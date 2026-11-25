#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="directadmin_dns_cluster_sync"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : directadmin_dns_cluster_sync.sh
# Description : Adds temporary TXT records to DirectAdmin DNS zones, then
#               removes the exact records in a separate invocation.
# Team        : Tech Support L3
# Author      : Amir
# Version     : 1.1.0
# Usage       : directadmin_dns_cluster_sync.sh -f FILE --add|--delete [OPTIONS]
# Options     : -f FILE       Domain list (required)
#               --add         Add one unique TXT record per domain and save a manifest
#               --delete      Delete only records previously saved in the manifest
#               --manifest    Manifest path (default: /var/lib/tsl3/directadmin_dns_cluster_sync/manifest.tsv)
#               --dry-run     Show planned operations without changing DNS or manifest
#               --yes         Skip interactive confirmation
#               --verify      Query the domain SOA on the nameserver specified by --ns
#               --ns NS       Nameserver hostname or IP used with --verify
#               -v            Enable verbose trace logging
#               -h, --help    Show this help
#               -V, --version Show the script version
# Requires    : DirectAdmin, curl, awk, stat, base64, flock, mktemp, mv, rm, date;
#               /etc/virtual/domainowners; dig when --verify is used
# Exit codes  : 0 OK, 1 operation error, 2 usage, 3 dependency, 4 permission
# ==========================================================

SCRIPT_VERSION="1.1.0"
DEFAULT_KEY_FILE="/root/.tsl3_da_key"
DEFAULT_MANIFEST="/var/lib/tsl3/directadmin_dns_cluster_sync/manifest.tsv"
DA_API_URL="https://127.0.0.1:2222/CMD_API_DNS_CONTROL"
DA_ADMIN_USER="admin"
DOMAIN_OWNERS_FILE="/etc/virtual/domainowners"
INPUT_FILE=""
MANIFEST_FILE="$DEFAULT_MANIFEST"
MODE=""
VERIFY_ENABLED=false
VERIFY_NS=""
CONFIRM_ENABLED=false
VERBOSE_ENABLED=false
DOMAIN_REGEX='^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z0-9][a-zA-Z0-9-]{0,61}[a-zA-Z0-9]$'
NS_REGEX='^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)*[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$'
DOMAINS=()
LOCK_FD=9

# Function    : show_help
# Description : Prints usage information and supported options.
# Arguments   : None
# Returns     : 0
show_help() {
    cat <<'HELP'
Usage: directadmin_dns_cluster_sync.sh -f FILE --add|--delete [OPTIONS]

Modes (choose exactly one):
  --add         Add one unique TXT record per domain and save it in the manifest
  --delete      Delete only records previously saved in the manifest

Options:
  -f FILE       Input file with one domain per line (required)
  --manifest    Manifest path (default: /var/lib/tsl3/directadmin_dns_cluster_sync/manifest.tsv)
  --dry-run     Show planned operations without changing DNS or manifest
  --yes         Skip the interactive confirmation
  --verify      Query the domain SOA on the nameserver specified by --ns
  --ns NS       Nameserver hostname or IP used with --verify
  -v            Enable verbose trace logging
  -h, --help    Show this help
  -V, --version Show the script version

Run --add first, wait for DNS cluster synchronization, then run --delete.
The Login Key is read from /root/.tsl3_da_key (root-owned, mode 600).
The manifest stores pending TXT records so a later --delete can remove the exact records.
HELP
}

# Function    : parse_arguments
# Description : Parses command-line options and rejects unknown or incomplete arguments.
# Arguments   : $@ - command-line arguments
# Returns     : 0 on success, 2 on invalid usage
parse_arguments() {
    while (($#)); do
        case "$1" in
            -f)
                (($# >= 2)) || { echo_error "Option -f requires a file path."; return "$TSL3_EXIT_USAGE"; }
                INPUT_FILE="$2"
                shift 2
                ;;
            --add|--delete)
                [[ -z "$MODE" ]] || { echo_error "Choose only one operation: --add or --delete."; return "$TSL3_EXIT_USAGE"; }
                MODE="${1#--}"
                shift
                ;;
            --manifest)
                (($# >= 2)) || { echo_error "Option --manifest requires a file path."; return "$TSL3_EXIT_USAGE"; }
                MANIFEST_FILE="$2"
                shift 2
                ;;
            --dry-run)
                TSL3_DRY_RUN=true
                shift
                ;;
            --yes)
                CONFIRM_ENABLED=true
                shift
                ;;
            --verify)
                VERIFY_ENABLED=true
                shift
                ;;
            --ns)
                (($# >= 2)) || { echo_error "Option --ns requires a nameserver."; return "$TSL3_EXIT_USAGE"; }
                VERIFY_NS="$2"
                shift 2
                ;;
            -v|--verbose)
                VERBOSE_ENABLED=true
                shift
                ;;
            -h|--help)
                show_help
                exit "$TSL3_EXIT_OK"
                ;;
            -V|--version)
                printf '%s\n' "$SCRIPT_VERSION"
                exit "$TSL3_EXIT_OK"
                ;;
            --)
                shift
                (($# == 0)) || { echo_error "Positional arguments are not supported."; return "$TSL3_EXIT_USAGE"; }
                ;;
            *)
                echo_error "Unknown option: $1"
                return "$TSL3_EXIT_USAGE"
                ;;
        esac
    done

    [[ -n "$MODE" ]] || { echo_error "Choose --add or --delete."; return "$TSL3_EXIT_USAGE"; }
    [[ -n "$INPUT_FILE" ]] || { echo_error "Option -f is required."; return "$TSL3_EXIT_USAGE"; }
    return 0
}

# Function    : load_domains
# Description : Validates and loads unique domain names from the input file.
# Arguments   : None
# Returns     : 0 when at least one valid domain exists; 1 otherwise
load_domains() {
    local domain line_number=0 invalid_count=0
    while IFS= read -r domain || [[ -n "$domain" ]]; do
        line_number=$((line_number + 1))
        domain="${domain%$'\r'}"
        [[ -z "$domain" || "$domain" == \#* ]] && continue
        if [[ ${#domain} -gt 253 || ! "$domain" =~ $DOMAIN_REGEX ]]; then
            echo_error "Invalid domain at input line ${line_number}; skipping."
            invalid_count=$((invalid_count + 1))
            continue
        fi
        if ! domain_in_list "$domain"; then
            DOMAINS+=("$domain")
        fi
    done < "$INPUT_FILE"

    if ((${#DOMAINS[@]} == 0)); then
        echo_error "The input file contains no valid domain entries."
        return 1
    fi
    if ((invalid_count > 0)); then
        echo_warning "${invalid_count} invalid input line(s) will be skipped."
    fi
    return 0
}

# Function    : domain_in_list
# Description : Checks whether a domain is in the validated input array.
# Arguments   : $1 - domain name
# Returns     : 0 when found, 1 otherwise
domain_in_list() {
    local item
    for item in "${DOMAINS[@]}"; do
        [[ "$item" == "$1" ]] && return 0
    done
    return 1
}

# Function    : validate_configuration
# Description : Checks privileges, dependencies, input files, API key and manifest paths.
# Arguments   : None
# Returns     : 0 on success, standard TSL3 error code on failure
validate_configuration() {
    require_root || return "$TSL3_EXIT_PERMISSION"

    local required_binary
    for required_binary in curl awk stat base64 flock mktemp mv rm date dirname install cat chmod chown; do
        check_binary "$required_binary" || { echo_error "Required binary not found: ${required_binary}"; return "$TSL3_EXIT_DEPENDENCY"; }
    done
    if [[ "$VERIFY_ENABLED" == "true" ]]; then
        check_binary dig || { echo_error "Required binary not found: dig"; return "$TSL3_EXIT_DEPENDENCY"; }
        [[ -n "$VERIFY_NS" && "$VERIFY_NS" =~ $NS_REGEX ]] || {
            echo_error "--verify requires a valid nameserver supplied with --ns."
            return "$TSL3_EXIT_USAGE"
        }
    elif [[ -n "$VERIFY_NS" ]]; then
        echo_error "Option --ns can only be used with --verify."
        return "$TSL3_EXIT_USAGE"
    fi

    [[ "$INPUT_FILE" != *"/../"* && "$INPUT_FILE" != "../"* && "$INPUT_FILE" != */.. && "$INPUT_FILE" != *$'\n'* ]] || {
        echo_error "Input file path contains an invalid traversal sequence."
        return "$TSL3_EXIT_USAGE"
    }
    [[ -f "$INPUT_FILE" && -r "$INPUT_FILE" ]] || { echo_error "Input file is missing or unreadable."; return "$TSL3_EXIT_DEPENDENCY"; }
    [[ -r "$DOMAIN_OWNERS_FILE" ]] || { echo_error "Domain ownership file is missing or unreadable."; return "$TSL3_EXIT_DEPENDENCY"; }
    [[ -f "$DEFAULT_KEY_FILE" && -r "$DEFAULT_KEY_FILE" ]] || { echo_error "Login Key file is missing or unreadable: $DEFAULT_KEY_FILE"; return "$TSL3_EXIT_DEPENDENCY"; }

    local key_mode key_owner manifest_dir
    key_mode="$(stat -c '%a' "$DEFAULT_KEY_FILE" 2>/dev/null)" || { echo_error "Unable to inspect Login Key file permissions."; return "$TSL3_EXIT_ERROR"; }
    key_owner="$(stat -c '%u' "$DEFAULT_KEY_FILE" 2>/dev/null)" || { echo_error "Unable to inspect Login Key file ownership."; return "$TSL3_EXIT_ERROR"; }
    [[ "$key_mode" == "600" && "$key_owner" == "0" ]] || {
        echo_error "Login Key file must be owned by root and have mode 600."
        return "$TSL3_EXIT_PERMISSION"
    }

    [[ -d /usr/local/directadmin ]] || { echo_error "DirectAdmin installation was not detected."; return "$TSL3_EXIT_ERROR"; }
    [[ "$MANIFEST_FILE" == /* && "$MANIFEST_FILE" != *$'\n'* ]] || { echo_error "Manifest path must be an absolute path without newlines."; return "$TSL3_EXIT_USAGE"; }
    manifest_dir="$(dirname "$MANIFEST_FILE")"
    if [[ "$TSL3_DRY_RUN" != "true" ]]; then
        run_or_dry install -d -o root -g root -m 700 "$manifest_dir" || return "$TSL3_EXIT_ERROR"
        exec {LOCK_FD}>"${MANIFEST_FILE}.lock" || { echo_error "Unable to open manifest lock file."; return "$TSL3_EXIT_ERROR"; }
        flock -n "$LOCK_FD" || { echo_error "Another script instance is using this manifest."; return "$TSL3_EXIT_ERROR"; }
        if [[ ! -e "$MANIFEST_FILE" ]]; then
            run_or_dry install -o root -g root -m 600 /dev/null "$MANIFEST_FILE" || return "$TSL3_EXIT_ERROR"
        fi
    fi
    if [[ -e "$MANIFEST_FILE" ]]; then
        [[ -f "$MANIFEST_FILE" && -r "$MANIFEST_FILE" ]] || { echo_error "Manifest is not a readable regular file."; return "$TSL3_EXIT_PERMISSION"; }
        local manifest_mode manifest_owner
        manifest_mode="$(stat -c '%a' "$MANIFEST_FILE" 2>/dev/null)" || return "$TSL3_EXIT_ERROR"
        manifest_owner="$(stat -c '%u' "$MANIFEST_FILE" 2>/dev/null)" || return "$TSL3_EXIT_ERROR"
        [[ "$manifest_mode" == "600" && "$manifest_owner" == "0" ]] || {
            echo_error "Manifest must be owned by root and have mode 600."
            return "$TSL3_EXIT_PERMISSION"
        }
    elif [[ "$MODE" == "delete" ]]; then
        echo_error "Manifest does not exist: ${MANIFEST_FILE}"
        return "$TSL3_EXIT_DEPENDENCY"
    fi
    return 0
}

# Function    : get_domain_owner
# Description : Resolves the exact DirectAdmin owner for a domain.
# Arguments   : $1 - domain name
# Returns     : Prints the owner; returns 1 when no unique valid owner exists
get_domain_owner() {
    local domain="$1" owner
    owner="$(awk -F: -v target="$domain" '$1 == target { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2 }' "$DOMAIN_OWNERS_FILE")"
    [[ "$owner" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,30}$ ]] || return 1
    printf '%s' "$owner"
}

# Function    : api_request
# Description : Sends a form-encoded API request using a private curl config for authentication.
# Arguments   : $1 - owner, remaining arguments - form fields
# Returns     : Prints the API response; returns 1 on transport failure
api_request() {
    local owner="$1" api_key auth_header response
    shift
    api_key="$(< "$DEFAULT_KEY_FILE")"
    [[ -n "$api_key" && "$api_key" != *$'\n'* ]] || { echo_error "Login Key file is empty or contains multiple lines."; return 1; }
    auth_header="$(printf '%s|%s:%s' "$DA_ADMIN_USER" "$owner" "$api_key" | base64 -w 0)"
    unset api_key

    if ! response="$(curl --silent --show-error --fail --insecure --proto '=https' \
        --connect-timeout 5 --max-time 20 --max-redirs 0 \
        --config <(printf 'header = "Authorization: Basic %s"\n' "$auth_header") \
        --request POST "$DA_API_URL" "$@" 2>/dev/null)"; then
        unset auth_header
        echo_error "DirectAdmin API request failed for an owner account."
        return 1
    fi
    unset auth_header
    printf '%s' "$response"
}

# Function    : api_response_ok
# Description : Checks the DirectAdmin API error field and optional deletion details.
# Arguments   : $1 - response body, $2 - strict deletion check (true or false)
# Returns     : 0 when the API reports success, otherwise 1
api_response_ok() {
    local response="$1" strict_delete="${2:-false}" response_lower
    [[ "$response" =~ (^|\&)error=0(\&|$) ]] || return 1
    response_lower="${response,,}"
    response_lower="${response_lower//+/ }"
    if [[ "$strict_delete" == "true" && "$response_lower" =~ (did.not.exist|does.not.exist|not.found|no.matching) ]]; then
        return 1
    fi
    return 0
}

# Function    : verify_soa
# Description : Queries the configured nameserver for the domain SOA.
# Arguments   : $1 - domain name
# Returns     : 0 when an SOA answer is received, otherwise 1
verify_soa() {
    local domain="$1" soa
    soa="$(dig +time=3 +tries=1 +short SOA "$domain" "@$VERIFY_NS" 2>/dev/null)" || return 1
    [[ -n "$soa" ]] || return 1
    echo_trace "SOA response from ${VERIFY_NS} for ${domain}: ${soa}"
}

# Function    : manifest_append
# Description : Atomically appends a successfully created TXT record to the manifest.
# Arguments   : $1 - domain, $2 - owner, $3 - record name, $4 - record value
# Returns     : 0 on success, 1 otherwise
manifest_append_impl() {
    local line temp_file
    line="$1"$'\t'"$2"$'\t'"$3"$'\t'"$4"
    temp_file="$(mktemp "${MANIFEST_FILE}.tmp.XXXXXX")" || return 1
    if ! cat -- "$MANIFEST_FILE" > "$temp_file" || ! printf '%s\n' "$line" >> "$temp_file"; then
        rm -f -- "$temp_file"
        return 1
    fi
    chmod 600 "$temp_file" && chown root:root "$temp_file" && mv -f -- "$temp_file" "$MANIFEST_FILE"
}

# Function    : manifest_append
# Description : Routes the manifest update through the TSL3 dry-run wrapper.
# Arguments   : $1 - domain, $2 - owner, $3 - record name, $4 - record value
# Returns     : 0 on success, 1 otherwise
manifest_append() {
    run_or_dry manifest_append_impl "$@"
}

# Function    : manifest_remove_line
# Description : Atomically removes one exact manifest entry after confirmed deletion.
# Arguments   : $1 - exact manifest line
# Returns     : 0 on success, 1 otherwise
manifest_remove_line_impl() {
    local target="$1" temp_file line
    temp_file="$(mktemp "${MANIFEST_FILE}.tmp.XXXXXX")" || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == "$target" ]] || printf '%s\n' "$line" >> "$temp_file"
    done < "$MANIFEST_FILE"
    if ! chmod 600 "$temp_file" || ! chown root:root "$temp_file" || ! mv -f -- "$temp_file" "$MANIFEST_FILE"; then
        rm -f -- "$temp_file"
        return 1
    fi
}

# Function    : manifest_remove_line
# Description : Routes manifest cleanup through the TSL3 dry-run wrapper.
# Arguments   : $1 - exact manifest line
# Returns     : 0 on success, 1 otherwise
manifest_remove_line() {
    run_or_dry manifest_remove_line_impl "$@"
}

# Function    : manifest_has_domain
# Description : Checks whether a pending TXT record already exists for a domain.
# Arguments   : $1 - domain name
# Returns     : 0 when a record exists, 1 otherwise
manifest_has_domain() {
    [[ -f "$MANIFEST_FILE" ]] || return 1
    awk -F '\t' -v target="$1" '$1 == target { found=1 } END { exit !found }' "$MANIFEST_FILE"
}

# Function    : add_domain
# Description : Adds one unique TXT record and persists its details immediately.
# Arguments   : $1 - domain name
# Returns     : 0 on success, 1 on failure
add_domain() {
    local domain="$1" owner record_name record_value response
    if ! owner="$(get_domain_owner "$domain")"; then
        echo_error "No unique valid DirectAdmin owner found for ${domain}."
        return 1
    fi
    if manifest_has_domain "$domain"; then
        echo_warning "A pending TXT record is already tracked for ${domain}; skipping add."
        return 1
    fi

    record_name="tsl3-sync-${RANDOM}${RANDOM}-$(date +%s)"
    record_value="tsl3-sync-${RANDOM}-${RANDOM}-$(date +%s)"
    echo_info "Adding TXT record for ${domain} (owner: ${owner})."
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would add TXT ${record_name}.${domain} = ${record_value}."
        return 0
    fi

    if ! response="$(run_or_dry api_request "$owner" \
        --data-urlencode "domain=${domain}" \
        --data-urlencode "action=add" \
        --data-urlencode "type=TXT" \
        --data-urlencode "name=${record_name}" \
        --data-urlencode "value=${record_value}" \
        --data-urlencode "add=Add")"; then
        return 1
    fi
    if ! api_response_ok "$response"; then
        echo_error "DirectAdmin rejected the TXT add request for ${domain}."
        echo_log_only "Add API response for ${domain}: ${response}"
        return 1
    fi

    if ! manifest_append "$domain" "$owner" "$record_name" "$record_value"; then
        echo_error "TXT was added but manifest update failed for ${domain}."
        echo_log_only "Untracked TXT record requires manual cleanup: domain=${domain}, name=${record_name}, value=${record_value}"
        return 1
    fi
    echo_success "TXT record added and saved to manifest for ${domain}."
    return 0
}

# Function    : delete_domain_record
# Description : Deletes one tracked TXT record and removes it from the manifest only after confirmation.
# Arguments   : $1 - manifest line
# Returns     : 0 on success, 1 on failure
delete_domain_record() {
    local line="$1" domain owner record_name record_value response
    IFS=$'\t' read -r domain owner record_name record_value <<< "$line"
    if [[ ! "$domain" =~ $DOMAIN_REGEX || ! "$owner" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,30}$ || ! "$record_name" =~ ^tsl3-sync-[a-zA-Z0-9-]+$ || ! "$record_value" =~ ^tsl3-sync-[a-zA-Z0-9-]+$ ]]; then
        echo_error "Invalid manifest entry; leaving it untouched."
        echo_log_only "Invalid manifest line: ${line}"
        return 1
    fi
    if ! domain_in_list "$domain"; then
        return 2
    fi

    echo_info "Deleting tracked TXT record for ${domain} (owner: ${owner})."
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would delete TXT ${record_name}.${domain} = ${record_value}."
        return 0
    fi
    if ! response="$(run_or_dry api_request "$owner" \
        --data-urlencode "domain=${domain}" \
        --data-urlencode "action=select" \
        --data-urlencode "txtrecs0=name=${record_name}&value=${record_value}" \
        --data-urlencode "delete=Delete Selected")"; then
        echo_error "Delete request failed; tracked TXT remains in manifest for ${domain}."
        return 1
    fi
    if ! api_response_ok "$response" true; then
        echo_error "TXT deletion was not confirmed; manifest entry retained for ${domain}."
        echo_log_only "Delete API response for ${domain}: ${response}"
        return 1
    fi
    if ! manifest_remove_line "$line"; then
        echo_error "TXT was deleted but manifest cleanup failed for ${domain}."
        return 1
    fi
    echo_success "Tracked TXT record deleted for ${domain}."
    if [[ "$VERIFY_ENABLED" == "true" ]]; then
        if verify_soa "$domain"; then
            echo_success "SOA query succeeded for ${domain} on ${VERIFY_NS}."
        else
            echo_error "SOA query failed for ${domain} on ${VERIFY_NS}."
            return 1
        fi
    fi
    return 0
}

# Function    : process_add
# Description : Adds one tracked TXT record for each validated domain.
# Arguments   : None
# Returns     : 0 when all domains succeed, 1 otherwise
process_add() {
    local domain processed=0 failed=0
    for domain in "${DOMAINS[@]}"; do
        if add_domain "$domain"; then
            processed=$((processed + 1))
        else
            failed=$((failed + 1))
        fi
    done
    echo_info "Add phase finished: ${processed} successful, ${failed} failed or skipped."
    ((failed == 0))
}

# Function    : process_delete
# Description : Deletes tracked records for domains selected by the input file.
# Arguments   : None
# Returns     : 0 when all selected records succeed, 1 otherwise
process_delete() {
    local line domain processed=0 failed=0 selected=0 rc
    local -a manifest_lines=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        manifest_lines+=("$line")
    done < "$MANIFEST_FILE"

    for line in "${manifest_lines[@]}"; do
        domain="${line%%$'\t'*}"
        domain_in_list "$domain" || continue
        selected=$((selected + 1))
        if delete_domain_record "$line"; then
            processed=$((processed + 1))
        else
            rc=$?
            if ((rc != 2)); then
                failed=$((failed + 1))
            fi
        fi
    done
    if ((selected == 0)); then
        echo_warning "No pending manifest records matched the input domains."
    fi
    echo_info "Delete phase finished: ${processed} successful, ${failed} failed."
    ((failed == 0))
}

# Function    : main
# Description : Coordinates argument parsing, validation, locking and the selected operation.
# Arguments   : $@ - command-line arguments
# Returns     : Standard TSL3 exit code
main() {
    local answer rc
    parse_arguments "$@" || return $?
    echo_info "Version ${SCRIPT_VERSION}"
    [[ "$VERBOSE_ENABLED" == "true" ]] && echo_trace "Verbose logging enabled."

    validate_configuration || return $?
    load_domains || return "$TSL3_EXIT_ERROR"

    if [[ "$TSL3_DRY_RUN" != "true" && "$CONFIRM_ENABLED" != "true" ]]; then
        if [[ ! -t 0 ]]; then
            echo_error "Non-interactive execution requires --yes (or use --dry-run)."
            return "$TSL3_EXIT_USAGE"
        fi
        echo_warning "This will run the ${MODE} operation for ${#DOMAINS[@]} domain(s)."
        echo_warning "Continue? Enter y to proceed; any other response cancels."
        read -r answer
        [[ "$answer" =~ ^[Yy]$ ]] || { echo_notice "Operation cancelled by user."; return "$TSL3_EXIT_OK"; }
    fi

    if [[ "$MODE" == "add" ]]; then
        process_add
        rc=$?
    else
        process_delete
        rc=$?
    fi
    ((rc == 0)) || return "$TSL3_EXIT_ERROR"
    return "$TSL3_EXIT_OK"
}

main "$@"
