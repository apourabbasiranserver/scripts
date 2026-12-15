#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
# shellcheck disable=SC2034 # Consumed by loader.sh after it is sourced.
TSL3_SCRIPT_NAME="setup_bridge"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck disable=SC1090,SC1091 # The loader is downloaded at runtime and cannot be followed statically.
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : setup_bridge.sh
# Description : Moves the IP configuration of a NetworkManager-managed
#               interface onto a new bridge (br0) and verifies the network
#               before removing the old connection. Any failure rolls back
#               to the original connection.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : setup_bridge.sh [--dry-run] [--yes] [-h|--help] [-V|--version]
#                    <interface> <ip_address/prefix> <gateway> <dns_servers>
# Options     : <interface>     Physical interface to enslave (e.g. enp94s0f0)
#               <ip_address>    IPv4 address with prefix (e.g. 185.116.161.119/24)
#               <gateway>       IPv4 gateway (e.g. 185.116.161.254)
#               <dns_servers>   Comma-separated IPv4 DNS servers (e.g. "8.8.8.8,4.2.2.4")
#               --dry-run       Show the planned changes without applying them
#               -y, --yes       Do not ask for confirmation
#               -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : root, NetworkManager (nmcli), ip, ping, sysctl
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.0.0"

BRIDGE_NAME="br0"
PORT_NAME="br0-port"
PING_COUNT=4
PING_WAIT=3

ASSUME_YES="false"
INTERFACE=""
IP_ADDRESS=""
GATEWAY=""
DNS_SERVERS=""
OLD_CONN_NAME=""
OLD_CONN_UUID=""

# Function    : print_help
# Description : Prints usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION}

Usage:
  ${SCRIPT_NAME}.sh [options] <interface> <ip_address/prefix> <gateway> <dns_servers>

Example:
  ${SCRIPT_NAME}.sh enp94s0f0 185.116.161.119/24 185.116.161.254 "8.8.8.8,4.2.2.4"

Options:
  --dry-run          Show the planned changes without applying them
  -y, --yes          Do not ask for confirmation
  -h, --help         Show this help message
  -V, --version      Show script version
EOF
    exit "$TSL3_EXIT_OK"
}

# Function    : parse_arguments
# Description : Parses options and the four positional arguments.
# Arguments   : $@ - All command-line arguments
# Returns     : 0 on success, 2 on a usage error
parse_arguments() {
    local positional=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) TSL3_DRY_RUN="true" ;;
            -y|--yes) ASSUME_YES="true" ;;
            -h|--help) print_help ;;
            -V|--version)
                echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"
                exit "$TSL3_EXIT_OK"
                ;;
            -*)
                echo_error "Unknown option: $1"
                return 2
                ;;
            *) positional+=("$1") ;;
        esac
        shift
    done

    if [[ ${#positional[@]} -ne 4 ]]; then
        echo_error "Expected 4 arguments: <interface> <ip_address/prefix> <gateway> <dns_servers>"
        echo_info "Example: ${SCRIPT_NAME}.sh enp94s0f0 185.116.161.119/24 185.116.161.254 \"8.8.8.8,4.2.2.4\""
        return 2
    fi

    INTERFACE="${positional[0]}"
    IP_ADDRESS="${positional[1]}"
    GATEWAY="${positional[2]}"
    DNS_SERVERS="${positional[3]}"
    return 0
}

# Function    : validate_inputs
# Description : Strictly validates the interface name, address, gateway and DNS list.
#               DNS_SERVERS is normalised to a comma-separated list without spaces.
# Arguments   : None
# Returns     : 0 if all inputs are valid, 2 otherwise
validate_inputs() {
    local ip_part prefix dns_item
    local dns_list=() clean_dns=()

    if ! check_regex "$INTERFACE" '^[A-Za-z0-9_.:-]{1,15}$'; then
        echo_error "Invalid interface name: ${INTERFACE}"
        return 2
    fi
    if [[ "$INTERFACE" == "$BRIDGE_NAME" || "$INTERFACE" == "$PORT_NAME" ]]; then
        echo_error "Interface must be the physical NIC, not ${INTERFACE}"
        return 2
    fi

    if ! check_regex "$IP_ADDRESS" '^[0-9.]+/[0-9]{1,2}$'; then
        echo_error "Invalid IP address, expected <ip>/<prefix>: ${IP_ADDRESS}"
        return 2
    fi
    ip_part="${IP_ADDRESS%/*}"
    prefix="${IP_ADDRESS#*/}"
    if ! check_ip "$ip_part" || [[ "$prefix" -lt 1 || "$prefix" -gt 32 ]]; then
        echo_error "Invalid IP address or prefix: ${IP_ADDRESS}"
        return 2
    fi

    if ! check_ip "$GATEWAY"; then
        echo_error "Invalid gateway: ${GATEWAY}"
        return 2
    fi

    IFS=',' read -r -a dns_list <<< "$DNS_SERVERS"
    for dns_item in "${dns_list[@]}"; do
        dns_item="${dns_item// /}"
        if ! check_ip "$dns_item"; then
            echo_error "Invalid DNS server: ${dns_item:-<empty>}"
            return 2
        fi
        clean_dns+=("$dns_item")
    done
    if [[ ${#clean_dns[@]} -eq 0 ]]; then
        echo_error "At least one DNS server is required"
        return 2
    fi
    DNS_SERVERS=$(IFS=','; echo "${clean_dns[*]}")
    return 0
}

# Function    : ping_gateway
# Description : Pings the gateway through the bridge so the test cannot pass via another interface.
# Arguments   : None
# Returns     : ping exit status
ping_gateway() {
    ping -c "$PING_COUNT" -W "$PING_WAIT" -I "$BRIDGE_NAME" "$GATEWAY" >/dev/null 2>&1
}

# Function    : rollback
# Description : Removes the bridge and its port and brings the original connection back.
# Arguments   : None
# Returns     : Always 0
rollback() {
    echo_warning "Rolling back to the original connection [${OLD_CONN_NAME}]"
    nmcli connection down "$PORT_NAME" >/dev/null 2>&1 || true
    nmcli connection down "$BRIDGE_NAME" >/dev/null 2>&1 || true
    nmcli connection delete "$PORT_NAME" >/dev/null 2>&1 || true
    nmcli connection delete "$BRIDGE_NAME" >/dev/null 2>&1 || true
    if nmcli connection up uuid "$OLD_CONN_UUID" >/dev/null 2>&1; then
        echo_notice "Original connection [${OLD_CONN_NAME}] restored"
    else
        echo_error "Could not restore [${OLD_CONN_NAME}]; check the network from the console (IPMI/KVM)"
    fi
    return 0
}

# Function    : find_current_connection
# Description : Finds the active NetworkManager connection of the interface.
#               Sets OLD_CONN_NAME and OLD_CONN_UUID.
# Arguments   : None
# Returns     : 0 if found, 1 otherwise
find_current_connection() {
    OLD_CONN_NAME=$(nmcli -g GENERAL.CONNECTION device show "$INTERFACE" 2>/dev/null)
    OLD_CONN_UUID=$(nmcli -g GENERAL.CON-UUID device show "$INTERFACE" 2>/dev/null)

    if [[ -z "$OLD_CONN_UUID" || "$OLD_CONN_NAME" == "--" ]]; then
        echo_error "No active NetworkManager connection found for ${INTERFACE}"
        return 1
    fi
    if [[ "$OLD_CONN_NAME" == "$BRIDGE_NAME" || "$OLD_CONN_NAME" == "$PORT_NAME" ]]; then
        echo_error "${INTERFACE} is already using connection [${OLD_CONN_NAME}]; nothing to migrate"
        return 1
    fi
    echo_info "Current connection of ${INTERFACE}: [${OLD_CONN_NAME}] (${OLD_CONN_UUID})"
    return 0
}

# Function    : cleanup_stale_connections
# Description : Deletes leftover br0 / br0-port connections from an earlier attempt.
#               The connection currently used by the interface is never touched.
# Arguments   : None
# Returns     : 0 on success
cleanup_stale_connections() {
    local line uuid name

    # nmcli -t prints "UUID:NAME"; a UUID never contains a colon, so split on the first one.
    while IFS= read -r line; do
        uuid="${line%%:*}"
        name="${line#*:}"
        [[ "$uuid" == "$OLD_CONN_UUID" ]] && continue
        if [[ "$name" == "$BRIDGE_NAME" || "$name" == "$PORT_NAME" ]]; then
            echo_notice "Removing stale connection [${name}] (${uuid})"
            run_or_dry nmcli connection delete uuid "$uuid" >/dev/null 2>&1 || true
        fi
    done < <(nmcli -t -f UUID,NAME connection show 2>/dev/null)
    return 0
}

# Function    : confirm_run
# Description : Asks for confirmation unless --yes or --dry-run is used.
#               Reads from the terminal so it also works with remote execution.
# Arguments   : None
# Returns     : 0 to continue, 1 to abort
confirm_run() {
    local answer=""

    [[ "$ASSUME_YES" == "true" || "$TSL3_DRY_RUN" == "true" ]] && return 0

    echo_warning "The network of ${INTERFACE} will be moved to ${BRIDGE_NAME}. Run this from a console or be ready for a short drop."
    # The prompt is written to /dev/tty by hand: with stdin redirected, "read -p" would print it to
    # stderr only when stdin is a terminal, and hiding stderr here would hide the prompt as well.
    if ! { printf 'Continue? [y/N]: ' >/dev/tty; } 2>/dev/null; then
        echo_error "No terminal available for confirmation; use --yes to continue"
        return 1
    fi
    # Drop anything typed or pasted earlier (e.g. the Enter that started the command).
    read -r -t 0.1 -n 10000 -s </dev/tty 2>/dev/null || true
    read -r answer </dev/tty 2>/dev/null || answer=""
    echo_log_only "Confirmation answer: ${answer:-<empty>}"
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# Function    : apply_bridge
# Description : Creates the bridge and port, switches the NIC over, verifies
#               connectivity and removes the old connection.
# Arguments   : None
# Returns     : 0 on success, 1 on failure (after rollback)
apply_bridge() {
    local mac

    mac=$(cat "/sys/class/net/${INTERFACE}/address" 2>/dev/null)
    if ! [[ "$mac" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]]; then
        echo_error "Cannot read the MAC address of ${INTERFACE}"
        return 1
    fi

    cleanup_stale_connections

    # The bridge keeps the NIC's MAC so upstream switches and DHCP/MAC locks do not see a new device.
    echo_info "Creating bridge ${BRIDGE_NAME} (STP off, MAC ${mac})"
    if ! run_or_dry nmcli connection add type bridge con-name "$BRIDGE_NAME" ifname "$BRIDGE_NAME" \
        bridge.stp no 802-3-ethernet.cloned-mac-address "$mac" \
        ipv4.addresses "$IP_ADDRESS" ipv4.gateway "$GATEWAY" ipv4.dns "$DNS_SERVERS" ipv4.method manual >/dev/null; then
        echo_error "Failed to create ${BRIDGE_NAME}"
        rollback
        return 1
    fi

    echo_info "Creating bridge port ${PORT_NAME} on ${INTERFACE}"
    if ! run_or_dry nmcli connection add type ethernet con-name "$PORT_NAME" ifname "$INTERFACE" \
        master "$BRIDGE_NAME" slave-type bridge autoconnect yes >/dev/null; then
        echo_error "Failed to create ${PORT_NAME}"
        rollback
        return 1
    fi

    if ! run_or_dry ip link set "$INTERFACE" up; then
        echo_error "Failed to set ${INTERFACE} up"
        rollback
        return 1
    fi

    echo_info "Activating ${BRIDGE_NAME}"
    if ! run_or_dry nmcli connection up "$BRIDGE_NAME" >/dev/null; then
        echo_error "Failed to activate ${BRIDGE_NAME}"
        rollback
        return 1
    fi

    # From here the NIC leaves its old connection: this is the moment connectivity can drop.
    echo_info "Activating ${PORT_NAME}"
    if ! run_or_dry nmcli connection up "$PORT_NAME" >/dev/null; then
        echo_error "Failed to activate ${PORT_NAME}"
        rollback
        return 1
    fi

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would verify ${IP_ADDRESS} on ${BRIDGE_NAME} and ping ${GATEWAY} twice"
    else
        if ! ip -4 -o addr show dev "$BRIDGE_NAME" 2>/dev/null | grep -qF "inet ${IP_ADDRESS} "; then
            echo_error "IP ${IP_ADDRESS} is not set on ${BRIDGE_NAME}"
            rollback
            return 1
        fi
        if ! ping_gateway; then
            echo_error "Gateway ${GATEWAY} is not reachable through ${BRIDGE_NAME}"
            rollback
            return 1
        fi
        echo_success "Gateway reachable through ${BRIDGE_NAME}"

        # Second check after a pause to make sure the link is stable, not just briefly up.
        sleep 2
        if ! ping_gateway; then
            echo_error "Network unstable after the switch"
            rollback
            return 1
        fi
    fi

    # Needs the br_netfilter module; not fatal when it is not loaded.
    if ! run_or_dry sysctl -w net.bridge.bridge-nf-call-iptables=0 >/dev/null 2>&1; then
        echo_warning "Could not set net.bridge.bridge-nf-call-iptables=0 (br_netfilter not loaded?)"
    fi

    run_or_dry nmcli connection modify "$BRIDGE_NAME" connection.autoconnect yes >/dev/null 2>&1 \
        || echo_warning "Could not enable autoconnect on ${BRIDGE_NAME}"
    run_or_dry nmcli connection modify "$PORT_NAME" connection.autoconnect yes >/dev/null 2>&1 \
        || echo_warning "Could not enable autoconnect on ${PORT_NAME}"
    run_or_dry nmcli connection reload >/dev/null 2>&1 || echo_warning "nmcli connection reload failed"

    echo_info "Removing old connection [${OLD_CONN_NAME}]"
    if ! run_or_dry nmcli connection delete uuid "$OLD_CONN_UUID" >/dev/null; then
        echo_warning "Could not delete the old connection [${OLD_CONN_NAME}]; remove it manually"
    fi
    return 0
}

# Function    : main
# Description : Validates input and environment, then migrates the interface to a bridge.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local bin

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    validate_inputs || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"

    require_root || return "$TSL3_EXIT_PERMISSION"
    for bin in nmcli ip ping sysctl; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done

    if [[ "$(nmcli -t -f RUNNING general 2>/dev/null)" != "running" ]]; then
        echo_error "NetworkManager is not running"
        return "$TSL3_EXIT_ERROR"
    fi
    if ! ip link show "$INTERFACE" >/dev/null 2>&1; then
        echo_error "Interface ${INTERFACE} does not exist"
        return "$TSL3_EXIT_ERROR"
    fi
    if ! ip -4 -o addr show dev "$INTERFACE" 2>/dev/null | grep -qF "inet ${IP_ADDRESS} "; then
        echo_warning "${IP_ADDRESS} is not currently set on ${INTERFACE}; make sure the address is correct"
    fi

    find_current_connection || return "$TSL3_EXIT_ERROR"
    confirm_run || { echo_notice "Aborted by user"; return "$TSL3_EXIT_ERROR"; }

    apply_bridge || return "$TSL3_EXIT_ERROR"

    echo_success "Bridge ${BRIDGE_NAME} is up with ${IP_ADDRESS} on ${INTERFACE}"
    return "$TSL3_EXIT_OK"
}

main "$@"
