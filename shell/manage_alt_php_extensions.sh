#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="manage_alt_php_extensions"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : manage_alt_php_extensions.sh
# Description : Audits, enables and disables CloudLinux ALT-PHP extensions
#               through selectorctl for global defaults and all existing users.
# Team        : Tech Support L3
# Author      : ar.hosseini
# Version     : 1.2.0
# Usage       : bash manage_alt_php_extensions.sh [-e MODULE[,MODULE...]] [-p VERSION|all] [--check|--enable|--disable|--list] [--dry-run] [--yes] [--force-disable-conflict]
# Options     : -e, --ext MODULE             Extension name
#               -p, --php VERSION|all       ALT-PHP version (8.2, 82, php82) or all
#               --check                    Inspect current state (default)
#               --enable                   Enable globally and for all existing users
#               --disable                  Disable globally and for all existing users
#               --list                     List extensions and their selectorctl state
#               --dry-run                  Show changes without applying them
#               -y, --yes                  Skip confirmation prompts
#               --force-disable-conflict   Disable conflicting extensions before enabling
#               -v, --verbose              Show detailed diagnostics
#               -V, --version              Print script version
#               -h, --help                 Print this help
# Requires    : CloudLinux OS (including AlmaLinux-based CloudLinux 10), cldetect or legacy OS detection, selectorctl, curl; optional dnf/yum and repoquery; root for changes
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : /etc/cl.selector/php.extensions.conflicts (read-only, optional)
# ==========================================================

SCRIPT_VERSION="1.2.0"
echo_info "Version: $SCRIPT_VERSION"
CONFLICTS_FILE="/etc/cl.selector/php.extensions.conflicts"
ALT_PHP_ROOT="/opt/alt"
ACTION="check"
EXTENSION=""
PHP_VERSION=""
EXTENSION_PROVIDED=false
PHP_PROVIDED=false
DRY_RUN_REQUESTED=false
ASSUME_YES=false
FORCE_DISABLE_CONFLICT=false
VERBOSE=false
ACTIVE_UNMANAGED_CONFLICTS=()

# Default extension set requested for the TSL3 ALT-PHP baseline.
# Built-in extensions are checked through selectorctl and are not force-installed.
DEFAULT_EXTENSIONS=(
    spl reflection phar pdo core ctype calendar bz2 sourceguardian simplexml
    filter exif dom date curl i360 hash gettext gd ftp json ioncube_loader imap
    igbinary iconv mysqli msgpack mbstring litespeed libxml pdo_mysql pcre pcntl
    openssl mysqlnd session redis readline posix pdo_sqlite tokenizer standard
    sqlite3 sockets shmop zip xsl xmlwriter xmlreader xml zlib
)
REQUESTED_EXTENSIONS=()

# Function    : print_help
# Description : Prints command usage and supported options.
# Arguments   : none
# Returns     : 0
print_help() {
    cat <<'HELP'
Usage:
  bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/manage_alt_php_extensions.sh) [options]

Options:
  -e, --ext MODULE[,MODULE...] Extension name(s), comma-separated
  -p, --php VERSION|all        ALT-PHP version: 82, 8.2, php82, or all
      If --ext is omitted, the predefined extension set is processed.
      --check                  Inspect current state (default)
      --enable                 Enable globally and for all existing users
      --disable                Disable globally and for all existing users
      --list                   List extensions and selectorctl state
      --dry-run                Show changes without applying them
      -y, --yes                Skip confirmation prompts
      --force-disable-conflict Disable conflicts before enabling (requires --yes or confirmation)
  -v, --verbose                Show detailed diagnostics
  -V, --version                Print script version
  -h, --help                   Print this help

Examples:
  bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/manage_alt_php_extensions.sh) -e redis -p 82 --check
  bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/manage_alt_php_extensions.sh) -p all --enable --yes
  bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/manage_alt_php_extensions.sh) -e redis -p all --enable
  bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/manage_alt_php_extensions.sh) -e redis -p 8.2 --enable --dry-run
HELP
}

# Function    : parse_arguments
# Description : Parses and validates command-line options.
# Arguments   : $@ - command-line arguments
# Returns     : 0 on success, 2 on invalid usage
parse_arguments() {
    while (($#)); do
        case "$1" in
            -e|--ext)
                (($# >= 2)) || { echo_error "Missing value for $1"; return 2; }
                EXTENSION="$2"; EXTENSION_PROVIDED=true; shift 2 ;;
            --ext=*) EXTENSION="${1#*=}"; EXTENSION_PROVIDED=true; shift ;;
            -p|--php)
                (($# >= 2)) || { echo_error "Missing value for $1"; return 2; }
                PHP_VERSION="$2"; PHP_PROVIDED=true; shift 2 ;;
            --php=*) PHP_VERSION="${1#*=}"; PHP_PROVIDED=true; shift ;;
            --check) ACTION="check"; shift ;;
            --enable) ACTION="enable"; shift ;;
            --disable) ACTION="disable"; shift ;;
            --list) ACTION="list"; shift ;;
            --dry-run) DRY_RUN_REQUESTED=true; shift ;;
            --yes|-y) ASSUME_YES=true; shift ;;
            --force-disable-conflict) FORCE_DISABLE_CONFLICT=true; shift ;;
            -v|--verbose) VERBOSE=true; shift ;;
            -V|--version) echo_message "$SCRIPT_VERSION"; exit 0 ;;
            -h|--help) print_help; exit 0 ;;
            --) shift; (($# == 0)) || { echo_error "Unexpected positional arguments"; return 2; } ;;
            *) echo_error "Unknown option: $1"; return 2 ;;
        esac
    done

    if [[ "$ACTION" == "list" && -n "$EXTENSION" ]]; then
        echo_warning "--ext is ignored with --list."
    fi
    if [[ "$FORCE_DISABLE_CONFLICT" == "true" && "$ACTION" != "enable" ]]; then
        echo_error "--force-disable-conflict can only be used with --enable."
        return 2
    fi
    if [[ "$EXTENSION_PROVIDED" == "true" && -z "$EXTENSION" ]]; then
        echo_error "Extension name cannot be empty."
        return 2
    fi
    if [[ "$PHP_PROVIDED" == "true" && -z "$PHP_VERSION" ]]; then
        echo_error "PHP version cannot be empty."
        return 2
    fi
    if [[ -n "$EXTENSION" ]] && ! [[ "$EXTENSION" =~ ^[A-Za-z0-9_,]+$ ]]; then
        echo_error "Invalid extension list: $EXTENSION"
        return 2
    fi
    if [[ -n "$PHP_VERSION" ]]; then
        PHP_VERSION="${PHP_VERSION,,}"
        PHP_VERSION="${PHP_VERSION#php}"
        if [[ "$PHP_VERSION" == "all" ]]; then
            PHP_VERSION="all"
        else
            PHP_VERSION="${PHP_VERSION//./}"
            [[ -n "$PHP_VERSION" && "$PHP_VERSION" =~ ^[0-9]{2,3}$ ]] || {
                echo_error "Invalid PHP version; use 82, 8.2, php82, or all."
                return 2
            }
        fi
    fi
    if [[ "$PHP_PROVIDED" == "true" && -z "$PHP_VERSION" ]]; then
        echo_error "PHP version cannot be empty."
        return 2
    fi
    if [[ "$DRY_RUN_REQUESTED" == "true" ]]; then
        TSL3_DRY_RUN=true
    fi
    return 0
}

# Function    : prepare_extension_list
# Description : Builds the requested extension list from --ext or the predefined baseline.
# Arguments   : none
# Returns     : fills REQUESTED_EXTENSIONS with unique normalized names
prepare_extension_list() {
    local item normalized
    local -A seen=()
    REQUESTED_EXTENSIONS=()
    if [[ "$ACTION" == "list" ]]; then
        return 0
    fi
    if [[ -n "$EXTENSION" ]]; then
        IFS=',' read -r -a REQUESTED_EXTENSIONS <<< "$EXTENSION"
    else
        REQUESTED_EXTENSIONS=("${DEFAULT_EXTENSIONS[@]}")
        echo_info "No --ext specified; using the predefined TSL3 extension set (${#REQUESTED_EXTENSIONS[@]} extensions)."
    fi
    local -a unique=()
    for item in "${REQUESTED_EXTENSIONS[@]}"; do
        normalized="${item,,}"
        [[ "$normalized" =~ ^[a-z0-9_]+$ ]] || {
            echo_error "Invalid extension name in list: $item"
            return 2
        }
        [[ -n "${seen[$normalized]:-}" ]] && continue
        seen[$normalized]=1
        unique+=("$normalized")
    done
    REQUESTED_EXTENSIONS=("${unique[@]}")
    ((${#REQUESTED_EXTENSIONS[@]})) || { echo_error "Extension list is empty."; return 2; }
}

# Function    : get_available_versions
# Description : Reads installed ALT-PHP alternatives from selectorctl.
# Arguments   : none
# Returns     : prints normalized versions, one per line
get_available_versions() {
    local output version full path
    output=$(selectorctl --list 2>&1) || {
        echo_error "selectorctl --list failed: $output" >&2
        return 1
    }
    while read -r version full path _; do
        [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]] || continue
        local normalized="${version//./}"
        [[ -d "${ALT_PHP_ROOT}/php${normalized}" ]] || {
            echo_warning "selectorctl listed PHP $version but ${ALT_PHP_ROOT}/php${normalized} is missing; skipping it." >&2
            continue
        }
        printf '%s\n' "$normalized"
    done <<< "$output" | sort -Vu
}


# Function    : display_php_version
# Description : Formats a normalized ALT-PHP suffix as a dotted version.
# Arguments   : $1 - normalized version suffix
# Returns     : prints dotted version
display_php_version() {
    local version="$1"
    if ((${#version} == 3)); then
        printf '%s.%s\n' "${version:0:2}" "${version:2}"
    else
        printf '%s.%s\n' "${version:0:1}" "${version:1}"
    fi
}

# Function    : read_prompt
# Description : Reads interactive input from the controlling terminal, not script stdin.
# Arguments   : $1 - prompt text
# Returns     : sets REPLY and returns 0, or 1 when no terminal is available
read_prompt() {
    local prompt="$1"
    [[ -r /dev/tty && -w /dev/tty ]] || { echo_error "Interactive input requires a terminal; provide the required command-line options."; return 1; }
    read -r -p "$prompt" REPLY </dev/tty || return 1
}

# Function    : choose_php_version
# Description : Selects a PHP version from the supplied argument or interactively.
# Arguments   : none
# Returns     : sets SELECTED_VERSIONS array
choose_php_version() {
    local choice i=1 available_output version
    local -a available=()
    available_output=$(get_available_versions) || return 1
    if [[ -n "$available_output" ]]; then
        mapfile -t available <<< "$available_output"
    fi
    ((${#available[@]})) || { echo_error "No installed ALT-PHP versions were found by selectorctl."; return 1; }

    if [[ -n "$PHP_VERSION" ]]; then
        if [[ "$PHP_VERSION" == "all" ]]; then
            SELECTED_VERSIONS=("${available[@]}")
        else
            for version in "${available[@]}"; do
                if [[ "$version" == "$PHP_VERSION" ]]; then
                    SELECTED_VERSIONS=("$version")
                    break
                fi
            done
            ((${#SELECTED_VERSIONS[@]})) || { echo_error "ALT-PHP $PHP_VERSION is not installed or not listed by selectorctl."; return 1; }
        fi
        return 0
    fi

    echo_message "Available ALT-PHP versions:"
    for version in "${available[@]}"; do
        echo_message "$(printf '%2d) PHP %s' "$i" "$(display_php_version "$version")")"
        i=$((i + 1))
    done
    echo_message " a) All versions"
    read_prompt "Select PHP version: " || return 2
    choice="$REPLY"
    if [[ "$choice" == "a" || "$choice" == "A" || "$choice" == "all" ]]; then
        SELECTED_VERSIONS=("${available[@]}")
        return 0
    fi
    [[ "$choice" =~ ^[0-9]+$ ]] || { echo_error "Invalid selection."; return 2; }
    ((choice >= 1 && choice <= ${#available[@]})) || { echo_error "Selection is out of range."; return 2; }
    SELECTED_VERSIONS=("${available[$((choice - 1))]}")
}

# Function    : get_extension_catalog
# Description : Returns selectorctl's extension catalog for a PHP version.
# Arguments   : $1 - normalized PHP version
# Returns     : prints selectorctl --list-extensions output
get_extension_catalog() {
    selectorctl --list-extensions --version="$(display_php_version "$1")"
}

# Function    : list_module_names
# Description : Lists extension module names found in the selected ALT-PHP module directory.
# Arguments   : $1 - normalized PHP version
# Returns     : prints unique extension names, one per line
list_module_names() {
    local version="$1" module_dir="${ALT_PHP_ROOT}/php${1}/usr/lib64/php/modules" file base
    [[ -d "$module_dir" ]] || return 0
    while IFS= read -r file; do
        base="${file##*/}"
        case "$base" in
            ioncube_loader*.so) printf 'ioncube_loader\n' ;;
            ixed*.lin) printf 'sourceguardian\n' ;;
            *.so) printf '%s\n' "${base%.so}" ;;
        esac
    done < <(find -L "$module_dir" -maxdepth 3 \( -type f -o -type l \) -print 2>/dev/null) | sort -u
}

# Function    : find_extension_package
# Description : Resolves the installed repository package that provides a missing extension module.
# Arguments   : $1 - normalized PHP version, $2 - extension name
# Returns     : prints an ALT-PHP package name when repository metadata can resolve it
find_extension_package() {
    local version="$1" extension="${2,,}" pattern output package
    case "$extension" in
        ioncube_loader) pattern='*/ioncube_loader*.so' ;;
        sourceguardian) pattern='*/ixed*.lin' ;;
        nd_mysql) pattern='*/mysql.so' ;;
        nd_mysqli) pattern='*/mysqli.so' ;;
        nd_pdo_mysql) pattern='*/pdo_mysql.so' ;;
        *) pattern="*/${extension}.so" ;;
    esac
    if check_binary dnf; then
        output=$(dnf -q repoquery --whatprovides "$pattern" --qf '%{name}' 2>/dev/null) || output=""
    fi
    if [[ -z "$output" ]] && check_binary repoquery; then
        output=$(repoquery --quiet --whatprovides "$pattern" --qf '%{name}' 2>/dev/null) || output=""
    fi
    if [[ -z "$output" ]] && check_binary dnf; then
        output=$(dnf -q provides "$pattern" 2>/dev/null | awk -v prefix="alt-php${version}-" '$1 ~ ("^" prefix) { package=$1; sub(/-[0-9].*$/, "", package); if (package ~ ("^" prefix)) { print package; exit } }')
    fi
    if [[ -z "$output" ]] && check_binary yum; then
        output=$(yum -q provides "$pattern" 2>/dev/null | awk -v prefix="alt-php${version}-" '$1 ~ ("^" prefix) { package=$1; sub(/-[0-9].*$/, "", package); if (package ~ ("^" prefix)) { print package; exit } }')
    fi
    [[ -n "$output" ]] || return 1
    while IFS= read -r package; do
        [[ "$package" =~ ^alt-php${version}-[A-Za-z0-9_.+-]+$ ]] || continue
        printf '%s\n' "$package"
        return 0
    done <<< "$output"
    return 1
}

# Function    : install_missing_extension
# Description : Installs the repository package that provides a missing ALT-PHP module.
# Arguments   : $1 - normalized PHP version, $2 - extension name
# Returns     : 0 installed or dry-run planned, 1 when package resolution or installation fails
install_missing_extension() {
    local version="$1" extension="$2" package manager
    package=$(find_extension_package "$version" "$extension") || package=""
    if [[ -z "$package" ]]; then
        echo_error "No exact repository package could be resolved for '$extension' on PHP $(display_php_version "$version")."
        echo_warning "Check CloudLinux repositories or repair this version's packages with: yum groupupdate 'alt-php${version}*' (dnf on newer systems)."
        return 1
    fi
    if check_binary dnf; then
        manager="dnf"
    elif check_binary yum; then
        manager="yum"
    else
        echo_error "Neither dnf nor yum is available to install package '$package'."
        return 1
    fi
    confirm_action "Install package '$package' to provide '$extension'?" || return 1
    if ! run_or_dry "$manager" install -y "$package"; then
        echo_error "Package installation failed: $package"
        return 1
    fi
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "Package installation was only planned; rerun without --dry-run after reviewing the command."
        return 2
    fi
    return 0
}

# Function    : choose_extension
# Description : Lists module files from the selected version and validates the requested extension name.
# Arguments   : $1 - normalized PHP version
# Returns     : sets EXTENSION
choose_extension() {
    local version="$1" name i=1 choice module_output
    local -a names=()
    module_output=$(list_module_names "$version") || module_output=""
    if [[ -n "$module_output" ]]; then
        mapfile -t names <<< "$module_output"
    fi

    if [[ -n "$EXTENSION" ]]; then
        [[ "$EXTENSION" =~ ^[A-Za-z0-9_]+$ ]] || { echo_error "Invalid extension name."; return 2; }
        for name in "${names[@]}"; do
            [[ "${name,,}" == "${EXTENSION,,}" ]] && { EXTENSION="$name"; return 0; }
        done
        # Explicit names are allowed even when their module file is missing so the package resolver can run.
        return 0
    fi

    if ((${#names[@]} == 0)); then
        echo_warning "No extension module files were found under ${ALT_PHP_ROOT}/php${version}/usr/lib64/php/modules."
        echo_warning "Enter a module name manually if it is a built-in, Zend loader or a package that is currently missing."
    else
        echo_message "Modules found for PHP $(display_php_version "$version"):"
        local row=""
        for name in "${names[@]}"; do
            row+="${name} "
            if ((i % 8 == 0)); then
                echo_message "$row"
                row=""
            fi
            i=$((i + 1))
        done
        [[ -z "$row" ]] || echo_message "$row"
    fi
    read_prompt "Enter extension name: " || return 2
    choice="$REPLY"
    [[ "$choice" =~ ^[A-Za-z0-9_]+$ ]] || { echo_error "Invalid extension name."; return 2; }
    EXTENSION="$choice"
}


# Function    : extension_state
# Description : Returns selectorctl state marker for one extension.
# Arguments   : $1 - normalized PHP version, $2 - extension name
# Returns     : prints +, -, ~ or ?
extension_state() {
    local catalog="$3" line
    [[ -n "$catalog" ]] || catalog=$(get_extension_catalog "$1") || return 1
    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*([+~-])[[:space:]]*([A-Za-z0-9_]+)[[:space:]]*$ ]] \
            && [[ "${BASH_REMATCH[2],,}" == "${2,,}" ]]; then
            printf '%s\n' "${BASH_REMATCH[1]}"
            return 0
        fi
    done <<< "$catalog"
    printf '?\n'
}

# Function    : module_source_path
# Description : Finds a matching extension module file for conflict diagnostics.
# Arguments   : $1 - normalized PHP version, $2 - extension name
# Returns     : prints the resolved module path or a descriptive fallback
module_source_path() {
    local version="$1" module="$2" found
    found=$(find_extension_module "$version" "$module") || found=""
    if [[ -n "$found" ]]; then
        readlink -f "$found" 2>/dev/null || printf '%s\n' "$found"
        return 0
    fi
    printf 'compiled-in or selector configuration (no matching module file found under %s)\n' "${ALT_PHP_ROOT}/php${version}/usr/lib64/php/modules"
}


# Function    : find_extension_module
# Description : Locates the extension shared object, including versioned Zend loader names.
# Arguments   : $1 - normalized PHP version, $2 - extension name
# Returns     : prints the first matching module path, or returns 1
find_extension_module() {
    local version="$1" extension="$2" module_dir="${ALT_PHP_ROOT}/php${1}/usr/lib64/php/modules" pattern
    [[ -d "$module_dir" ]] || return 1
    case "${extension,,}" in
        ioncube_loader) pattern='ioncube_loader*.so' ;;
        sourceguardian) pattern='ixed*.lin' ;;
        nd_mysql) pattern='mysql.so' ;;
        nd_mysqli) pattern='mysqli.so' ;;
        nd_pdo_mysql) pattern='pdo_mysql.so' ;;
        *) pattern="${extension}.so" ;;
    esac
    find -L "$module_dir" -maxdepth 3 \( -type f -o -type l \) -iname "$pattern" -print -quit 2>/dev/null
}

# Function    : load_conflict_groups
# Description : Parses the runtime CloudLinux extension conflict file.
# Arguments   : none
# Returns     : fills CONFLICT_GROUPS with comma-separated groups
load_conflict_groups() {
    local line cleaned
    CONFLICT_GROUPS=()
    if [[ ! -r "$CONFLICTS_FILE" ]]; then
        echo_warning "Conflict file is missing or unreadable: $CONFLICTS_FILE. Conflict-file checks will be skipped."
        return 0
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        cleaned=$(printf '%s' "$line" | tr -d '[:space:]')
        [[ -n "$cleaned" ]] || continue
        [[ "$cleaned" =~ ^[A-Za-z0-9_,]+$ ]] || {
            echo_warning "Ignoring malformed conflict definition: $line"
            continue
        }
        CONFLICT_GROUPS+=("$cleaned")
    done < "$CONFLICTS_FILE"
}

# Function    : get_declared_conflicts
# Description : Finds other extensions in conflict groups containing the target extension.
# Arguments   : $1 - extension name
# Returns     : prints conflicting extension names, one per line
get_declared_conflicts() {
    local target="${1,,}" group item
    local -a items=()
    for group in "${CONFLICT_GROUPS[@]}"; do
        IFS=',' read -r -a items <<< "$group"
        local contains=false
        for item in "${items[@]}"; do
            [[ "${item,,}" == "$target" ]] && contains=true
        done
        if [[ "$contains" == "true" ]]; then
            for item in "${items[@]}"; do
                [[ "${item,,}" == "$target" ]] || printf '%s\n' "$item"
            done
        fi
    done
}

# Function    : get_mysql_family_conflicts
# Description : Enforces the CloudLinux MySQL extension-family separation requested for this tool.
# Arguments   : $1 - target extension
# Returns     : prints currently incompatible family members
get_mysql_family_conflicts() {
    local target="${1,,}" item
    local -a mysqlnd_family=(mysqlnd nd_mysql nd_mysqli nd_pdo_mysql)
    local -a mysql_family=(mysql mysqli pdo_mysql)
    if [[ " ${mysqlnd_family[*]} " == *" ${target} "* ]]; then
        for item in "${mysql_family[@]}"; do printf '%s\n' "$item"; done
    elif [[ " ${mysql_family[*]} " == *" ${target} "* ]]; then
        for item in "${mysqlnd_family[@]}"; do printf '%s\n' "$item"; done
    fi
}

# Function    : list_users_for_version
# Description : Retrieves users associated with a PHP Selector version.
# Arguments   : $1 - normalized PHP version
# Returns     : prints validated usernames, one per line
list_users_for_version() {
    local output token user
    local -a user_tokens=()
    output=$(selectorctl --list-users --version="$(display_php_version "$1")" 2>&1) || {
        echo_error "selectorctl --list-users failed for PHP $(display_php_version "$1"): $output" >&2
        return 1
    }
    while IFS= read -r token; do
        token="${token//,/ }"
        read -r -a user_tokens <<< "$token"
        for user in "${user_tokens[@]}"; do
            [[ "$user" =~ ^[A-Za-z0-9_.-]+$ ]] || continue
            case "${user,,}" in no|none|user|users|list|found|available) continue ;; esac
            printf '%s\n' "$user"
        done
    done <<< "$output" | sort -u
}

# Function    : is_extension_enabled_for_any_user
# Description : Checks all users for a conflicting extension using selectorctl.
# Arguments   : $1 - normalized PHP version, $2 - extension name
# Returns     : 0 if enabled for at least one user, 1 if not enabled, 2 on inspection failure
is_extension_enabled_for_any_user() {
    local version="$1" extension="$2" users user output line
    users=$(list_users_for_version "$version") || return 2
    [[ -n "$users" ]] || return 1
    while IFS= read -r user; do
        [[ -n "$user" ]] || continue
        output=$(selectorctl --list-user-extensions --all --version="$(display_php_version "$version")" --user="$user" 2>&1) || {
            echo_error "Cannot inspect extensions for user '$user' on PHP $(display_php_version "$version"): $output"
            return 2
        }
        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*\+[[:space:]]*([A-Za-z0-9_]+)[[:space:]]*$ ]] \
                && [[ "${BASH_REMATCH[1],,}" == "${extension,,}" ]]; then
                echo_warning "Conflict '$extension' is enabled for user '$user' (PHP $(display_php_version "$version"))."
                return 0
            fi
        done <<< "$output"
    done <<< "$users"
    return 1
}

# Function    : php_cli_has_extension
# Description : Checks whether the ALT-PHP CLI binary currently loads an extension name or its driver alias.
# Arguments   : $1 - normalized PHP version, $2 - extension name
# Returns     : 0 loaded, 1 not loaded or CLI binary unavailable
php_cli_has_extension() {
    local version="$1" extension="$2" php_bin modules cli_name
    php_bin="${ALT_PHP_ROOT}/php${version}/usr/bin/php"
    [[ -x "$php_bin" ]] || return 1
    modules=$("$php_bin" -m 2>/dev/null) || modules=""
    case "${extension,,}" in
        nd_mysql) cli_name="mysql" ;;
        nd_mysqli) cli_name="mysqli" ;;
        nd_pdo_mysql) cli_name="pdo_mysql" ;;
        *) cli_name="$extension" ;;
    esac
    grep -Fxqi "$cli_name" <<< "$modules"
}

# Function    : conflict_is_active
# Description : Checks whether a conflicting extension is active globally or for any user.
# Arguments   : $1 - normalized PHP version, $2 - conflicting extension, $3 - global catalog
# Returns     : 0 active, 1 inactive, 2 inspection failure
conflict_is_active() {
    local version="$1" conflict="$2" catalog="$3" state
    state=$(extension_state "$version" "$conflict" "$catalog") || return 2
    if [[ "$state" == "+" ]]; then
        return 0
    elif [[ "$state" == "~" ]]; then
        ACTIVE_UNMANAGED_CONFLICTS+=("$conflict")
        return 0
    fi
    if php_cli_has_extension "$version" "$conflict"; then
        ACTIVE_UNMANAGED_CONFLICTS+=("$conflict")
        return 0
    fi
    is_extension_enabled_for_any_user "$version" "$conflict"
}


# Function    : collect_active_conflicts
# Description : Collects active conflicts from the runtime file and MySQL-family guard.
# Arguments   : $1 - normalized PHP version, $2 - target extension, $3 - global catalog
# Returns     : fills ACTIVE_CONFLICTS array; inspection failure returns 2
collect_active_conflicts() {
    local version="$1" target="$2" catalog="$3" conflict status
    local -A seen=()
    ACTIVE_CONFLICTS=()
    ACTIVE_UNMANAGED_CONFLICTS=()
    local -a candidates=()
    mapfile -t candidates < <({ get_declared_conflicts "$target"; get_mysql_family_conflicts "$target"; } | sort -u)
    for conflict in "${candidates[@]}"; do
        [[ -n "$conflict" ]] || continue
        [[ -n "${seen[${conflict,,}]:-}" ]] && continue
        seen[${conflict,,}]=1
        status=0
        conflict_is_active "$version" "$conflict" "$catalog" || status=$?
        if ((status == 2)); then
            return 2
        elif ((status == 0)); then
            ACTIVE_CONFLICTS+=("$conflict")
            echo_warning "Active conflict found: $conflict | Source: $(module_source_path "$version" "$conflict")"
        fi
    done
}

# Function    : verify_conflicts_disabled
# Description : Confirms that disabled conflicts are no longer active globally, in CLI PHP or for users.
# Arguments   : $1 - normalized PHP version, $2 - array of extension names
# Returns     : 0 when all conflicts are cleared, 1 on residual state, 2 on inspection failure
verify_conflicts_disabled() {
    local version="$1" conflict state
    shift
    for conflict in "$@"; do
        state=$(extension_state "$version" "$conflict") || return 2
        if [[ "$state" == "+" || "$state" == "~" ]]; then
            echo_error "Conflict '$conflict' remains globally active after selectorctl disable (state '$state')."
            return 1
        fi
        if php_cli_has_extension "$version" "$conflict"; then
            echo_error "Conflict '$conflict' is still loaded by the ALT-PHP CLI after selectorctl disable."
            return 1
        fi
        verify_user_extension_state "$version" "$conflict" "-" || return 1
    done
    return 0
}

# Function    : confirm_action
# Description : Confirms an operation unless --yes was supplied.
# Arguments   : $1 - prompt text
# Returns     : 0 approved, 1 declined
confirm_action() {
    local prompt="$1" answer
    [[ "$ASSUME_YES" == "true" || "$TSL3_DRY_RUN" == "true" ]] && return 0
    [[ -r /dev/tty && -w /dev/tty ]] || { echo_error "Non-interactive execution requires --yes for this operation."; return 1; }
    read -r -p "$prompt [y/N]: " answer </dev/tty || return 1
    [[ "$answer" =~ ^([Yy]|[Yy][Ee][Ss])$ ]]
}

# Function    : run_selector_change
# Description : Applies global and all-user extension changes through selectorctl only.
# Arguments   : $1 - operation (enable|disable), $2 - normalized PHP version, $3 - comma-separated extensions
# Returns     : 0 on success, 1 on failure
run_selector_change() {
    local operation="$1" version="$2" extensions="$3" selector_version
    selector_version=$(display_php_version "$version")
    if [[ "$operation" == "enable" ]]; then
        run_or_dry selectorctl "--enable-extensions=${extensions}" "--version=${selector_version}" || return 1
        if ! run_or_dry selectorctl "--enable-user-extensions=${extensions}" "--version=${selector_version}" --for-all-users; then
            echo_warning "User-level enable failed; rolling back the global Selector default for PHP $selector_version."
            run_or_dry selectorctl "--disable-user-extensions=${extensions}" "--version=${selector_version}" --for-all-users || echo_error "User-level rollback failed for: $extensions"
            run_or_dry selectorctl "--disable-extensions=${extensions}" "--version=${selector_version}" || echo_error "Global rollback failed for: $extensions"
            return 1
        fi
    else
        if ! run_or_dry selectorctl "--disable-user-extensions=${extensions}" "--version=${selector_version}" --for-all-users; then
            echo_warning "User-level disable failed; attempting to restore the requested extensions for PHP $selector_version."
            run_or_dry selectorctl "--enable-user-extensions=${extensions}" "--version=${selector_version}" --for-all-users || echo_error "User-level recovery failed for: $extensions"
            return 1
        fi
        if ! run_or_dry selectorctl "--disable-extensions=${extensions}" "--version=${selector_version}"; then
            echo_warning "Global disable failed; restoring user-level extensions for PHP $selector_version."
            run_or_dry selectorctl "--enable-user-extensions=${extensions}" "--version=${selector_version}" --for-all-users || echo_error "User-level rollback failed for: $extensions"
            return 1
        fi
    fi
}

# Function    : verify_user_extension_state
# Description : Verifies the requested extension state for every user returned by selectorctl.
# Arguments   : $1 - normalized PHP version, $2 - extension name, $3 - expected marker (+ or -)
# Returns     : 0 when all users match, 1 when a mismatch is found, 2 on inspection failure
verify_user_extension_state() {
    local version="$1" extension="$2" expected="$3" users user output line found
    users=$(list_users_for_version "$version") || return 2
    [[ -n "$users" ]] || return 0
    while IFS= read -r user; do
        [[ -n "$user" ]] || continue
        output=$(selectorctl --list-user-extensions --all --version="$(display_php_version "$version")" --user="$user" 2>&1) || {
            echo_error "Cannot verify PHP $(display_php_version "$version") extensions for user '$user': $output"
            return 2
        }
        found="?"
        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*([+~-])[[:space:]]*([A-Za-z0-9_]+)[[:space:]]*$ ]] \
                && [[ "${BASH_REMATCH[2],,}" == "${extension,,}" ]]; then
                found="${BASH_REMATCH[1]}"
                break
            fi
        done <<< "$output"
        if [[ "$found" != "$expected" ]]; then
            echo_error "User-level verification failed for '$extension' on PHP $(display_php_version "$version"), user '$user': expected '$expected', got '$found'."
            return 1
        fi
    done <<< "$users"
    return 0
}

# Function    : is_builtin_extension
# Description : Identifies core PHP modules that do not require a separate ALT-PHP package.
# Arguments   : $1 - extension name
# Returns     : 0 for known core modules, 1 otherwise
is_builtin_extension() {
    case "${1,,}" in
        core|spl|reflection|phar|pdo|ctype|calendar|simplexml|filter|date|hash|ftp|json|libxml|pcre|session|tokenizer|standard|xml|zlib|openssl|iconv|readline|posix|sockets|shmop|xmlwriter|xmlreader)
            return 0 ;;
        *) return 1 ;;
    esac
}

# Function    : process_version
# Description : Checks, lists, enables or disables the selected extension for one PHP version.
# Arguments   : $1 - normalized PHP version
# Returns     : 0 on success, non-zero on failure
process_version() {
    local version="$1" selector_version catalog state module_dir
    selector_version=$(display_php_version "$version")
    catalog=$(get_extension_catalog "$version" 2>&1) || { echo_error "Cannot query PHP $selector_version extensions: $catalog"; return 1; }
    [[ "$VERBOSE" == "true" ]] && echo_trace "selectorctl extension catalog for PHP $selector_version: $catalog"

    if [[ "$ACTION" == "list" ]]; then
        echo_message "PHP $selector_version extension state (+ enabled, - disabled, ~ built-in/global):"
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*[+~-][[:space:]]*[A-Za-z0-9_]+[[:space:]]*$ ]] && echo_message "$line"
        done <<< "$catalog"
        return 0
    fi

    choose_extension "$version" || return $?
    state=$(extension_state "$version" "$EXTENSION" "$catalog") || return 1
    module_dir="${ALT_PHP_ROOT}/php${version}/usr/lib64/php/modules"
    if [[ "$ACTION" == "enable" ]]; then
        load_conflict_groups
        collect_active_conflicts "$version" "$EXTENSION" "$catalog" || return 1
        if ((${#ACTIVE_CONFLICTS[@]})) && [[ "$FORCE_DISABLE_CONFLICT" != "true" ]]; then
            echo_error "Cannot enable '$EXTENSION': active conflicting extensions were found. Use --force-disable-conflict to disable manageable conflicts first."
            return 1
        fi
        if ((${#ACTIVE_UNMANAGED_CONFLICTS[@]})) && [[ "$FORCE_DISABLE_CONFLICT" == "true" ]]; then
            echo_error "Cannot safely continue: these conflicts are compiled-in or loaded outside PHP Selector and cannot be disabled through selectorctl: ${ACTIVE_UNMANAGED_CONFLICTS[*]}"
            return 1
        fi
    fi
    local module_file=""
    module_file=$(find_extension_module "$version" "$EXTENSION") || module_file=""
    if [[ "$state" == "?" ]] && is_builtin_extension "$EXTENSION" && php_cli_has_extension "$version" "$EXTENSION"; then
        state="~"
        echo_info "'$EXTENSION' is a core PHP module loaded by the ALT-PHP CLI; no separate package installation is needed."
    fi
    if [[ "$ACTION" == "enable" && "$state" != "~" && -z "$module_file" ]]; then
        local install_rc=0
        install_missing_extension "$version" "$EXTENSION" || install_rc=$?
        if ((install_rc == 2)); then
            return 0
        elif ((install_rc != 0)); then
            return 1
        fi
        module_file=$(find_extension_module "$version" "$EXTENSION") || module_file=""
        [[ -n "$module_file" ]] || { echo_error "The module file for '$EXTENSION' is still missing after package installation."; return 1; }
        catalog=$(get_extension_catalog "$version" 2>&1) || { echo_error "Cannot refresh selectorctl catalog after installing '$EXTENSION': $catalog"; return 1; }
        state=$(extension_state "$version" "$EXTENSION" "$catalog") || return 1
    fi
    if [[ "$state" == "?" ]]; then
        echo_error "Extension '$EXTENSION' is not listed by selectorctl for PHP $selector_version."
        echo_warning "Expected module directory: $module_dir"
        if [[ "$ACTION" == "check" ]]; then
            echo_warning "Check the matching CloudLinux ALT-PHP package and repository availability."
        fi
        return 1
    fi

    if [[ "$ACTION" == "check" ]]; then
        case "$state" in
            +) echo_success "$EXTENSION is enabled in global PHP Selector defaults for PHP $selector_version." ;;
            ~) echo_info "$EXTENSION is built into PHP or enabled in global php.ini for PHP $selector_version (selectorctl marks it as ~)." ;;
            -) echo_warning "$EXTENSION is currently disabled in global PHP Selector defaults for PHP $selector_version." ;;
        esac
        echo_info "Module directory: $module_dir"
        if [[ -n "$module_file" ]]; then
            echo_info "Module file: $(readlink -f "$module_file" 2>/dev/null || printf '%s' "$module_file")"
        elif [[ "$state" != "~" ]]; then
            echo_warning "No matching module file was found; the extension package may be missing or incomplete."
        fi
        local php_bin loaded_modules
        php_bin="${ALT_PHP_ROOT}/php${version}/usr/bin/php"
        if [[ -x "$php_bin" ]]; then
            loaded_modules=$("$php_bin" -m 2>/dev/null) || loaded_modules=""
            if grep -Fxqi "$EXTENSION" <<< "$loaded_modules"; then
                echo_success "'$EXTENSION' is currently loaded by the ALT-PHP CLI binary."
            else
                echo_info "'$EXTENSION' is not currently loaded by the ALT-PHP CLI binary."
            fi
        fi
        return 0
    fi

    if [[ "$ACTION" == "enable" ]]; then
        if [[ "$state" == "~" ]]; then
            if ((${#ACTIVE_CONFLICTS[@]})); then
                echo_error "'$EXTENSION' is already built-in or globally loaded, but conflicting extensions are active: ${ACTIVE_CONFLICTS[*]}. selectorctl cannot safely disable this state."
                return 1
            fi
            echo_success "'$EXTENSION' is already built into PHP or loaded globally for PHP $selector_version; selectorctl reports '~'. No change is required."
            return 0
        fi
        [[ -n "$module_file" ]] || { echo_error "The extension module '$EXTENSION' is still missing after package handling."; return 1; }
        echo_info "Extension module: $(readlink -f "$module_file" 2>/dev/null || printf '%s' "$module_file")"
        if ((${#ACTIVE_CONFLICTS[@]})); then
            confirm_action "Disable ${ACTIVE_CONFLICTS[*]} and enable $EXTENSION for PHP $selector_version?" || return 1
            local conflict_csv
            conflict_csv=$(IFS=,; printf '%s' "${ACTIVE_CONFLICTS[*]}")
            echo_warning "Disabling conflicting extensions: $conflict_csv"
            if ! run_selector_change disable "$version" "$conflict_csv"; then
                echo_error "Failed to disable conflicting extensions; '$EXTENSION' was not enabled."
                return 1
            fi
            if [[ "$TSL3_DRY_RUN" != "true" ]]; then
                if ! verify_conflicts_disabled "$version" "${ACTIVE_CONFLICTS[@]}"; then
                    echo_error "Conflict verification failed; restoring the previous conflict settings and aborting."
                    run_selector_change enable "$version" "$conflict_csv" || echo_error "Conflict restoration failed; manual review is required."
                    return 1
                fi
            else
                echo_notice "Dry-run: conflict state was not changed or verified."
            fi
        else
            confirm_action "Enable $EXTENSION globally and for all existing users on PHP $selector_version?" || return 1
        fi
        if ! run_selector_change enable "$version" "$EXTENSION"; then
            echo_error "selectorctl failed while enabling '$EXTENSION' for PHP $selector_version."
            if ((${#ACTIVE_CONFLICTS[@]})) && [[ "$FORCE_DISABLE_CONFLICT" == "true" ]]; then
                echo_warning "Attempting to restore previously disabled conflicts: ${ACTIVE_CONFLICTS[*]}"
                local restore_csv
                restore_csv=$(IFS=,; printf '%s' "${ACTIVE_CONFLICTS[*]}")
                run_selector_change enable "$version" "$restore_csv" || echo_error "Conflict restoration failed; manual review is required."
            fi
            return 1
        fi
        if [[ "$TSL3_DRY_RUN" == "true" ]]; then
            echo_notice "Dry-run completed; no selectorctl changes were applied and no post-change verification was attempted."
            return 0
        fi
        state=$(extension_state "$version" "$EXTENSION") || return 1
        if [[ "$state" != "+" && "$state" != "~" ]]; then
            echo_error "Post-change verification failed: selectorctl state for '$EXTENSION' is '$state' on PHP $selector_version."
            run_selector_change disable "$version" "$EXTENSION" || echo_error "Target extension rollback failed; manual review is required."
            if ((${#ACTIVE_CONFLICTS[@]})) && [[ "$FORCE_DISABLE_CONFLICT" == "true" ]]; then
                local restore_after_verify
                restore_after_verify=$(IFS=,; printf '%s' "${ACTIVE_CONFLICTS[*]}")
                run_selector_change enable "$version" "$restore_after_verify" || echo_error "Conflict restoration failed; manual review is required."
            fi
            return 1
        fi
        if [[ "$state" == "+" ]] && ! verify_user_extension_state "$version" "$EXTENSION" "+"; then
            echo_error "User-level post-change verification failed for '$EXTENSION' on PHP $selector_version."
            run_selector_change disable "$version" "$EXTENSION" || echo_error "Target extension rollback failed; manual review is required."
            if ((${#ACTIVE_CONFLICTS[@]})) && [[ "$FORCE_DISABLE_CONFLICT" == "true" ]]; then
                local restore_after_user_verify
                restore_after_user_verify=$(IFS=,; printf '%s' "${ACTIVE_CONFLICTS[*]}")
                run_selector_change enable "$version" "$restore_after_user_verify" || echo_error "Conflict restoration failed; manual review is required."
            fi
            return 1
        fi
        echo_success "selectorctl accepted '$EXTENSION' for PHP $selector_version and user-level state was verified."
        print_restart_guidance
        return 0
    fi

    if [[ "$ACTION" == "disable" ]]; then
        if [[ "$state" == "~" ]]; then
            echo_error "'$EXTENSION' is marked '~' (built-in or globally loaded) and cannot be disabled safely through selectorctl."
            return 1
        fi
        confirm_action "Disable $EXTENSION globally and for all existing users on PHP $selector_version?" || return 1
        run_selector_change disable "$version" "$EXTENSION" || { echo_error "selectorctl failed while disabling '$EXTENSION' for PHP $selector_version."; return 1; }
        if [[ "$TSL3_DRY_RUN" == "true" ]]; then
            echo_notice "Dry-run completed; no selectorctl changes were applied and no post-change verification was attempted."
            return 0
        fi
        state=$(extension_state "$version" "$EXTENSION") || return 1
        [[ "$state" == "-" ]] || { echo_error "Post-change verification failed: selectorctl state is '$state' for '$EXTENSION' on PHP $selector_version."; return 1; }
        verify_user_extension_state "$version" "$EXTENSION" "-" || { echo_error "User-level post-change verification failed for '$EXTENSION' on PHP $selector_version."; return 1; }
        echo_success "'$EXTENSION' disabled through selectorctl for PHP $selector_version and user-level state was verified."
        print_restart_guidance
        return 0
    fi
}

# Function    : print_restart_guidance
# Description : Prints web-server-specific restart guidance without restarting services.
# Arguments   : none
# Returns     : 0
print_restart_guidance() {
    local web_server
    web_server=$(get_web_server)
    echo_notice "No service was restarted automatically. Apply the PHP change through the hosting stack's normal reload/restart procedure."
    case "$web_server" in
        litespeed)
            echo_notice "LiteSpeed detected: use LiteSpeed WebAdmin > Actions > Graceful Restart. If a service restart is required, the common command is: systemctl restart lsws" ;;
        apache)
            echo_notice "Apache detected: reload/restart the active Apache service using the panel-supported procedure (commonly: systemctl reload httpd)." ;;
        nginx)
            echo_notice "Nginx detected: reload Nginx using the panel-supported procedure (commonly: systemctl reload nginx). PHP handler changes may also require the relevant PHP/Apache service reload." ;;
        *)
            echo_notice "Web server could not be identified. Review the active PHP handler and reload it using the control-panel-supported procedure." ;;
    esac
}

# Function    : verify_cloudlinux_installation
# Description : Detects CloudLinux using cldetect when available, including
#               CloudLinux 10 Subsystem Mode on an AlmaLinux base OS.
# Arguments   : none
# Returns     : 0 when CloudLinux is detected, 3 otherwise
verify_cloudlinux_installation() {
    local cldetect_bin="" edition="" detect_rc=0

    if [[ -x "/usr/bin/cldetect" ]]; then
        cldetect_bin="/usr/bin/cldetect"
    elif check_binary cldetect; then
        cldetect_bin="$(command -v cldetect)"
    fi

    if [[ -n "$cldetect_bin" ]]; then
        edition=$("$cldetect_bin" --detect-edition 2>&1) || detect_rc=$?
        if ((detect_rc != 0)); then
            echo_error "CloudLinux detection failed: cldetect --detect-edition returned exit code $detect_rc: $edition"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
        if [[ -z "${edition//[[:space:]]/}" ]]; then
            echo_error "CloudLinux detection failed: cldetect --detect-edition returned empty output."
            return "$TSL3_EXIT_DEPENDENCY"
        fi
        if [[ "$edition" =~ [Ee]rror|[Ff]ailed|[Uu]nknown ]]; then
            echo_error "CloudLinux detection returned an unusable edition result: $edition"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
        echo_info "CloudLinux detected by cldetect: $edition"
        return 0
    fi

    # CloudLinux 10 intentionally keeps AlmaLinux in /etc/os-release.
    # On that base OS, cldetect is mandatory; legacy ID-based detection is unsafe.
    if grep -Eq '^ID="?almalinux"?$' /etc/os-release 2>/dev/null; then
        local os_version
        os_version=$(sed -n 's/^VERSION_ID="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' /etc/os-release 2>/dev/null | head -n 1)
        if [[ "$os_version" == 10* ]]; then
            echo_error "AlmaLinux $os_version was detected, but cldetect is unavailable. CloudLinux 10 Subsystem Mode cannot be verified."
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    fi

    if is_cloudlinux; then
        echo_info "CloudLinux detected through legacy OS identification."
        return 0
    fi

    echo_error "CloudLinux OS could not be verified. cldetect is unavailable and legacy CloudLinux detection did not match."
    return "$TSL3_EXIT_DEPENDENCY"
}

# Function    : main
# Description : Validates the environment and runs the requested operation.
# Arguments   : $@ - command-line arguments
# Returns     : standard TSL3 exit code
main() {
    local rc=0 version extension item_rc
    local -a SELECTED_VERSIONS=()
    parse_arguments "$@" || return $?
    echo_info "Control panel: $(get_control_panel); web server: $(get_web_server)"

    verify_cloudlinux_installation || return "$TSL3_EXIT_DEPENDENCY"
    if ! check_binary selectorctl; then
        echo_error "Required binary 'selectorctl' was not found."
        return "$TSL3_EXIT_DEPENDENCY"
    fi
    if [[ "$ACTION" == "enable" || "$ACTION" == "disable" ]]; then
        require_root || return "$TSL3_EXIT_PERMISSION"
    fi

    choose_php_version || return $?
    if [[ "$ACTION" != "list" ]]; then
        prepare_extension_list || return $?
    fi

    if [[ "$ACTION" == "enable" || "$ACTION" == "disable" ]]; then
        if [[ "$ASSUME_YES" == "false" && "$TSL3_DRY_RUN" != "true" && ! -r /dev/tty ]]; then
            echo_error "Remote/non-interactive changes require --yes."
            return "$TSL3_EXIT_USAGE"
        fi
    fi

    for version in "${SELECTED_VERSIONS[@]}"; do
        echo_info "Processing PHP $(display_php_version "$version")"
        [[ "$VERBOSE" == "true" ]] && echo_trace "ALT-PHP root: ${ALT_PHP_ROOT}/php${version}; action: $ACTION"
        if [[ "$ACTION" == "list" ]]; then
            process_version "$version" || rc=$?
            continue
        fi
        for extension in "${REQUESTED_EXTENSIONS[@]}"; do
            EXTENSION="$extension"
            echo_info "Processing extension '$EXTENSION' for PHP $(display_php_version "$version")"
            item_rc=0
            process_version "$version" || item_rc=$?
            if ((item_rc != 0)); then
                echo_error "Extension '$EXTENSION' failed for PHP $(display_php_version "$version"); continuing with remaining extensions."
                rc=1
            fi
        done
    done
    return "$rc"
}

main "$@"
