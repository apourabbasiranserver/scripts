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
# Description : Adds a temporary TXT record to each DirectAdmin DNS zone and
#               deletes it to trigger DNS cluster synchronization.
# Team        : Tech Support L3
# Author      : Amir
# Version     : 1.0.0
# Usage       : directadmin_dns_cluster_sync.sh -f FILE [--dry-run] [--yes] [--delay SECONDS] [--verify --ns NS] [-v] [-h] [-V]
# Options     : -f FILE       Input file containing one domain per line (required)
#               --dry-run     Show planned changes without calling the API
#               --yes         Skip the interactive confirmation
#               --delay N     Seconds to wait between adding and deleting records (default: 1)
#               --verify      Query the domain SOA on the nameserver specified by --ns
#               --ns NS       Nameserver hostname or IP used with --verify
#               -v            Enable verbose trace logging
#               -h, --help    Show this help
#               -V, --version Show the script version
# Requires    : DirectAdmin, curl, root, /etc/virtual/domainowners; dig when --verify is used
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# ==========================================================

SCRIPT_VERSION="1.0.0"
DEFAULT_KEY_FILE="/root/.tsl3_da_key"
DA_API_URL="https://127.0.0.1:2222/CMD_API_DNS_CONTROL"
DA_ADMIN_USER="admin"
DOMAIN_OWNERS_FILE="/etc/virtual/domainowners"
INPUT_FILE=""
KEY_FILE="$DEFAULT_KEY_FILE"
DELAY_SECONDS=1
VERIFY_ENABLED=false
VERIFY_NS=""
CONFIRM_ENABLED=false
VERBOSE_ENABLED=false
DOMAIN_REGEX='^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z0-9][a-zA-Z0-9-]{0,61}[a-zA-Z0-9]$'
NS_REGEX='^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)*[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$'

# Function    : show_help
# Description : Prints usage information and supported options.
# Arguments   : None
# Returns     : 0
show_help() {
    cat <<'HELP'
Usage: directadmin_dns_cluster_sync.sh -f FILE [OPTIONS]

Options:
  -f FILE       Input file with one domain per line (required)
  --dry-run     Show planned changes without calling the DirectAdmin API
  --yes         Skip the interactive confirmation
  --delay N     Seconds to wait between adding and deleting records (default: 1)
  --verify      Query the domain SOA on the nameserver specified by --ns
  --ns NS       Nameserver hostname or IP used with --verify
  -v            Enable verbose trace logging
  -h, --help    Show this help
  -V, --version Show the script version

The API is contacted only over HTTPS on 127.0.0.1:2222. The admin Login Key is read
from /root/.tsl3_da_key, which must be owned by root and have mode 600.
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
            --dry-run)
                TSL3_DRY_RUN=true
                shift
                ;;
            --yes)
                CONFIRM_ENABLED=true
                shift
                ;;
            --delay)
                (($# >= 2)) || { echo_error "Option --delay requires a value."; return "$TSL3_EXIT_USAGE"; }
                [[ "$2" =~ ^[0-9]+$ ]] || { echo_error "Delay must be a non-negative integer."; return "$TSL3_EXIT_USAGE"; }
                DELAY_SECONDS="$2"
                shift 2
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
    return 0
}

# Function    : validate_configuration
# Description : Checks privileges, dependencies, input files, API key permissions and option combinations.
# Arguments   : None
# Returns     : 0 on success, standard TSL3 error code on failure
validate_configuration() {
    require_root || return "$TSL3_EXIT_PERMISSION"

    local required_binary
    for required_binary in curl awk stat base64; do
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

    [[ -n "$INPUT_FILE" ]] || { echo_error "Option -f is required."; return "$TSL3_EXIT_USAGE"; }
    [[ "$INPUT_FILE" != *"/../"* && "$INPUT_FILE" != "../"* && "$INPUT_FILE" != */.. && "$INPUT_FILE" != *$'\n'* ]] || {
        echo_error "Input file path contains an invalid traversal sequence."
        return "$TSL3_EXIT_USAGE"
    }
    [[ -f "$INPUT_FILE" && -r "$INPUT_FILE" ]] || { echo_error "Input file is missing or unreadable."; return "$TSL3_EXIT_DEPENDENCY"; }
    [[ -r "$DOMAIN_OWNERS_FILE" ]] || { echo_error "Domain ownership file is missing or unreadable."; return "$TSL3_EXIT_DEPENDENCY"; }
    [[ -f "$KEY_FILE" && -r "$KEY_FILE" ]] || { echo_error "Login Key file is missing or unreadable: $KEY_FILE"; return "$TSL3_EXIT_DEPENDENCY"; }

    local key_mode key_owner
    key_mode="$(stat -c '%a' "$KEY_FILE" 2>/dev/null)" || { echo_error "Unable to inspect Login Key file permissions."; return "$TSL3_EXIT_ERROR"; }
    key_owner="$(stat -c '%u' "$KEY_FILE" 2>/dev/null)" || { echo_error "Unable to inspect Login Key file ownership."; return "$TSL3_EXIT_ERROR"; }
    [[ "$key_mode" == "600" && "$key_owner" == "0" ]] || {
        echo_error "Login Key file must be owned by root and have mode 600."
        return "$TSL3_EXIT_PERMISSION"
    }

    [[ -d /usr/local/directadmin ]] || { echo_error "DirectAdmin installation was not detected."; return "$TSL3_EXIT_ERROR"; }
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
# Description : Sends a form-encoded API request using a temporary process-substitution curl config for authentication.
# Arguments   : $1 - owner, remaining arguments - form fields
# Returns     : Prints the API response; returns 1 on transport failure
api_request() {
    local owner="$1" api_key auth_header response
    shift
    api_key="$(< "$KEY_FILE")"
    [[ -n "$api_key" && "$api_key" != *$'\n'* ]] || { echo_error "Login Key file is empty or contains multiple lines."; return 1; }
    auth_header="$(printf '%s|%s:%s' "$DA_ADMIN_USER" "$owner" "$api_key" | base64 -w 0)"
    unset api_key

    # The credential is passed to curl through a private pipe, not in curl's command-line arguments.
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
    local response="$1" strict_delete="${2:-false}"
    [[ "$response" =~ (^|\&)error=0(\&|$) ]] || return 1
    local response_lower="${response,,}"
    response_lower="${response_lower//+/ }"
    if [[ "$strict_delete" == "true" && "$response_lower" =~ (did.not.exist|does.not.exist|not.found|no.matching) ]]; then
        return 1
    fi
    return 0
}

# Function    : verify_soa
# Description : Queries the configured nameserver for the domain SOA after the API changes.
# Arguments   : $1 - domain name
# Returns     : 0 when an SOA answer is received, otherwise 1
verify_soa() {
    local domain="$1" soa
    soa="$(dig +time=3 +tries=1 +short SOA "$domain" "@$VERIFY_NS" 2>/dev/null)" || return 1
    [[ -n "$soa" ]] || return 1
    echo_trace "SOA response from ${VERIFY_NS} for ${domain}: ${soa}"
}

# Function    : process_domain
# Description : Adds a unique temporary TXT record, waits, deletes it and optionally verifies the SOA.
# Arguments   : $1 - domain name
# Returns     : 0 on success, 1 on any domain-level failure
process_domain() {
    local domain="$1" owner record_name record_value add_response delete_response
    if ! owner="$(get_domain_owner "$domain")"; then
        echo_error "No unique valid DirectAdmin owner found for ${domain}."
        return 1
    fi

    record_name="tsl3-sync-${RANDOM}${RANDOM}-$(date +%s)"
    record_value="tsl3-sync-${RANDOM}-${RANDOM}-$(date +%s)"
    echo_info "Processing ${domain} (owner: ${owner})."

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would add TXT ${record_name}=${record_value}, wait ${DELAY_SECONDS}s, then delete it for ${domain}."
        return 0
    fi

    if ! add_response="$(api_request "$owner" \
        --data-urlencode "domain=${domain}" \
        --data-urlencode "action=add" \
        --data-urlencode "type=TXT" \
        --data-urlencode "name=${record_name}" \
        --data-urlencode "value=${record_value}" \
        --data-urlencode "add=Add")"; then
        return 1
    fi
    if ! api_response_ok "$add_response"; then
        echo_error "DirectAdmin rejected the TXT add request for ${domain}."
        echo_log_only "Add API response for ${domain}: ${add_response}"
        return 1
    fi
    echo_success "Temporary TXT record added for ${domain}."

    sleep "$DELAY_SECONDS"
    if ! delete_response="$(api_request "$owner" \
        --data-urlencode "domain=${domain}" \
        --data-urlencode "action=select" \
        --data-urlencode "txtrecs0=name=${record_name}&value=${record_value}" \
        --data-urlencode "delete=Delete Selected")"; then
        echo_error "Delete request failed; leftover TXT record: ${record_name}.${domain} = ${record_value}"
        echo_log_only "Leftover TXT record for manual cleanup: domain=${domain}, name=${record_name}, value=${record_value}"
        return 1
    fi
    if ! api_response_ok "$delete_response" true; then
        echo_error "TXT deletion was not confirmed; leftover TXT record: ${record_name}.${domain} = ${record_value}"
        echo_log_only "Leftover TXT record for manual cleanup: domain=${domain}, name=${record_name}, value=${record_value}; response=${delete_response}"
        return 1
    fi
    echo_success "Temporary TXT record deleted for ${domain}."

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

# Function    : main
# Description : Coordinates argument parsing, validation, confirmation and domain processing.
# Arguments   : $@ - command-line arguments
# Returns     : Standard TSL3 exit code
main() {
    local rc=0 domain line_number=0 processed=0 failed=0 valid_domains=0 answer
    parse_arguments "$@" || return $?
    echo_info "Version ${SCRIPT_VERSION}"
    [[ "$VERBOSE_ENABLED" == "true" ]] && echo_trace "Verbose logging enabled."

    validate_configuration || return $?

    if [[ "$TSL3_DRY_RUN" != "true" && "$CONFIRM_ENABLED" != "true" ]]; then
        if [[ ! -t 0 ]]; then
            echo_error "Non-interactive execution requires --yes (or use --dry-run)."
            return "$TSL3_EXIT_USAGE"
        fi
        echo_warning "This will add and delete temporary TXT records for every valid domain in ${INPUT_FILE}."
        echo_warning "Continue? Enter y to proceed; any other response cancels."
        read -r answer
        [[ "$answer" =~ ^[Yy]$ ]] || { echo_notice "Operation cancelled by user."; return "$TSL3_EXIT_OK"; }
    fi

    while IFS= read -r domain || [[ -n "$domain" ]]; do
        line_number=$((line_number + 1))
        domain="${domain%$'\r'}"
        [[ -z "$domain" || "$domain" == \#* ]] && continue
        if [[ ${#domain} -gt 253 || ! "$domain" =~ $DOMAIN_REGEX ]]; then
            echo_error "Invalid domain at input line ${line_number}; skipping."
            failed=$((failed + 1))
            continue
        fi
        valid_domains=$((valid_domains + 1))
        if process_domain "$domain"; then
            processed=$((processed + 1))
        else
            failed=$((failed + 1))
        fi
    done < "$INPUT_FILE"

    if ((valid_domains == 0)); then
        echo_error "The input file contains no valid domain entries."
        return "$TSL3_EXIT_ERROR"
    fi
    echo_info "Finished: ${processed} processed, ${failed} failed."
    ((failed == 0)) || rc="$TSL3_EXIT_ERROR"
    return "$rc"
}

main "$@"
