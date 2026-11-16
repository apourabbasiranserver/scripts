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
# Description : Makes sure GNU tar is at least 1.35 (package manager first, then a verified source build into
#               /usr/local), then writes the standard DirectAdmin system backup path list to
#               sysbk.custom_paths (without /var/lib/mysql) and runs sysbk.sh.
# Team        : Tech Support L3
# Author      : Tech Support L3 Team
# Version     : 1.0.0
# Usage       : update_tar_sysbk.sh [-h] [-V] [-n] [--skip-tar] [--skip-directadmin]
# Options     : -h, --help            Show this help and exit
#               -V, --version         Show the script version and exit
#               -n, --dry-run         Show what would be done; change nothing
#                   --skip-tar        Do not touch tar
#                   --skip-directadmin  Do not touch sysbk.custom_paths and do not run sysbk.sh
# Requires    : root; curl, sha256sum, sort, awk, df, cmp; dnf/yum or apt-get (only when tar must be installed or
#               built); lsattr and chattr (DirectAdmin step); DirectAdmin for the sysbk step (skipped elsewhere)
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

# -------------- CONSTANTS --------------
SCRIPT_VERSION="1.0.0"

# GNU tar that must be reached. The checksum is pinned: a source build is executed as root, so the tarball
# is verified before it is unpacked (sha256 published by the Buildroot project after checking the GNU signature).
TAR_TARGET_VERSION="1.35"
TAR_SHA256="4d62ff37342ec7aed748535323930c7cf94acf71c3591882b26a7ea50f3edc16"
TAR_URLS=(
    "https://ftp.gnu.org/gnu/tar/tar-${TAR_TARGET_VERSION}.tar.xz"
    "https://ftpmirror.gnu.org/tar/tar-${TAR_TARGET_VERSION}.tar.xz"
)
TAR_PREFIX="/usr/local"
# Not /tmp: hardened servers mount it noexec and ./configure could not run its test programs there.
TAR_BUILD_ROOT="/usr/local/src"
TAR_MIN_FREE_KB=204800

DA_ADMIN_DIR="/usr/local/directadmin/data/admin"
DA_CUSTOM_PATHS="${DA_ADMIN_DIR}/sysbk.custom_paths"
DA_SYSBK="/usr/local/directadmin/shared/sysbk.sh"
# The standard list. /var/lib/mysql is intentionally absent; /root/.my.cnf and /etc/bind are separate lines.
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
TMP_FILES=()
BUILD_DIR=""
BUILD_LOG=""

# Function    : usage
# Description : Prints the help text (usage and options).
# Arguments   : none
# Returns     : 0
usage() {
    cat <<EOF
Usage: ${TSL3_SCRIPT_NAME}.sh [-h] [-V] [-n] [--skip-tar] [--skip-directadmin]

Makes sure GNU tar is at least ${TAR_TARGET_VERSION}, then refreshes the DirectAdmin system backup path list
(${DA_CUSTOM_PATHS}) and runs ${DA_SYSBK} -q.

Options:
  -h, --help             Show this help and exit
  -V, --version          Show the script version and exit
  -n, --dry-run          Show what would be done; change nothing
      --skip-tar         Do not touch tar
      --skip-directadmin Do not touch sysbk.custom_paths and do not run sysbk.sh
EOF
    return 0
}

# Function    : cleanup
# Description : Removes temporary files and the source build directory. Called from the EXIT trap.
# Arguments   : none
# Returns     : 0
cleanup() {
    local f
    for f in "${TMP_FILES[@]}"; do
        [[ -n "$f" ]] && rm -f -- "$f"
    done
    # rm -rf only on a directory that is non-empty and under the fixed build root.
    if [[ -n "$BUILD_DIR" && "$BUILD_DIR" == "${TAR_BUILD_ROOT}"/tar-build.* ]]; then
        rm -rf -- "$BUILD_DIR"
    fi
    return 0
}

# Function    : make_temp
# Description : Creates a temporary file in TSL3_TMP_DIR and registers it for cleanup.
# Arguments   : none
# Returns     : prints the path; 1 if mktemp fails
make_temp() {
    local f
    f="$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX")" || return 1
    TMP_FILES+=("$f")
    echo "$f"
}

# Function    : run_step
# Description : Runs a long or noisy command with its output going to the build log, and shows the log tail on
#               failure. In dry-run mode it only reports the command through run_or_dry.
# Arguments   : $1 - label shown to the operator, $2.. - command and its arguments
# Returns     : exit status of the command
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
        echo_error "Step failed: ${label} (exit ${rc}). Last lines of ${BUILD_LOG}:"
        while IFS= read -r line; do
            echo_error "    ${line}"
        done < <(tail -n 15 "$BUILD_LOG")
    fi
    return "$rc"
}

# -------------- TAR --------------

# Function    : tar_version_of
# Description : Prints the GNU tar version (for example 1.34) of a given tar binary.
# Arguments   : $1 - path of the tar binary
# Returns     : 0 and the version; 1 if the binary is missing, not GNU tar or the version cannot be parsed
tar_version_of() {
    local bin="$1" first
    [[ -x "$bin" ]] || return 1
    first="$("$bin" --version 2>/dev/null | head -n 1)"
    [[ "$first" == *"GNU tar"* ]] || return 1
    # First dotted number on the line, e.g. "tar (GNU tar) 1.34" -> 1.34
    [[ "$first" =~ ([0-9]+\.[0-9]+(\.[0-9]+)?) ]] || return 1
    echo "${BASH_REMATCH[1]}"
}

# Function    : version_ge
# Description : Compares two dotted versions.
# Arguments   : $1 - version A, $2 - version B
# Returns     : 0 if A >= B, 1 otherwise
version_ge() {
    # sort -V puts the smaller version first; A >= B exactly when B is that first line.
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" == "$2" ]]
}

# Function    : get_pkg_manager
# Description : Detects the package manager (the loader has no helper for it).
# Arguments   : none
# Returns     : prints dnf, yum or apt-get; 1 if none is found
get_pkg_manager() {
    local pm
    for pm in dnf yum apt-get; do
        if check_binary "$pm"; then
            echo "$pm"
            return 0
        fi
    done
    return 1
}

# Function    : pkg_install
# Description : Installs (or upgrades, when already present) packages non-interactively.
# Arguments   : $1 - package manager, $2.. - package names
# Returns     : exit status of the package manager
pkg_install() {
    local pm="$1"
    shift
    if [[ "$pm" == "apt-get" ]]; then
        run_step "Installing packages: $*" env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
    else
        run_step "Installing packages: $*" "$pm" -y install "$@"
    fi
}

# Function    : update_tar_via_package_manager
# Description : First attempt: upgrade the distribution tar package. A failure is not fatal; the source build
#               is the fallback.
# Arguments   : $1 - package manager
# Returns     : 0 (always; the caller re-checks the version)
update_tar_via_package_manager() {
    local pm="$1"
    if [[ "$pm" == "apt-get" ]]; then
        run_step "Upgrading the tar package with apt-get" env DEBIAN_FRONTEND=noninteractive apt-get install --only-upgrade -y tar \
            || echo_warning "apt-get could not upgrade tar; will fall back to a source build if needed."
    else
        run_step "Upgrading the tar package with ${pm}" "$pm" -y update tar \
            || echo_warning "${pm} could not update tar; will fall back to a source build if needed."
    fi
    return 0
}

# Function    : install_build_deps
# Description : Installs only the missing build tools (gcc, make, xz) with the package manager.
# Arguments   : $1 - package manager
# Returns     : 0 if everything needed is present afterwards, 1 otherwise
install_build_deps() {
    local pm="$1" pkgs=() xz_pkg="xz"
    [[ "$pm" == "apt-get" ]] && xz_pkg="xz-utils"
    check_binary gcc  || pkgs+=("gcc")
    check_binary make || pkgs+=("make")
    check_binary xz   || pkgs+=("$xz_pkg")
    if [[ "${#pkgs[@]}" -gt 0 ]]; then
        pkg_install "$pm" "${pkgs[@]}" || return 1
    fi
    [[ "$TSL3_DRY_RUN" == "true" ]] && return 0
    local tool
    for tool in gcc make xz; do
        if ! check_binary "$tool"; then
            echo_error "Build tool [${tool}] is still missing after the installation."
            return 1
        fi
    done
    return 0
}

# Function    : download_tar_source
# Description : Downloads the tar tarball (trying the mirrors in order) and verifies its sha256.
# Arguments   : $1 - destination file
# Returns     : 0 on success, 1 if no mirror worked or the checksum differs
download_tar_source() {
    local dest="$1" url actual
    for url in "${TAR_URLS[@]}"; do
        echo_info "Downloading ${url}"
        if curl -fsSL --connect-timeout 10 --max-time 300 -o "$dest" "$url"; then
            actual="$(sha256sum "$dest" | awk '{print $1}')"
            if [[ "$actual" == "$TAR_SHA256" ]]; then
                echo_success "Checksum verified (sha256 ${actual})."
                return 0
            fi
            echo_error "Checksum mismatch for ${url} (got ${actual}); file discarded."
            rm -f -- "$dest"
        else
            echo_warning "Download failed from ${url}"
        fi
    done
    return 1
}

# Function    : build_tar_from_source
# Description : Builds GNU tar from the verified tarball and installs it under TAR_PREFIX.
#               FORCE_UNSAFE_CONFIGURE=1 is required because configure refuses to run as root otherwise.
# Arguments   : $1 - package manager
# Returns     : 0 on success, 1 on failure
build_tar_from_source() {
    local pm="$1" tarball src_dir jobs free_kb

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] would install missing build tools, download tar-${TAR_TARGET_VERSION}.tar.xz, verify its sha256, build it in ${TAR_BUILD_ROOT} and run make install into ${TAR_PREFIX}"
        return 0
    fi

    install_build_deps "$pm" || return 1

    mkdir -p "$TAR_BUILD_ROOT" || { echo_error "Cannot create ${TAR_BUILD_ROOT}"; return 1; }
    free_kb="$(df -Pk "$TAR_BUILD_ROOT" | awk 'NR==2 {print $4}')"
    if ! [[ "$free_kb" =~ ^[0-9]+$ ]] || [[ "$free_kb" -lt "$TAR_MIN_FREE_KB" ]]; then
        echo_error "Not enough free space in ${TAR_BUILD_ROOT} (${free_kb:-unknown} KB free, ${TAR_MIN_FREE_KB} KB needed)."
        return 1
    fi

    BUILD_DIR="$(mktemp -d "${TAR_BUILD_ROOT}/tar-build.XXXXXX")" || { echo_error "Cannot create a build directory"; return 1; }
    tarball="${BUILD_DIR}/tar-${TAR_TARGET_VERSION}.tar.xz"
    download_tar_source "$tarball" || { echo_error "Could not obtain a verified tar-${TAR_TARGET_VERSION} source."; return 1; }

    # The system tar (old version) unpacks the xz archive; this is why xz is a requirement.
    run_step "Extracting the source" tar -xf "$tarball" -C "$BUILD_DIR" || return 1
    src_dir="${BUILD_DIR}/tar-${TAR_TARGET_VERSION}"
    [[ -d "$src_dir" ]] || { echo_error "Source directory ${src_dir} not found after extraction."; return 1; }

    # Capped at 4 jobs and niced: this runs on production hosting servers.
    jobs="$(nproc 2>/dev/null)"
    [[ "$jobs" =~ ^[0-9]+$ && "$jobs" -ge 1 ]] || jobs=1
    [[ "$jobs" -gt 4 ]] && jobs=4

    run_step "Configuring (prefix ${TAR_PREFIX})" bash -c 'cd "$1" && exec env FORCE_UNSAFE_CONFIGURE=1 ./configure --prefix="$2"' _ "$src_dir" "$TAR_PREFIX" || return 1
    run_step "Compiling with ${jobs} job(s)" bash -c 'cd "$1" && exec nice -n 10 make -j"$2"' _ "$src_dir" "$jobs" || return 1
    run_step "Installing into ${TAR_PREFIX}" bash -c 'cd "$1" && exec make install' _ "$src_dir" || return 1
    return 0
}

# Function    : update_tar
# Description : Brings the tar found in PATH to TAR_TARGET_VERSION or newer. Order: already fine, package
#               manager upgrade, source build into /usr/local.
# Arguments   : none
# Returns     : 0 if tar is at the target version afterwards (or in dry-run), 1 otherwise
update_tar() {
    local pm="" tar_bin current local_bin local_ver sys_ver minimal

    log_separator
    echo_info "Step 1: GNU tar (target >= ${TAR_TARGET_VERSION})"

    tar_bin="$(command -v tar)"
    current="$(tar_version_of "${tar_bin:-/nonexistent}")" || current=""
    if [[ -z "$current" ]]; then
        echo_warning "Cannot determine the GNU tar version of [${tar_bin:-not found}]; treating it as outdated."
        current="0.0"
    fi
    echo_info "tar in PATH: ${tar_bin:-none}, version ${current}"

    if version_ge "$current" "$TAR_TARGET_VERSION"; then
        echo_success "tar ${current} already satisfies >= ${TAR_TARGET_VERSION}; nothing to do."
        report_tar_paths
        return 0
    fi

    pm="$(get_pkg_manager)" || { echo_error "No supported package manager (dnf, yum, apt-get) found."; return "$TSL3_EXIT_DEPENDENCY"; }
    BUILD_LOG="${TSL3_LOG_DIR}/${SCRIPT_NAME}_${RUN_TIME}.build.log"
    echo_log_only "Build and package manager output goes to ${BUILD_LOG}"

    update_tar_via_package_manager "$pm"
    tar_bin="$(command -v tar)"
    current="$(tar_version_of "${tar_bin:-/nonexistent}")" || current="0.0"
    if version_ge "$current" "$TAR_TARGET_VERSION"; then
        echo_success "tar is now ${current} after the package upgrade."
        report_tar_paths
        return 0
    fi
    echo_warning "tar is still ${current} after the package upgrade (the repository has no newer build)."

    # A previous manual install may already exist but be hidden by an earlier PATH entry.
    local_bin="${TAR_PREFIX}/bin/tar"
    local_ver="$(tar_version_of "$local_bin")" || local_ver=""
    if [[ -n "$local_ver" ]] && version_ge "$local_ver" "$TAR_TARGET_VERSION"; then
        echo_notice "${local_bin} is already ${local_ver}; skipping the source build."
        report_tar_paths
        return 0
    fi

    echo_info "Building GNU tar ${TAR_TARGET_VERSION} from source."
    build_tar_from_source "$pm" || { echo_error "Source build of tar ${TAR_TARGET_VERSION} failed."; return 1; }

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        return 0
    fi
    local_ver="$(tar_version_of "$local_bin")" || local_ver=""
    if [[ -z "$local_ver" ]] || ! version_ge "$local_ver" "$TAR_TARGET_VERSION"; then
        echo_error "Verification failed: ${local_bin} reports [${local_ver:-nothing}] after the install."
        return 1
    fi
    echo_success "Installed ${local_bin} version ${local_ver}."
    report_tar_paths
    return 0
}

# Function    : report_tar_paths
# Description : Tells the operator which tar a normal shell and a minimal PATH (cron-like) will use. A source
#               build lands in /usr/local/bin and does not replace the packaged /usr/bin/tar.
# Arguments   : none
# Returns     : 0
report_tar_paths() {
    local shell_tar shell_ver min_tar min_ver
    shell_tar="$(command -v tar)"
    shell_ver="$(tar_version_of "${shell_tar:-/nonexistent}")" || shell_ver="unknown"
    echo_info "Interactive PATH uses ${shell_tar:-none} (${shell_ver})"

    min_tar="$(env -i PATH=/usr/bin:/bin bash -c 'command -v tar' 2>/dev/null)"
    min_ver="$(tar_version_of "${min_tar:-/nonexistent}")" || min_ver="unknown"
    if [[ -n "$min_tar" && "$min_tar" != "$shell_tar" ]]; then
        if [[ "$min_ver" != "unknown" ]] && ! version_ge "$min_ver" "$TAR_TARGET_VERSION"; then
            echo_warning "A minimal PATH (cron, some services) still uses ${min_tar} (${min_ver}); only PATH entries before /usr/bin see the new tar."
        fi
    fi
    return 0
}

# -------------- DIRECTADMIN --------------

# Function    : get_special_attrs
# Description : Reads the chattr flags of a file and keeps the ones that block writing: i (immutable), a (append only).
# Arguments   : $1 - file path
# Returns     : prints the flag letters, for example "i" or "ia" (empty if none or lsattr is unsupported)
get_special_attrs() {
    local file="$1" field flags="" c
    field="$(lsattr -d "$file" 2>/dev/null | awk '{print $1}')" || return 0
    for c in i a; do
        [[ "$field" == *"$c"* ]] && flags+="$c"
    done
    echo "$flags"
}

# Function    : write_custom_paths
# Description : Writes the standard list into sysbk.custom_paths: backup, chattr check (flags are lifted for the
#               write and restored afterwards), write, verify.
# Arguments   : $1 - file with the new content
# Returns     : 0 on success, 1 on failure
write_custom_paths() {
    local newfile="$1" target="$DA_CUSTOM_PATHS" flags="" backup existed="false" rc=0 removed

    if [[ -e "$target" ]]; then
        existed="true"
        # Entries that exist today but not in the standard list are dropped; show them so nothing vanishes silently.
        removed="$(grep -vxFf "$newfile" "$target" 2>/dev/null | grep -v '^[[:space:]]*$')"
        if [[ -n "$removed" ]]; then
            echo_warning "These existing entries are not in the standard list and will be removed:"
            while IFS= read -r line; do
                echo_warning "    ${line}"
            done <<< "$removed"
        fi

        flags="$(get_special_attrs "$target")"
        if [[ -n "$flags" ]]; then
            echo_warning "chattr flag(s) [${flags}] are set on ${target}; they will be lifted for the write and restored afterwards."
        else
            echo_info "No immutable/append-only chattr flag on ${target}."
        fi

        # Backup first: reading an immutable file is fine, and a failed backup must stop before any change.
        backup="${target}.bak_${RUN_TIME}"
        run_or_dry cp -p -- "$target" "$backup" || { echo_error "Cannot create the backup ${backup}"; return 1; }
        echo_info "Backup: ${backup}"
    else
        echo_info "${target} does not exist yet; it will be created."
    fi

    if [[ -n "$flags" ]]; then
        run_or_dry chattr "-${flags}" "$target" || { echo_error "Cannot remove chattr flag(s) [${flags}] from ${target}"; return 1; }
    fi

    # cp onto an existing file keeps its owner, group and mode (DirectAdmin files are owned by diradmin).
    if ! run_or_dry cp -- "$newfile" "$target"; then
        echo_error "Cannot write ${target}"
        rc=1
    elif [[ "$existed" == "false" ]]; then
        run_or_dry chown --reference="$DA_ADMIN_DIR" "$target" || rc=1
        run_or_dry chmod 600 "$target" || rc=1
    fi

    if [[ -n "$flags" ]]; then
        run_or_dry chattr "+${flags}" "$target" || { echo_error "Cannot restore chattr flag(s) [${flags}] on ${target}"; rc=1; }
    fi
    [[ "$rc" -eq 0 ]] || return 1

    if [[ "$TSL3_DRY_RUN" != "true" ]]; then
        if ! cmp -s "$newfile" "$target"; then
            echo_error "Verification failed: ${target} differs from the intended content."
            return 1
        fi
        echo_success "${target} updated and verified."
    fi
    return 0
}

# Function    : configure_directadmin
# Description : Refreshes sysbk.custom_paths and runs sysbk.sh -q. Skipped (not an error) on non-DirectAdmin servers.
# Arguments   : none
# Returns     : 0 on success or skip, 1 on failure
configure_directadmin() {
    local newfile rc

    log_separator
    echo_info "Step 2: DirectAdmin sysbk.custom_paths"

    if ! is_directadmin; then
        echo_warning "This server is not DirectAdmin (panel: $(get_control_panel)); skipping."
        return 0
    fi
    if [[ ! -d "$DA_ADMIN_DIR" ]]; then
        echo_error "Directory ${DA_ADMIN_DIR} not found."
        return 1
    fi
    if [[ ! -x "$DA_SYSBK" ]]; then
        echo_error "${DA_SYSBK} not found or not executable."
        return 1
    fi

    newfile="$(make_temp)" || { echo_error "Cannot create a temporary file"; return 1; }
    printf '%s\n' "${DA_PATHS[@]}" > "$newfile" || { echo_error "Cannot write the temporary list"; return 1; }

    if [[ -f "$DA_CUSTOM_PATHS" ]] && cmp -s "$newfile" "$DA_CUSTOM_PATHS"; then
        echo_success "${DA_CUSTOM_PATHS} already holds the standard list; no change needed."
    else
        write_custom_paths "$newfile" || return 1
    fi

    echo_info "Running ${DA_SYSBK} -q"
    run_or_dry "$DA_SYSBK" -q
    rc=$?
    if [[ "$rc" -ne 0 ]]; then
        echo_error "${DA_SYSBK} -q failed with exit code ${rc}."
        return 1
    fi
    [[ "$TSL3_DRY_RUN" == "true" ]] || echo_success "sysbk.sh finished."
    return 0
}

# -------------- MAIN --------------

# Function    : check_dependencies
# Description : Verifies the binaries the script itself needs, before anything is changed.
# Arguments   : none
# Returns     : 0 if all present, TSL3_EXIT_DEPENDENCY otherwise
check_dependencies() {
    local tool missing=0 tools=(curl sha256sum sort awk df cmp mktemp grep)
    [[ "$SKIP_DA" == "true" ]] || tools+=(lsattr chattr)
    for tool in "${tools[@]}"; do
        if ! check_binary "$tool"; then
            echo_error "Required binary [${tool}] not found."
            missing=1
        fi
    done
    [[ "$missing" -eq 0 ]] || return "$TSL3_EXIT_DEPENDENCY"
    return 0
}

# Function    : main
# Description : Parses arguments, validates the environment and runs the steps. A failed step does not stop the
#               other one; the exit code is 1 if any step failed.
# Arguments   : script arguments
# Returns     : exit code of the script
main() {
    local rc=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)        TSL3_SKIP_REPORT="true"; usage; return 0 ;;
            -V|--version)     TSL3_SKIP_REPORT="true"; echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"; return 0 ;;
            -n|--dry-run)     TSL3_DRY_RUN="true" ;;
            --skip-tar)       SKIP_TAR="true" ;;
            --skip-directadmin) SKIP_DA="true" ;;
            *) echo_error "Unknown option: $1"; usage; return "$TSL3_EXIT_USAGE" ;;
        esac
        shift
    done

    echo_info "${SCRIPT_NAME} version ${SCRIPT_VERSION}"
    if [[ "$SKIP_TAR" == "true" && "$SKIP_DA" == "true" ]]; then
        echo_error "Nothing to do: both --skip-tar and --skip-directadmin were given."
        return "$TSL3_EXIT_USAGE"
    fi

    require_root || return "$TSL3_EXIT_PERMISSION"
    check_dependencies || return "$TSL3_EXIT_DEPENDENCY"
    [[ "$TSL3_DRY_RUN" == "true" ]] && echo_notice "DRY-RUN mode: nothing will be changed."

    if [[ "$SKIP_TAR" != "true" ]]; then
        update_tar || rc=1
    fi
    if [[ "$SKIP_DA" != "true" ]]; then
        configure_directadmin || rc=1
    fi
    return "$rc"
}

# Chain cleanup with the loader's EXIT behavior so log_end and the run report still happen.
trap 'exit_code=$?; cleanup; log_end "$exit_code"' EXIT

main "$@"
exit $?