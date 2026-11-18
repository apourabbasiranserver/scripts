#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="update_tar_sysbk"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : update_tar_sysbk.sh
# Description : Updates GNU tar to 1.35 or newer (package manager first, verified source build as fallback),
#               refreshes DirectAdmin sysbk.custom_paths without /var/lib/mysql, and runs sysbk.sh -q.
# Team        : Tech Support L3
<<<<<<< HEAD
# Author      : Ar.hosseini
# Version     : 1.0.0
=======
# Author      : Amir
# Version     : 1.2.0
>>>>>>> 3e7ec33d150fe2bc9846bedc2fa59adc6e06e0a4
# Usage       : update_tar_sysbk.sh [-h] [-V] [-n] [-y] [--skip-tar] [--skip-directadmin]
# Options     : -h, --help              Show this help and exit
#               -V, --version           Show the script version and exit
#               -n, --dry-run           Show planned actions without changing anything
#               -y, --yes               Skip the interactive confirmation
#                   --skip-tar          Do not update or build GNU tar
#                   --skip-directadmin  Do not edit DirectAdmin paths or run sysbk.sh
# Requires    : root; curl, sha256sum, sort, awk, df, cmp, mktemp, grep, lsattr, chattr; dnf/yum/apt-get
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

# -------------- CONSTANTS --------------
<<<<<<< HEAD
SCRIPT_VERSION="1.0.0"
=======
SCRIPT_VERSION="1.2.0"
>>>>>>> 3e7ec33d150fe2bc9846bedc2fa59adc6e06e0a4
TAR_TARGET_VERSION="1.35"
# SHA-256 published for the official GNU tar 1.35 xz source archive.
TAR_SHA256="4d62ff37342ec7aed748535323930c7cf94acf71c3591882b26a7ea50f3edc16"
TAR_URLS=(
    "https://ftp.gnu.org/gnu/tar/tar-${TAR_TARGET_VERSION}.tar.xz"
    "https://ftpmirror.gnu.org/tar/tar-${TAR_TARGET_VERSION}.tar.xz"
)
TAR_PREFIX="/usr/local"
TAR_BUILD_ROOT="/usr/local/src"
TAR_MIN_FREE_KB=204800

DA_ADMIN_DIR="/usr/local/directadmin/data/admin"
DA_CUSTOM_PATHS="${DA_ADMIN_DIR}/sysbk.custom_paths"
DA_SYSBK="/usr/local/directadmin/shared/sysbk.sh"
<<<<<<< HEAD
=======
DA_SYSBK_STATUS_LOG="/var/log/directadmin/sysbk.status.log"
DA_SYSBK_BACKUP_ROOT="/usr/SysBack/R_backup"
>>>>>>> 3e7ec33d150fe2bc9846bedc2fa59adc6e06e0a4
DA_PATHS=(
    "/etc/my.cnf"
    "/etc/bind/named.conf"
    "/etc/pure-ftpd.conf"
    "/root/my.cnf"
    "/etc/yum.conf"
    "/etc/apt/sources.list"
    "/home/mysqld_exporter/.my.cnf"
    "/root/.my.cnf"
    "/etc/bind"
    "/etc/yum.repos.d"
)

# -------------- GLOBALS --------------
SKIP_TAR="false"
SKIP_DA="false"
ASSUME_YES="false"
TMP_FILES=()
BUILD_DIR=""
BUILD_LOG=""

# Function    : usage
# Description : Prints command usage and supported options.
# Arguments   : none
# Returns     : 0
usage() {
    cat <<EOF
Usage: ${TSL3_SCRIPT_NAME}.sh [-h] [-V] [-n] [-y] [--skip-tar] [--skip-directadmin]

Updates GNU tar to >= ${TAR_TARGET_VERSION}, then updates ${DA_CUSTOM_PATHS}
and runs ${DA_SYSBK} -q on DirectAdmin servers.

Options:
  -h, --help              Show this help and exit
  -V, --version           Show the script version and exit
  -n, --dry-run           Show planned actions without changing anything
  -y, --yes               Skip the interactive confirmation
      --skip-tar          Do not update or build GNU tar
      --skip-directadmin  Do not edit DirectAdmin paths or run sysbk.sh
EOF
}

# Function    : cleanup
# Description : Removes temporary files and the script-owned source build directory.
# Arguments   : none
# Returns     : 0
cleanup() {
    local file
    for file in "${TMP_FILES[@]}"; do
        [[ -n "$file" ]] && rm -f -- "$file"
    done
    if [[ -n "$BUILD_DIR" && "$BUILD_DIR" == "${TAR_BUILD_ROOT}"/tar-build.* && -d "$BUILD_DIR" ]]; then
        rm -rf -- "$BUILD_DIR"
    fi
    return 0
}

# Function    : make_temp
# Description : Creates a private temporary file under the loader-managed temporary directory.
# Arguments   : none
# Returns     : prints the path, or returns 1
make_temp() {
    local file
    file="$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX")" || return 1
    TMP_FILES+=("$file")
    printf '%s\n' "$file"
}

# Function    : run_step
# Description : Runs a command and captures its output in the build log; dry-run delegates to the loader.
# Arguments   : $1 - step label, $2.. - command and arguments
# Returns     : command exit status
run_step() {
    local label="$1" rc line
    shift
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        run_or_dry "$@"
        return 0
    fi
    echo_info "$label"
    "$@" >>"$BUILD_LOG" 2>&1
    rc=$?
    if [[ "$rc" -ne 0 ]]; then
        echo_error "Step failed: ${label} (exit ${rc}). Last build-log lines:"
        while IFS= read -r line; do
            echo_error "    ${line}"
        done < <(tail -n 15 "$BUILD_LOG")
    fi
    return "$rc"
}

# Function    : run_in_dir
# Description : Executes a command from a specific working directory without evaluating a command string.
# Arguments   : $1 - working directory, $2.. - command and arguments
# Returns     : command exit status
run_in_dir() {
    local directory="$1"
    shift
    (cd "$directory" && "$@")
}

# Function    : tar_version_of
# Description : Prints a GNU tar version from a binary path.
# Arguments   : $1 - binary path
# Returns     : 0 and version on success; 1 if missing, not GNU tar, or unparsable
tar_version_of() {
    local binary="$1" first
    [[ -x "$binary" ]] || return 1
    first="$("$binary" --version 2>/dev/null | head -n 1)"
    [[ "$first" == *"GNU tar"* ]] || return 1
    [[ "$first" =~ ([0-9]+\.[0-9]+(\.[0-9]+)?) ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

# Function    : version_ge
# Description : Compares dotted version numbers using version sorting.
# Arguments   : $1 - installed version, $2 - minimum version
# Returns     : 0 when version 1 is greater than or equal to version 2
version_ge() {
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" == "$2" ]]
}

# Function    : get_pkg_manager
# Description : Detects the supported package manager available on this host.
# Arguments   : none
# Returns     : prints dnf, yum, or apt-get; 1 when none is found
get_pkg_manager() {
    local manager
    for manager in dnf yum apt-get; do
        if check_binary "$manager"; then
            printf '%s\n' "$manager"
            return 0
        fi
    done
    return 1
}

# Function    : package_install
# Description : Installs or upgrades packages non-interactively using the detected package manager.
# Arguments   : $1 - package manager, $2.. - package names
# Returns     : package manager exit status
package_install() {
    local manager="$1"
    shift
    if [[ "$manager" == "apt-get" ]]; then
        run_step "Installing packages: $*" env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
    else
        run_step "Installing packages: $*" "$manager" -y install "$@"
    fi
}

# Function    : install_build_dependencies
# Description : Installs only missing compiler, make, and xz tools required for the source build.
# Arguments   : $1 - package manager
# Returns     : 0 when all tools are available; 1 otherwise
install_build_dependencies() {
    local manager="$1" xz_package="xz" packages=() tool
    [[ "$manager" == "apt-get" ]] && xz_package="xz-utils"
    check_binary gcc || packages+=(gcc)
    check_binary make || packages+=(make)
    check_binary xz || packages+=("$xz_package")
    if [[ ${#packages[@]} -gt 0 ]]; then
        package_install "$manager" "${packages[@]}" || return 1
    fi
    [[ "$TSL3_DRY_RUN" == "true" ]] && return 0
    for tool in gcc make xz; do
        if ! check_binary "$tool"; then
            echo_error "Required build tool [${tool}] is still missing."
            return 1
        fi
    done
    return 0
}

# Function    : download_tar_source
# Description : Downloads the official GNU tar source archive and verifies its pinned SHA-256 checksum.
# Arguments   : $1 - destination archive path
# Returns     : 0 on verified download; 1 if all mirrors fail or checksum validation fails
download_tar_source() {
    local destination="$1" url actual
    for url in "${TAR_URLS[@]}"; do
        echo_info "Downloading GNU tar source from ${url}"
        if curl -fsSL --connect-timeout 10 --max-time 300 -o "$destination" "$url"; then
            actual="$(sha256sum "$destination" | awk '{print $1}')"
            if [[ "$actual" == "$TAR_SHA256" ]]; then
                echo_success "GNU tar source checksum verified."
                return 0
            fi
            echo_error "SHA-256 mismatch for ${url}; downloaded file rejected."
            rm -f -- "$destination"
            return 1
        fi
        echo_warning "Download failed from ${url}; trying the next mirror."
    done
    return 1
}

# Function    : build_tar_from_source
# Description : Builds verified GNU tar source into /usr/local without replacing the OS package binary.
# Arguments   : $1 - package manager
# Returns     : 0 on success or dry-run; 1 on build or verification failure
build_tar_from_source() {
    local manager="$1" free_kb jobs archive source_dir local_binary
    local_binary="${TAR_PREFIX}/bin/tar"
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would install build dependencies, verify GNU tar ${TAR_TARGET_VERSION}, compile it, and install under ${TAR_PREFIX}."
        return 0
    fi

    install_build_dependencies "$manager" || return 1
    mkdir -p "$TAR_BUILD_ROOT" || { echo_error "Cannot create ${TAR_BUILD_ROOT}."; return 1; }
    free_kb="$(df -Pk "$TAR_BUILD_ROOT" | awk 'NR==2 {print $4}')"
    if ! [[ "$free_kb" =~ ^[0-9]+$ ]] || [[ "$free_kb" -lt "$TAR_MIN_FREE_KB" ]]; then
        echo_error "Insufficient free space under ${TAR_BUILD_ROOT}; at least ${TAR_MIN_FREE_KB} KB is required."
        return 1
    fi

    BUILD_DIR="$(mktemp -d "${TAR_BUILD_ROOT}/tar-build.XXXXXX")" || return 1
    archive="${BUILD_DIR}/tar-${TAR_TARGET_VERSION}.tar.xz"
    download_tar_source "$archive" || { echo_error "Could not download a verified GNU tar source archive."; return 1; }

    run_step "Extracting GNU tar source" tar -xf "$archive" -C "$BUILD_DIR" || return 1
    source_dir="${BUILD_DIR}/tar-${TAR_TARGET_VERSION}"
    [[ -d "$source_dir" ]] || { echo_error "Expected source directory ${source_dir} was not created."; return 1; }

    jobs="$(nproc 2>/dev/null)"
    [[ "$jobs" =~ ^[0-9]+$ && "$jobs" -ge 1 ]] || jobs=1
    (( jobs > 4 )) && jobs=4

    if [[ -e "$local_binary" ]]; then
        if [[ ! -f "$local_binary" || ! -x "$local_binary" ]]; then
            echo_error "${local_binary} exists but is not an executable regular file; refusing to overwrite it."
            return 1
        fi
        run_step "Backing up existing local tar binary" cp -a -- "$local_binary" "${local_binary}.pre_${RUN_TIME}" || return 1
        echo_info "Previous local tar binary backed up to ${local_binary}.pre_${RUN_TIME}."
    fi

    run_step "Configuring GNU tar with prefix ${TAR_PREFIX}" \
        run_in_dir "$source_dir" env FORCE_UNSAFE_CONFIGURE=1 "${source_dir}/configure" --prefix="$TAR_PREFIX" || return 1
    run_step "Compiling GNU tar with ${jobs} job(s)" \
        run_in_dir "$source_dir" nice -n 10 make -j"$jobs" || return 1
    run_step "Installing GNU tar under ${TAR_PREFIX}" \
        run_in_dir "$source_dir" make install || return 1

    local installed_version
    installed_version="$(tar_version_of "$local_binary")" || installed_version=""
    if [[ -z "$installed_version" ]] || ! version_ge "$installed_version" "$TAR_TARGET_VERSION"; then
        echo_error "Post-install verification failed for ${local_binary}; reported version: ${installed_version:-unknown}."
        return 1
    fi
    echo_success "Installed ${local_binary} version ${installed_version}."
    return 0
}

# Function    : report_tar_paths
# Description : Reports tar resolution in the current and minimal cron-like PATH environments.
# Arguments   : none
# Returns     : 0
report_tar_paths() {
    local shell_binary shell_version minimal_binary minimal_version
    shell_binary="$(command -v tar 2>/dev/null)"
    shell_version="$(tar_version_of "${shell_binary:-/nonexistent}")" || shell_version="unknown"
    echo_info "Current PATH resolves tar to ${shell_binary:-not found} (${shell_version})."
    minimal_binary="$(env -i PATH=/usr/bin:/bin bash -c 'command -v tar' 2>/dev/null)"
    minimal_version="$(tar_version_of "${minimal_binary:-/nonexistent}")" || minimal_version="unknown"
    if [[ -n "$minimal_binary" && "$minimal_version" != "unknown" ]] \
        && ! version_ge "$minimal_version" "$TAR_TARGET_VERSION"; then
        echo_warning "Minimal PATH still resolves to ${minimal_binary} (${minimal_version}); /usr/local/bin must precede /usr/bin for this context."
    fi
    return 0
}

# Function    : update_tar
# Description : Updates GNU tar using the package manager first, then a checksum-verified source build if needed.
# Arguments   : none
# Returns     : 0 on success or dry-run; nonzero on failure
update_tar() {
    local current_binary current_version manager local_binary local_version
    log_separator
    echo_info "Step 1: GNU tar target >= ${TAR_TARGET_VERSION}."

    current_binary="$(command -v tar 2>/dev/null)"
    current_version="$(tar_version_of "${current_binary:-/nonexistent}")" || current_version="0.0"
    local_binary="${TAR_PREFIX}/bin/tar"
    local_version="$(tar_version_of "$local_binary")" || local_version=""
    echo_info "tar in current PATH: ${current_binary:-not found} (${current_version})."

    if [[ -n "$local_version" ]] && version_ge "$local_version" "$TAR_TARGET_VERSION"; then
        echo_success "${local_binary} already satisfies the target; it will be preferred for sysbk.sh."
        PATH="${TAR_PREFIX}/bin:${PATH}"
        export PATH
        report_tar_paths
        return 0
    fi
    if version_ge "$current_version" "$TAR_TARGET_VERSION"; then
        echo_success "GNU tar ${current_version} already satisfies the target."
        report_tar_paths
        return 0
    fi

    manager="$(get_pkg_manager)" || { echo_error "No supported package manager (dnf, yum, apt-get) found."; return "$TSL3_EXIT_DEPENDENCY"; }
    BUILD_LOG="${TSL3_LOG_DIR}/${SCRIPT_NAME}_${RUN_TIME}.build.log"
    : > "$BUILD_LOG" || { echo_error "Cannot create build log ${BUILD_LOG}."; return 1; }
    echo_log_only "Package manager and source build output: ${BUILD_LOG}"

    # Installing the package also covers hosts where tar is unexpectedly absent.
    package_install "$manager" tar \
        || echo_warning "Package-manager tar installation/update failed; checking whether a source build is required."

    current_binary="$(command -v tar 2>/dev/null)"
    current_version="$(tar_version_of "${current_binary:-/nonexistent}")" || current_version="0.0"
    if version_ge "$current_version" "$TAR_TARGET_VERSION"; then
        echo_success "GNU tar ${current_version} is now available from ${current_binary}."
        report_tar_paths
        return 0
    fi

    echo_warning "Package manager left tar at ${current_version}; falling back to the verified GNU source build."
    build_tar_from_source "$manager" || return 1
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        return 0
    fi
    local_version="$(tar_version_of "$local_binary")" || local_version=""
    [[ -n "$local_version" ]] && version_ge "$local_version" "$TAR_TARGET_VERSION" \
        || { echo_error "${local_binary} did not pass the final version check."; return 1; }

    # Prepending /usr/local/bin makes the manually built binary available to this script and child processes.
    PATH="${TAR_PREFIX}/bin:${PATH}"
    export PATH
    report_tar_paths
    return 0
}

# Function    : get_special_attrs
# Description : Reads immutable and append-only flags; fails closed if lsattr cannot inspect the target.
# Arguments   : $1 - target file
# Returns     : prints blocking flags; returns 1 when lsattr output cannot be parsed
get_special_attrs() {
    local target="$1" output field flags="" flag
    output="$(lsattr -d -- "$target" 2>/dev/null)" || return 1
    field="${output%%[[:space:]]*}"
    [[ -n "$field" ]] || return 1
    for flag in i a; do
        [[ "$field" == *"$flag"* ]] && flags+="$flag"
    done
    printf '%s\n' "$flags"
}

# Function    : write_custom_paths
# Description : Backs up the current DirectAdmin list, handles immutable flags, atomically replaces the file, and verifies it.
# Arguments   : $1 - prepared file containing the desired path list
# Returns     : 0 on success; 1 on failure
write_custom_paths() {
    local source_file="$1" target="$DA_CUSTOM_PATHS" backup="" flags="" staging="" removed="" rc=0
    local target_existed="false" attrs_removed="false" line

    if [[ -L "$target" ]]; then
        echo_error "${target} is a symbolic link; refusing to replace it."
        return 1
    fi
    if [[ -e "$target" && ! -f "$target" ]]; then
        echo_error "${target} exists but is not a regular file; refusing to replace it."
        return 1
    fi

    if [[ -f "$target" ]]; then
        target_existed="true"
        removed="$(grep -vxFf "$source_file" "$target" 2>/dev/null | grep -v '^[[:space:]]*$')"
        if [[ -n "$removed" ]]; then
            echo_warning "Existing entries not in the requested list will be removed:"
            while IFS= read -r line; do
                echo_warning "    ${line}"
            done <<< "$removed"
        fi
        backup="${target}.bak_${RUN_TIME}"
        if [[ -e "$backup" ]]; then
            echo_error "Backup path already exists: ${backup}. Refusing to overwrite it."
            return 1
        fi
        run_or_dry cp -p -- "$target" "$backup" || { echo_error "Could not back up ${target}."; return 1; }
        if [[ "$TSL3_DRY_RUN" == "true" ]]; then
            echo_notice "[DRY-RUN] Would create backup: ${backup}."
        else
            echo_info "Backup created: ${backup}."
        fi
        flags="$(get_special_attrs "$target")" || { echo_error "Could not read chattr attributes for ${target}; refusing to modify it."; return 1; }
        if [[ -n "$flags" ]]; then
            echo_warning "Removing chattr flag(s) [${flags}] temporarily from ${target}."
            run_or_dry chattr "-${flags}" "$target" || { echo_error "Could not remove chattr flags from ${target}."; return 1; }
            attrs_removed="true"
        else
            echo_info "No immutable or append-only chattr flags found on ${target}."
        fi
    fi

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would atomically replace ${target} with the requested path list and restore chattr flags [${flags:-none}]."
        return 0
    fi

    staging="$(mktemp "${DA_ADMIN_DIR}/.sysbk.custom_paths.XXXXXX")" \
        || { echo_error "Could not create a staging file in ${DA_ADMIN_DIR}."; rc=1; }
    if [[ "$rc" -eq 0 ]]; then
        if [[ "$target_existed" == "true" ]]; then
            run_or_dry cp -p -- "$target" "$staging" || rc=1
        else
            run_or_dry chown --reference="$DA_ADMIN_DIR" "$staging" || rc=1
            run_or_dry chmod 600 "$staging" || rc=1
        fi
    fi
    if [[ "$rc" -eq 0 ]]; then
        run_or_dry cp -- "$source_file" "$staging" || rc=1
    fi
    if [[ "$rc" -eq 0 ]]; then
        run_or_dry mv -f -- "$staging" "$target" || rc=1
        [[ "$rc" -ne 0 ]] || staging=""
    fi

    if [[ "$attrs_removed" == "true" ]]; then
        # Restore the same protection flags on whichever inode is now at the target path.
        if [[ -e "$target" ]]; then
            run_or_dry chattr "+${flags}" "$target" || rc=1
        else
            echo_error "Target disappeared before chattr flags could be restored."
            rc=1
        fi
    fi
    [[ -z "$staging" ]] || rm -f -- "$staging"
    [[ "$rc" -eq 0 ]] || { echo_error "Failed to update ${target}; inspect the backup and TSL3 log."; return 1; }

    if [[ "$TSL3_DRY_RUN" != "true" ]]; then
        cmp -s "$source_file" "$target" || { echo_error "Verification failed: ${target} content differs from the requested list."; return 1; }
        echo_success "${target} updated and verified."
    fi
    return 0
}

<<<<<<< HEAD
# Function    : configure_directadmin
# Description : Replaces sysbk.custom_paths with the requested list and runs the DirectAdmin system backup script.
=======
# Function    : clear_sysbk_backup_root
# Description : Removes the entire configured DirectAdmin system-backup root after explicit approval.
# Arguments   : none
# Returns     : 0 on success or dry-run; 1 when path safety checks or removal fail
clear_sysbk_backup_root() {
    local target="$DA_SYSBK_BACKUP_ROOT"

    # Fail closed unless the path is the exact expected absolute path.
    if [[ "$target" != "/usr/SysBack/R_backup" || "$target" != /* || "$target" == "/" ]]; then
        echo_error "Unsafe backup-root path configured; refusing to remove: ${target}."
        return 1
    fi
    if [[ -L "$target" ]]; then
        echo_error "Backup root is a symbolic link; refusing to remove it: ${target}."
        return 1
    fi
    if [[ -e "$target" && ! -d "$target" ]]; then
        echo_error "Backup root exists but is not a directory; refusing to remove it: ${target}."
        return 1
    fi

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would recursively delete the entire backup root and all dated backups: ${target}."
        return 0
    fi

    if [[ -d "$target" ]]; then
        echo_warning "Deleting the entire DirectAdmin backup root, including ALL historical backups: ${target}."
        rm -rf --one-file-system -- "$target" || {
            echo_error "Failed to remove the complete backup root: ${target}."
            return 1
        }
        echo_success "Entire backup root removed: ${target}."
    else
        echo_info "Backup root does not exist; nothing to delete: ${target}."
    fi
    return 0
}

# Function    : configure_directadmin
# Description : Replaces sysbk.custom_paths, clears the configured DirectAdmin backup root, and runs the system backup script.
>>>>>>> 3e7ec33d150fe2bc9846bedc2fa59adc6e06e0a4
# Arguments   : none
# Returns     : 0 on success or when DirectAdmin is not installed; 1 on failure
configure_directadmin() {
    local new_file rc
    log_separator
    echo_info "Step 2: DirectAdmin system backup configuration."

    if ! is_directadmin; then
        echo_notice "DirectAdmin is not installed; skipping sysbk configuration."
        return 0
    fi
    [[ -d "$DA_ADMIN_DIR" ]] || { echo_error "DirectAdmin admin directory not found: ${DA_ADMIN_DIR}."; return 1; }
    [[ -x "$DA_SYSBK" ]] || { echo_error "DirectAdmin backup script is missing or not executable: ${DA_SYSBK}."; return 1; }

    new_file="$(make_temp)" || { echo_error "Could not create the requested path-list file."; return 1; }
    printf '%s\n' "${DA_PATHS[@]}" > "$new_file" || { echo_error "Could not write the requested path list."; return 1; }

    if [[ -f "$DA_CUSTOM_PATHS" ]] && cmp -s "$new_file" "$DA_CUSTOM_PATHS"; then
        echo_success "${DA_CUSTOM_PATHS} already matches the requested list."
    else
        write_custom_paths "$new_file" || return 1
    fi

    echo_info "Running ${DA_SYSBK} -q with /usr/local/bin first in PATH when available."
    if [[ -x "${TAR_PREFIX}/bin/tar" ]] && version_ge "$(tar_version_of "${TAR_PREFIX}/bin/tar" 2>/dev/null || printf '0.0')" "$TAR_TARGET_VERSION"; then
        PATH="${TAR_PREFIX}/bin:${PATH}"
        export PATH
<<<<<<< HEAD
    fi
    run_or_dry "$DA_SYSBK" -q
    rc=$?
    if [[ "$rc" -ne 0 ]]; then
        echo_error "${DA_SYSBK} -q failed with exit code ${rc}."
        return 1
    fi
    [[ "$TSL3_DRY_RUN" == "true" ]] || echo_success "DirectAdmin sysbk.sh completed successfully."
=======
        hash -r 2>/dev/null || true
    fi

    run_or_dry "$DA_SYSBK" -q
    rc=$?
    if [[ "$rc" -ne 0 ]]; then
        echo_error "${DA_SYSBK} -q failed with exit code ${rc}; inspect ${DA_SYSBK_STATUS_LOG}."
        return 1
    fi
    echo_success "DirectAdmin sysbk.sh completed successfully."
>>>>>>> 3e7ec33d150fe2bc9846bedc2fa59adc6e06e0a4
    return 0
}

# Function    : check_dependencies
# Description : Checks script dependencies before any system changes are attempted.
# Arguments   : none
# Returns     : 0 when dependencies are available; TSL3_EXIT_DEPENDENCY otherwise
check_dependencies() {
    local tool missing=0 tools=(curl sha256sum sort awk df cmp mktemp grep cp mv head tail nproc nice env tar date)
    if [[ "$SKIP_DA" != "true" ]] && is_directadmin; then
<<<<<<< HEAD
        tools+=(lsattr chattr chown chmod)
=======
        tools+=(lsattr chattr chown chmod rm)
>>>>>>> 3e7ec33d150fe2bc9846bedc2fa59adc6e06e0a4
    fi
    for tool in "${tools[@]}"; do
        if ! check_binary "$tool"; then
            echo_error "Required binary [${tool}] was not found."
            missing=1
        fi
    done
    [[ "$missing" -eq 0 ]] || return "$TSL3_EXIT_DEPENDENCY"
    return 0
}

# Function    : confirm_changes
# Description : Requires explicit confirmation before production changes unless --yes or --dry-run is supplied.
# Arguments   : none
# Returns     : 0 when approved; 1 when declined or non-interactive without --yes
confirm_changes() {
    local answer
    [[ "$TSL3_DRY_RUN" == "true" || "$ASSUME_YES" == "true" ]] && return 0
    if [[ ! -t 0 ]]; then
        echo_error "Non-interactive execution requires --yes (or use --dry-run first)."
        return 1
    fi
    echo_warning "This will update GNU tar and replace the DirectAdmin custom backup path list."
    echo_warning "The current sysbk.custom_paths file will be backed up before replacement."
<<<<<<< HEAD
=======
    echo_warning "DESTRUCTIVE: the entire ${DA_SYSBK_BACKUP_ROOT} directory, including ALL historical backups, will be deleted."
>>>>>>> 3e7ec33d150fe2bc9846bedc2fa59adc6e06e0a4
    read -r -p "Continue? [y/N]: " answer
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# Function    : main
# Description : Parses options, validates prerequisites, confirms the operation, and runs requested stages.
# Arguments   : script arguments
# Returns     : standard TSL3 exit code
main() {
    local rc=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) TSL3_SKIP_REPORT="true"; usage; return 0 ;;
            -V|--version) TSL3_SKIP_REPORT="true"; printf '%s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"; return 0 ;;
            -n|--dry-run) TSL3_DRY_RUN="true" ;;
            -y|--yes) ASSUME_YES="true" ;;
            --skip-tar) SKIP_TAR="true" ;;
            --skip-directadmin) SKIP_DA="true" ;;
            *) echo_error "Unknown option: $1"; usage; return "$TSL3_EXIT_USAGE" ;;
        esac
        shift
    done

    echo_info "${SCRIPT_NAME} version ${SCRIPT_VERSION}."
    if [[ "$SKIP_TAR" == "true" && "$SKIP_DA" == "true" ]]; then
        echo_error "Nothing to do: both update stages were skipped."
        return "$TSL3_EXIT_USAGE"
    fi
    require_root || return "$TSL3_EXIT_PERMISSION"
    check_dependencies || return "$TSL3_EXIT_DEPENDENCY"
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "DRY-RUN mode enabled; no changes will be made."
    else
        confirm_changes || { echo_error "Operation cancelled or confirmation missing."; return "$TSL3_EXIT_USAGE"; }
    fi

<<<<<<< HEAD
=======
    if [[ "$SKIP_DA" != "true" ]] && is_directadmin; then
        clear_sysbk_backup_root || return 1
    fi

>>>>>>> 3e7ec33d150fe2bc9846bedc2fa59adc6e06e0a4
    [[ "$SKIP_TAR" == "true" ]] || update_tar || rc=1
    [[ "$SKIP_DA" == "true" ]] || configure_directadmin || rc=1
    return "$rc"
}

# Preserve the loader's EXIT reporting while cleaning up this script's temporary build artifacts.
trap 'exit_code=$?; cleanup; log_end "$exit_code"' EXIT

main "$@"
exit $?
