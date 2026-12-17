#!/usr/bin/env bash

TSL3_SCRIPT_NAME="install_wazuh_agent"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck source=lib/loader.sh
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : install_wazuh_agent
# Description : Install Wazuh RC3 via apt/dnf/yum by default;
#               optionally build pinned source into /opt/wazuh.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.3.9
# Usage       : bash install_wazuh_agent.sh [--token-file PATH]
#               [--method package|source] [--yes] [--dry-run] [-h] [-V]
# Options     : --token-file PATH  Root-owned token file, mode 400/600.
#               -y, --yes          Confirm build dependencies, installation and service changes.
#               --dry-run          Preview without installing or reading secrets.
#               -h, --help         Show usage and security notes.
#               -V, --version      Show script version.
# Requires    : root, Bash, curl, CA certificates, systemd, flock,
#               coreutils, grep, apt-get/dpkg-query or dnf/yum/rpm.
#               A Wazuh 5.x manager compatible with the installed agent.
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : Package: /var/ossec; source: /opt/wazuh.
#               Package mode refuses existing /var/ossec.
# ==========================================================

# Disable tracing before touching credentials, including inherited environment values.
set +x
SCRIPT_VERSION="1.3.9"
INSTALL_METHOD=package
SOURCE_DEPS=source
AGENT_NAME=""
TOKEN_FILE=""
DEFAULT_TOKEN_FILE="/root/.config/tsl3/wazuh-enrollment.token"
INSTALL_DIR="/opt/wazuh"
SOURCE_COMMIT="d474bba8f861e9f290fb032625ef4ad96898525a"
SOURCE_DIR=""
INSTALL_TOKEN="${WAZUH_ENROLLMENT_TOKEN:-}"
export -n INSTALL_TOKEN
unset WAZUH_ENROLLMENT_TOKEN WAZUH_AGENT_NAME
CONFIRM_INSTALL=false
PACKAGE_MANAGER=""
OS_FAMILY=""
WORK_DIR=""
echo_info "Version: ${SCRIPT_VERSION}"

# Function    : fail
# Description : Log a safe error and exit with a standard code.
# Arguments   : $1 - message, $2 - optional exit code
# Returns     : Does not return
fail() {
    echo_error "$1"
    exit "${2:-1}"
}

# Function    : show_help
# Description : Document options and credential handling for local/remote runs.
# Arguments   : none
# Returns     : 0
show_help() {
    echo_message "Usage: bash install_wazuh_agent.sh [--method package|source] [--source-deps source|prebuilt] [--token-file PATH] [--yes] [--dry-run]"
    echo_message "Source mode defaults to locally built dependencies (slower, avoids incompatible prebuilt archives); --source-deps prebuilt opts into vendor prebuilt libraries."
    echo_message "Options: --token-file PATH; -y/--yes; --dry-run; -h/--help; -V/--version"
    echo_message "Token: use a root-owned regular file (400/600), or WAZUH_ENROLLMENT_TOKEN in the environment. Never pass the token as an argument."
    echo_message "File content is data, never sourced. Do not store tokens in Git. Use short-lived, limited-use enrollment tokens."
    echo_message "Default token file: ${DEFAULT_TOKEN_FILE}; used when neither --token-file nor an environment token is supplied."
    echo_message "Default: --method package installs fixed RC3 artifacts with apt/dnf/yum into /var/ossec; no compiler."
    echo_message "Optional: --method source builds official commit ${SOURCE_COMMIT} into /opt/wazuh. Agent name comes from hostname."
    echo_message "Existing /var/ossec blocks package mode; use source mode for a separate path. Coexistence needs host testing."
    echo_message "Only fresh Wazuh installs are supported. Existing Wazuh directories/services are never overwritten. systemd is required."
    echo_message "No Wazuh repository is added. Source mode installs build dependencies. No automatic cross-method fallback after failures."
    echo_message "The source token file is retained; remove/revoke it yourself when no longer needed."
    echo_message "--dry-run does not read or require a token. Loader logging/reporting still occurs. Use --yes for non-interactive execution."
}

# Function    : parse_args
# Description : Parse supported options without accepting secret arguments.
# Arguments   : script arguments
# Returns     : 0 or exits with code 2
parse_args() {
    while (( $# )); do
        case "$1" in
            --source-deps)
                [[ $# -ge 2 && ( "$2" == source || "$2" == prebuilt ) ]] || fail "Use --source-deps source or --source-deps prebuilt." 2
                SOURCE_DEPS="$2"; shift 2 ;;
            --method)
                [[ $# -ge 2 && ( "$2" == package || "$2" == source ) ]] || fail "Use --method package or --method source." 2
                INSTALL_METHOD="$2"; shift 2 ;;
            --token-file)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || fail "Missing option value." 2
                TOKEN_FILE="$2"
                shift 2 ;;
            -y|--yes) CONFIRM_INSTALL=true; shift ;;
            --dry-run) TSL3_DRY_RUN=true; shift ;;
            -h|--help) TSL3_SKIP_REPORT=true; show_help; exit 0 ;;
            -V|--version) TSL3_SKIP_REPORT=true; echo_message "$SCRIPT_VERSION"; exit 0 ;;
            *) fail "Unsupported option. Use --help; tokens must not be passed as arguments." 2 ;;
        esac
    done
    if [[ "$INSTALL_METHOD" == package ]]; then INSTALL_DIR=/var/ossec; else INSTALL_DIR=/opt/wazuh; fi
    if [[ -z "$TOKEN_FILE" && -z "$INSTALL_TOKEN" ]]; then
        TOKEN_FILE="$DEFAULT_TOKEN_FILE"
    fi
}

# Function    : cleanup
# Description : Remove only this run's private source workspace; preserve loader reporting.
# Arguments   : $1 - original exit code
# Returns     : Exits with the original code unless cleanup fails
cleanup() {
    local code="$1"
    unset INSTALL_TOKEN WAZUH_ENROLLMENT_TOKEN
    if [[ ( "$WORK_DIR" == /var/tmp/tsl3-wazuh-source.* || "$WORK_DIR" == /root/tsl3-wazuh-source.* ) && -d "$WORK_DIR" && ! -L "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR" || code=1
    fi
    # EXIT is handled here so that cleanup failures reach the official loader trap.
    trap - EXIT
    log_end "$code"
    exit "$code"
}

# Function    : prepare_workspace
# Description : Select a private workspace permitting native execution for source builds.
# Arguments   : none
# Returns     : 0 or exits; never changes mount flags or security policy
prepare_workspace() {
    local base probe_source
    if [[ "$INSTALL_METHOD" == package ]]; then
        WORK_DIR=$(mktemp -d /var/tmp/tsl3-wazuh-source.XXXXXX) || fail "Cannot create private workspace."
        SOURCE_DIR="${WORK_DIR}/source"
        return
    fi
    probe_source=$(type -P true) || fail "Cannot locate native execution probe." 3
    for base in /var/tmp /root; do
        WORK_DIR=$(mktemp -d "${base}/tsl3-wazuh-source.XXXXXX") || fail "Cannot create private workspace in ${base}."
        if install -m 700 "$probe_source" "$WORK_DIR/exec-check" \
            && "$WORK_DIR/exec-check" >/dev/null 2>&1; then
            rm -f -- "$WORK_DIR/exec-check" || fail "Cannot remove execution probe."
            SOURCE_DIR="${WORK_DIR}/source"
            echo_info "Executable source workspace selected: ${WORK_DIR}"
            return
        fi
        echo_warning "Execution probe failed in ${base} (possible noexec or security policy); mount/security settings are unchanged."
        rm -rf -- "$WORK_DIR" || fail "Cannot remove rejected private workspace."
        WORK_DIR=""
    done
    fail "Neither /var/tmp nor /root permits the source execution probe. Inspect mount flags and security policy; no build was started." 3
}

# Function    : validate_host
# Description : Validate privileges, OS, dependencies and fresh-install preconditions.
# Arguments   : none
# Returns     : 0 or exits with a standard code
validate_host() {
    local binary distro installed unit
    require_root || exit 4
    for binary in curl systemctl flock stat hostname grep mktemp rm sleep uname sed install; do
        check_binary "$binary" || fail "Missing dependency: ${binary}" 3
    done
    [[ -d /run/systemd/system ]] || fail "A running systemd host is required." 3
    [[ "$(uname -m)" == x86_64 ]] || fail "Only x86_64 hosts are supported." 3
    distro=$(get_os_distro)
    case "$distro" in
        debian|ubuntu|linuxmint|pop|raspbian) OS_FAMILY=deb; PACKAGE_MANAGER=apt-get ;;
        rhel|centos|almalinux|rocky|cloudlinux|ol|amzn|fedora)
            OS_FAMILY=rpm
            if check_binary dnf; then PACKAGE_MANAGER=dnf; else PACKAGE_MANAGER=yum; fi ;;
        *) fail "Unsupported OS. Expected Debian/Ubuntu or a RHEL-compatible distribution." 3 ;;
    esac
    check_binary "$PACKAGE_MANAGER" || fail "Required package manager is missing." 3
    if [[ "$OS_FAMILY" == deb ]]; then
        check_binary dpkg-query || fail "Missing dependency: dpkg-query" 3
        installed=$(dpkg-query -W -f='${Status}' wazuh-agent 2>/dev/null)
        [[ "$installed" != *installed* ]] || fail "An agent is already installed; upgrades/re-enrollment require a separate procedure."
    else
        check_binary rpm || fail "Missing rpm." 3
        if rpm -q wazuh-agent >/dev/null 2>&1; then fail "An agent is already installed; refusing to change it."; fi
    fi
    [[ ! -e /opt/wazuh && ! -L /opt/wazuh ]] || fail "Existing /opt/wazuh detected; refusing a second installation or automatic migration."
    if [[ "$INSTALL_METHOD" == package && ( -e /var/ossec || -L /var/ossec ) ]]; then
        fail "Package mode targets /var/ossec, which already exists. Preserve OSSEC: use --method source for /opt/wazuh."
    fi
    [[ ! -L /opt ]] || fail "Refusing a symlinked /opt installation parent." 4
    for unit in wazuh-agent.service wazuh-manager.service; do
        installed=$(systemctl show "$unit" -p LoadState --value 2>/dev/null)
        [[ "$installed" == not-found ]] || fail "Existing or uninspectable ${unit}; refusing service takeover."
    done
    AGENT_NAME=$(hostname) || fail "Cannot read the server hostname."
    check_regex "$AGENT_NAME" '^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$' || fail "Invalid agent name (1-128 letters, digits, dots, underscores or hyphens)." 2
    echo_info "Detected OS: ${distro}; package manager: ${PACKAGE_MANAGER}; agent: ${AGENT_NAME}"
}

# Function    : read_token
# Description : Read a bounded single-line secret without printing its value.
# Arguments   : none; uses TOKEN_FILE or captured environment
# Returns     : 0 or exits with code 2/4
read_token() {
    local metadata size owner mode
    # ASCII byte checks must not depend on the server's locale or loader helpers.
    local LC_ALL=C
    if [[ -n "$TOKEN_FILE" ]]; then
        [[ -z "$INSTALL_TOKEN" ]] || fail "Choose either --token-file or the environment, not both." 2
        [[ "$TOKEN_FILE" == /* && "$TOKEN_FILE" != *'/../'* && "$TOKEN_FILE" != */.. ]] || fail "Token file must be an absolute path without traversal." 2
        [[ -f "$TOKEN_FILE" && ! -L "$TOKEN_FILE" && -r "$TOKEN_FILE" ]] || fail "Token file must be a readable, non-symlink regular file." 4
        metadata=$(stat -c '%u %a %s' -- "$TOKEN_FILE") || fail "Cannot inspect token file." 4
        read -r owner mode size <<< "$metadata"
        [[ "$owner" == 0 && ( "$mode" == 600 || "$mode" == 400 ) ]] || fail "Token file must be root-owned with permissions 400 or 600." 4
        [[ "$size" -gt 0 && "$size" -le 65536 ]] || fail "Token file is empty or exceeds 64 KiB." 2
        INSTALL_TOKEN=$(< "$TOKEN_FILE")
    fi
    [[ -n "$INSTALL_TOKEN" ]] || fail "Enrollment token is empty after reading the selected source." 2
    [[ ${#INSTALL_TOKEN} -le 65536 ]] || fail "Enrollment token exceeds 64 KiB." 2
    [[ "$INSTALL_TOKEN" != *$'\n'* ]] || fail "Enrollment token contains multiple lines; provide only the token value." 2
    [[ "$INSTALL_TOKEN" != *$'\r'* ]] || fail "Enrollment token contains CR characters; save the token file with Unix line endings." 2
    # Allow opaque printable ASCII without spaces; vendor enrollment validates its format.
    [[ "$INSTALL_TOKEN" != *[!\!-\~]* ]] || fail "Enrollment token contains whitespace or non-ASCII/control characters." 2
}

# Function    : prepare_build
# Description : Install source-build prerequisites without adding a Wazuh repository.
# Arguments   : none
# Returns     : 0
prepare_build() {
    local -a python_packages=()
    if [[ "$OS_FAMILY" == deb ]]; then
        apt-get update || fail "Cannot refresh build dependency metadata."
        DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential cmake git python3 \
            autoconf automake libtool pkg-config curl ca-certificates libssl-dev libsystemd-dev \
            libcap-dev libselinux1-dev libudev-dev zlib1g-dev libpcre2-dev || fail "Build dependency installation failed."
    else
        # EL8 may provide python3 through a package named python36. Resolve the
        # executable provider instead of requiring the literal package name.
        if ! python3 -c 'import sys, json, pathlib; sys.exit(0 if sys.version_info >= (3, 6) else 1)' >/dev/null 2>&1; then
            python_packages=(/usr/bin/python3)
        fi
        "$PACKAGE_MANAGER" install -y gcc gcc-c++ make cmake git "${python_packages[@]}" autoconf automake libtool \
            pkgconf-pkg-config curl ca-certificates openssl-devel systemd-devel libcap-devel \
            libselinux-devel zlib-devel pcre2-devel libstdc++-static || fail "Build dependency installation failed; inspect the package-manager error above. Python 3 and libstdc++-static must be available from approved OS repositories; no module/repository changes were attempted."
    fi
    local binary compiler archive
    for binary in git python3 gcc g++ c++ make cmake ld head env; do
        check_binary "$binary" || fail "Missing build dependency: ${binary}" 3
    done
    python3 -c 'import sys, json, pathlib; sys.exit(0 if sys.version_info >= (3, 6) else 1)' \
        || fail "A working Python 3.6+ with json/pathlib is required; inspect the installed interpreter and approved OS repositories." 3
    # Flatbuffers uses static C++/GCC runtimes even for its compiler sanity test.
    # Link (but do not execute) a small program before downloading/building Wazuh.
    printf '#include <iostream>\nint main() { std::cout << "ok"; return 0; }\n' > "$WORK_DIR/toolchain-check.cpp" || fail "Cannot stage compiler check."
    for compiler in g++ c++; do
        archive=$(env -i PATH="$PATH" HOME=/root "$compiler" -print-file-name=libstdc++.a) || fail "Cannot inspect ${compiler} static runtime." 3
        [[ "$archive" == /* && -r "$archive" ]] || fail "${compiler} cannot find libstdc++.a. Install libstdc++-static matching this compiler from approved OS repositories." 3
        env -i PATH="$PATH" HOME=/root "$compiler" -fPIE -static-libstdc++ -static-libgcc \
            "$WORK_DIR/toolchain-check.cpp" -o "$WORK_DIR/toolchain-check" \
            || fail "${compiler} static-runtime link test failed. Check compiler/runtime package versions; source download/build has not started." 3
    done
    echo_success "Both g++ and c++ passed static-runtime link checks."
}

# Function    : download_source
# Description : Fetch only the fixed official RC3 commit and verify its version metadata.
# Arguments   : none
# Returns     : 0 or exits with code 1
download_source() {
    git init -q "$SOURCE_DIR" || fail "Cannot initialize source workspace."
    git -C "$SOURCE_DIR" -c http.sslVerify=true -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=60 \
        fetch --depth=1 https://github.com/wazuh/wazuh.git "$SOURCE_COMMIT" || fail "Cannot fetch pinned RC3 source. For proxy CONNECT errors inspect HTTPS_PROXY/ALL_PROXY and Git http.proxy locally; request an approved working proxy route. No automatic proxy bypass or package fallback."
    [[ "$(git -C "$SOURCE_DIR" rev-parse FETCH_HEAD)" == "$SOURCE_COMMIT" ]] || fail "Source commit mismatch."
    git -C "$SOURCE_DIR" checkout -q --detach FETCH_HEAD || fail "Cannot check out RC3 source."
    python3 - "$SOURCE_DIR/VERSION.json" <<'PY' || fail "Source is not Wazuh 5.0.0 RC3."
import json, sys
with open(sys.argv[1], encoding='utf-8') as stream:
    version = json.load(stream)
sys.exit(0 if version.get('version') == '5.0.0' and version.get('stage') == 'rc3' else 1)
PY
    patch_gcc8_filesystem
    patch_sysinfo_gcc8_filesystem
    patch_npm_template
}

# Function    : patch_npm_template
# Description : Spell out default template arguments for GCC 8 compatibility.
# Arguments   : none
# Returns     : 0 or exits if the expected pinned call cannot be found
patch_npm_template() {
    python3 - "$SOURCE_DIR/src/data_provider/src/packages/modernPackageDataRetriever.hpp" <<'PY' || fail "Cannot apply NPM template compatibility fix."
import sys
from pathlib import Path
path = Path(sys.argv[1])
text = path.read_text()
old = 'NPM().getPackages(paths.at("NPM"), std::move(cbCopy));'
new = 'NPM<>().getPackages(paths.at("NPM"), std::move(cbCopy));'
if text.count(new) == 1 and old not in text:
    sys.exit(0)
if text.count(old) != 1 or new in text:
    sys.exit('Unexpected NPM factory call in pinned source')
path.write_text(text.replace(old, new))
PY
    echo_info "Applied explicit NPM<> default-template compatibility fix."
}

# Function    : patch_gcc8_filesystem
# Description : Add the missing GCC 8 filesystem link dependency to the pinned source target.
# Arguments   : none
# Returns     : 0 or exits if the expected pinned CMake target cannot be found
patch_gcc8_filesystem() {
    python3 - "$SOURCE_DIR/src/shared_modules/sync_protocol/CMakeLists.txt" <<'PY' || fail "Cannot apply GCC 8 filesystem compatibility fix."
import sys
from pathlib import Path
path = Path(sys.argv[1])
text = path.read_text()
marker = '# TSL3: GCC 8 filesystem compatibility'
if marker in text:
    sys.exit(0)
if 'add_library(\n  agent_sync_protocol SHARED' not in text:
    sys.exit('Unexpected sync_protocol CMake target')
text += '''
# TSL3: GCC 8 filesystem compatibility
# PUBLIC propagates the link library to consumers, including the test tool.
if(CMAKE_CXX_COMPILER_ID STREQUAL "GNU"
   AND CMAKE_CXX_COMPILER_VERSION VERSION_GREATER_EQUAL "8"
   AND CMAKE_CXX_COMPILER_VERSION VERSION_LESS "9")
  target_link_libraries(agent_sync_protocol PUBLIC stdc++fs)
endif()
'''
path.write_text(text)
PY
    echo_info "Applied conditional GCC 8 stdc++fs link fix to sync_protocol (including consumers)."
}

# Function    : patch_sysinfo_gcc8_filesystem
# Description : Add the GCC 8 filesystem link dependency to sysinfo and its consumers.
# Arguments   : none
# Returns     : 0 or exits if the expected pinned target cannot be found
patch_sysinfo_gcc8_filesystem() {
    python3 - "$SOURCE_DIR/src/data_provider/CMakeLists.txt" <<'PY' || fail "Cannot apply GCC 8 sysinfo filesystem compatibility fix."
import sys
from pathlib import Path
path = Path(sys.argv[1])
text = path.read_text()
marker = '# TSL3: GCC 8 filesystem compatibility for sysinfo'
if marker in text:
    sys.exit(0)
needle = 'target_link_libraries(sysinfo PRIVATE wazuhext FilesystemWrapper FileIO)'
if text.count(needle) != 1:
    sys.exit('Unexpected sysinfo target shape')
addition = '''

# TSL3: GCC 8 filesystem compatibility for sysinfo
# PUBLIC propagates the dependency to test tools and other consumers.
if(CMAKE_CXX_COMPILER_ID STREQUAL "GNU"
   AND CMAKE_CXX_COMPILER_VERSION VERSION_GREATER_EQUAL "8"
   AND CMAKE_CXX_COMPILER_VERSION VERSION_LESS "9")
  target_link_libraries(sysinfo PUBLIC stdc++fs)
endif()
'''
path.write_text(text.replace(needle, needle + addition))
PY
    echo_info "Applied conditional GCC 8 stdc++fs link fix to sysinfo (including consumers)."
}

# Function    : install_agent
# Description : Build into /opt/wazuh, set hostname identity, enroll privately, register isolated service.
# Arguments   : none
# Returns     : 0 or exits with code 1
install_agent() {
    local result external_src_only=yes
    if [[ "$SOURCE_DEPS" == prebuilt ]]; then external_src_only=no; fi
    echo_info "Building RC3 in ${INSTALL_DIR}; requested build threads: 1 (lower memory use); this may take several minutes."
    echo_info "Source dependencies: ${SOURCE_DEPS}; compiler/linker: $(gcc -dumpversion) / $(ld --version | head -n 1)"
    # Explicit preloads skip discovery/migration of /var/ossec. Never permit directory deletion.
    cat > "$SOURCE_DIR/etc/preloaded-vars.conf" <<'VARS' || fail "Cannot stage installer options."
USER_LANGUAGE="en"
USER_INSTALL_TYPE="agent"
USER_DIR="/opt/wazuh"
USER_CLEANINSTALL="y"
USER_DELETE_DIR="n"
USER_REGISTER_SERVICE="n"
USER_AUTO_START="n"
USER_AGENT_MANAGER_IP="127.0.0.1"
USER_ENABLE_ACTIVE_RESPONSE="n"
USER_CA_STORE="n"
VARS
    # No credential is exported to the build or vendor installer. Enrollment later
    # replaces the temporary localhost endpoint using the token's manager address.
    (
        cd "$SOURCE_DIR" || exit 1
        unset INSTALL_TOKEN
        # EXTERNAL_SRC_ONLY is the vendor Makefile's supported switch. Set it for
        # both dependency acquisition and build through the installer's environment.
        env -i PATH="$PATH" HOME=/root USER_DIR="$INSTALL_DIR" THREADS=1 \
            EXTERNAL_SRC_ONLY="$external_src_only" \
            sh ./install.sh < /dev/null
    ) || fail "Source installation failed; partial /opt/wazuh is retained for inspection, not automatically removed."
    [[ -x "$INSTALL_DIR/bin/wazuh-agent-auth" && -f "$INSTALL_DIR/etc/ossec.conf" ]] || fail "Source install did not produce the expected agent files."
    [[ "$("$INSTALL_DIR/bin/wazuh-control" info -r)" == rc3 ]] || fail "Installed revision is not RC3."
    # The name was validated as XML-safe ASCII in validate_host. Change only our new config.
    python3 - "$INSTALL_DIR/etc/ossec.conf" "$AGENT_NAME" <<'PY' || fail "Cannot configure hostname identity."
import sys
from pathlib import Path
path = Path(sys.argv[1])
text = path.read_text()
if text.count('</agent>') != 1 or '<enrollment>' in text:
    sys.exit('Unexpected fresh agent configuration')
text = text.replace('</agent>', '<enrollment><agent_name>' + sys.argv[2] + '</agent_name></enrollment>\n  </agent>')
path.write_text(text)
PY
    echo_info "Enrolling using private standard input; enrollment output is suppressed."
    "$INSTALL_DIR/bin/wazuh-agent-auth" <<< "$INSTALL_TOKEN" >/dev/null 2>&1
    result=$?
    unset INSTALL_TOKEN
    [[ "$result" == 0 ]] || fail "Enrollment failed (exit ${result}); inspect /opt/wazuh/logs/ossec.log privately. Installation retained; OSSEC was not stopped."
    sed "s|WAZUH_HOME_TMP|${INSTALL_DIR}|g" "$SOURCE_DIR/src/init/templates/wazuh-agent.service" \
        > "$WORK_DIR/wazuh-agent.service" || fail "Cannot render agent service."
    install -o root -g root -m 644 "$WORK_DIR/wazuh-agent.service" /etc/systemd/system/wazuh-agent.service || fail "Cannot install agent service."
}

# Function    : install_package
# Description : Download fixed RC3 over HTTPS and install locally using the OS package manager.
# Arguments   : none
# Returns     : 0 or exits; never falls back after a package transaction
install_package() {
    local name url path metadata result
    if [[ "$OS_FAMILY" == deb ]]; then
        check_binary dpkg-deb || fail "Missing dpkg-deb." 3
        name=wazuh-agent_5.0.0-rc3_amd64.deb
        url="https://packages-staging.xdrsiem.wazuh.info/pre-release/5.x/apt/pool/main/w/wazuh-agent/${name}"
    else
        name=wazuh-agent-5.0.0-rc3.x86_64.rpm
        url="https://packages-staging.xdrsiem.wazuh.info/pre-release/5.x/yum/${name}"
        # Import the official signing key; do not disable the system's signature checks.
        curl -fLsS --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 60 \
            https://packages.wazuh.com/key/GPG-KEY-WAZUH -o "$WORK_DIR/wazuh.asc" || fail "Signing key download failed."
        rpm --import "$WORK_DIR/wazuh.asc" || fail "Cannot import Wazuh signing key."
    fi
    path="$WORK_DIR/$name"
    echo_info "Downloading fixed RC3 artifact: ${name}"
    curl -fLsS --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 600 \
        "$url" -o "$path" || fail "RC3 package download failed; no install attempted. You may rerun with --method source."
    if [[ "$OS_FAMILY" == deb ]]; then
        metadata=$(dpkg-deb -f "$path" Package Architecture Version) || fail "Cannot inspect DEB."
        [[ "$metadata" == *'Package: wazuh-agent'* && "$metadata" == *'Architecture: amd64'* && "$metadata" == *'Version: 5.0.0'* ]] || fail "Unexpected DEB metadata."
        apt-get update || fail "APT refresh failed."
    else
        metadata=$(rpm -qp --qf '%{NAME} %{ARCH} %{VERSION} %{RELEASE}' "$path" 2>/dev/null) || fail "Cannot inspect RPM."
        [[ "$metadata" == 'wazuh-agent x86_64 5.0.0 1' ]] || fail "Unexpected RPM metadata."
        metadata=$(LC_ALL=C rpm -Kv "$path" 2>&1) || fail "RPM signature/digest verification failed."
        [[ "$metadata" == *'Signature'*': OK'* && "$metadata" != *NOKEY* && "$metadata" != *'NOT OK'* ]] || fail "RPM has no verifiable signature."
    fi
    echo_info "Installing with ${PACKAGE_MANAGER}; deployment output is suppressed to protect the token."
    (
        export WAZUH_ENROLLMENT_TOKEN="$INSTALL_TOKEN" WAZUH_AGENT_NAME="$AGENT_NAME"
        if [[ "$OS_FAMILY" == deb ]]; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get install -y "$path"
        else
            "$PACKAGE_MANAGER" --setopt=localpkg_gpgcheck=1 install -y "$path"
        fi
    ) >/dev/null 2>&1
    result=$?
    unset INSTALL_TOKEN
    [[ "$result" == 0 ]] || fail "Package transaction failed; inspect package/service state privately. No automatic source fallback or rollback."
    [[ -x "$INSTALL_DIR/bin/wazuh-control" ]] || fail "Installed agent control binary missing."
    [[ "$("$INSTALL_DIR/bin/wazuh-control" info -r)" == rc3 ]] || fail "Installed revision is not RC3; inspect package state before continuing."
}

# Function    : main
# Description : Validate, confirm, install and verify agent connectivity with a bounded wait.
# Arguments   : script arguments
# Returns     : 0 on connected agent or dry-run; otherwise exits with a standard code
main() {
    local answer attempt
    parse_args "$@"
    validate_host
    echo_info "Method: ${INSTALL_METHOD}; RC3 directory: ${INSTALL_DIR}; agent name: ${AGENT_NAME}"
    if [[ "$TSL3_DRY_RUN" == true ]]; then
        unset INSTALL_TOKEN
        if [[ "$INSTALL_METHOD" == package ]]; then
            echo_notice "[DRY-RUN] Download fixed official RC3 RPM/DEB over HTTPS; install with ${PACKAGE_MANAGER} into /var/ossec using private token and hostname; enable/start wazuh-agent. No GCC."
        else
            echo_notice "[DRY-RUN] Install build dependencies; fetch pinned RC3 source; dependencies=${SOURCE_DEPS}; build into /opt/wazuh; enroll via private stdin; enable/start wazuh-agent. OSSEC paths/services are not installation targets; active response starts disabled."
        fi
        return 0
    fi
    # A persistent lock file is intentional: deleting it could allow concurrent installers.
    [[ ! -L /run/lock/tsl3-wazuh-agent.lock ]] || fail "Unsafe lock path." 4
    exec 9>/run/lock/tsl3-wazuh-agent.lock || fail "Cannot open installation lock." 4
    flock -n 9 || fail "Another agent installer is running."
    # Recheck after locking, before making any changes.
    validate_host
    read_token
    if [[ "$CONFIRM_INSTALL" != true ]]; then
        echo_notice "Install RC3 using method ${INSTALL_METHOD} into ${INSTALL_DIR} and enable/start wazuh-agent? Type yes."
        read -r answer < /dev/tty || fail "No terminal available; use --yes." 2
        [[ "$answer" == yes ]] || fail "Installation cancelled." 2
    fi
    umask 077
    trap 'cleanup $?' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    prepare_workspace
    if [[ "$INSTALL_METHOD" == package ]]; then
        install_package
    else
        prepare_build
        download_source
        install_agent
    fi
    run_or_dry systemctl daemon-reload || fail "systemd reload failed."
    run_or_dry systemctl enable wazuh-agent || fail "Cannot enable wazuh-agent."
    run_or_dry systemctl start wazuh-agent || fail "Cannot start wazuh-agent."
    echo_info "Waiting up to 60 seconds for enrollment and connectivity."
    for (( attempt=0; attempt<12; attempt++ )); do
        if systemctl is-active --quiet wazuh-agent && grep -Eq "^status='connected'" "$INSTALL_DIR/var/run/wazuh-agentd.state" 2>/dev/null; then
            echo_success "Wazuh agent is running and connected."
            return 0
        fi
        sleep 5 || fail "Connectivity wait interrupted."
    done
    fail "Agent did not connect within 60 seconds. Inspect ${INSTALL_DIR}/logs/ossec.log locally and verify token validity, unique name, manager compatibility and connectivity."
}

main "$@"
