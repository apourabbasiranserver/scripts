#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="update_kernel_check"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : update_kernel_check.sh
# Description : Updates all packages (dnf or apt), reports update errors,
#               lists installed kernels, the running kernel and the default
#               kernel after reboot, checks /boot free space and the health
#               of the latest installed kernel, then advises on a reboot.
#               Shows live progress (bar, phase, current package) while updating.
#               On dnf systems it repairs a corrupt rpm database (with backup)
#               and retries when check-update fails with an rpmdb error.
#               The script never reboots the server by itself.
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 1.2.0
# Usage       : update_kernel_check.sh [-y] [--dry-run] [--skip-update]
#               [--no-progress] [--no-rpmdb-fix]
#               [--full-upgrade] [--boot-min-free MB] [-h] [-V]
# Options     : -h, --help          Show help
#               -V, --version       Show version
#               -y, --yes           Do not ask for confirmation before updating
#                   --dry-run       Log update commands without running them
#                   --skip-update   Run only the kernel and /boot checks
#                   --no-progress   No live progress, save the output to the log only
#                   --no-rpmdb-fix  Do not try to repair a corrupt rpm database
#                   --full-upgrade  apt only: use full-upgrade (may remove packages)
#                   --boot-min-free Minimum free space in /boot in MB (default 100)
# Requires    : root; dnf, rpm, grubby (RHEL family) or apt-get, dpkg (Debian family)
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.2.0"
SHOW_PROGRESS=true
FIX_RPMDB=true
RPMDB_DIR="/var/lib/rpm"
RPMDB_BACKUP_ROOT="/root/rpmdb-backup"
PROGRESS_TTY=false
PROGRESS_COLS=80
PROGRESS_START=0
PROGRESS_LAST=0
BOOT_MIN_FREE_MB=100
BOOT_WARN_PCT=90
DO_UPDATE=true
FULL_UPGRADE=false
ASSUME_YES=false
PKG_MGR=""
KERNEL_PKG=""
OUT_FILE=""
RUNNING_KERNEL=""
DEFAULT_KERNEL=""
LATEST_KERNEL=""
REBOOT_NEEDED=false
DNF_DISABLED_REPOS=(
    --disablerepo='alt-nodejs*'
    --disablerepo='alt-python*'
    --disablerepo='alt-ruby*'
)
INSTALLED_KERNELS=()
ISSUES=()
WARNINGS=()

# Function    : usage
# Description : Prints usage and options.
# Arguments   : none
# Returns     : 0
usage() {
    cat <<EOF
Usage: ${TSL3_SCRIPT_NAME}.sh [options]

Options:
  -h, --help              Show this help
  -V, --version           Show version
  -y, --yes               Do not ask for confirmation before updating
      --dry-run           Log update commands without running them
      --skip-update       Run only the kernel and /boot checks
      --no-progress       No live progress, save the output to the log only
      --no-rpmdb-fix      Do not try to repair a corrupt rpm database (dnf)
      --full-upgrade      apt only: use full-upgrade (may remove packages)
      --boot-min-free MB  Minimum free space in /boot (default: ${BOOT_MIN_FREE_MB})
EOF
}

# Function    : add_issue
# Description : Records a problem and logs it as an error.
# Arguments   : $1 - message
# Returns     : 0
add_issue() {
    ISSUES+=("$1")
    echo_error "$1"
}

# Function    : add_warning
# Description : Records a warning and logs it.
# Arguments   : $1 - message
# Returns     : 0
add_warning() {
    WARNINGS+=("$1")
    echo_warning "$1"
}

# Function    : cleanup_tmp
# Description : Removes the temp file holding package manager output.
# Arguments   : none
# Returns     : 0
cleanup_tmp() {
    if [[ -n "$OUT_FILE" && -f "$OUT_FILE" ]]; then
        rm -f -- "$OUT_FILE"
    fi
    return 0
}

# Function    : parse_args
# Description : Parses command line options.
# Arguments   : "$@"
# Returns     : exits on help, version or usage error
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                usage
                exit "$TSL3_EXIT_OK"
                ;;
            -V|--version)
                echo "${TSL3_SCRIPT_NAME} ${SCRIPT_VERSION}"
                exit "$TSL3_EXIT_OK"
                ;;
            -y|--yes) ASSUME_YES=true ;;
            --dry-run) TSL3_DRY_RUN=true ;;
            --skip-update) DO_UPDATE=false ;;
            --no-progress) SHOW_PROGRESS=false ;;
            --no-rpmdb-fix) FIX_RPMDB=false ;;
            --full-upgrade) FULL_UPGRADE=true ;;
            --boot-min-free)
                if [[ $# -lt 2 ]] || ! check_regex "$2" '^[0-9]+$'; then
                    echo_error "--boot-min-free requires a number in MB"
                    exit "$TSL3_EXIT_USAGE"
                fi
                BOOT_MIN_FREE_MB="$2"
                shift
                ;;
            *)
                echo_error "Unknown option: $1"
                usage >&2
                exit "$TSL3_EXIT_USAGE"
                ;;
        esac
        shift
    done
}

# Function    : detect_pkg_manager
# Description : Sets PKG_MGR to dnf or apt.
# Arguments   : none
# Returns     : 0 if supported, 1 otherwise
detect_pkg_manager() {
    if command -v dnf >/dev/null 2>&1; then
        PKG_MGR="dnf"
    elif command -v apt-get >/dev/null 2>&1; then
        PKG_MGR="apt"
    else
        echo_error "Neither dnf nor apt-get was found. This OS is not supported."
        return 1
    fi
    echo_info "Package manager: ${PKG_MGR}"
}

# Function    : check_dependencies
# Description : Verifies every binary the script needs.
# Arguments   : none
# Returns     : 0 if all present, 1 otherwise
check_dependencies() {
    local bin
    local -a bins=(df awk sort uname mktemp grep sed tail head)
    if [[ "$PKG_MGR" == "dnf" ]]; then
        bins+=(rpm grubby pgrep cp tar)
    else
        bins+=(dpkg dpkg-query)
    fi
    for bin in "${bins[@]}"; do
        check_binary "$bin" || { echo_error "Required binary not found: ${bin}"; return 1; }
    done
}

# Function    : confirm_update
# Description : Asks for confirmation unless --yes or --dry-run is used.
# Arguments   : $1 - optional question text
# Returns     : 0 to continue, 1 if declined, 2 if no way to ask
confirm_update() {
    local answer="" prompt="${1:-Update ALL packages on this server now?}"
    if [[ "$ASSUME_YES" == true || "${TSL3_DRY_RUN:-false}" == true ]]; then
        return 0
    fi
    if [[ -t 0 ]]; then
        read -r -p "${prompt} [y/N] " answer
    else
        # Remote execution (curl | bash) has no stdin, so ask on the terminal.
        read -r -p "${prompt} [y/N] " answer </dev/tty 2>/dev/null || return 2
    fi
    [[ "$answer" == "y" || "$answer" == "Y" ]]
}

# Function    : check_kernel_excludes
# Description : Warns when dnf config excludes kernel packages (common on
#               cPanel), because kernel updates would be skipped silently.
# Arguments   : none
# Returns     : 0
check_kernel_excludes() {
    local hit
    hit=$(grep -hEi '^[[:space:]]*(exclude|excludepkgs)[[:space:]]*=.*kernel' /etc/dnf/dnf.conf /etc/yum.conf 2>/dev/null | sort -u)
    if [[ -n "$hit" ]]; then
        add_warning "Kernel packages are excluded in the dnf config, kernel updates are skipped: ${hit//$'\n'/ ; }"
    fi
    return 0
}

# Function    : render_progress
# Description : Draws one progress status. On a terminal it redraws a single
#               line with a bar; otherwise it prints a plain line at most
#               every 15 seconds or when the phase changes.
# Arguments   : $1 - phase label, $2 - current, $3 - total, $4 - item name,
#               $5 - force a plain line on a non-terminal (true/false)
# Returns     : 0
render_progress() {
    local label="$1" cur="$2" tot="$3" name="$4" force="${5:-false}"
    local full="##############################" empty="------------------------------"
    local width=30 pct=0 filled elapsed text now
    elapsed=$(( SECONDS - PROGRESS_START ))
    if (( tot > 0 )); then
        pct=$(( cur * 100 / tot ))
        (( pct > 100 )) && pct=100
    fi
    filled=$(( pct * width / 100 ))
    printf -v text '[%s%s] %3d%% %s %d/%d %02d:%02d %s' \
        "${full:0:filled}" "${empty:0:width-filled}" "$pct" "$label" "$cur" "$tot" \
        $(( elapsed / 60 )) $(( elapsed % 60 )) "$name"

    if [[ "$PROGRESS_TTY" == true ]]; then
        printf '\r\033[K%s' "${text:0:PROGRESS_COLS-1}" >&2
    else
        printf -v now '%(%s)T' -1
        if [[ "$force" == true ]] || (( now - PROGRESS_LAST >= 15 )); then
            PROGRESS_LAST=$now
            printf '%s\n' "$text" >&2
        fi
    fi
    return 0
}

# Function    : progress_filter
# Description : Reads package manager output from stdin and shows the current
#               phase, a progress bar and the package being processed.
#               Understands dnf (4 and 5) and apt output. Error and warning
#               lines are always shown immediately.
# Arguments   : $1 - total number of packages (used for apt, 0 if unknown)
# Returns     : 0
progress_filter() {
    local total="$1" line label cur tot name force last_label=""
    local dl=0 unpack=0 setup=0 w1 w2
    local re_dnf4 re_dl re_br re_get re_unpack re_setup re_err
    re_dnf4='^[[:space:]]+(Upgrading|Installing|Cleanup|Verifying|Erasing|Obsoleting|Downgrading|Reinstalling|Running scriptlet|Preparing)[[:space:]]*:[[:space:]]*([^[:space:]]*).*[[:space:]]([0-9]+)/([0-9]+)[[:space:]]*$'
    re_dl='^\(([0-9]+)/([0-9]+)\):[[:space:]]+([^[:space:]]+)'
    re_br='^\[([0-9]+)/([0-9]+)\][[:space:]]+(.*)$'
    re_get='^Get:[0-9]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+([^[:space:]]+)'
    re_unpack='^Unpacking[[:space:]]+([^[:space:]]+)'
    re_setup='^Setting up[[:space:]]+([^[:space:]]+)'
    re_err='^(Error|E:|W:|Err:|Failed|Problem|Transaction failed)'
    PROGRESS_LAST=0

    while IFS= read -r line; do
        # Keep only the last carriage-return segment (in-place progress updates).
        line="${line##*$'\r'}"
        label=""
        if [[ "$line" =~ $re_dnf4 ]]; then
            label="${BASH_REMATCH[1]}"
            name="${BASH_REMATCH[2]}"
            cur="${BASH_REMATCH[3]}"
            tot="${BASH_REMATCH[4]}"
        elif [[ "$line" =~ $re_dl ]]; then
            label="Download"
            cur="${BASH_REMATCH[1]}"
            tot="${BASH_REMATCH[2]}"
            name="${BASH_REMATCH[3]}"
        elif [[ "$line" =~ $re_br ]]; then
            label="Progress"
            cur="${BASH_REMATCH[1]}"
            tot="${BASH_REMATCH[2]}"
            # dnf5 lines look like "[3/9] Upgrade pkg" or "[3/9] pkg.rpm 100% | ...": keep verb + name or name only.
            read -r w1 w2 _ <<< "${BASH_REMATCH[3]}"
            if [[ "$w1" =~ ^[A-Z] ]]; then name="${w1} ${w2}"; else name="$w1"; fi
        elif [[ "$line" =~ $re_get ]]; then
            dl=$(( dl + 1 ))
            label="Download"
            cur="$dl"
            tot="$total"
            name="${BASH_REMATCH[1]}"
        elif [[ "$line" =~ $re_unpack ]]; then
            unpack=$(( unpack + 1 ))
            label="Unpack"
            cur=$(( unpack + setup ))
            tot=$(( total * 2 ))
            name="${BASH_REMATCH[1]}"
        elif [[ "$line" =~ $re_setup ]]; then
            setup=$(( setup + 1 ))
            label="Configure"
            cur=$(( unpack + setup ))
            tot=$(( total * 2 ))
            name="${BASH_REMATCH[1]}"
        elif [[ "$line" =~ $re_err ]]; then
            if [[ "$PROGRESS_TTY" == true ]]; then
                printf '\r\033[K%s\n' "$line" >&2
            else
                printf '%s\n' "$line" >&2
            fi
            continue
        else
            continue
        fi

        force=false
        [[ "$label" != "$last_label" ]] && force=true
        last_label="$label"
        render_progress "$label" "$cur" "$tot" "${name:0:60}" "$force"
    done

    if [[ "$PROGRESS_TTY" == true ]]; then
        printf '\r\033[K' >&2
    fi
    return 0
}

# Function    : run_with_progress
# Description : Runs a package manager command. The full output is always
#               appended to OUT_FILE; live progress is shown unless
#               --no-progress is used. In dry-run mode the command is only
#               logged by run_or_dry.
# Arguments   : $1 - total packages, remaining arguments - the command
# Returns     : exit status of the command
run_with_progress() {
    local total="$1"
    shift

    if [[ "${TSL3_DRY_RUN:-false}" == true ]]; then
        run_or_dry "$@"
        return $?
    fi
    if [[ "$SHOW_PROGRESS" != true ]]; then
        run_or_dry "$@" >>"$OUT_FILE" 2>&1
        return $?
    fi

    PROGRESS_START=$SECONDS
    PROGRESS_TTY=false
    [[ -t 2 ]] && PROGRESS_TTY=true
    PROGRESS_COLS=$(tput cols 2>/dev/null) || PROGRESS_COLS=80
    [[ "$PROGRESS_COLS" =~ ^[0-9]+$ ]] || PROGRESS_COLS=80

    # dnf is Python: without this its output is block-buffered in a pipe and progress would lag.
    export PYTHONUNBUFFERED=1
    run_or_dry "$@" 2>&1 | tee -a "$OUT_FILE" | progress_filter "$total"
    return "${PIPESTATUS[0]}"
}

# Function    : show_output_tail
# Description : Logs the last lines of the captured package manager output as errors.
# Arguments   : $1 - number of lines
# Returns     : 0
show_output_tail() {
    local line
    while IFS= read -r line; do
        echo_error "    ${line}"
    done < <(tail -n "$1" "$OUT_FILE")
}

# Function    : rpmdb_error_detected
# Description : Checks the recent package manager output for rpmdb/Berkeley DB errors.
# Arguments   : none
# Returns     : 0 if an rpmdb error is present, 1 otherwise
rpmdb_error_detected() {
    tail -n 30 "$OUT_FILE" | grep -qiE 'rpmdb|BDB[0-9]{4}|DB_RUNRECOVERY|cannot open Packages'
}

# Function    : repair_rpmdb
# Description : Repairs a broken rpm database: refuses to run while another
#               rpm/dnf/yum process exists, backs up the database directory
#               (cp, then tar as fallback), removes the stale __db* files and
#               rebuilds the database. Nothing is touched if the backup fails.
# Arguments   : none
# Returns     : 0 if the database is readable again, 1 otherwise
repair_rpmdb() {
    local ts backup_dir rc=0
    echo_warning "The rpm database looks corrupt or locked by a dead process, trying to repair it"

    if pgrep -f '(^|/)(rpm|dnf|yum)( |$)' >/dev/null 2>&1; then
        add_issue "Another rpm/dnf/yum process is running, refusing to repair the rpm database. Wait for it or stop it first."
        return 1
    fi

    confirm_update "Repair the rpm database (backup, remove stale __db* files, rebuild)?"
    rc=$?
    if (( rc != 0 )); then
        add_issue "rpm database repair was not confirmed (use --yes for non-interactive runs)"
        return 1
    fi

    printf -v ts '%(%Y%m%d-%H%M%S)T' -1
    backup_dir="${RPMDB_BACKUP_ROOT}/${ts}"
    echo_info "Backing up ${RPMDB_DIR} to ${backup_dir}"
    if ! run_or_dry mkdir -p -- "$backup_dir"; then
        add_issue "Cannot create ${backup_dir}, the rpm database was not touched"
        return 1
    fi
    if ! run_or_dry cp -a -- "$RPMDB_DIR" "${backup_dir}/"; then
        echo_warning "cp backup failed, trying tar"
        if ! run_or_dry tar -C "${RPMDB_DIR%/*}" -czf "${backup_dir}/rpm.tgz" "${RPMDB_DIR##*/}"; then
            add_issue "Backup of ${RPMDB_DIR} failed, the rpm database was not touched"
            return 1
        fi
    fi

    echo_info "Removing stale rpm database environment files (${RPMDB_DIR}/__db*)"
    run_or_dry rm -f -- "${RPMDB_DIR}"/__db*

    echo_info "Rebuilding the rpm database, this can take a few minutes"
    run_or_dry rpm --rebuilddb -v -v >>"$OUT_FILE" 2>&1
    rc=$?
    if (( rc != 0 )); then
        add_issue "rpm --rebuilddb failed with exit code ${rc}. Backup is in ${backup_dir}. Last output lines:"
        show_output_tail 15
        return 1
    fi

    if [[ "${TSL3_DRY_RUN:-false}" == true ]]; then
        echo_notice "Dry-run: the rpm database repair was not executed"
        return 1
    fi
    if ! rpm -qa >/dev/null 2>&1; then
        add_issue "The rpm database is still unreadable after the rebuild. Backup is in ${backup_dir}"
        return 1
    fi
    echo_success "rpm database rebuilt, backup kept in ${backup_dir}"
}

# Function    : run_update
# Description : Counts pending updates, runs the full package update with live
#               progress, and reports failures. Also flags errors that the
#               package manager prints while still exiting 0 (for example a
#               skipped broken repo).
# Arguments   : none
# Returns     : 0 on success, 1 on failure
run_update() {
    local rc=0 line kept list total=0 up_to_date=false t0=$SECONDS elapsed
    local -a apt_opts=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
    local -a apt_action=(--with-new-pkgs upgrade)

    OUT_FILE=$(mktemp "${TSL3_TMP_DIR}/${TSL3_SCRIPT_NAME}.XXXXXX") || {
        add_issue "Cannot create a temp file in ${TSL3_TMP_DIR}"
        return 1
    }
    # Plain "upgrade" would hold back new kernel packages, so allow new packages.
    [[ "$FULL_UPGRADE" == true ]] && apt_action=(full-upgrade)
    echo_info "Updating all packages with ${PKG_MGR}"

    if [[ "$PKG_MGR" == "dnf" ]]; then
        check_kernel_excludes
        echo_info "Refreshing metadata and checking for updates"
        list=$(dnf "${DNF_DISABLED_REPOS[@]}" -q check-update --refresh 2>>"$OUT_FILE")
        rc=$?
        if (( rc != 0 && rc != 100 )) && [[ "$FIX_RPMDB" == true ]] && rpmdb_error_detected; then
            if repair_rpmdb; then
                echo_info "Retrying the update check after the rpm database repair"
                list=$(dnf "${DNF_DISABLED_REPOS[@]}" -q check-update --refresh 2>>"$OUT_FILE")
                rc=$?
            fi
        fi
        if (( rc != 0 && rc != 100 )); then
            add_issue "dnf check-update failed with exit code ${rc}. Last output lines:"
            show_output_tail 15
            return 1
        fi
        total=$(awk '/^Obsoleting Packages/ {exit} NF >= 3 && $1 ~ /\.[A-Za-z0-9_]+$/ {n++} END {print n+0}' <<< "$list")
        if (( rc == 0 )); then
            up_to_date=true
        else
            if (( total > 0 )); then
                echo_info "Packages to update: ${total}"
            fi
            run_with_progress "$total" dnf "${DNF_DISABLED_REPOS[@]}" -y upgrade
            rc=$?
        fi
    else
        export DEBIAN_FRONTEND=noninteractive
        echo_info "Refreshing package lists"
        run_or_dry apt-get update >>"$OUT_FILE" 2>&1
        rc=$?
        if (( rc == 0 )); then
            total=$(apt-get -s "${apt_action[@]}" 2>/dev/null | grep -c '^Inst' || true)
            if (( total == 0 )); then
                up_to_date=true
            else
                echo_info "Packages to upgrade or install: ${total}"
                run_with_progress "$total" apt-get "${apt_opts[@]}" "${apt_action[@]}"
                rc=$?
            fi
        fi
    fi

    echo_log_only "$(tail -n 100 "$OUT_FILE")"

    if (( rc != 0 )); then
        add_issue "Package update failed with exit code ${rc}. Last output lines:"
        show_output_tail 15
        return 1
    fi

    while IFS= read -r line; do
        add_warning "Update reported: ${line}"
    done < <(grep -E '^(W:|E:|Err:|Error:|Errors during downloading|Failed to download)' "$OUT_FILE" | sort -u | head -n 10)

    if [[ "$PKG_MGR" == "apt" && "${TSL3_DRY_RUN:-false}" != true ]]; then
        kept=$(apt-get -s upgrade 2>/dev/null | awk '/have been kept back/ {f=1; next} f && /^  / {print; next} {f=0}' | xargs)
        if [[ -n "$kept" ]]; then
            add_warning "Packages kept back (review or use --full-upgrade): ${kept}"
        fi
    fi

    elapsed=$(( SECONDS - t0 ))
    if [[ "${TSL3_DRY_RUN:-false}" == true ]]; then
        echo_notice "Dry-run: no package was changed"
    elif [[ "$up_to_date" == true ]]; then
        echo_success "System is already up to date"
    else
        echo_success "Package update finished in $(( elapsed / 60 ))m $(( elapsed % 60 ))s"
    fi
}

# Function    : collect_kernels
# Description : Fills INSTALLED_KERNELS (sorted), RUNNING_KERNEL, LATEST_KERNEL
#               and DEFAULT_KERNEL (the kernel that boots after a reboot).
# Arguments   : none
# Returns     : 0 on success, 1 if no installed kernel was found
collect_kernels() {
    local path cfg line gd
    RUNNING_KERNEL=$(uname -r)

    if [[ "$PKG_MGR" == "dnf" ]]; then
        KERNEL_PKG="kernel-core"
        rpm -q kernel-core >/dev/null 2>&1 || KERNEL_PKG="kernel"
        mapfile -t INSTALLED_KERNELS < <(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' "$KERNEL_PKG" 2>/dev/null | grep -E '^[0-9]' | sort -Vu)

        path=$(grubby --default-kernel 2>/dev/null) || path=""
        if [[ -z "$path" ]]; then
            add_warning "grubby could not report the default kernel"
        else
            DEFAULT_KERNEL="${path##*/vmlinuz-}"
            [[ -f "$path" ]] || add_issue "Default kernel file is missing: ${path}"
        fi
    else
        mapfile -t INSTALLED_KERNELS < <(dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\n' 'linux-image-[0-9]*' 'linux-image-unsigned-[0-9]*' 2>/dev/null \
            | awk -F'\t' '$1 ~ /^ii/ {print $2}' | sed -E 's/^linux-image-(unsigned-)?//' | sort -Vu)

        cfg="/boot/grub/grub.cfg"
        if [[ -r "$cfg" ]]; then
            # The first linux entry of grub.cfg is entry 0, the default when GRUB_DEFAULT=0.
            line=$(awk '/^[[:space:]]*linux(efi)?[[:space:]]/ {print $2; exit}' "$cfg")
            DEFAULT_KERNEL="${line##*/vmlinuz-}"
        else
            add_warning "Cannot read ${cfg}, default kernel is unknown"
        fi
        gd=$(awk -F= '/^[[:space:]]*GRUB_DEFAULT=/ {v=$2} END {print v}' /etc/default/grub 2>/dev/null | tr -d "\"' ")
        if [[ -n "$gd" && "$gd" != "0" ]]; then
            add_warning "GRUB_DEFAULT=${gd}: the default entry may differ from the first one, verify with grub-editenv list"
        fi
    fi

    if (( ${#INSTALLED_KERNELS[@]} == 0 )); then
        add_issue "No installed kernel package was found"
        return 1
    fi
    LATEST_KERNEL="${INSTALLED_KERNELS[${#INSTALLED_KERNELS[@]}-1]}"
}

# Function    : report_kernels
# Description : Prints the kernel list and compares running, default and latest.
# Arguments   : none
# Returns     : 0
report_kernels() {
    local k tags
    echo_info "Installed kernels: ${#INSTALLED_KERNELS[@]}"
    for k in "${INSTALLED_KERNELS[@]}"; do
        tags=""
        [[ "$k" == "$RUNNING_KERNEL" ]] && tags+=" [running]"
        [[ "$k" == "$DEFAULT_KERNEL" ]] && tags+=" [default after reboot]"
        [[ "$k" == "$LATEST_KERNEL" ]] && tags+=" [latest]"
        echo_info "  ${k}${tags}"
    done

    if command -v kcarectl >/dev/null 2>&1; then
        echo_info "KernelCare effective kernel: $(kcarectl --uname 2>/dev/null || echo unknown)"
    fi

    printf '%s\n' "${INSTALLED_KERNELS[@]}" | grep -qxF -- "$RUNNING_KERNEL" \
        || add_warning "Running kernel ${RUNNING_KERNEL} is not in the installed kernel list"

    if [[ "$RUNNING_KERNEL" != "$LATEST_KERNEL" ]]; then
        REBOOT_NEEDED=true
        echo_notice "Running kernel (${RUNNING_KERNEL}) is older than the latest installed (${LATEST_KERNEL})"
    fi

    if [[ -z "$DEFAULT_KERNEL" ]]; then
        return 0
    fi
    if ! printf '%s\n' "${INSTALLED_KERNELS[@]}" | grep -qxF -- "$DEFAULT_KERNEL"; then
        add_issue "Default kernel ${DEFAULT_KERNEL} is not an installed kernel, the server may not boot"
    elif [[ "$DEFAULT_KERNEL" != "$LATEST_KERNEL" ]]; then
        add_warning "Default kernel after reboot (${DEFAULT_KERNEL}) is NOT the latest (${LATEST_KERNEL})"
        if [[ "$PKG_MGR" == "dnf" ]]; then
            echo_notice "Fix: grubby --set-default /boot/vmlinuz-${LATEST_KERNEL}"
        else
            echo_notice "Fix: update-grub (and check GRUB_DEFAULT in /etc/default/grub)"
        fi
    fi
}

# Function    : check_boot_space
# Description : Checks free space, usage and read-only state of /boot.
# Arguments   : none
# Returns     : 0
check_boot_space() {
    local line avail_kb pct mnt avail_mb opts
    line=$(df -Pk /boot 2>/dev/null | awk 'NR==2 {print $1, $2, $3, $4, $5, $6}')
    if [[ -z "$line" ]]; then
        add_warning "Cannot read /boot usage with df"
        return 0
    fi
    read -r _ _ _ avail_kb pct mnt <<< "$line"
    pct="${pct%\%}"
    if ! [[ "$avail_kb" =~ ^[0-9]+$ && "$pct" =~ ^[0-9]+$ ]]; then
        add_warning "Unexpected df output for /boot: ${line}"
        return 0
    fi
    avail_mb=$(( avail_kb / 1024 ))
    echo_info "/boot: ${pct}% used, ${avail_mb} MB free (mounted on ${mnt})"

    if (( avail_mb < BOOT_MIN_FREE_MB )); then
        add_issue "/boot has only ${avail_mb} MB free (minimum ${BOOT_MIN_FREE_MB} MB), the next kernel update may fail"
        echo_notice "Remove old kernels, for example: dnf remove --oldinstallonly --setopt installonly_limit=2 kernel (RHEL) or apt-get autoremove --purge (Debian)"
    elif (( pct >= BOOT_WARN_PCT )); then
        add_warning "/boot is ${pct}% full"
    fi

    opts=$(awk '$2=="/boot" {print $4}' /proc/mounts)
    if [[ ",${opts}," == *",ro,"* ]]; then
        add_issue "/boot is mounted read-only"
    fi
}

# Function    : check_latest_kernel_health
# Description : Verifies the files and package integrity of the latest kernel.
# Arguments   : none
# Returns     : 0
check_latest_kernel_health() {
    local ver="$LATEST_KERNEL" vmlinuz initrd pkg out
    vmlinuz="/boot/vmlinuz-${ver}"
    echo_info "Checking health of the latest kernel: ${ver}"

    if [[ "$PKG_MGR" == "dnf" ]]; then
        initrd="/boot/initramfs-${ver}.img"
    else
        initrd="/boot/initrd.img-${ver}"
    fi

    [[ -s "$vmlinuz" ]] || add_issue "Kernel image is missing or empty: ${vmlinuz}"
    [[ -s "$initrd" ]] || add_issue "Initramfs is missing or empty: ${initrd}"
    [[ -s "/lib/modules/${ver}/modules.dep" ]] || add_issue "Kernel modules are missing or incomplete: /lib/modules/${ver}"

    if [[ -s "$initrd" ]]; then
        if [[ "$PKG_MGR" == "dnf" ]]; then
            if command -v lsinitrd >/dev/null 2>&1; then
                lsinitrd "$initrd" >/dev/null 2>&1 || add_issue "Initramfs cannot be read and may be corrupt: ${initrd}"
            else
                add_warning "lsinitrd not found, initramfs content was not verified"
            fi
        else
            if command -v lsinitramfs >/dev/null 2>&1; then
                lsinitramfs "$initrd" >/dev/null 2>&1 || add_issue "Initramfs cannot be read and may be corrupt: ${initrd}"
            else
                add_warning "lsinitramfs not found, initramfs content was not verified"
            fi
        fi
    fi

    if [[ "$PKG_MGR" == "dnf" ]]; then
        out=$(rpm -V "${KERNEL_PKG}-${ver}" 2>&1 | head -n 5)
        [[ -z "$out" ]] || add_issue "RPM verification of ${KERNEL_PKG}-${ver} reported differences: ${out//$'\n'/ ; }"
        if [[ -d /boot/loader/entries ]] && ! compgen -G "/boot/loader/entries/*-${ver}.conf" >/dev/null; then
            add_warning "No BLS boot entry found for ${ver} in /boot/loader/entries"
        fi
    else
        pkg="linux-image-${ver}"
        dpkg -s "$pkg" >/dev/null 2>&1 || pkg="linux-image-unsigned-${ver}"
        out=$(dpkg --verify "$pkg" 2>&1 | head -n 5)
        [[ -z "$out" ]] || add_issue "dpkg verification of ${pkg} reported differences: ${out//$'\n'/ ; }"
    fi
}

# Function    : check_reboot_required
# Description : Sets REBOOT_NEEDED from the package manager's own signals.
# Arguments   : none
# Returns     : 0
check_reboot_required() {
    local rc=0
    if [[ "$PKG_MGR" == "dnf" ]]; then
        if command -v needs-restarting >/dev/null 2>&1; then
            needs-restarting -r >/dev/null 2>&1
            rc=$?
            if (( rc == 1 )); then
                REBOOT_NEEDED=true
                echo_notice "needs-restarting reports that a reboot is required"
            fi
        else
            echo_notice "needs-restarting not found (install dnf-utils), only the kernel version was compared"
        fi
    elif [[ -f /var/run/reboot-required ]]; then
        REBOOT_NEEDED=true
        echo_notice "/var/run/reboot-required exists: $(tr '\n' ' ' < /var/run/reboot-required.pkgs 2>/dev/null)"
    fi
}

# Function    : print_summary
# Description : Prints all problems and warnings and the reboot advice.
# Arguments   : none
# Returns     : 0
print_summary() {
    local item
    log_separator
    if (( ${#WARNINGS[@]} > 0 )); then
        echo_warning "Warnings: ${#WARNINGS[@]}"
        for item in "${WARNINGS[@]}"; do echo_warning "  - ${item}"; done
    fi
    if (( ${#ISSUES[@]} > 0 )); then
        echo_error "Problems: ${#ISSUES[@]}"
        for item in "${ISSUES[@]}"; do echo_error "  - ${item}"; done
        echo_error "Do NOT reboot yet. Fix the problems above first."
        return 0
    fi
    if [[ "$REBOOT_NEEDED" != true ]]; then
        echo_success "All checks passed. No reboot is needed."
    elif [[ -n "$DEFAULT_KERNEL" && "$DEFAULT_KERNEL" != "$LATEST_KERNEL" ]]; then
        echo_warning "A reboot is pending, but the next boot would load ${DEFAULT_KERNEL}, not ${LATEST_KERNEL}. Fix the default kernel first."
    else
        echo_success "All checks passed. A reboot is RECOMMENDED (running: ${RUNNING_KERNEL}, next boot: ${DEFAULT_KERNEL:-${LATEST_KERNEL}})."
        echo_notice "This script does not reboot the server. Run reboot yourself when ready."
    fi
}

# Function    : main
# Description : Entry point.
# Arguments   : "$@"
# Returns     : exit status per the header
main() {
    local rc=0
    parse_args "$@"
    require_root || exit "$TSL3_EXIT_PERMISSION"
    detect_pkg_manager || exit "$TSL3_EXIT_DEPENDENCY"
    check_dependencies || exit "$TSL3_EXIT_DEPENDENCY"
    echo_info "${TSL3_SCRIPT_NAME} version ${SCRIPT_VERSION}"

    trap 'cleanup_tmp; exit 130' INT
    trap 'cleanup_tmp; exit 143' TERM

    if [[ "$DO_UPDATE" == true ]]; then
        confirm_update
        rc=$?
        if (( rc == 1 )); then
            echo_notice "Update declined, nothing was changed"
            exit "$TSL3_EXIT_OK"
        elif (( rc == 2 )); then
            echo_error "No terminal available to confirm. Use --yes for non-interactive runs."
            exit "$TSL3_EXIT_USAGE"
        fi
        run_update
        cleanup_tmp
        log_separator
    fi

    if collect_kernels; then
        report_kernels
        check_boot_space
        check_latest_kernel_health
        check_reboot_required
    fi

    print_summary
    if (( ${#ISSUES[@]} > 0 )); then
        exit "$TSL3_EXIT_ERROR"
    fi
    return 0
}

main "$@"