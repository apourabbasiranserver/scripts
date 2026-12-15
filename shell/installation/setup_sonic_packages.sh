#!/usr/bin/env bash
# ==========================================================
# Script      : setup_sonic_packages.sh
# Description : Installs the Sonic cPanel packages into /var/cpanel/packages
#               and the CloudLinux LVE config into /etc/container/ve.cfg.
#               The existing ve.cfg and any package file about to be
#               overwritten are backed up first, then limits are applied
#               with "lvectl apply all".
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 1.0.0
# Usage       : setup_sonic_packages.sh [--dry-run] [--yes] [--sha256 HASH]
#                                       [--skip-ve] [--skip-packages] [-v]
# Options     : --dry-run        Show actions without changing anything
#               -y, --yes        Do not ask for confirmation
#               --sha256 HASH    Verify sonics.zip against this SHA-256
#               --skip-ve        Only install packages, leave ve.cfg alone
#               --skip-packages  Only install ve.cfg, leave packages alone
#               -v, --verbose    Enable trace output
#               -h, --help       Show this help
#               -V, --version    Show version
# Requires    : root, cPanel + CloudLinux (lvectl), curl, unzip
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : sonic_packages.zip (Sonic_5, Sonic_10, Sonic_30, Sonic_50,
#               Sonic_120, ve.cfg)
# ==========================================================

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="setup_sonic_packages"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

SCRIPT_VERSION="1.0.0"
ZIP_NAME="sonic_packages.zip"
PKG_DIR="/var/cpanel/packages"
VE_CFG="/etc/container/ve.cfg"
PACKAGES=(Sonic_5 Sonic_10 Sonic_30 Sonic_50 Sonic_120)

OPT_YES="false"
OPT_SKIP_VE="false"
OPT_SKIP_PKG="false"
OPT_SHA256=""
WORK_DIR=""
VE_BACKUP=""

# Function    : usage
# Description : Prints usage and options.
# Arguments   : none
# Returns     : 0
usage() {
    cat <<'EOF'
Usage: setup_sonic_packages.sh [--dry-run] [--yes] [--sha256 HASH]
                               [--skip-ve] [--skip-packages] [-v]

Options:
  --dry-run        Show actions without changing anything
  -y, --yes        Do not ask for confirmation
  --sha256 HASH    Verify sonics.zip against this SHA-256
  --skip-ve        Only install packages, leave ve.cfg alone
  --skip-packages  Only install ve.cfg, leave packages alone
  -v, --verbose    Enable trace output
  -h, --help       Show this help
  -V, --version    Show version
EOF
}

# Function    : cleanup
# Description : Removes the working directory created by this script.
# Arguments   : none
# Returns     : 0
cleanup() {
    # Only delete a directory that lives under the loader temp dir.
    if [[ -n "$WORK_DIR" && -n "${TSL3_TMP_DIR:-}" && "$WORK_DIR" == "${TSL3_TMP_DIR}/"* ]]; then
        rm -rf -- "$WORK_DIR"
    fi
    return 0
}

# Function    : die
# Description : Logs an error, cleans up and exits.
# Arguments   : $1 - exit code, $2 - message
# Returns     : does not return
die() {
    local code="$1" msg="$2"
    echo_error "$msg"
    cleanup
    exit "$code"
}

# Function    : parse_args
# Description : Parses command line options.
# Arguments   : "$@"
# Returns     : 0, exits on usage errors
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) TSL3_DRY_RUN=true ;;
            -y|--yes) OPT_YES="true" ;;
            --skip-ve) OPT_SKIP_VE="true" ;;
            --skip-packages) OPT_SKIP_PKG="true" ;;
            --sha256)
                [[ $# -ge 2 ]] || { usage >&2; exit "$TSL3_EXIT_USAGE"; }
                OPT_SHA256="$2"
                shift
                ;;
            -v|--verbose) TSL3_VERBOSE=true ;;
            -h|--help) usage; exit "$TSL3_EXIT_OK" ;;
            -V|--version) echo "$SCRIPT_VERSION"; exit "$TSL3_EXIT_OK" ;;
            *) usage >&2; exit "$TSL3_EXIT_USAGE" ;;
        esac
        shift
    done

    if [[ "$OPT_SKIP_VE" == "true" && "$OPT_SKIP_PKG" == "true" ]]; then
        echo_error "--skip-ve and --skip-packages together leave nothing to do"
        exit "$TSL3_EXIT_USAGE"
    fi
    if [[ -n "$OPT_SHA256" && ! "$OPT_SHA256" =~ ^[0-9a-fA-F]{64}$ ]]; then
        echo_error "Invalid SHA-256 value"
        exit "$TSL3_EXIT_USAGE"
    fi
}

# Function    : check_environment
# Description : Verifies root, binaries and that this is cPanel + CloudLinux.
# Arguments   : none
# Returns     : 0, exits with the proper code otherwise
check_environment() {
    require_root || exit "$TSL3_EXIT_PERMISSION"
    check_binary curl || exit "$TSL3_EXIT_DEPENDENCY"
    check_binary unzip || exit "$TSL3_EXIT_DEPENDENCY"
    check_binary install || exit "$TSL3_EXIT_DEPENDENCY"
    [[ "$OPT_SKIP_VE" == "true" ]] || check_binary lvectl || exit "$TSL3_EXIT_DEPENDENCY"

    [[ -d "$PKG_DIR" ]] || { echo_error "$PKG_DIR not found, is this a cPanel server?"; exit "$TSL3_EXIT_DEPENDENCY"; }
    if [[ "$OPT_SKIP_VE" != "true" && ! -d "$(dirname "$VE_CFG")" ]]; then
        echo_error "$(dirname "$VE_CFG") not found, is CloudLinux installed?"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi
}

# Function    : confirm_run
# Description : Asks for confirmation unless --yes or dry-run is used.
# Arguments   : none
# Returns     : 0 if confirmed, exits otherwise
confirm_run() {
    local answer=""
    [[ "$OPT_YES" == "true" || "${TSL3_DRY_RUN:-false}" == "true" ]] && return 0

    echo_warning "This will overwrite ${VE_CFG} (a backup is taken) and the Sonic packages in ${PKG_DIR}."
    echo_warning "Any server-specific LVE limits stored in ve.cfg will be replaced by the file from the zip."
    # Read from the terminal because stdin may be the script itself.
    if [[ -r /dev/tty ]] && read -r -p "Continue? [y/N] " answer < /dev/tty; then
        [[ "$answer" =~ ^[Yy]$ ]] || die "$TSL3_EXIT_ERROR" "Aborted by user"
    else
        die "$TSL3_EXIT_USAGE" "No terminal available, re-run with --yes"
    fi
}

# Function    : fetch_and_extract
# Description : Downloads sonic_packages.zip into the temp dir and extracts it.
# Arguments   : none
# Returns     : 0, exits on failure
fetch_and_extract() {
    local zip_path
    WORK_DIR=$(mktemp -d "${TSL3_TMP_DIR}/${TSL3_SCRIPT_NAME}.XXXXXX") \
        || die "$TSL3_EXIT_ERROR" "Cannot create temp directory"
    zip_path="${WORK_DIR}/${ZIP_NAME}"

    echo_info "Downloading ${ZIP_NAME}"
    if [[ -n "$OPT_SHA256" ]]; then
        fetch_file "$ZIP_NAME" "$zip_path" "$OPT_SHA256" || die "$TSL3_EXIT_ERROR" "Download or checksum failed for ${ZIP_NAME}"
    else
        fetch_file "$ZIP_NAME" "$zip_path" || die "$TSL3_EXIT_ERROR" "Download failed for ${ZIP_NAME}"
    fi

    echo_info "Extracting ${ZIP_NAME}"
    mkdir -p -- "${WORK_DIR}/extract" || die "$TSL3_EXIT_ERROR" "Cannot create extract directory"
    unzip -q -o "$zip_path" -d "${WORK_DIR}/extract" || die "$TSL3_EXIT_ERROR" "Extraction failed"
}

# Function    : find_extracted
# Description : Locates a regular file by exact name inside the extract dir.
# Arguments   : $1 - file name
# Returns     : prints the path, status 1 if not found
find_extracted() {
    local name="$1" found
    found=$(find "${WORK_DIR}/extract" -type f -name "$name" -print -quit)
    [[ -n "$found" ]] || return 1
    echo "$found"
}

# Function    : validate_files
# Description : Checks that every expected file exists and looks sane.
# Arguments   : none
# Returns     : 0, exits on failure
validate_files() {
    local name path
    if [[ "$OPT_SKIP_PKG" != "true" ]]; then
        for name in "${PACKAGES[@]}"; do
            path=$(find_extracted "$name") || die "$TSL3_EXIT_ERROR" "Missing ${name} in the zip"
            # A cPanel package file must at least define a feature list and quota.
            grep -q '^FEATURELIST=' "$path" && grep -q '^QUOTA=' "$path" \
                || die "$TSL3_EXIT_ERROR" "${name} does not look like a cPanel package"
        done
    fi
    if [[ "$OPT_SKIP_VE" != "true" ]]; then
        path=$(find_extracted "ve.cfg") || die "$TSL3_EXIT_ERROR" "Missing ve.cfg in the zip"
        grep -q '<lveconfig>' "$path" || die "$TSL3_EXIT_ERROR" "ve.cfg does not look like an LVE config"
        for name in "${PACKAGES[@]}"; do
            grep -q "<package id=\"${name}\">" "$path" \
                || die "$TSL3_EXIT_ERROR" "ve.cfg has no package section for ${name}"
        done
        # Full XML validation when xmllint is present.
        if command -v xmllint > /dev/null 2>&1; then
            xmllint --noout "$path" || die "$TSL3_EXIT_ERROR" "ve.cfg is not valid XML"
        fi
    fi
    echo_success "Files validated"
}

# Function    : install_packages
# Description : Backs up and installs the cPanel packages.
# Arguments   : $1 - timestamp used for the backup directory
# Returns     : 0, exits on failure
install_packages() {
    local ts="$1" name src backup_dir="/root/tsl3_sonic_packages_backup_${1}"

    run_or_dry mkdir -p -- "$backup_dir" || die "$TSL3_EXIT_ERROR" "Cannot create ${backup_dir}"
    for name in "${PACKAGES[@]}"; do
        src=$(find_extracted "$name")
        if [[ -f "${PKG_DIR}/${name}" ]]; then
            run_or_dry cp -p -- "${PKG_DIR}/${name}" "${backup_dir}/${name}" \
                || die "$TSL3_EXIT_ERROR" "Backup of ${name} failed"
        fi
        run_or_dry install -m 0644 -o root -g root -- "$src" "${PKG_DIR}/${name}" \
            || die "$TSL3_EXIT_ERROR" "Install of ${name} failed"
        echo_success "Package ${name} installed"
    done
    echo_info "Previous package files (if any) saved in ${backup_dir}"
}

# Function    : install_ve_cfg
# Description : Backs up and installs ve.cfg, then applies limits.
#               Restores the backup if lvectl fails.
# Arguments   : $1 - timestamp used in the backup file name
# Returns     : 0, exits on failure
install_ve_cfg() {
    local ts="$1" src
    src=$(find_extracted "ve.cfg")

    if [[ -f "$VE_CFG" ]]; then
        VE_BACKUP="${VE_CFG}.bak_${ts}"
        run_or_dry cp -p -- "$VE_CFG" "$VE_BACKUP" || die "$TSL3_EXIT_ERROR" "Backup of ${VE_CFG} failed"
        echo_info "ve.cfg backup: ${VE_BACKUP}"
    else
        echo_warning "${VE_CFG} does not exist yet, no backup taken"
    fi

    run_or_dry install -m 0644 -o root -g root -- "$src" "$VE_CFG" \
        || die "$TSL3_EXIT_ERROR" "Install of ${VE_CFG} failed"
    echo_success "ve.cfg installed"

    echo_info "Applying LVE limits"
    if ! run_or_dry lvectl apply all; then
        if [[ -n "$VE_BACKUP" && "${TSL3_DRY_RUN:-false}" != "true" ]]; then
            echo_warning "lvectl apply failed, restoring previous ve.cfg"
            cp -p -- "$VE_BACKUP" "$VE_CFG" && lvectl apply all
        fi
        die "$TSL3_EXIT_ERROR" "lvectl apply all failed"
    fi
    echo_success "LVE limits applied"
}

# Function    : main
# Description : Entry point.
# Arguments   : "$@"
# Returns     : 0 on success
main() {
    local ts
    echo_info "Version ${SCRIPT_VERSION}"
    parse_args "$@"
    check_environment
    confirm_run
    fetch_and_extract
    validate_files

    ts=$(date +%Y%m%d_%H%M%S)
    [[ "$OPT_SKIP_PKG" == "true" ]] || install_packages "$ts"
    [[ "$OPT_SKIP_VE" == "true" ]] || install_ve_cfg "$ts"

    cleanup
    echo_success "Sonic packages setup finished"
}

main "$@"