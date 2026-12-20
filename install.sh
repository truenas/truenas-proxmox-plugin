#!/usr/bin/env bash
# vim: noai:ts=4:sw=4:expandtab
# shellcheck disable=SC2015,SC2016
#
# TrueNAS Proxmox VE Plugin Installer
# Interactive installation, update, and configuration wizard
#

# Re-exec under bash when invoked via `sh install.sh`: dash ignores the
# shebang and dies on the bashisms below (e.g. [[ =~ ]]) with a syntax
# error. POSIX-safe on purpose — nothing bash-specific may run first.
if [ -z "${BASH_VERSION:-}" ]; then
    exec bash "$0" "$@"
fi
set -euo pipefail

# ============================================================================
# CONSTANTS AND CONFIGURATION
# ============================================================================

readonly INSTALLER_VERSION="2.0.0"

# Private temp directory. Predictable /tmp names (spinner script, backup path,
# install log, artifacts) were writable by any local user and could be used to
# clobber root-owned files through symlinks.
INSTALL_TMPDIR=""
ensure_install_tmpdir() {
    if [[ -n "${INSTALL_TMPDIR:-}" && -d "$INSTALL_TMPDIR" ]]; then
        return 0
    fi
    INSTALL_TMPDIR=$(mktemp -d /tmp/truenas-installer.XXXXXX) || return 1
    chmod 700 "$INSTALL_TMPDIR"
    return 0
}
readonly GITHUB_REPO="truenas/truenas-proxmox-plugin"
readonly PLUGIN_FILE="/usr/share/perl5/PVE/Storage/Custom/TrueNASPlugin.pm"
readonly STORAGE_CFG="/etc/pve/storage.cfg"
readonly BACKUP_DIR="/var/lib/truenas-plugin-backups"
readonly LOG_FILE="/var/log/truenas-installer.log"
readonly APT_REPO_URL="https://truenas.github.io/truenas-proxmox-plugin/apt/"
readonly APT_KEY_URL="https://truenas.github.io/truenas-proxmox-plugin/apt/pubkey.gpg"
readonly APT_KEYRING_PATH="/etc/apt/keyrings/truenas-proxmox-plugin.gpg"
readonly APT_SOURCES_PATH="/etc/apt/sources.list.d/truenas-proxmox-plugin.sources"
readonly APT_PACKAGE_NAME="truenas-proxmox-plugin"

# Exit codes
readonly EXIT_SUCCESS=0
readonly EXIT_ERROR=1
readonly EXIT_USER_CANCEL=2

# Escape sequence helper
esc() {
    case $1 in
        CUU) printf '\033[%sA' "${2:-1}" ;;      # cursor up
        CUD) printf '\033[%sB' "${2:-1}" ;;      # cursor down
        CUF) printf '\033[%sC' "${2:-1}" ;;      # cursor forward
        CUB) printf '\033[%sD' "${2:-1}" ;;      # cursor backward
        SCP) printf '\033[s' ;;                   # save cursor position
        RCP) printf '\033[u' ;;                   # restore cursor position
        SGR) printf '\033[%sm' "$2" ;;            # Select Graphic Rendition
    esac
}

# Detect terminal color support
detect_color_support() {
    # Check COLORTERM for truecolor support first (before TTY check)
    if [[ "${COLORTERM:-}" =~ (truecolor|24bit) ]]; then
        echo "truecolor"
        return
    fi

    # Check TERM environment variable for explicit color capability
    if [[ "$TERM" =~ 256color ]]; then
        echo "256"
        return
    elif [[ "$TERM" =~ (xterm-color|.*-256|xterm-16color) ]]; then
        echo "256"
        return
    fi

    # Try tput if available
    local colors
    colors=$(tput colors 2>/dev/null || echo 0)

    if [[ "$colors" -ge 256 ]]; then
        echo "256"
    elif [[ "$colors" -ge 16 ]]; then
        echo "16"
    elif [[ "$colors" -ge 8 ]]; then
        echo "8"
    else
        # Enhanced fallback logic
        # SSH sessions typically support 256 colors
        if [[ -n "$SSH_CLIENT" || -n "$SSH_TTY" || -n "$SSH_CONNECTION" ]]; then
            echo "256"
        elif [[ "$TERM" =~ (xterm|screen|tmux|rxvt|linux|ansi|vt) ]]; then
            echo "16"
        else
            # Check if we have a TTY - if so, assume basic colors
            if [[ -t 1 ]] || [[ -t 0 ]]; then
                echo "16"
            else
                echo "none"
            fi
        fi
    fi
}

# Color support level (can be overridden with INSTALLER_COLORS env var)
readonly COLOR_SUPPORT="${INSTALLER_COLORS:-$(detect_color_support)}"

# Debug: Show detected color support (comment out in production)
# Uncomment the line below to debug color detection:
# echo "DEBUG: COLOR_SUPPORT=$COLOR_SUPPORT TERM=$TERM SSH_CLIENT=${SSH_CLIENT:-none}" >&2

# Color definitions (Dylan Araps style)
c0=$(esc SGR 0)      # reset
c1=$(esc SGR 31)     # red
c2=$(esc SGR 32)     # green
c3=$(esc SGR 33)     # yellow
c4=$(esc SGR 34)     # blue
c5=$(esc SGR 35)     # magenta
c6=$(esc SGR 36)     # cyan
c7=$(esc SGR 37)     # white
c8=$(esc SGR 1)      # bold

# Legacy color compatibility
readonly COLOR_RESET="$c0"
readonly COLOR_RED="$c1"
readonly COLOR_GREEN="$c2"
readonly COLOR_YELLOW="$c3"
readonly COLOR_BLUE="$c4"
readonly COLOR_CYAN="$c6"
readonly COLOR_BOLD="$c8"

# 256-color palette generator
color256() {
    printf '\033[38;5;%dm' "$1"
}

# RGB color (truecolor) generator
rgb() {
    printf '\033[38;2;%d;%d;%dm' "$1" "$2" "$3"
}

# Generate gradient color for line number (0-based)
# Uses cyan to blue gradient (Neofetch-inspired)
gradient_color() {
    local line_num="$1"
    local total_lines="${2:-15}"

    case "$COLOR_SUPPORT" in
        truecolor)
            # Smooth RGB gradient: cyan (0,255,255) -> blue (0,100,255) -> deep blue (0,50,200)
            local ratio=$((line_num * 100 / total_lines))
            local r=0
            local g=$((255 - ratio * 155 / 100))
            local b=$((255 - ratio * 55 / 100))
            rgb "$r" "$g" "$b"
            ;;
        256)
            # Use 256-color palette: cyan spectrum
            # Colors: 51(cyan) -> 45 -> 39 -> 33(blue)
            local colors=(51 50 49 48 45 44 39 38 33 32 27 26 21 20 19)
            local idx=$((line_num * ${#colors[@]} / total_lines))
            [[ $idx -ge ${#colors[@]} ]] && idx=$((${#colors[@]} - 1))
            color256 "${colors[$idx]}"
            ;;
        16|8)
            # Gradient using basic colors: cyan -> blue
            # Divide into thirds for smooth-ish transition
            local third=$((total_lines / 3))
            if [[ $line_num -lt $third ]]; then
                # First third: bright cyan
                printf '\033[1;36m'
            elif [[ $line_num -lt $((third * 2)) ]]; then
                # Middle third: cyan
                printf '%s' "$c6"
            else
                # Last third: blue
                printf '%s' "$c4"
            fi
            ;;
        *)
            # No color support - return empty string
            :
            ;;
    esac
}

# ============================================================================
# LOGGING AND OUTPUT FUNCTIONS
# ============================================================================

# Global spinner control
SPINNER_PID=""

# Start spinner animation
start_spinner() {
    local spinner_chars=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    local spinner_pos=0

    # Hide cursor
    printf "\033[?25l" >&2

    # Create a wrapper script that runs spinner in its own process group
    # This ensures all children (including sleep) can be killed together
    if ! ensure_install_tmpdir; then
        warning "Cannot create a private temp directory; spinner disabled"
        return 0
    fi
    local spinner_script="$INSTALL_TMPDIR/spinner.sh"
    cat > "$spinner_script" << 'SPINNER_EOF'
#!/bin/bash
# Create new process group
set -m

# Trap to kill entire process group on exit
cleanup() {
    # Kill all processes in this process group
    kill -- -$$ 2>/dev/null || true
    exit 0
}
trap cleanup TERM INT HUP EXIT

# Spinner loop
spinner_chars=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
spinner_pos=0
max_iterations=3000
iterations=0

while [[ $iterations -lt $max_iterations ]]; do
    printf "\033[s%s\033[u" "${spinner_chars[$spinner_pos]}" >&2
    spinner_pos=$(( (spinner_pos + 1) % 10 ))
    iterations=$((iterations + 1))
    sleep 0.1
done
SPINNER_EOF

    chmod +x "$spinner_script"

    # Start spinner script in background
    "$spinner_script" &
    SPINNER_PID=$!

    # Give it a moment to set up its process group
    sleep 0.05
}

# Stop spinner animation
stop_spinner() {
    if [[ -n "$SPINNER_PID" ]] && [[ "$SPINNER_PID" != "0" ]]; then
        # Check if process exists
        if kill -0 "$SPINNER_PID" 2>/dev/null; then
            # Kill the entire process group (negative PID)
            # This kills the spinner script AND all its children (including sleep)
            kill -- -"$SPINNER_PID" 2>/dev/null || true

            # Also send to the process itself
            kill -TERM "$SPINNER_PID" 2>/dev/null || true

            # Wait briefly for termination (max 1 second)
            local wait_count=0
            while [[ $wait_count -lt 10 ]]; do
                if ! kill -0 "$SPINNER_PID" 2>/dev/null; then
                    break
                fi
                sleep 0.1
                wait_count=$((wait_count + 1))
            done

            # Force kill if still alive
            if kill -0 "$SPINNER_PID" 2>/dev/null; then
                kill -9 "$SPINNER_PID" 2>/dev/null || true
                kill -9 -"$SPINNER_PID" 2>/dev/null || true
            fi

            # Final cleanup: kill any remaining children
            pkill -P "$SPINNER_PID" 2>/dev/null || true
        fi

        # Clean up temporary spinner script

        SPINNER_PID=""
    fi

    # Show cursor - calling code will overwrite spinner with \r
    printf "\033[?25h" >&2
}

# Clear screen
clear_screen() {
    printf '\033[2J\033[H'
}

# Clear from cursor to end of screen
clear_below() {
    printf '\033[0J'
}

# Display ASCII banner with gradient colors
print_banner() {
    # Banner lines array
    local -a lines=(
        "    "
        "   d8P                                                       "
        "d888888P                                                     "
        "  ?88'    88bd88b?88   d8P d8888b  88bd88b  d888b8b   .d888b,"
        "  88P     88P'  \`d88   88 d8b_,dP  88P' ?8bd8P' ?88   ?8b,   "
        "  88b    d88     ?8(  d88 88b     d88   88P88b  ,88b    \`?8b "
        "  \`?8b  d88'     \`?88P'?8b\`?888P'd88'   88b\`?88P'\`88b\`?888P' "
        "                                                              "
        "              d8b                      d8,          "
        "              88P                     \`8P           "
        "             d88                                    "
        "   ?88,.d88b,888  ?88   d8P d888b8b    88b  88bd88b "
        "   \`?88'  ?88?88  d88   88 d8P' ?88    88P  88P' ?8b"
        "     88b  d8P 88b ?8(  d88 88b  ,88b  d88  d88   88P"
        "     888888P'  88b\`?88P'?8b\`?88P'\`88bd88' d88'   88b"
        "     88P'                         )88               "
        "    d88                          ,88P     For Proxmox VE"
        "    ?8P                      \`?8888P                "
        " "
    )

    local total_lines=${#lines[@]}

    # Print each line with gradient color
    local i=0
    for line in "${lines[@]}"; do
        local color
        color=$(gradient_color "$i" "$total_lines")
        printf '%b%s%b\n' "$color" "$line" "$c0"
        i=$((i + 1))
    done
}

# One installer per node. Two concurrent runs share /etc/pve/storage.cfg,
# the package state and the backup directory; an append from one run is lost
# when the other rewrites the file. An advisory lock on tmpfs cannot go stale:
# the kernel drops it when the process dies, including SIGKILL.
acquire_installer_lock() {
    local lock_file="/run/truenas-plugin-installer.lock"

    exec 9>"$lock_file" || {
        error "Cannot open installer lock $lock_file"
        return 1
    }
    if ! flock -n 9; then
        error "Another installer instance is already running on this node."
        error "Wait for it to finish, then run the installer again."
        return 1
    fi
    return 0
}

# Initialize logging
init_logging() {
    mkdir -p "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE" 2>/dev/null || {
        echo "Warning: Cannot create log file at $LOG_FILE" >&2
        return 1
    }
    log "INFO" "Installer started (version $INSTALLER_VERSION)"
}

# Write to log file
log() {
    local level="$1"
    shift
    local message="$*"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$timestamp] [$level] $message" >> "$LOG_FILE" 2>/dev/null || true
}

# Info message (blue)
info() {
    printf '%b\n' "${c4}  ${*}${c0}"
    log "INFO" "$*"
}

# Success message (green)
success() {
    printf '%b\n' "${c2}  ${*}${c0}"
    log "SUCCESS" "$*"
}

# Warning message (yellow)
warning() {
    printf '%b\n' "${c3}  ${*}${c0}"
    log "WARNING" "$*"
}

# Error message (red)
error() {
    printf '%b\n' "${c1}  ${*}${c0}" >&2
    log "ERROR" "$*"
}

# Fatal error - print and exit
fatal() {
    error "$*"
    exit $EXIT_ERROR
}

# Print section header
print_header() {
    printf '\n%b\n' "${c6}${c8}${*}${c0}"
    printf '%b\n\n' "${c6}$(printf '%*s' ${#1} '' | tr ' ' '-')${c0}"
}

# ============================================================================
# PRIVILEGE AND DEPENDENCY CHECKS
# ============================================================================

# Check if running as root
check_root() {
    if [[ $EUID -ne 0 ]]; then
        fatal "This installer must be run as root. Please use: sudo $0"
    fi
    log "INFO" "Root privilege check passed"
}

# Check required dependencies
check_dependencies() {
    local missing_deps=()
    local deps=("perl" "systemctl")

    # Check for wget or curl
    if ! command -v wget >/dev/null 2>&1 && ! command -v curl >/dev/null 2>&1; then
        missing_deps+=("wget or curl")
    fi

    # Check other dependencies
    for dep in "${deps[@]}"; do
        if ! command -v "$dep" >/dev/null 2>&1; then
            missing_deps+=("$dep")
        fi
    done

    if [[ ${#missing_deps[@]} -gt 0 ]]; then
        error "Missing required dependencies: ${missing_deps[*]}"
        echo
        info "Please install missing dependencies:"
        echo "  apt-get update && apt-get install -y ${missing_deps[*]}"
        echo
        exit $EXIT_ERROR
    fi

    log "INFO" "All dependencies satisfied"
}

# ============================================================================
# CLUSTER DETECTION
# ============================================================================

# Detect if running on a Proxmox cluster node
is_cluster_node() {
    # Cluster membership comes from the authoritative count (get_cluster_node_count),
    # which reads /etc/pve/.members rather than counting /etc/pve/nodes/ subdirs —
    # the latter can include stale directories left behind by removed/renamed nodes.
    local count
    count=$(get_cluster_node_count)
    if [[ "${count:-0}" -gt 1 ]]; then
        return 0
    fi
    return 1
}

# Get cluster node count
get_cluster_node_count() {
    # Count the authoritative membership list (/etc/pve/.members) — the same
    # source get_cluster_nodes() reads. Do NOT count /etc/pve/nodes/ subdirs:
    # they can include stale directories from removed/renamed nodes (e.g. an old
    # "pve-920x-3"), which inflates the reported cluster size.
    local count
    count=$(get_cluster_nodes 2>/dev/null | grep -c .)
    if [[ -n "$count" ]] && [[ "$count" -ge 1 ]]; then
        echo "$count"
    elif [[ -d "/etc/pve/nodes" ]]; then
        find /etc/pve/nodes -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l
    else
        echo "0"
    fi
}

# Display cluster warning
show_cluster_warning() {
    local node_count
    node_count=$(get_cluster_node_count)

    if [[ "$node_count" -gt 1 ]]; then
        echo
        warning "⚠️  Proxmox Cluster Detected (${node_count} nodes)"
        echo
        info "Installation was performed on this node only."
        info "To update all cluster nodes, re-run this installer and select:"
        info "  'Update plugin' → 'Update all cluster nodes'"
        echo
        return 0
    fi
    return 1
}

# Get current node name from cluster membership
get_current_node_name() {
    if [[ ! -f /etc/pve/.members ]]; then
        echo ""
        return 1
    fi

    # Extract nodename from JSON
    grep -Po '"nodename":\s*"\K[^"]+' /etc/pve/.members 2>/dev/null || echo ""
}

# Get list of all cluster nodes with their IPs
# Returns array of "nodename:ip" strings
get_cluster_nodes() {
    if [[ ! -f /etc/pve/.members ]]; then
        return 1
    fi

    local -a nodes=()
    local content
    content=$(cat /etc/pve/.members 2>/dev/null) || return 1

    # Validate basic JSON structure
    if [[ ! "$content" =~ \{.*nodelist.*\} ]]; then
        log "ERROR" "Invalid or corrupted /etc/pve/.members file - missing nodelist structure"
        return 1
    fi

    # Extract nodelist section and parse each node entry
    # Look for pattern: "nodename": { ... "ip": "x.x.x.x" ... }
    local in_nodelist=false
    local current_node=""

    while IFS= read -r line; do
        # Check if we're in the nodelist section
        if [[ "$line" =~ \"nodelist\" ]]; then
            in_nodelist=true
            continue
        fi

        if [[ "$in_nodelist" == true ]]; then
            # Extract node name from line like: "nodename": {
            # Supports any valid hostname (alphanumeric, dots, hyphens, underscores)
            if [[ "$line" =~ \"([a-zA-Z0-9._-]+)\":[[:space:]]*\{ ]]; then
                current_node="${BASH_REMATCH[1]}"
            fi

            # Extract IP from line like: "ip": "10.15.14.195"
            if [[ -n "$current_node" ]] && [[ "$line" =~ \"ip\":[[:space:]]*\"([0-9.]+)\" ]]; then
                local ip="${BASH_REMATCH[1]}"

                # Validate IP format (basic check for x.x.x.x pattern)
                if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
                    # Validate each octet is 0-255
                    local valid=true
                    IFS='.' read -ra octets <<< "$ip"
                    for octet in "${octets[@]}"; do
                        if [[ "$octet" -gt 255 ]]; then
                            valid=false
                            break
                        fi
                    done

                    if [[ "$valid" == true ]]; then
                        nodes+=("${current_node}:${ip}")
                    fi
                fi
                current_node=""
            fi

            # Exit nodelist section when we hit the closing brace for the nodelist object
            # Only exit if we have nodes and we're not in a node sub-object (current_node is empty)
            if [[ "$line" =~ ^[[:space:]]*\}[[:space:]]*(,)?[[:space:]]*$ ]]; then
                if [[ ${#nodes[@]} -gt 0 ]] && [[ -z "$current_node" ]]; then
                    break
                fi
            fi
        fi
    done <<< "$content"

    # Output the nodes array
    printf '%s\n' "${nodes[@]}"
    return 0
}

# Get list of remote cluster nodes (excludes current node)
# Returns array of "nodename:ip" strings
get_remote_cluster_nodes() {
    local current_node
    current_node=$(get_current_node_name)

    if [[ -z "$current_node" ]]; then
        return 1
    fi

    local -a all_nodes
    mapfile -t all_nodes < <(get_cluster_nodes)

    local -a remote_nodes=()
    for node in "${all_nodes[@]}"; do
        local name="${node%%:*}"
        if [[ "$name" != "$current_node" ]]; then
            remote_nodes+=("$node")
        fi
    done

    # Output the remote nodes array
    printf '%s\n' "${remote_nodes[@]}"
    return 0
}

# Validate SSH connectivity to a cluster node
# Args: $1 = node IP
# Returns: 0 on success, 1 on failure
validate_ssh_to_node() {
    local node_ip="$1"

    if [[ -z "$node_ip" ]]; then
        return 1
    fi

    # Test SSH with timeout and batch mode (no password prompts)
    if ssh -o ConnectTimeout=5 \
           -o BatchMode=yes \
           -o StrictHostKeyChecking=accept-new \
           "root@${node_ip}" "echo test" >/dev/null 2>&1; then
        return 0
    fi

    return 1
}

# Validate SSH connectivity to all cluster nodes
# Populates arrays: ssh_reachable_nodes, ssh_unreachable_nodes
# Returns: 0 if all nodes reachable, 1 if any unreachable
validate_cluster_ssh() {
    local -a remote_nodes
    mapfile -t remote_nodes < <(get_remote_cluster_nodes)

    if [[ ${#remote_nodes[@]} -eq 0 ]]; then
        info "No remote cluster nodes found"
        return 0
    fi

    info "Validating SSH connectivity to cluster nodes..."
    echo

    ssh_reachable_nodes=()
    ssh_unreachable_nodes=()

    for node_info in "${remote_nodes[@]}"; do
        local node_name="${node_info%%:*}"
        local node_ip="${node_info##*:}"

        printf "  Testing %s (%s)... " "$node_name" "$node_ip"

        if validate_ssh_to_node "$node_ip"; then
            echo "${c3}✓ Reachable${c0}"
            ssh_reachable_nodes+=("$node_info")
        else
            echo "${c5}✗ Unreachable${c0}"
            ssh_unreachable_nodes+=("$node_info")
        fi
    done

    echo

    if [[ ${#ssh_unreachable_nodes[@]} -gt 0 ]]; then
        warning "Some nodes are not reachable via SSH:"
        for node_info in "${ssh_unreachable_nodes[@]}"; do
            local node_name="${node_info%%:*}"
            local node_ip="${node_info##*:}"
            echo "  • $node_name ($node_ip)"
        done
        echo
        info "Ensure passwordless SSH is configured between cluster nodes"
        info "To test manually: ssh root@<node_ip> hostname"
        return 1
    fi

    success "All cluster nodes are reachable via SSH"
    return 0
}

# Collect multipath/iscsid parity facts for a TrueNAS target on one node (#21).
# Runs a self-contained POSIX sh script locally or over ssh, so it does not
# depend on the remote node having the same installer version. Read-only.
# Args: $1 = kind (iscsi|nvme), $2 = target (IQN or NQN), $3 = node IP ("" = local)
# kind/target are passed to the script via environment (not positional args):
# `sh -s` positional-arg semantics differ between dash and bash-as-sh.
# Prints: "records sessions luns"
#   iscsi: records = portal node records, sessions = active sessions,
#          luns = by-path devices for the target
#   nvme:  records = 1 if the subsystem is connected, sessions = 0 (unused),
#          luns = live namespaces across the subsystem's controllers
collect_parity_facts() {
    local kind="$1"
    local target="$2"
    local node_ip="${3:-}"
    local script
    read -r -d '' script <<'PARITY_SCRIPT' || true
if [ "$kind" = "nvme" ]; then
    # Exact NQN match: the header line is 'nvme-subsysN - NQN=<nqn>'; compare
    # the value after the first 'NQN=' for equality (a substring match would
    # also accept sibling subsystems whose NQN is a superstring of the
    # target). Controllers are taken from port lines only (' +- nvmeN
    # tcp/pcie …') so an NQN that happens to contain 'nvme<digit>' cannot
    # inject a local PCIe controller into the count.
    subsys=0
    ctrls=$(nvme list-subsys 2>/dev/null | awk -v nqn="$target" '
        {
            p = index($0, "NQN=")
            if (p > 0) { inb = (substr($0, p + 4) == nqn) }
        }
        inb && $2 ~ /^nvme[0-9]+$/ { print $2 }
    ' | sort -u)
    if [ -n "$ctrls" ]; then subsys=1; fi
    luns=0
    for c in $ctrls; do
        # Namespace devices only: /dev/${c}n* also matches partition nodes
        # (nvmeXnYpZ), which would inflate the count and produce a permanent
        # spurious WARN on a partitioned LUN.
        n=$(ls /dev/${c}n* 2>/dev/null | grep -vcE 'n[0-9]+p[0-9]+$' || true)
        luns=$((luns + n))
    done
    echo "$subsys 0 $luns"
else
    recs=$(iscsiadm -m node 2>/dev/null | awk -v t="$target" '$2 == t' | wc -l)
    sess=$(iscsiadm -m session 2>/dev/null | awk -v t="$target" '$1 == "tcp:" { for (i = 2; i <= NF; i++) if ($i == t) { n++; break } } END { print n + 0 }')
    luns=$(ls /dev/disk/by-path 2>/dev/null | grep -cF "iscsi-${target}-lun-" || true)
    echo "$recs $sess ${luns:-0}"
fi
PARITY_SCRIPT
    if [[ -z "$node_ip" ]]; then
        kind="$kind" target="$target" sh -c "$script"
    else
        printf '%s\n' "$script" | ssh -o ConnectTimeout=5 -o BatchMode=yes "root@${node_ip}" "kind='$kind' target='$target' sh -s"
    fi
}

# ============================================================================
# INSTALLATION STATE DETECTION
# ============================================================================

# Get currently installed plugin version
# When the plugin is dpkg-managed, the package version is the
# authoritative source (issue #87, tracked in #93): the embedded
# $VERSION string in the .pm was frozen at 2.1.5 for a long stretch of
# releases (see #64), so a stale raw-file copy reported the wrong
# version permanently. Returns the semver core (e.g. "2.1.23") with the
# Debian revision (+deb1) and pre-release suffix (-beta5 / ~beta5)
# stripped — compare_versions() and GitHub tag lookups cannot handle
# those.
get_installed_version() {
    local dpkg_version
    dpkg_version=$(dpkg-query -W -f='${Version}' "$APT_PACKAGE_NAME" 2>/dev/null) || dpkg_version=""
    if [[ -n "$dpkg_version" ]]; then
        local core
        core=$(printf '%s' "$dpkg_version" | grep -Po '^[0-9]+(\.[0-9]+)*' || true)
        if [[ -n "$core" ]]; then
            echo "$core"
            return 0
        fi
    fi

    if [[ ! -f "$PLUGIN_FILE" ]]; then
        echo ""
        return 1
    fi

    # Extract version from plugin file
    local version
    version=$(perl -ne 'print $1 if /VERSION\s*=\s*['\''"]([0-9]+\.[0-9]+\.[0-9]+)/' "$PLUGIN_FILE" 2>/dev/null || echo "")

    if [[ -z "$version" ]]; then
        # Try alternative version extraction
        version=$(perl -ne 'print $1 if /version:\s*([0-9]+\.[0-9]+\.[0-9]+)/' "$PLUGIN_FILE" 2>/dev/null || echo "")
    fi

    echo "$version"
}

# Get pre-release status for installed version
# Returns: "true" if pre-release, "false" otherwise
get_installed_prerelease_status() {
    local version="$1"

    if [[ -z "$version" ]]; then
        echo "false"
        return 0
    fi

    # dpkg-managed: derive pre-release status from the package version
    # string itself (e.g. 2.1.23~beta5, 2.1.21-alpha1) — no network
    # round-trip needed, and it works even when the release API does not
    # expose the exact tag.
    local dpkg_version
    dpkg_version=$(dpkg-query -W -f='${Version}' "$APT_PACKAGE_NAME" 2>/dev/null) || dpkg_version=""
    if [[ -n "$dpkg_version" ]]; then
        local pre_re='[-~](alpha|beta|rc)[0-9]'
        if [[ "$dpkg_version" =~ ${pre_re} ]]; then
            echo "true"
        else
            echo "false"
        fi
        return 0
    fi

    # Fetch release data from GitHub for this version (raw-file install)
    local release_data
    release_data=$(github_api_call "/releases/tags/v${version}" 2>/dev/null) || {
        # If API call fails, assume not a pre-release
        echo "false"
        return 0
    }

    get_release_prerelease_status "$release_data"
}

# Check if plugin is installed
is_plugin_installed() {
    [[ -f "$PLUGIN_FILE" ]]
}

# Get installation state summary
get_install_state() {
    if is_plugin_installed; then
        local version
        version=$(get_installed_version)
        if [[ -n "$version" ]]; then
            echo "installed:$version"
        else
            echo "installed:unknown"
        fi
    else
        echo "not_installed"
    fi
}

# Get install source classification (issue #93 sweep, P0).
# Returns one of:
#   apt  = dpkg package registered AND the plugin APT source is configured
#   dpkg = dpkg package registered via bare `dpkg -i` (no plugin APT source)
#   raw  = no dpkg package (raw-file install)
# apt and bare `dpkg -i` are indistinguishable in dpkg state; the configured
# APT source file (APT_SOURCES_PATH) is the tell.
get_install_source() {
    if dpkg -s "$APT_PACKAGE_NAME" >/dev/null 2>&1; then
        if [[ -f "$APT_SOURCES_PATH" ]]; then
            echo "apt"
        else
            echo "dpkg"
        fi
    else
        echo "raw"
    fi
}

# Echo the APT candidate version for the plugin package (empty string when the
# package is not installed or no candidate is published). Single source of truth
# for reading the APT candidate, shared by check_for_updates and the update action
# so the two never diverge.
get_apt_candidate_version() {
    local v
    v=$(apt-cache policy "$APT_PACKAGE_NAME" 2>/dev/null \
        | awk -F': ' '/^  Candidate:/{print $2}' | xargs)
    # apt-cache prints the literal sentinel '(none)' when no candidate exists
    # (unreachable repo / unknown package). Normalize it to empty so callers
    # can rely on -z alone instead of remembering the sentinel spelling.
    if [[ -z "$v" || "$v" == "(none)" || "$v" == "none" ]]; then
        echo ""
        return 0
    fi
    printf '%s\n' "$v"
}

# ============================================================================
# ERROR HANDLING
# ============================================================================

# Cleanup on error
cleanup_on_error() {
    local exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
        error "Installation failed with exit code $exit_code"
        log "ERROR" "Installation failed with exit code $exit_code"
    fi
}

# Cleanup all background processes
cleanup_all() {
    # Stop spinner first
    stop_spinner

    # Kill any remaining background jobs
    local jobs_pids
    jobs_pids=$(jobs -p 2>/dev/null || true)
    if [[ -n "$jobs_pids" ]]; then
        # shellcheck disable=SC2086
        kill $jobs_pids 2>/dev/null || true
    fi

    # Extra safety: kill any orphaned sleep 0.1 processes that belong to this script
    # This is a safety net for any edge cases
    :

    # Remove the private temp directory (predictable /tmp paths were a
    # symlink target for any local user).
    if [[ -n "${INSTALL_TMPDIR:-}" && -d "$INSTALL_TMPDIR" ]]; then
        rm -rf "$INSTALL_TMPDIR"
    fi

    # Restore cursor visibility
    printf "\033[?25h" >&2

    # If interrupted (not normal exit), show user-friendly message
    if [[ "${1:-}" == "interrupted" ]]; then
        echo
        echo
        warning "Installation interrupted by user"
    fi
}

# Set up error trap and cleanup
trap 'cleanup_all; cleanup_on_error' EXIT
trap 'cleanup_all interrupted; exit 130' INT
trap 'cleanup_all; exit 143' TERM

# ============================================================================
# ARGUMENT PARSING
# ============================================================================

# Show help message
show_help() {
    cat << EOF
TrueNAS Proxmox VE Plugin Installer v${INSTALLER_VERSION}

Usage: $0 [OPTIONS]

COMMANDS:
    import-snapshots <vmid> [--dry-run] [--yes] [--match REGEX]
                        Import the snapshots that already exist on TrueNAS for
                        this VM's zvols into its Proxmox configuration, so the
                        Snapshots tab lists them and qm delsnapshot can remove
                        them. Only snapshots present on every disk of the VM,
                        with a name PVE accepts and no dependent clone, are
                        imported.

OPTIONS:
    --version           Display installer version
    --non-interactive   Run in non-interactive mode with defaults
    --apt-install       Install/upgrade via APT repository bootstrap
    --apt-suite         APT suite override: bookworm or trixie
    --help              Show this help message

EXAMPLES:
    # Interactive installation (default)
    $0

    # Non-interactive installation
    $0 --non-interactive

    # Show what could be imported for VM 100, without writing anything
    truenas-proxmox-manage import-snapshots 100 --dry-run

    # Non-interactive APT bootstrap install
    $0 --non-interactive --apt-install --apt-suite trixie

    # One-liner installation from GitHub (auto-detects non-interactive)
    curl -sSL https://raw.githubusercontent.com/${GITHUB_REPO}/main/install.sh | bash

    # Or with wget
    wget -qO- https://raw.githubusercontent.com/${GITHUB_REPO}/main/install.sh | bash

For more information, visit:
https://github.com/${GITHUB_REPO}

EOF
}

# Parse command line arguments
parse_arguments() {
    NON_INTERACTIVE=false
    APT_INSTALL=false
    APT_SUITE=""

    while [[ $# -gt 0 ]]; do
        case $1 in
            import-snapshots)
                # A subcommand, not an installation. It is dispatched from
                # here, before main() reconnects stdin to /dev/tty and arms
                # the installer's cleanup traps, and exec replaces this shell
                # entirely so none of the installer's state applies to it.
                # The logic lives in the plugin, which is the only thing that
                # knows how to talk to the array.
                shift
                exec perl -MPVE::Storage::Custom::TrueNASPlugin \
                    -e 'exit PVE::Storage::Custom::TrueNASPlugin::snapshot_import_cli(@ARGV)' \
                    -- "$@"
                ;;
            --version)
                echo "TrueNAS Proxmox VE Plugin Installer v${INSTALLER_VERSION}"
                exit 0
                ;;
            --non-interactive)
                NON_INTERACTIVE=true
                shift
                ;;
            --apt-install)
                APT_INSTALL=true
                shift
                ;;
            --apt-suite)
                if [[ $# -lt 2 ]]; then
                    error "--apt-suite requires a value: bookworm or trixie"
                    exit $EXIT_ERROR
                fi
                case "$2" in
                    bookworm|trixie)
                        APT_SUITE="$2"
                        ;;
                    *)
                        error "Invalid --apt-suite value: $2 (expected: bookworm or trixie)"
                        exit $EXIT_ERROR
                        ;;
                esac
                shift 2
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                error "Unknown option: $1"
                echo
                show_help
                exit $EXIT_ERROR
                ;;
        esac
    done
}

detect_apt_suite() {
    if [[ -n "${APT_SUITE:-}" ]]; then
        echo "$APT_SUITE"
        return 0
    fi

    local os_release_file
    local version_codename=""

    for os_release_file in /etc/os-release /usr/lib/os-release; do
        if [[ -r "$os_release_file" ]]; then
            version_codename=$( ( set +u; . "$os_release_file" 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}" ) )
            case "$version_codename" in
                bookworm|trixie)
                    echo "$version_codename"
                    return 0
                    ;;
            esac
        fi
    done

    local pve_major=""
    local pve_line
    while IFS= read -r pve_line; do
        if [[ "$pve_line" =~ ^pve-manager/([0-9]+) ]]; then
            pve_major="${BASH_REMATCH[1]}"
            break
        fi
    done < <(pveversion 2>/dev/null || true)

    case "$pve_major" in
        8)
            echo "bookworm"
            return 0
            ;;
        9)
            echo "trixie"
            return 0
            ;;
    esac

    error "Could not auto-detect APT suite. Please specify --apt-suite bookworm|trixie"
    return 1
}

apt_bootstrap_install() {
    local suite
    if ! suite=$(detect_apt_suite); then
        return 1
    fi

    printf "%-30s %s\n" "APT suite:" "$suite"

    if ! command -v apt-get >/dev/null 2>&1; then
        error "apt-get is required for --apt-install"
        return 1
    fi

    printf "%-30s " "Creating keyring directory:"
    install -d -m 0755 /etc/apt/keyrings
    echo -e "${c2}OK${c0}"

    printf "%-30s " "Downloading repo key:"
    local key_tmp
    key_tmp=$(mktemp)
    if ! download_file "$APT_KEY_URL" "$key_tmp"; then
        rm -f "$key_tmp"
        echo -e "${c1}FAILED${c0}"
        error "Failed to download APT key from $APT_KEY_URL"
        return 1
    fi
    # Validate before installing: a 200-with-empty-body (or truncated) key
    # download passes download_file, and installing it leaves a 0-byte
    # keyring that fails every apt signature check afterwards.
    #
    # Accept either an ASCII-armored key (starts with "-----BEGIN PGP
    # PUBLIC KEY BLOCK-----") or a binary OpenPGP public key (first byte
    # 0x98 or 0x99: the old-format Public-Key packet tag). The /apt/
    # keyring convention under Debian trixie's Signed-By is binary, so
    # servers routinely publish the binary form — rejecting it is wrong.
    local first_byte
    first_byte=$(head -c 1 "$key_tmp" | od -An -tu1 | tr -d ' ')
    local is_valid_key=0
    if [[ ! -s "$key_tmp" ]]; then
        is_valid_key=0
    elif grep -q "BEGIN PGP PUBLIC KEY BLOCK" "$key_tmp"; then
        is_valid_key=1
    elif [[ "$first_byte" == "152" || "$first_byte" == "153" ]]; then
        # 0x98 (152) or 0x99 (153) = OpenPGP old-format public-key packet.
        is_valid_key=1
    fi
    if [[ "$is_valid_key" != "1" ]]; then
        rm -f "$key_tmp"
        echo -e "${c1}FAILED${c0}"
        error "Downloaded APT key is empty or not a valid PGP key (neither ASCII-armored nor binary OpenPGP) -- not installing it"
        return 1
    fi
    install -m 0644 "$key_tmp" "$APT_KEYRING_PATH"
    rm -f "$key_tmp"
    echo -e "${c2}OK${c0}"

    printf "%-30s " "Writing APT source file:"
    local sources_tmp
    sources_tmp=$(mktemp)
    cat > "$sources_tmp" << EOF
Types: deb
URIs: ${APT_REPO_URL}
Suites: ${suite}
Components: main
Architectures: amd64
Signed-By: ${APT_KEYRING_PATH}
EOF
    install -m 0644 "$sources_tmp" "$APT_SOURCES_PATH"
    rm -f "$sources_tmp"
    echo -e "${c2}OK${c0}"

    printf "%-30s " "Running apt-get update:"
    if ! apt-get update; then
        echo -e "${c1}FAILED${c0}"
        error "apt-get update failed"
        return 1
    fi
    echo -e "${c2}OK${c0}"

    if dpkg -s "$APT_PACKAGE_NAME" >/dev/null 2>&1; then
        # Preserve the current version (plugin file + .deb) before we change
        # it, so a later rollback can restore it dpkg-consistently. The .deb
        # must be captured BEFORE the upgrade, since apt-get replaces the
        # cached .deb with the new version's. No-op when nothing to back up.
        backup_plugin || warning "Could not back up current version before APT upgrade"
        if [[ ! -f "$PLUGIN_FILE" ]]; then
            # Package is registered but the plugin file is missing — this
            # is the state left behind by the installer's uninstall menu,
            # which removes the raw file without `apt remove`. A plain
            # upgrade is a no-op here (apt reports "already the newest
            # version"), so the file would never be restored and the
            # verify step below would fail. Reinstall instead (issue
            # #105, tracked in #93).
            printf "%-30s " "Reinstalling package (plugin file missing):"
            if ! apt-get install --reinstall -y "$APT_PACKAGE_NAME"; then
                echo -e "${c1}FAILED${c0}"
                error "Failed to reinstall $APT_PACKAGE_NAME"
                return 1
            fi
        else
            printf "%-30s " "Upgrading package:"
            if ! apt-get install --only-upgrade -y "$APT_PACKAGE_NAME"; then
                echo -e "${c1}FAILED${c0}"
                error "Failed to upgrade $APT_PACKAGE_NAME"
                return 1
            fi
        fi
    else
        printf "%-30s " "Installing package:"
        if ! apt-get install -y "$APT_PACKAGE_NAME"; then
            echo -e "${c1}FAILED${c0}"
            error "Failed to install $APT_PACKAGE_NAME"
            return 1
        fi
    fi
    echo -e "${c2}OK${c0}"

    printf "%-30s " "Verifying package state:"
    if ! dpkg -s "$APT_PACKAGE_NAME" >/dev/null 2>&1; then
        echo -e "${c1}FAILED${c0}"
        error "dpkg -s verification failed for $APT_PACKAGE_NAME"
        return 1
    fi
    if [[ ! -f "$PLUGIN_FILE" ]]; then
        echo -e "${c1}FAILED${c0}"
        error "Plugin file not found at $PLUGIN_FILE"
        return 1
    fi
    echo -e "${c2}OK${c0}"

    success "APT bootstrap installation complete"
    return 0
}

# ============================================================================
# GITHUB API INTEGRATION
# ============================================================================

# Detect which download tool to use
get_download_tool() {
    if command -v curl >/dev/null 2>&1; then
        echo "curl"
    elif command -v wget >/dev/null 2>&1; then
        echo "wget"
    else
        return 1
    fi
}

# Download file using available tool
download_file() {
    local url="$1"
    local output="$2"
    local tool
    tool=$(get_download_tool)

    log "INFO" "Downloading $url to $output using $tool"

    case "$tool" in
        curl)
            curl -fsSL -o "$output" "$url" || return 1
            ;;
        wget)
            wget -q -O "$output" "$url" || return 1
            ;;
        *)
            return 1
            ;;
    esac
}

# Download to stdout
download_stdout() {
    local url="$1"
    local timeout="${2:-5}"  # Default 5 second timeout
    local tool
    tool=$(get_download_tool)

    case "$tool" in
        curl)
            curl -fsSL --connect-timeout "$timeout" --max-time "$((timeout * 2))" "$url" || return 1
            ;;
        wget)
            wget -q -O - --connect-timeout="$timeout" --read-timeout="$((timeout * 2))" "$url" || return 1
            ;;
        *)
            return 1
            ;;
    esac
}

# Fetch GitHub API data
github_api_call() {
    local endpoint="$1"
    local url="https://api.github.com/repos/${GITHUB_REPO}${endpoint}"

    log "INFO" "GitHub API call: $url"

    local response
    response=$(download_stdout "$url" 2>&1) || {
        log "ERROR" "GitHub API call failed: $url"
        return 1
    }

    # Check for rate limiting - only check message field if response lacks expected success fields
    # GitHub success responses have tag_name, assets, etc. Error responses have message field.
    if ! echo "$response" | grep -q '"tag_name"\|"assets"\|"version"'; then
        # This looks like an error response, check for rate limit message
        if echo "$response" | grep -q '"message"'; then
            local message
            message=$(echo "$response" | grep -Po '"message":\s*"\K[^"]+')
            if [[ "$message" == *"rate limit"* ]]; then
                error "GitHub API rate limit exceeded. Please try again later."
                log "ERROR" "GitHub API rate limit exceeded"
                return 1
            fi
        fi
    fi

    echo "$response"
}

# Get latest release from GitHub
get_latest_release() {
    local release_data
    release_data=$(github_api_call "/releases/latest") || {
        error "Failed to fetch latest release from GitHub"
        info "Please check your internet connection and try again"
        return 1
    }

    echo "$release_data"
}

# Get all releases from GitHub
get_all_releases() {
    local releases_data
    releases_data=$(github_api_call "/releases") || {
        error "Failed to fetch releases from GitHub"
        return 1
    }

    echo "$releases_data"
}

normalize_tag_version() {
    local raw_tag="${1:-}"
    local tag

    [[ -n "$raw_tag" ]] || return 1

    tag="${raw_tag#v}"

    # Accept any pre-release suffix (`-alphaN`, `-betaN`, `-rcN`,
    # `-debN`, `-anything`) rather than only `-debN`. Historically this
    # regex was hardcoded to `-deb[0-9]+`, which rejected all
    # alpha/beta releases outright with "Release tag format is invalid;
    # expected vX.Y.Z or vX.Y.Z-debN" and forced admins to fall back to
    # `dpkg -i` on a manually-downloaded .deb (issue #86 comment by
    # RobD68; tracked in #93). The suffix's content is not
    # semantically parsed here, only recognised as valid; the picker
    # still displays the raw tag name for the user to choose.
    if [[ "$tag" =~ ^([0-9]+\.[0-9]+\.[0-9]+)(-[A-Za-z0-9._~+-]+)?$ ]]; then
        echo "${BASH_REMATCH[1]}"
        return 0
    fi

    return 1
}

# Extract version from release data
get_release_version() {
    local release_data="$1"
    local tag_name
    local version

    tag_name=$(echo "$release_data" | grep -Po '"tag_name":\s*"\K[^"]+' || true)

    if ! version=$(normalize_tag_version "$tag_name"); then
        return 1
    fi

    echo "$version"
}

# Check if release is a pre-release
# Returns: "true" if pre-release, "false" otherwise
get_release_prerelease_status() {
    local release_data="$1"
    local prerelease
    prerelease=$(echo "$release_data" | grep -Po '"prerelease":\s*\K(true|false)' | head -1)
    echo "${prerelease:-false}"
}

# Get download URL for plugin file from release
get_plugin_download_url() {
    local release_data="$1"
    local plugin_url

    # Try to find TrueNASPlugin.pm in assets
    # Use sed to extract assets section more reliably than grep -Pzo
    plugin_url=""

    # Check if the asset exists and extract its download URL
    if echo "$release_data" | grep -q '"name":\s*"TrueNASPlugin\.pm"'; then
        # Found the matching asset, extract the browser_download_url from context
        local context_lines
        context_lines=$(echo "$release_data" | grep -A 10 '"name":\s*"TrueNASPlugin\.pm"')
        plugin_url=$(echo "$context_lines" | grep -Po '"browser_download_url":\s*"\K[^"]+' | head -1)
    fi

    if [[ -z "$plugin_url" || "$plugin_url" == "null" ]]; then
        # Fallback to raw GitHub URL
        local tag_name
        tag_name=$(echo "$release_data" | grep -Po '"tag_name":\s*"\K[^"]+')
        plugin_url="https://raw.githubusercontent.com/${GITHUB_REPO}/${tag_name}/TrueNASPlugin.pm"
    fi

    echo "$plugin_url"
}

# Get download URL for the .deb asset in a release, if the release ships one.
# Returns 1 when the release has no package asset (releases before 2.1.21).
get_deb_download_url() {
    local release_data="$1"
    local deb_url

    deb_url=$(echo "$release_data" | \
        grep -Po '"browser_download_url":\s*"\K[^"]*truenas-proxmox-plugin_[^"/]*\.deb(?=")' | head -1)

    if [[ -z "$deb_url" ]]; then
        return 1
    fi
    echo "$deb_url"
}

# Get the SHA256SUMS asset URL for a release, if published.
get_sums_download_url() {
    local release_data="$1"
    echo "$release_data" | \
        grep -Po '"browser_download_url":\s*"\K[^"]*/SHA256SUMS(?=")' | head -1
}

# Verify a downloaded package against the release's SHA256SUMS. Asset names
# use dots ("2.1.24.beta8") while the checksum file uses tildes
# ("2.1.24~beta8"), so match the computed digest instead of the filename.
verify_package_checksum() {
    local package="$1"
    local release_data="$2"
    local sums_url sums_file actual

    if ! sums_url=$(get_sums_download_url "$release_data"); then
        warning "Release publishes no SHA256SUMS; skipping checksum verification"
        return 0
    fi

    # mktemp: $$ is shared by subshells, so concurrent verifications used to
    # overwrite and delete each other's checksum file.
    ensure_install_tmpdir || true
    sums_file=$(mktemp "${INSTALL_TMPDIR:-/tmp}/SHA256SUMS.XXXXXX") || {
        error "Could not create a temporary file for SHA256SUMS"
        return 1
    }
    if ! download_file "$sums_url" "$sums_file" >/dev/null 2>&1 || [[ ! -s "$sums_file" ]]; then
        rm -f "$sums_file"
        error "Could not download SHA256SUMS from $sums_url"
        return 1
    fi

    actual=$(sha256sum "$package" | awk '{print $1}')
    if ! grep -q "^${actual} " "$sums_file"; then
        error "Checksum mismatch for $(basename "$package")"
        error "Digest $actual is not listed in $sums_url"
        rm -f "$sums_file"
        return 1
    fi
    rm -f "$sums_file"
    success "Checksum verified against SHA256SUMS"
    return 0
}

# Compare two semantic versions
# Returns: 0 if equal, 1 if v1 > v2, 2 if v1 < v2
compare_versions() {
    local v1="$1"
    local v2="$2"

    if [[ "$v1" == "$v2" ]]; then
        return 0
    fi

    local IFS=.
    local i ver1=($v1) ver2=($v2)

    # Fill empty positions with zeros
    for ((i=${#ver1[@]}; i<${#ver2[@]}; i++)); do
        ver1[i]=0
    done

    for ((i=0; i<${#ver1[@]}; i++)); do
        if [[ -z ${ver2[i]} ]]; then
            ver2[i]=0
        fi
        if ((10#${ver1[i]} > 10#${ver2[i]})); then
            return 1
        fi
        if ((10#${ver1[i]} < 10#${ver2[i]})); then
            return 2
        fi
    done

    return 0
}

# Check if update is available
# Returns: "version:prerelease" (e.g., "1.1.3:true") if update available, empty otherwise
check_for_updates() {
    local current_version="$1"

    # Source-aware detection (issue #93 sweep, P0): for an APT-managed install
    # the source of truth is the APT candidate, not the GitHub latest release.
    # Comparing against GitHub and then raw-pulling would desync dpkg state.
    # Report an update only when the APT candidate is newer than what is
    # installed (using dpkg's own version ordering).
    local install_source
    install_source=$(get_install_source)
    if [[ "$install_source" == "apt" ]]; then
        local installed_full="" candidate=""
        installed_full=$(dpkg-query -W -f='${Version}' "$APT_PACKAGE_NAME" 2>/dev/null) || true
        candidate=$(get_apt_candidate_version) || true
        if [[ -z "$candidate" || "$candidate" == "none" || "$candidate" == "(none)" ]]; then
            log "INFO" "apt-managed: no APT candidate available; not reporting an update"
            return 1
        fi
        if [[ -n "$installed_full" ]] && dpkg --compare-versions "$installed_full" "lt" "$candidate"; then
            local apt_core=""
            local apt_pre=false
            apt_core=$(printf '%s' "$candidate" | grep -Po '^[0-9]+(\.[0-9]+)*' || true)
            if [[ "$candidate" =~ [-~](alpha|beta|rc)[0-9] ]]; then apt_pre=true; fi
            log "INFO" "apt-managed: update available via APT (installed $installed_full -> candidate $candidate)"
            echo "${apt_core:-$candidate}:${apt_pre}"
            return 0
        fi
        log "INFO" "apt-managed: no APT update available (installed ${installed_full:-unknown}, candidate $candidate)"
        return 1
    fi
    local latest_release
    latest_release=$(get_latest_release) || return 1

    local latest_tag_name
    latest_tag_name=$(echo "$latest_release" | grep -Po '"tag_name":\s*"\K[^"]+' || true)

    local latest_version
    latest_version=$(get_release_version "$latest_release") || {
        log "ERROR" "Failed to parse latest release tag into semantic version"
        return 1
    }

    local is_prerelease
    is_prerelease=$(get_release_prerelease_status "$latest_release")

    log "INFO" "Current version: $current_version, Latest release tag: ${latest_tag_name:-unknown}, Latest semver: $latest_version, Pre-release: $is_prerelease"

    local result=0
    if compare_versions "$current_version" "$latest_version"; then
        result=0
    else
        result=$?
    fi

    if [[ $result -eq 2 ]]; then
        # Current version is older
        echo "${latest_version}:${is_prerelease}"
        return 0
    else
        # Current version is same or newer
        return 1
    fi
}

# Download plugin file with progress
download_plugin() {
    local url="$1"
    local output="$2"
    local show_progress="${3:-true}"

    if [[ "$show_progress" == "true" ]]; then
        info "Downloading plugin from GitHub..."
    fi

    # Create temporary file
    local temp_file="${output}.tmp"

    if download_file "$url" "$temp_file"; then
        mv "$temp_file" "$output"
        log "INFO" "Plugin downloaded successfully to $output"
        return 0
    else
        rm -f "$temp_file"
        log "ERROR" "Failed to download plugin from $url"
        return 1
    fi
}

# ============================================================================
# BACKUP AND ROLLBACK
# ============================================================================

# Create backup of plugin file
backup_plugin() {
    mkdir -p "$BACKUP_DIR"

    if [[ -f "$PLUGIN_FILE" ]]; then
        local timestamp
        timestamp=$(date '+%Y%m%d_%H%M%S')
        local version
        version=$(get_installed_version)
        # Unique per process: two runs in the same second used to collide and
        # one aborted on cp EEXIST. Write to a mktemp file then rename so a
        # reader never sees a partial module and parallel writers never share
        # a temporary path.
        local backup_file="${BACKUP_DIR}/TrueNASPlugin.pm.backup.${version:-unknown}.${timestamp}.$$"
        local backup_tmp
        backup_tmp=$(mktemp "${BACKUP_DIR}/.module-backup.XXXXXX") || {
            error "Failed to create backup temp file"
            return 1
        }

        if ! cp "$PLUGIN_FILE" "$backup_tmp" || ! mv -f "$backup_tmp" "$backup_file"; then
            rm -f "$backup_tmp"
            error "Failed to create backup"
            return 1
        fi

        success "Backup created: $backup_file"
        log "INFO" "Backup created: $backup_file"
    else
        # Degraded state (#105): the module is gone but the package may still
        # be installed, so do not skip the package capture below.
        log "INFO" "No existing plugin module to backup"
    fi

    # Also capture the installed .deb (best-effort) so rollback can reinstall
    # it with dpkg and keep dpkg state consistent. Never blocks the caller.
    backup_installed_deb
    return 0
}

# Capture the currently-installed package's .deb into BACKUP_DIR so a later
# rollback can reinstall it with `dpkg -i` (keeps dpkg state consistent with
# the on-disk plugin, unlike a raw .pm copy). Best-effort: the .deb is only in
# /var/cache/apt/archives until `apt-get clean`, and beta/alpha versions were
# never in the APT repo -- if it can't be found we log and move on (the .pm
# backup remains the fallback). Never blocks the caller.
backup_installed_deb() {
    local version
    version=$(dpkg-query -W -f='${Version}' "$APT_PACKAGE_NAME" 2>/dev/null) || true
    if [[ -z "$version" ]]; then
        return 0
    fi
    local src
    src=$(ls -1 "/var/cache/apt/archives/${APT_PACKAGE_NAME}_${version}"*.deb 2>/dev/null | head -n1)
    if [[ -z "$src" || ! -f "$src" ]]; then
        log "WARNING" "backup_installed_deb: no cached .deb for ${APT_PACKAGE_NAME}_${version}; .pm backup is the rollback fallback"
        return 0
    fi
    local dest
    dest="${BACKUP_DIR}/$(basename "$src")"
    if [[ -f "$dest" ]]; then
        return 0
    fi
    mkdir -p "$BACKUP_DIR"
    # Atomic publish: a rollback reader must never see a partial package.
    local deb_tmp
    deb_tmp=$(mktemp "${BACKUP_DIR}/.deb-backup.XXXXXX") || return 0
    if ! cp "$src" "$deb_tmp" 2>/dev/null || ! mv -f "$deb_tmp" "$dest" 2>/dev/null; then
        rm -f "$deb_tmp" 2>/dev/null
        log "WARNING" "backup_installed_deb: failed to copy $(basename "$src") to $BACKUP_DIR"
        return 0
    fi
    log "INFO" "backup_installed_deb: captured $(basename "$dest") for dpkg-consistent rollback"
    return 0
}

# List available backups
list_backups() {
    if [[ ! -d "$BACKUP_DIR" ]]; then
        return 1
    fi

    find "$BACKUP_DIR" -name "TrueNASPlugin.pm.backup.*" -type f | sort -r
}

# List available package (.deb) backups
list_deb_backups() {
    if [[ ! -d "$BACKUP_DIR" ]]; then
        return 1
    fi

    find "$BACKUP_DIR" -name "${APT_PACKAGE_NAME}_*.deb" -type f | sort -r
}

# Human-readable file size
format_size() {
    local bytes="$1"
    local size

    if [[ "$bytes" -lt 1024 ]]; then
        echo "${bytes}B"
    elif [[ "$bytes" -lt $((1024 * 1024)) ]]; then
        size=$((bytes / 1024))
        echo "${size}KB"
    elif [[ "$bytes" -lt $((1024 * 1024 * 1024)) ]]; then
        size=$((bytes / 1024 / 1024))
        echo "${size}MB"
    else
        size=$((bytes / 1024 / 1024 / 1024))
        echo "${size}GB"
    fi
}

# Calculate backup age in days
backup_age_days() {
    local backup_file="$1"
    local file_time
    local current_time
    local age_seconds

    file_time=$(stat -c %Y "$backup_file" 2>/dev/null || stat -f %m "$backup_file" 2>/dev/null)
    current_time=$(date +%s)
    age_seconds=$((current_time - file_time))
    echo $((age_seconds / 86400))
}

# Format age in human-readable form
format_age() {
    local days="$1"

    if [[ "$days" -eq 0 ]]; then
        echo "Today"
    elif [[ "$days" -eq 1 ]]; then
        echo "1 day ago"
    elif [[ "$days" -lt 30 ]]; then
        echo "${days} days ago"
    elif [[ "$days" -lt 365 ]]; then
        local months=$((days / 30))
        if [[ "$months" -eq 1 ]]; then
            echo "1 month ago"
        else
            echo "${months} months ago"
        fi
    else
        local years=$((days / 365))
        if [[ "$years" -eq 1 ]]; then
            echo "1 year ago"
        else
            echo "${years} years ago"
        fi
    fi
}

# Scan backups and return statistics
scan_backups() {
    local backups
    backups=$(list_backups 2>/dev/null || true)

    if [[ -z "$backups" ]]; then
        echo "0:0:0:0"  # count:total_size:oldest_age:newest_age
        return
    fi

    local count=0
    local total_size=0
    local oldest_age=0
    local newest_age=999999

    while IFS= read -r backup; do
        ((count++))
        local size
        size=$(stat -c %s "$backup" 2>/dev/null || stat -f %z "$backup" 2>/dev/null)
        total_size=$((total_size + size))

        local age
        age=$(backup_age_days "$backup")

        if [[ "$age" -gt "$oldest_age" ]]; then
            oldest_age="$age"
        fi

        if [[ "$age" -lt "$newest_age" ]]; then
            newest_age="$age"
        fi
    done <<< "$backups"

    echo "${count}:${total_size}:${oldest_age}:${newest_age}"
}

# Check if backup cleanup should be offered
should_offer_cleanup() {
    local stats
    stats=$(scan_backups)

    IFS=':' read -r count total_size oldest_age newest_age <<< "$stats"

    # Thresholds (can be customized via env vars)
    local max_backups="${BACKUP_MAX_COUNT:-10}"
    local max_age_days="${BACKUP_MAX_AGE_DAYS:-90}"
    local max_size_mb="${BACKUP_MAX_SIZE_MB:-100}"

    local total_size_mb=$((total_size / 1024 / 1024))

    # Offer cleanup if any threshold is exceeded
    if [[ "$count" -gt "$max_backups" ]] || \
       [[ "$oldest_age" -gt "$max_age_days" ]] || \
       [[ "$total_size_mb" -gt "$max_size_mb" ]]; then
        return 0
    fi

    return 1
}

# ============================================================================
# PLUGIN INSTALLATION
# ============================================================================

# Validate plugin syntax
validate_plugin() {
    local plugin_file="$1"

    info "Validating plugin syntax..."
    if perl -c "$plugin_file" >/dev/null 2>&1; then
        success "Plugin syntax is valid"
        return 0
    else
        error "Plugin syntax validation failed"
        perl -c "$plugin_file" 2>&1 | head -10
        return 1
    fi
}

# Broker enforcement started in 2.1.21~alpha1. Earlier modules also reference
# BROKER_SOCKET_PATH, but they load the broker opportunistically and still run
# standalone, so match the hard failure instead of the constant (issue #133).
plugin_file_requires_broker() {
    local file="$1"
    grep -q 'broker socket missing at' "$file" 2>/dev/null
}

broker_unit_installed() {
    [[ -f /usr/lib/systemd/system/truenas-plugin-broker.service ]]
}

# Shared refusal for any path that would install a broker-era .pm on a node
# without the broker (manual install, rollback, artifact install).
refuse_plugin_without_broker() {
    error "This plugin version requires the truenas-plugin-broker service,"
    error "but the service is not installed on this node."
    error "Install the Debian package instead of copying TrueNASPlugin.pm:"
    error "  apt install /path/to/truenas-proxmox-plugin_<version>_all.deb"
    return 1
}

# Install plugin file
install_plugin_file() {
    local source="$1"
    local backup="${2:-true}"

    # Refuse before the backup: a rejected file must not leave a backup entry
    # for a plugin that was never installed.
    if plugin_file_requires_broker "$source" && ! broker_unit_installed; then
        refuse_plugin_without_broker
        return 1
    fi

    # Create backup if requested and file exists
    if [[ "$backup" == "true" ]]; then
        backup_plugin || {
            error "Backup failed. Installation aborted for safety."
            return 1
        }
    fi

    # Validate plugin before installation
    if ! validate_plugin "$source"; then
        error "Plugin validation failed. Installation aborted."
        return 1
    fi

    # Ensure target directory exists
    local plugin_dir
    plugin_dir="$(dirname "$PLUGIN_FILE")"
    if [[ ! -d "$plugin_dir" ]]; then
        info "Creating plugin directory $plugin_dir..."
        mkdir -p "$plugin_dir" || {
            error "Failed to create plugin directory"
            return 1
        }
    fi

    # Install plugin
    info "Installing plugin to $PLUGIN_FILE..."
    cp "$source" "$PLUGIN_FILE" || {
        error "Failed to copy plugin file"
        return 1
    }

    # Set correct permissions
    chown root:root "$PLUGIN_FILE"
    chmod 644 "$PLUGIN_FILE"

    success "Plugin installed successfully"
    log "INFO" "Plugin installed to $PLUGIN_FILE"
    return 0
}

# Wait for the broker to publish its socket after a package install.
wait_for_broker_socket() {
    local tries="${1:-30}"
    local i
    for ((i = 0; i < tries; i++)); do
        [[ -S /run/truenas-plugin/broker.sock ]] && return 0
        sleep 1
    done
    return 1
}

# Install the Debian package locally, which supplies the plugin module, the
# broker, the LVM filter helper and the systemd unit. apt resolves the
# dependency tree that dpkg alone cannot (issue #133).
install_package_file() {
    local package="$1"
    ensure_install_tmpdir || true
    local install_log="${INSTALL_TMPDIR:-/tmp}/install.log"

    if [[ ! -f "$package" ]]; then
        error "Package file not found: $package"
        return 1
    fi

    # Captures the module when present and the package in every case (#105).
    backup_plugin || {
        error "Backup failed. Installation aborted for safety."
        return 1
    }

    info "Installing package $(basename "$package")..."
    # --reinstall: installing the package version that is already on disk is a
    # no-op for apt, which would leave a hand-copied or deleted module in place
    # while the installer reports success. This is the repair path for #133.
    if ! DEBIAN_FRONTEND=noninteractive \
        apt-get install --reinstall -y --allow-downgrades \
        -o Dpkg::Options::=--force-confdef \
        -o Dpkg::Options::=--force-confold "$package" >"$install_log" 2>&1; then
        warning "apt install failed; retrying with dpkg and dependency repair"
        if ! dpkg -i "$package" >>"$install_log" 2>&1; then
            error "Package installation failed. Last lines of $install_log:"
            tail -n 20 "$install_log" >&2
            return 1
        fi
        if ! DEBIAN_FRONTEND=noninteractive apt-get -f install -y >>"$install_log" 2>&1; then
            error "Dependency repair failed. Last lines of $install_log:"
            tail -n 20 "$install_log" >&2
            return 1
        fi
    fi

    # dpkg-query reports a version for removed and half-configured packages
    # too, so check the state and the file the plugin actually needs.
    local installed_version installed_status
    installed_version=$(dpkg-query -W -f='${Version}' truenas-proxmox-plugin 2>/dev/null || true)
    installed_status=$(dpkg-query -W -f='${Status}' truenas-proxmox-plugin 2>/dev/null || true)
    if [[ "$installed_status" != "install ok installed" ]]; then
        error "truenas-proxmox-plugin is not fully installed (dpkg status: ${installed_status:-unknown})"
        return 1
    fi
    if [[ ! -f "$PLUGIN_FILE" ]]; then
        error "Package installed but $PLUGIN_FILE is missing"
        return 1
    fi
    # A concurrent or previously failed run can leave a different version
    # installed; never report success for the wrong build.
    local expected_version
    expected_version=$(dpkg-deb -f "$package" Version 2>/dev/null || true)
    if [[ -n "$expected_version" && "$installed_version" != "$expected_version" ]]; then
        error "Version mismatch: installed $installed_version, expected $expected_version"
        return 1
    fi
    success "Package installed: truenas-proxmox-plugin $installed_version"

    # The broker is required only by the releases that ship it: 2.1.21 and
    # later. Pre-broker packages are valid installs and must not fail here.
    if dpkg -L truenas-proxmox-plugin 2>/dev/null | grep -q 'truenas-plugin-broker.service'; then
        systemctl enable truenas-plugin-broker >/dev/null 2>&1 || true
        # postinst enabled and started (or try-restarted) the broker. Restart it
        # here only when it is not running, otherwise the socket is torn down
        # while the freshly restarted daemons do their first poll.
        if ! systemctl is-active --quiet truenas-plugin-broker 2>/dev/null; then
            if ! timeout "$SYSTEMCTL_RESTART_TIMEOUT_SECS" systemctl start truenas-plugin-broker 2>/dev/null; then
                error "Failed to start truenas-plugin-broker.service"
                error "Run: systemctl status truenas-plugin-broker"
                return 1
            fi
        fi
        if ! wait_for_broker_socket 30; then
            error "truenas-plugin-broker did not create /run/truenas-plugin/broker.sock"
            return 1
        fi
        success "Broker socket present: /run/truenas-plugin/broker.sock"
    else
        info "This package predates the session broker; no broker service expected"
    fi
    rm -f "$install_log"
    log "INFO" "Package installed: $installed_version"
    return 0
}

# Install either artifact kind without duplicating the caller branches.
install_artifact() {
    local kind="$1"
    local file="$2"

    if [[ "$kind" == "deb" ]]; then
        install_package_file "$file"
    else
        install_plugin_file "$file"
    fi
}

install_artifact_on_remote_node() {
    local kind="$1"
    local node_ip="$2"
    local file="$3"
    local version="$4"
    local release_data="${5:-}"

    if [[ "$kind" == "deb" ]]; then
        install_package_on_remote_node "$node_ip" "$file" "$version" "$release_data"
    else
        install_plugin_on_remote_node "$node_ip" "$file" "$version"
    fi
}

# Bound every local-node `systemctl restart` call (issue #133). Without a
# bound, a wedged systemd job queue leaves the installer waiting until the
# target unit's TimeoutStopSec expires -- 90s on PVE's own units, unbounded
# elsewhere -- which users observe as an indefinite hang on "Restarting
# Proxmox services...". 60s is below PVE's own default so a stuck unit
# surfaces here with a diagnosable error instead of silently waiting out
# systemd's own kill.
SYSTEMCTL_RESTART_TIMEOUT_SECS=60

# True if a deferred pveproxy restart timer is already pending on this host.
# The transient unit is shared by every code path that defers pveproxy
# (postinst, restart_pve_services, the remote one-liners): a second
# `systemd-run --unit=truenas-pveproxy-restart` while the first timer is
# pending FAILS, and the old fallback then restarted pveproxy immediately --
# re-introducing the web-UI terminal drop this deferral exists to prevent.
pveproxy_restart_pending() {
    systemctl is-active --quiet truenas-pveproxy-restart.timer 2>/dev/null
}

# Schedule a deferred (~10s) pveproxy restart unless one is already pending.
# Returns 0 when the restart is covered (timer already pending, newly
# scheduled, or immediate fallback succeeded); 1 only if scheduling AND the
# immediate fallback both failed.
schedule_pveproxy_deferred_restart() {
    if pveproxy_restart_pending; then
        success "pveproxy restart already deferred (~10s, timer pending)"
        return 0
    fi
    # A previously failed transient unit keeps its name in the failed state,
    # and systemd-run then refuses to re-create the unit (rc=1) -- the
    # deferral would silently fall back to an immediate restart (the #60
    # drop). Reset any stale failed state; no-op when the units are clean.
    systemctl reset-failed truenas-pveproxy-restart.timer \
        truenas-pveproxy-restart.service 2>/dev/null || true
    if command -v systemd-run >/dev/null 2>&1; then
        if systemd-run --on-active=10s --unit=truenas-pveproxy-restart \
            systemctl try-restart pveproxy >/dev/null 2>&1; then
            success "pveproxy restart deferred ~10s"
            return 0
        fi
        warning "systemd-run scheduling failed; restarting pveproxy immediately"
    fi
    if timeout "$SYSTEMCTL_RESTART_TIMEOUT_SECS" systemctl restart pveproxy 2>/dev/null; then
        success "Restarted pveproxy"
        return 0
    fi
    local rc=$?
    if [[ "$rc" -eq 124 ]]; then
        error "Timed out restarting pveproxy after ${SYSTEMCTL_RESTART_TIMEOUT_SECS}s; check 'systemctl status pveproxy' and the unit journal"
    else
        error "Failed to restart pveproxy (exit code $rc)"
    fi
    return 1
}

# Deferred pveproxy restart, armed by restart_pve_services and consumed when
# the installer exits (review P2-9): arming the ~10s timer right after an
# install would drop the operator's web-UI terminal while they are still at
# the installer's main menu. Scheduling from the EXIT trap lands the restart
# after the installer has gone, and the pending-timer guard still prevents
# double-scheduling against the package postinst's own timer (issue #60).
PVEPROXY_DEFER_SCHEDULE=false

pveproxy_exit_schedule() {
    [[ "${PVEPROXY_DEFER_SCHEDULE:-false}" == "true" ]] || return 0
    PVEPROXY_DEFER_SCHEDULE=false
    # Best effort at exit: schedule_pveproxy_deferred_restart handles the
    # pending-timer guard, systemd-run scheduling, and the immediate
    # fallback. Output is suppressed; the operator has left the installer.
    schedule_pveproxy_deferred_restart >/dev/null 2>&1 || true
}

# Restart PVE services
#
# Every daemon that loads /usr/share/perl5/PVE/Storage/Custom/TrueNASPlugin.pm
# must restart to pick up new code. pveproxy is handled separately and DEFERRED
# ~10s: it serves the Proxmox web UI, including the xterm.js terminal that
# streams `apt upgrade` output when an operator updates from the UI (issue #60).
# Restarting it synchronously drops that terminal mid-transaction; deferring it
# past the (short) apt transaction keeps the operator's session alive while
# pveproxy still picks up the new plugin without manual action.
# Package installs are restarted by debian/postinst: pvedaemon, pvestatd,
# pvescheduler, the HA daemons, and a deferred pveproxy. The installer only
# verifies the result, so a package install is never restarted twice.
verify_pve_services_running() {
    local failed=false service

    for service in pvedaemon pvestatd pvescheduler; do
        if ! systemctl is-active --quiet "$service" 2>/dev/null; then
            error "$service is not running"
            failed=true
        fi
    done
    [[ "$failed" == "false" ]]
}

restart_pve_services() {
    info "Restarting Proxmox services..."
    # Plugin-loading daemons, restarted immediately. These are core PVE units
    # that exist on every node, so a hard restart + is-active check is safe.
    local services=("pvedaemon" "pvestatd" "pvescheduler")
    local failed=false

    for service in "${services[@]}"; do
        if timeout "$SYSTEMCTL_RESTART_TIMEOUT_SECS" systemctl restart "$service" 2>/dev/null; then
            success "Restarted $service"
        else
            local rc=$?
            if [[ "$rc" -eq 124 ]]; then
                error "Timed out restarting $service after ${SYSTEMCTL_RESTART_TIMEOUT_SECS}s; check 'systemctl status $service' and the unit journal"
            else
                error "Failed to restart $service (exit code $rc)"
            fi
            failed=true
        fi
    done

    # HA units are restarted by the package postinst; keep the raw path at
    # parity. try-restart tolerates nodes where HA is not active.
    systemctl try-restart pve-ha-crm pve-ha-lrm 2>/dev/null || true

    # Defer pveproxy until the installer exits so the ~10s restart does not
    # land while the operator is still at the installer's main menu (review
    # P2-9). A pending timer from the package postinst is detected at exit
    # and NOT re-scheduled: the second systemd-run would fail and the
    # fallback would restart pveproxy immediately -- re-introducing the web-UI
    # terminal drop this deferral exists to prevent (issue #60).
    PVEPROXY_DEFER_SCHEDULE=true
    trap 'pveproxy_exit_schedule; cleanup_all; cleanup_on_error' EXIT
    info "pveproxy restart will be scheduled when the installer exits"

    if [[ "$failed" == "true" ]]; then
        warning "Some services failed to restart. Please check manually."
        return 1
    fi

    # Verify the immediate set is running. pveproxy is intentionally not checked
    # here: it may still be pending its deferred restart.
    sleep 2
    for service in "${services[@]}"; do
        if systemctl is-active --quiet "$service"; then
            success "$service is running"
        else
            error "$service is not running"
            failed=true
        fi
    done

    if [[ "$failed" == "true" ]]; then
        return 1
    fi

    success "All Proxmox services restarted successfully"
    return 0
}

# Install plugin on a remote cluster node
# Args: $1 = node IP, $2 = local plugin file path, $3 = version string (for backup naming)
# Returns: 0 on success, 1 on failure, 2 on success with service restart failure
install_plugin_on_remote_node() {
    local node_ip="$1"
    local plugin_file="$2"
    local version="$3"

    if [[ -z "$node_ip" || ! -f "$plugin_file" ]]; then
        log "ERROR" "Remote installation: Invalid parameters (ip=$node_ip, file=$plugin_file)"
        return 1
    fi

    # A broker-era module copied onto a node without the broker leaves every
    # storage call failing (#133). Refuse before touching the node.
    if plugin_file_requires_broker "$plugin_file"; then
        if ! ssh -n -o ConnectTimeout=10 -o BatchMode=yes "root@${node_ip}" \
            "test -f /usr/lib/systemd/system/truenas-plugin-broker.service" 2>/dev/null; then
            log "ERROR" "Remote installation to $node_ip: broker unit is missing"
            refuse_plugin_without_broker
            echo "This plugin version requires truenas-plugin-broker on $node_ip"
            return 1
        fi
    fi

    local token="$$-$RANDOM$RANDOM"
    local temp_remote="/tmp/TrueNASPlugin.pm.${token}"
    log "INFO" "Starting remote installation to $node_ip (version $version)"

    # Transfer plugin file to remote node
    if ! ssh -o ConnectTimeout=10 -o BatchMode=yes "root@${node_ip}" \
        "cat > ${temp_remote}" < "$plugin_file" 2>/dev/null; then
        log "ERROR" "Remote installation to $node_ip: SSH transfer failed"
        echo "SSH transfer failed"
        return 1
    fi
    local local_hash remote_hash
    local_hash=$(sha256sum "$plugin_file" | awk '{print $1}')
    remote_hash=$(ssh -n "root@${node_ip}" "sha256sum ${temp_remote} 2>/dev/null | awk '{print \$1}'")
    if [[ "$local_hash" != "$remote_hash" ]]; then
        ssh -n "root@${node_ip}" "rm -f ${temp_remote}" 2>/dev/null || true
        log "ERROR" "Remote installation to $node_ip: transfer checksum mismatch"
        echo "Transfer checksum mismatch"
        return 1
    fi
    log "INFO" "Remote installation to $node_ip: File transferred successfully"

    # Validate plugin syntax on remote node
    if ! ssh "root@${node_ip}" "perl -c ${temp_remote}" >/dev/null 2>&1; then
        ssh "root@${node_ip}" "rm -f ${temp_remote}" 2>/dev/null
        log "ERROR" "Remote installation to $node_ip: Syntax validation failed"
        echo "Syntax validation failed"
        return 1
    fi
    log "INFO" "Remote installation to $node_ip: Syntax validation passed"

    # Create backup directory on remote if it doesn't exist
    ssh "root@${node_ip}" "mkdir -p ${BACKUP_DIR}" 2>/dev/null

    # Create backup on remote node (if plugin exists) using remote timestamp
    local backup_result
    backup_result=$(ssh "root@${node_ip}" "
        if [[ -f ${PLUGIN_FILE} ]]; then
            remote_ts=\$(date +%Y%m%d_%H%M%S)
            if cp ${PLUGIN_FILE} ${BACKUP_DIR}/TrueNASPlugin.pm.backup.${version}.\${remote_ts}.${token} 2>&1; then
                echo 'success'
            else
                echo 'failed'
            fi
        else
            echo 'no-plugin'
        fi
    " 2>&1)

    if [[ "$backup_result" == "failed" ]]; then
        log "WARNING" "Remote installation to $node_ip: Backup creation failed (proceeding anyway)"
        echo "Backup creation failed (proceeding anyway)" >&2
    elif [[ "$backup_result" == "success" ]]; then
        log "INFO" "Remote installation to $node_ip: Backup created successfully"
    fi

    # Install plugin on remote node atomically with error handling
    if ! ssh -n "root@${node_ip}" "
        set -e
        # Serialize with package installs on this node.
        exec 8>/var/lock/truenas-plugin-install.lock
        flock -w 120 8 || { echo 'another install is in progress on this node'; exit 1; }
        mkdir -p \$(dirname ${PLUGIN_FILE})
        cp ${temp_remote} ${PLUGIN_FILE}
        chown root:root ${PLUGIN_FILE}
        chmod 644 ${PLUGIN_FILE}
        rm -f ${temp_remote}
    " 2>&1; then
        # Clean up temp file on failure
        ssh "root@${node_ip}" "rm -f ${temp_remote}" 2>/dev/null || true
        log "ERROR" "Remote installation to $node_ip: Installation failed"
        echo "Installation failed"
        return 1
    fi
    log "INFO" "Remote installation to $node_ip: Plugin installed successfully"

    # Restart the plugin-loading daemons immediately; defer pveproxy ~10s so an
    # active web-UI upgrade terminal survives the transaction (issue #60), with
    # an immediate-restart fallback if systemd-run is unavailable. A pending
    # timer from a concurrent flow is detected and NOT re-scheduled (the
    # second systemd-run would fail), and a failed daemon restart is reported
    # (the old `; if` form swallowed its exit status).
    if ! ssh "root@${node_ip}" "
        if ! systemctl restart pvedaemon pvestatd pvescheduler 2>/dev/null; then
            echo 'daemon restart failed'
            exit 1
        fi
        if ! systemctl is-active --quiet truenas-pveproxy-restart.timer 2>/dev/null; then
            if command -v systemd-run >/dev/null 2>&1; then
                systemd-run --on-active=10s --unit=truenas-pveproxy-restart systemctl try-restart pveproxy >/dev/null 2>&1 || \
                    systemctl restart pveproxy 2>/dev/null || { echo 'pveproxy restart failed'; exit 1; }
            else
                systemctl restart pveproxy 2>/dev/null || { echo 'pveproxy restart failed'; exit 1; }
            fi
        fi
    " 2>/dev/null; then
        log "WARNING" "Remote installation to $node_ip: Service restart failed"
        echo "Service restart failed - manual restart required"
        return 2  # Special return code: installed but needs manual service restart
    fi
    log "INFO" "Remote installation to $node_ip: Services restarted successfully"

    return 0
}

# Install the Debian package on a remote node over SSH. Mirrors the .pm
# installer's return codes: 0 on success, 1 on failure, 2 when the package
# installed but the node still needs a manual service restart. The package
# carries the broker, so this is the only supported path from 2.1.21 onward
# (issue #133).
install_package_on_remote_node() {
    local node_ip="$1"
    local package="$2"
    local version="$3"
    local release_data="${4:-}"

    if [[ -z "$node_ip" || ! -f "$package" ]]; then
        log "ERROR" "Remote package installation: Invalid parameters (ip=$node_ip, file=$package)"
        return 1
    fi

    # Verify the release checksum here as well, so the function is safe when
    # called without the caller's precheck.
    if [[ -n "$release_data" ]] && ! verify_package_checksum "$package" "$release_data"; then
        log "ERROR" "Remote package installation to $node_ip: checksum verification failed"
        return 1
    fi

    # Per-call token: $$ is shared by subshells, so two installs launched from
    # one shell used to overwrite each other's remote file.
    local token="$$-$RANDOM$RANDOM"
    local remote_pkg="/tmp/truenas-proxmox-plugin.${token}.deb"
    log "INFO" "Starting remote package installation to $node_ip (version $version)"

    if ! scp -o ConnectTimeout=10 -o BatchMode=yes -q "$package" "root@${node_ip}:${remote_pkg}" 2>/dev/null; then
        log "ERROR" "Remote package installation to $node_ip: transfer failed"
        echo "Transfer failed"
        return 1
    fi

    # scp is reliable, but verify the bytes landed intact before running a
    # root-level package install from them.
    local local_hash remote_hash
    local_hash=$(sha256sum "$package" | awk '{print $1}')
    remote_hash=$(ssh -n "root@${node_ip}" "sha256sum ${remote_pkg} 2>/dev/null | awk '{print \$1}'")
    if [[ "$local_hash" != "$remote_hash" ]]; then
        log "ERROR" "Remote package installation to $node_ip: transfer checksum mismatch"
        echo "Transfer checksum mismatch"
        ssh -n "root@${node_ip}" "rm -f ${remote_pkg}" 2>/dev/null || true
        return 1
    fi

    # Back up the current module so a rollback keeps the previous file. -n so
    # a remote call cannot consume the caller's stdin (issue #133 review).
    ssh -n "root@${node_ip}" "mkdir -p ${BACKUP_DIR} && \
        if [[ -f ${PLUGIN_FILE} ]]; then \
            cp ${PLUGIN_FILE} ${BACKUP_DIR}/TrueNASPlugin.pm.backup.${version}.\$(date +%Y%m%d_%H%M%S).${token}; \
        fi" >/dev/null 2>&1 || true

    local install_output
    if ! install_output=$(ssh -n "root@${node_ip}" "
        set -e
        # Serialize installs per node so two admins starting from different
        # nodes cannot interleave apt/dpkg on this one.
        exec 8>/var/lock/truenas-plugin-install.lock
        flock -w 120 8 || { echo 'another install is in progress on this node'; exit 1; }
        expected=\$(dpkg-deb -f ${remote_pkg} Version 2>/dev/null || true)
        if ! DEBIAN_FRONTEND=noninteractive apt-get install --reinstall -y --allow-downgrades \
            -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
            ${remote_pkg} >/tmp/truenas-plugin-remote-install.log 2>&1; then
            dpkg -i ${remote_pkg} >>/tmp/truenas-plugin-remote-install.log 2>&1 || {
                tail -n 20 /tmp/truenas-plugin-remote-install.log
                rm -f ${remote_pkg}
                exit 1
            }
            DEBIAN_FRONTEND=noninteractive apt-get -f install -y >>/tmp/truenas-plugin-remote-install.log 2>&1 || {
                tail -n 20 /tmp/truenas-plugin-remote-install.log
                rm -f ${remote_pkg}
                exit 1
            }
        fi
        rm -f ${remote_pkg}
        status=\$(dpkg-query -W -f='\${Status}' truenas-proxmox-plugin 2>/dev/null || true)
        installed=\$(dpkg-query -W -f='\${Version}' truenas-proxmox-plugin 2>/dev/null || true)
        [[ \"\$status\" == 'install ok installed' ]] || { echo \"dpkg status: \$status\"; exit 1; }
        [[ -z \"\$expected\" || \"\$installed\" == \"\$expected\" ]] || { echo \"version mismatch: \$installed != \$expected\"; exit 1; }
        [[ -f ${PLUGIN_FILE} ]] || { echo 'plugin file missing'; exit 1; }
        if dpkg -L truenas-proxmox-plugin 2>/dev/null | grep -q 'truenas-plugin-broker.service'; then
            # postinst enabled/started the broker; only start it if inactive.
            systemctl is-active --quiet truenas-plugin-broker || systemctl start truenas-plugin-broker
            for _ in {1..30}; do
                [[ -S /run/truenas-plugin/broker.sock ]] && break
                sleep 1
            done
            [[ -S /run/truenas-plugin/broker.sock ]] || { echo 'broker socket missing'; exit 1; }
        fi
        echo 'package installed'
    " 2>&1); then
        log "ERROR" "Remote package installation to $node_ip failed: $install_output"
        echo "${install_output:-Package installation failed}"
        return 1
    fi
    log "INFO" "Remote package installation to $node_ip: package installed"

    # debian/postinst restarted the PVE daemons for this package install, so
    # verify the result instead of restarting them a second time.
    if ! ssh -n "root@${node_ip}" "
        for svc in pvedaemon pvestatd pvescheduler; do
            systemctl is-active --quiet \$svc || { echo \"\$svc is not running\"; exit 1; }
        done
    " 2>/dev/null; then
        log "WARNING" "Remote package installation to $node_ip: services are not all running"
        echo "Services not all running after package install - manual check required"
        return 2
    fi
    log "INFO" "Remote package installation to $node_ip: services verified"

    return 0
}

# Update the plugin on a remote node through its own APT repo (issue #93
# sweep, P0). Mirrors install_plugin_on_remote_node's return codes: 0 on
# success, 1 on failure, 2 on success with a pending service restart. Refuses
# to raw-pull so the node's dpkg state stays consistent.
install_plugin_on_remote_node_via_apt() {
    local node_ip="$1"
    if [[ -z "$node_ip" ]]; then
        echo "Invalid parameters"
        return 1
    fi
    log "INFO" "Starting remote APT update on $node_ip"
    local remote_out=""
    local rc=0
    remote_out=$(ssh -o ConnectTimeout=10 -o BatchMode=yes "root@${node_ip}" '
        set -e
        pkg="truenas-proxmox-plugin"
        src="/etc/apt/sources.list.d/truenas-proxmox-plugin.sources"
        pmf="/usr/share/perl5/PVE/Storage/Custom/TrueNASPlugin.pm"
        if ! dpkg -s "$pkg" >/dev/null 2>&1; then
            echo "node is not dpkg-managed; refusing raw cluster pull"
            exit 1
        fi
        if [[ ! -f "$src" ]]; then
            echo "no plugin APT source configured on node"
            exit 1
        fi
        apt-get update -qq >/dev/null 2>&1 || true
        if [[ ! -f "$pmf" ]]; then
            apt-get install --reinstall -y "$pkg" >/dev/null 2>&1
        else
            apt-get install --only-upgrade -y "$pkg" >/dev/null 2>&1
        fi
        # Restart the plugin-loading daemons immediately; defer pveproxy ~10s (it
        # serves the web-UI terminal, issue #60), falling back to an immediate
        # restart when systemd-run is absent. A timer pending from the apt
        # postinst in the same transaction is detected and NOT re-scheduled,
        # and a failed daemon restart is reported (the old `|| true` swallowed it).
        daemon_ok=true
        pveproxy_ok=true
        systemctl restart pvedaemon pvestatd pvescheduler >/dev/null 2>&1 || daemon_ok=false
        if ! systemctl is-active --quiet truenas-pveproxy-restart.timer 2>/dev/null; then
            if command -v systemd-run >/dev/null 2>&1; then
                systemd-run --on-active=10s --unit=truenas-pveproxy-restart \
                    systemctl try-restart pveproxy >/dev/null 2>&1 || \
                    systemctl restart pveproxy >/dev/null 2>&1 || pveproxy_ok=false
            else
                systemctl restart pveproxy >/dev/null 2>&1 || pveproxy_ok=false
            fi
        fi
        if [ "$daemon_ok" = "false" ] || [ "$pveproxy_ok" = "false" ]; then
            echo "updated; service restart required"
            exit 2
        fi
        echo "updated via apt"
    ' 2>&1) || rc=$?
    if [[ $rc -eq 0 ]]; then
        log "INFO" "Remote APT update on $node_ip: success"
        return 0
    fi
    if [[ $rc -eq 2 ]]; then
        log "WARNING" "Remote APT update on $node_ip: installed, service restart required"
        return 2
    fi
    log "ERROR" "Remote APT update on $node_ip failed: ${remote_out:-rc=$rc}"
    echo "${remote_out:-APT update failed (rc=$rc)}"
    return 1
}

# Display cluster installation summary
# Args: arrays successful_nodes, failed_nodes, failure_reasons
show_cluster_install_summary() {
    local total=$((${#successful_nodes[@]} + ${#failed_nodes[@]}))

    echo
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    if [[ ${#successful_nodes[@]} -gt 0 ]]; then
        success "Successfully updated ${#successful_nodes[@]} of $total nodes:"
        for node in "${successful_nodes[@]}"; do
            echo "  ${c3}✓${c0} $node"
        done
    fi

    if [[ ${#failed_nodes[@]} -gt 0 ]]; then
        echo
        warning "Failed to update ${#failed_nodes[@]} nodes:"
        for i in "${!failed_nodes[@]}"; do
            echo "  ${c5}✗${c0} ${failed_nodes[$i]}: ${failure_reasons[$i]}"
        done
    fi

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# Perform cluster-wide installation
# Args: $1 = version (e.g., "latest" or "1.0.7")
# Returns: 0 if any nodes succeeded, 1 if all failed
perform_cluster_wide_installation() {
    local version="${1:-latest}"
    local include_local="${2:-true}"

    clear_screen
    print_banner
    print_header "Installing TrueNAS Plugin (Cluster-Wide)"

    # Check for non-interactive mode
    if [[ "$NON_INTERACTIVE" == "true" ]]; then
        error "Cluster-wide installation requires interactive mode"
        info "In non-interactive mode, the installer only updates the local node"
        return 1
    fi

    # Validate cluster and SSH connectivity
    if ! is_cluster_node; then
        error "This is not a cluster node"
        info "Cluster-wide installation is only available for clustered nodes"
        return 1
    fi

    # Get remote nodes
    local -a remote_nodes
    mapfile -t remote_nodes < <(get_remote_cluster_nodes)

    if [[ ${#remote_nodes[@]} -eq 0 ]]; then
        warning "No remote cluster nodes found"
        info "Falling back to local installation only"
        perform_installation "$version"
        return $?
    fi

    # Show cluster information
    local current_node
    current_node=$(get_current_node_name)
    info "Current node: $current_node"
    info "Remote nodes: ${#remote_nodes[@]}"
    for node_info in "${remote_nodes[@]}"; do
        local node_name="${node_info%%:*}"
        local node_ip="${node_info##*:}"
        echo "  • $node_name ($node_ip)"
    done
    echo

    # Validate SSH connectivity
    declare -a ssh_reachable_nodes
    declare -a ssh_unreachable_nodes

    if ! validate_cluster_ssh; then
        echo
        read -rp "Continue with only reachable nodes? [y/N]: " continue_choice
        if [[ ! "$continue_choice" =~ ^[Yy] ]]; then
            info "Cluster installation cancelled"
            return 1
        fi
        # Update remote_nodes to only include reachable ones
        remote_nodes=("${ssh_reachable_nodes[@]}")
    fi

    # Confirmation prompt before proceeding
    echo
    warning "This will install/update the TrueNAS plugin on all cluster nodes"
    info "Total nodes to update: $((${#remote_nodes[@]} + 1)) (1 local + ${#remote_nodes[@]} remote)"
    echo
    read -rp "Do you want to proceed? [y/N]: " confirm_choice
    if [[ ! "$confirm_choice" =~ ^[Yy] ]]; then
        info "Cluster installation cancelled"
        return 1
    fi

    # Source-aware routing (issue #93 sweep, P0): an APT-managed cluster node
    # updates every node through the plugin's APT repo (local + remote), never
    # a raw-file pull, so dpkg state stays consistent cluster-wide. The raw
    # GitHub path below is left intact for dpkg-only / raw installs and for
    # specific-version installs.
    if [[ "$version" == "latest" ]] && [[ "$(get_install_source)" == "apt" ]]; then
        info "This node is APT-managed; updating all nodes through the plugin APT repo"

        local -a successful_nodes=()
        local -a failed_nodes=()
        local -a failure_reasons=()

        # Local node via APT
        if [[ "$include_local" == "true" ]]; then
            echo
            info "Updating local node ($current_node) via APT..."
            if apt_bootstrap_install; then
                if verify_pve_services_running; then
                    successful_nodes+=("$current_node")
                else
                    warning "Local node updated but services may need manual restart"
                    successful_nodes+=("$current_node (services need restart)")
                fi
            else
                error "Local node APT update failed"
                failed_nodes+=("$current_node")
                failure_reasons+=("APT update failed")
            fi
        fi

        # Remote nodes via their own APT repo
        echo
        info "Updating remote cluster nodes via APT..."
        echo
        local apt_total=${#remote_nodes[@]}
        local apt_current=0
        local apt_msg=""
        local apt_rc=0
        for node_info in "${remote_nodes[@]}"; do
            apt_current=$((apt_current + 1))
            local apt_node_name="${node_info%%:*}"
            local apt_node_ip="${node_info##*:}"
            printf "[%d/%d] %s (%s): " "$apt_current" "$apt_total" "$apt_node_name" "$apt_node_ip"
            start_spinner
            apt_rc=0
            apt_msg=$(install_plugin_on_remote_node_via_apt "$apt_node_ip" 2>&1) || apt_rc=$?
            stop_spinner
            if [[ $apt_rc -eq 0 ]]; then
                printf "\r[%d/%d] %s (%s): ${c3}✓ Success${c0}\n" "$apt_current" "$apt_total" "$apt_node_name" "$apt_node_ip"
                successful_nodes+=("$apt_node_name")
            elif [[ $apt_rc -eq 2 ]]; then
                printf "\r[%d/%d] %s (%s): ${c4}⚠ Success (restart needed)${c0}\n" "$apt_current" "$apt_total" "$apt_node_name" "$apt_node_ip"
                successful_nodes+=("$apt_node_name (services need restart)")
            else
                printf "\r[%d/%d] %s (%s): ${c5}✗ Failed${c0}\n" "$apt_current" "$apt_total" "$apt_node_name" "$apt_node_ip"
                failed_nodes+=("$apt_node_name")
                failure_reasons+=("${apt_msg:-APT update failed}")
            fi
        done

        show_cluster_install_summary
        echo
        if [[ ${#successful_nodes[@]} -gt 0 ]]; then
            success "Cluster-wide APT update completed"
            if [[ "$include_local" == "true" ]]; then
                show_next_steps
            fi
            return 0
        else
            error "All cluster nodes failed to update via APT"
            return 1
        fi
    fi

    # Download plugin from GitHub
    info "Fetching release from GitHub..."
    local release_data
    if [[ "$version" == "latest" ]]; then
        release_data=$(get_latest_release) || return 1
    else
        release_data=$(github_api_call "/releases/tags/v${version}") || {
            error "Version $version not found"
            return 1
        }
    fi

    local install_version
    install_version=$(get_release_version "$release_data") || {
        error "Release tag format is invalid; expected vX.Y.Z (optionally with a -prerelease suffix)"
        return 1
    }
    info "Installing version: $install_version"

    # Check if this is a pre-release and warn user
    local is_prerelease
    is_prerelease=$(get_release_prerelease_status "$release_data")
    if [[ "$is_prerelease" == "true" ]]; then
        echo
        warning "⚠️  This is a PRE-RELEASE version"
        info "Pre-release versions may contain bugs and are not recommended for production use"
        echo
        read -rp "Do you want to continue with cluster-wide installation? [y/N]: " confirm
        if [[ ! "$confirm" =~ ^[Yy] ]]; then
            info "Installation cancelled"
            return 1
        fi
    fi

    local artifact_kind="pm"
    local download_url
    if download_url=$(get_deb_download_url "$release_data"); then
        artifact_kind="deb"
    else
        download_url=$(get_plugin_download_url "$release_data")
    fi

    ensure_install_tmpdir || true
    local temp_file
    if [[ "$artifact_kind" == "deb" ]]; then
        temp_file="${INSTALL_TMPDIR:-/tmp}/artifact.deb"
    else
        temp_file="${INSTALL_TMPDIR:-/tmp}/artifact.pm"
    fi
    if ! download_plugin "$download_url" "$temp_file"; then
        error "Failed to download ${artifact_kind} artifact"
        rm -f "$temp_file"
        return 1
    fi

    if [[ "$artifact_kind" == "deb" ]] && ! verify_package_checksum "$temp_file" "$release_data"; then
        rm -f "$temp_file"
        return 1
    fi

    # Initialize arrays for tracking installation results
    declare -a successful_nodes=()
    declare -a failed_nodes=()
    declare -a failure_reasons=()

    # Install on local node first if requested
    if [[ "$include_local" == "true" ]]; then
        echo
        info "Installing on local node ($current_node)..."

        if install_artifact "$artifact_kind" "$temp_file"; then
            # Package postinst owns the restart; raw installs keep it here.
            if [[ "$artifact_kind" == "deb" ]]; then
                if verify_pve_services_running; then
                    success "Local node installation completed"
                    successful_nodes+=("$current_node")
                else
                    warning "Local node installed but services may need manual restart"
                    successful_nodes+=("$current_node (services need restart)")
                fi
            elif restart_pve_services; then
                success "Local node installation completed"
                successful_nodes+=("$current_node")
            else
                warning "Local node installed but services may need manual restart"
                successful_nodes+=("$current_node (services need restart)")
            fi
        else
            error "Local node installation failed"
            rm -f "$temp_file"
            return 1
        fi
    fi

    # Install on remote nodes
    echo
    info "Installing on remote cluster nodes..."
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo

    local total_nodes=${#remote_nodes[@]}
    local current=0

    for node_info in "${remote_nodes[@]}"; do
        ((current++))
        local node_name="${node_info%%:*}"
        local node_ip="${node_info##*:}"

        printf "[%d/%d] %s (%s): " "$current" "$total_nodes" "$node_name" "$node_ip"
        start_spinner

        local error_msg
        error_msg=$(install_artifact_on_remote_node "$artifact_kind" "$node_ip" "$temp_file" "$install_version" "$release_data" 2>&1)
        local result=$?

        stop_spinner
        if [[ $result -eq 0 ]]; then
            printf "\r[%d/%d] %s (%s): ${c3}✓ Success${c0}\n" "$current" "$total_nodes" "$node_name" "$node_ip"
            successful_nodes+=("$node_name")
        elif [[ $result -eq 2 ]]; then
            printf "\r[%d/%d] %s (%s): ${c4}⚠ Success (restart needed)${c0}\n" "$current" "$total_nodes" "$node_name" "$node_ip"
            successful_nodes+=("$node_name (services need restart)")
        else
            printf "\r[%d/%d] %s (%s): ${c5}✗ Failed${c0}\n" "$current" "$total_nodes" "$node_name" "$node_ip"
            failed_nodes+=("$node_name")
            failure_reasons+=("${error_msg:-Unknown error}")
        fi
    done

    rm -f "$temp_file"

    # Show summary
    show_cluster_install_summary

    # Offer retry for failed nodes
    if [[ ${#failed_nodes[@]} -gt 0 ]]; then
        echo
        read -rp "Retry failed nodes? [y/N]: " retry_choice
        if [[ "$retry_choice" =~ ^[Yy] ]]; then
            info "Waiting 5 seconds before retry..."
            sleep 5

            # Download plugin again for retry
            ensure_install_tmpdir || true
            local retry_temp
            if [[ "$artifact_kind" == "deb" ]]; then
                retry_temp="${INSTALL_TMPDIR:-/tmp}/retry.deb"
            else
                retry_temp="${INSTALL_TMPDIR:-/tmp}/retry.pm"
            fi
            local retry_ready="false"
            if download_plugin "$download_url" "$retry_temp"; then
                if [[ "$artifact_kind" == "deb" ]] && \
                   ! verify_package_checksum "$retry_temp" "$release_data"; then
                    error "Retry download failed checksum verification"
                    rm -f "$retry_temp"
                else
                    retry_ready="true"
                fi
            fi
            if [[ "$retry_ready" == "true" ]]; then
                echo
                info "Retrying failed nodes..."
                echo

                declare -a retry_successful=()
                declare -a retry_failed=()
                declare -a retry_reasons=()

                for i in "${!failed_nodes[@]}"; do
                    local node_name="${failed_nodes[$i]}"

                    # Find node IP from original list
                    local node_ip=""
                    for node_info in "${remote_nodes[@]}"; do
                        if [[ "${node_info%%:*}" == "$node_name" ]]; then
                            node_ip="${node_info##*:}"
                            break
                        fi
                    done

                    if [[ -z "$node_ip" ]]; then
                        continue
                    fi

                    printf "  %s (%s): " "$node_name" "$node_ip"

                    local retry_error
                    retry_error=$(install_artifact_on_remote_node "$artifact_kind" "$node_ip" "$retry_temp" "$install_version" "$release_data" 2>&1)
                    local retry_result=$?

                    if [[ $retry_result -eq 0 ]]; then
                        echo "${c3}✓ Success${c0}"
                        retry_successful+=("$node_name")
                        # Move from failed to successful
                        successful_nodes+=("$node_name")
                    elif [[ $retry_result -eq 2 ]]; then
                        echo "${c4}⚠ Success (restart needed)${c0}"
                        retry_successful+=("$node_name (services need restart)")
                        successful_nodes+=("$node_name (services need restart)")
                    else
                        echo "${c5}✗ Failed${c0}"
                        retry_failed+=("$node_name")
                        retry_reasons+=("${retry_error:-Unknown error}")
                    fi
                done

                rm -f "$retry_temp"

                # Update failed lists
                failed_nodes=("${retry_failed[@]}")
                failure_reasons=("${retry_reasons[@]}")

                # Show updated summary
                show_cluster_install_summary
            fi
        fi
    fi

    echo

    if [[ ${#successful_nodes[@]} -gt 0 ]]; then
        success "Cluster-wide installation completed"

        if [[ "$include_local" == "true" ]]; then
            show_next_steps
        fi

        return 0
    else
        error "All cluster nodes failed to update"
        return 1
    fi
}

# Full installation workflow
perform_installation() {
    local version="${1:-latest}"

    clear_screen
    print_banner
    print_header "Installing TrueNAS Plugin"

    # Source-aware routing (issue #93 sweep, P0): an APT-managed install
    # updates through the plugin's APT repo so dpkg state and the .pm file
    # stay in lockstep. A raw-file GitHub pull here would leave dpkg reporting
    # the old version while the file becomes a newer build — a mixed state the
    # next `apt-get upgrade` may clobber.
    local install_source
    install_source=$(get_install_source)
    if [[ "$install_source" == "apt" ]] && [[ "$version" == "latest" ]]; then
        info "Plugin is APT-managed; updating via the plugin APT repo (not a raw-file pull)"
        # Only bootstrap+restart when the APT candidate is actually newer than the
        # installed version. Otherwise a no-op "update" would still run apt, restart
        # pvedaemon/pveproxy, and claim an update happened.
        local installed_full apt_candidate
        installed_full=$(dpkg-query -W -f='${Version}' "$APT_PACKAGE_NAME" 2>/dev/null) || true
        apt_candidate=$(get_apt_candidate_version) || true
        if [[ -z "$installed_full" || -z "$apt_candidate" || "$apt_candidate" == "none" || "$apt_candidate" == "(none)" ]] \
            || ! dpkg --compare-versions "$installed_full" "lt" "$apt_candidate"; then
            echo
            info "TrueNAS Plugin is already up to date (v${installed_full:-unknown}; APT candidate: ${apt_candidate:-none})"
            return 0
        fi
        if ! apt_bootstrap_install; then
            error "APT update failed"
            return 1
        fi
        # debian/postinst restarted the PVE daemons; verify instead of a
        # second restart (the old call double-restarted every APT update).
        if ! verify_pve_services_running; then
            warning "Plugin updated but some PVE services are not running"
            warning "Check: systemctl status pvedaemon pvestatd pvescheduler"
        fi
        local updated_version
        updated_version=$(get_installed_version) || updated_version="unknown"
        echo
        success "TrueNAS Plugin v${updated_version} updated via APT!"
        if is_cluster_node; then
            show_cluster_warning
        fi
        show_next_steps
        return 0
    fi

    # Get release information
    local release_data
    if [[ "$version" == "latest" ]]; then
        info "Fetching latest release from GitHub..."
        release_data=$(get_latest_release) || return 1
    else
        info "Fetching release $version from GitHub..."
        release_data=$(github_api_call "/releases/tags/v${version}") || {
            error "Version $version not found"
            return 1
        }
    fi

    local install_version
    install_version=$(get_release_version "$release_data") || {
        error "Release tag format is invalid; expected vX.Y.Z (optionally with a -prerelease suffix)"
        return 1
    }
    info "Installing version: $install_version"

    # Check if this is a pre-release and warn user
    local is_prerelease
    is_prerelease=$(get_release_prerelease_status "$release_data")
    if [[ "$is_prerelease" == "true" ]] && [[ "$NON_INTERACTIVE" != "true" ]]; then
        echo
        warning "⚠️  This is a PRE-RELEASE version"
        info "Pre-release versions may contain bugs and are not recommended for production use"
        echo
        read -rp "Do you want to continue? [y/N]: " confirm
        if [[ ! "$confirm" =~ ^[Yy] ]]; then
            info "Installation cancelled"
            return 1
        fi
    fi

    # Prefer the package: it carries the broker that releases from 2.1.21
    # onward require (issue #133).
    local artifact_kind="pm"
    local download_url
    if download_url=$(get_deb_download_url "$release_data"); then
        artifact_kind="deb"
    else
        download_url=$(get_plugin_download_url "$release_data")
    fi
    info "Download URL: $download_url"

    # Download to temporary location
    ensure_install_tmpdir || true
    local temp_file
    if [[ "$artifact_kind" == "deb" ]]; then
        temp_file="${INSTALL_TMPDIR:-/tmp}/artifact.deb"
    else
        temp_file="${INSTALL_TMPDIR:-/tmp}/artifact.pm"
    fi
    if ! download_plugin "$download_url" "$temp_file"; then
        error "Failed to download ${artifact_kind} artifact"
        rm -f "$temp_file"
        return 1
    fi

    if [[ "$artifact_kind" == "deb" ]] && ! verify_package_checksum "$temp_file" "$release_data"; then
        rm -f "$temp_file"
        return 1
    fi

    # Install the plugin
    if ! install_artifact "$artifact_kind" "$temp_file"; then
        error "Installation failed"
        rm -f "$temp_file"
        return 1
    fi

    rm -f "$temp_file"

    # Restart scope: debian/postinst already restarted the PVE daemons for a
    # package install, so verify instead of restarting them a second time.
    # A raw .pm install has no postinst and keeps the installer restart.
    if [[ "$artifact_kind" == "deb" ]]; then
        if ! verify_pve_services_running; then
            warning "Plugin installed but some PVE services are not running"
            warning "Check: systemctl status pvedaemon pvestatd pvescheduler"
        fi
    elif ! restart_pve_services; then
        warning "Plugin installed but services may need manual restart"
    fi

    echo
    success "TrueNAS Plugin v${install_version} installed successfully!"

    # Show cluster warning if applicable
    if is_cluster_node; then
        show_cluster_warning
    fi

    # Show next steps
    show_next_steps

    return 0
}

# Display next steps and helpful information
show_next_steps() {
    echo
    info "Next steps:"
    echo "  1. Configure TrueNAS storage (if not done yet)"
    echo "  2. Run health check to verify connectivity"
    echo "  3. Create test VM to validate storage"
    echo
    info "Useful commands:"
    echo "  • Check storage status:    pvesm status"
    echo "  • List TrueNAS storage:    pvesm list <storage-name>"
    echo "  • Check iSCSI sessions:    iscsiadm -m session"
    echo
    info "Documentation:"
    echo "  • GitHub: https://github.com/${GITHUB_REPO}"
    echo "  • Wiki: https://github.com/${GITHUB_REPO}/wiki"
    echo
    info "Example: Create a test VM"
    echo "  qm create 999 --name test-vm --memory 2048 --net0 virtio,bridge=vmbr0"
    echo "  qm set 999 --scsi0 <storage-name>:10"
    echo "  qm start 999"
    echo
}

# ============================================================================
# INTERACTIVE MENU SYSTEM
# ============================================================================

# Display menu and get user choice
show_menu() {
    local title="$1"
    shift
    local options=("$@")

    printf '\n%b\n' "${c6}${c8}${title}${c0}"
    printf '%b\n\n' "${c6}$(printf '%*s' ${#title} '' | tr ' ' '-')${c0}"

    local i=1
    for option in "${options[@]}"; do
        printf '  %b%s%b %s\n' "${c6}" "$i)" "${c0}" "$option"
        ((i++))
    done
    printf '  %b%s%b %s\n\n' "${c3}" "0)" "${c0}" "Exit"
}

# Read user menu choice
read_choice() {
    local max="$1"
    local choice

    while true; do
        read -rp "Enter choice [0-${max}]: " choice
        if [[ "$choice" =~ ^[0-9]+$ ]] && [[ "$choice" -ge 0 ]] && [[ "$choice" -le "$max" ]]; then
            echo "$choice"
            return 0
        else
            # Move cursor up, clear to end of screen, show error, then re-prompt
            printf "\033[1A\033[J"
            echo ""
            echo "  ${c5}✗${c0} Invalid choice. Please enter a number between 0 and $max"
            echo ""
        fi
    done
}

# Main menu for when plugin is not installed
menu_not_installed() {
    while true; do
        # Clear screen and show banner
        clear_screen
        print_banner

        # Check if backups exist
        local backups
        backups=$( { list_backups 2>/dev/null || true; } | wc -l )
        local has_backups=false
        if [[ "$backups" -gt 0 ]]; then
            has_backups=true
        fi

        # The Debian package ships the plugin module, SCRAM library, broker,
        # LVM filter helper and systemd unit, so it is the primary path. The
        # GitHub entry installs the release .deb asset, not a bare .pm.
        local menu_options=("Install Debian package via APT (recommended)" "Install latest release (Debian package)" "Install specific version" "View available versions")
        local max_choice=4

        # Add cluster-wide option if in a cluster
        local cluster_option_position=0
        if is_cluster_node; then
            menu_options+=("Install latest release on all cluster nodes (Debian package)")
            max_choice=5
            cluster_option_position=5
        fi

        if [[ "$has_backups" = true ]]; then
            menu_options+=("Restore from backup ($backups available)")
            max_choice=$((max_choice + 1))
        fi

        # Check if backup cleanup should be offered
        local should_manage_backups=false
        if should_offer_cleanup; then
            should_manage_backups=true
            menu_options+=("Manage backups")
            max_choice=$((max_choice + 1))
        fi

        show_menu "TrueNAS Plugin - Not Installed" "${menu_options[@]}"

        local choice
        choice=$(read_choice "$max_choice")

        case $choice in
            0)
                info "Exiting installer"
                exit $EXIT_SUCCESS
                ;;
            1)
                if apt_bootstrap_install; then
                    if [[ "$NON_INTERACTIVE" != "true" ]]; then
                        echo
                        read -rp "Would you like to configure storage now? [y/N]: " response
                        if [[ "$response" =~ ^[Yy] ]]; then
                            menu_configure_storage
                            echo
                            read -rp "Would you like to run a health check now? [y/N]: " hc_response
                            if [[ "$hc_response" =~ ^[Yy] ]]; then
                                echo
                                menu_health_check
                            fi
                        fi
                    fi
                    read -rp "Press Enter to return to main menu..."
                    return 0
                else
                    read -rp "Press Enter to return to main menu..."
                fi
                ;;
            2)
                if perform_installation "latest"; then
                    # Prompt to configure storage after successful installation
                    if [[ "$NON_INTERACTIVE" != "true" ]]; then
                        echo
                        read -rp "Would you like to configure storage now? [y/N]: " response
                        if [[ "$response" =~ ^[Yy] ]]; then
                            menu_configure_storage
                            # Offer health check after configuration
                            echo
                            read -rp "Would you like to run a health check now? [y/N]: " hc_response
                            if [[ "$hc_response" =~ ^[Yy] ]]; then
                                echo
                                menu_health_check
                            fi
                        fi
                    fi
                    read -rp "Press Enter to return to main menu..."
                    # After successful installation, break out to re-detect state
                    return 0
                else
                    read -rp "Press Enter to return to main menu..."
                fi
                ;;
            3)
                if menu_install_specific_version; then
                    # After successful installation, break out to re-detect state
                    return 0
                fi
                read -rp "Press Enter to return to main menu..."
                ;;
            4)
                menu_view_versions
                ;;
            5)
                # Check if this is cluster-wide option or backup/manage option
                if [[ "$cluster_option_position" -eq 5 ]]; then
                    # Cluster-wide installation
                    if perform_cluster_wide_installation "latest"; then
                        read -rp "Press Enter to return to main menu..."
                        return 0
                    else
                        read -rp "Press Enter to return to main menu..."
                    fi
                elif [[ "$has_backups" = true ]]; then
                    menu_rollback
                elif [[ "$should_manage_backups" = true ]]; then
                    menu_manage_backups
                else
                    error "Invalid choice"
                fi
                ;;
            6)
                if [[ "$has_backups" = true ]]; then
                    menu_rollback
                elif [[ "$should_manage_backups" = true ]]; then
                    menu_manage_backups
                else
                    error "Invalid choice"
                fi
                ;;
            7)
                if [[ "$should_manage_backups" = true ]]; then
                    menu_manage_backups
                else
                    error "Invalid choice"
                fi
                ;;
        esac
    done
}

# Sub-menu for choosing update target (local or cluster-wide)
menu_update_choice() {
    local current_version="$1"

    clear_screen
    print_banner
    echo

    # Build menu options
    local -a menu_items=("Update this node only")
    local max_choice=1

    # Add cluster-wide option if in a cluster
    if is_cluster_node; then
        menu_items+=("Update all cluster nodes")
        max_choice=2
    fi

    show_menu "Select update target" "${menu_items[@]}"

    local choice
    choice=$(read_choice "$max_choice")

    case $choice in
        0)
            return 0
            ;;
        1)
            # Update local node only
            if perform_installation "latest"; then
                # Offer to run health check after successful update
                if [[ "$NON_INTERACTIVE" != "true" ]]; then
                    echo
                    read -rp "Would you like to run a health check now? [y/N]: " response
                    if [[ "$response" =~ ^[Yy] ]]; then
                        echo
                        menu_health_check
                    fi
                fi
                return 0
            else
                return 1
            fi
            ;;
        2)
            # Update all cluster nodes
            if is_cluster_node; then
                if perform_cluster_wide_installation "latest"; then
                    return 0
                else
                    return 1
                fi
            else
                error "Not running in a cluster"
                return 1
            fi
            ;;
    esac
}

# Main menu for when plugin is installed
menu_installed() {
    local current_version="$1"

    while true; do
        # Refresh current version in case it was updated
        local latest_installed_version
        latest_installed_version=$(get_installed_version)
        if [[ -n "$latest_installed_version" ]]; then
            current_version="$latest_installed_version"
        fi

        # Clear screen and show banner
        clear_screen
        print_banner

        # Check if current version is a pre-release
        local current_prerelease_tag=""
        local current_is_prerelease
        current_is_prerelease=$(get_installed_prerelease_status "$current_version" 2>/dev/null)
        if [[ "$current_is_prerelease" == "true" ]]; then
            current_prerelease_tag=" ${c3}(Pre-Release)${c0}"
        fi

        # Check for updates
        local update_notice=""
        local update_info
        if update_info=$(check_for_updates "$current_version" 2>/dev/null); then
            local latest_version="${update_info%%:*}"
            local latest_prerelease="${update_info##*:}"
            local prerelease_tag=""

            if [[ "$latest_prerelease" == "true" ]]; then
                prerelease_tag=" ${c3}(Pre-Release)${c0}"
            fi

            update_notice=" (Update available: v${latest_version}${prerelease_tag})"
        fi

        # Check if backup cleanup should be offered
        local should_manage_backups=false
        if should_offer_cleanup; then
            should_manage_backups=true
        fi

        # Build menu dynamically
        local -a menu_items=("Update plugin (Debian package)" "Install specific release" "Configure storage" "Diagnostics" "Rollback to backup")
        local max_choice=5

        if [[ "$should_manage_backups" = true ]]; then
            menu_items+=("Manage backups")
            max_choice=$((max_choice + 1))
        fi

        menu_items+=("Uninstall plugin")
        max_choice=$((max_choice + 1))

        show_menu "TrueNAS Plugin v${current_version}${current_prerelease_tag} - Installed${update_notice}" "${menu_items[@]}"

        local choice
        choice=$(read_choice "$max_choice")

        case $choice in
            0)
                info "Exiting installer"
                exit $EXIT_SUCCESS
                ;;
            1)
                # Update plugin (shows sub-menu for local vs cluster)
                menu_update_choice "$current_version"
                read -rp "Press Enter to return to main menu..."
                ;;
            2)
                # Install specific version
                menu_install_specific_version
                ;;
            3)
                # Configure storage
                menu_configure_storage
                ;;
            4)
                # Diagnostics
                menu_diagnostics
                ;;
            5)
                # Rollback to backup
                menu_rollback
                ;;
            6)
                # Manage backups OR Uninstall (depends on should_manage_backups)
                if [[ "$should_manage_backups" = true ]]; then
                    menu_manage_backups
                else
                    menu_uninstall
                    read -rp "Press Enter to return to main menu..."
                    return 0
                fi
                ;;
            7)
                # Uninstall plugin (when manage backups is also present)
                menu_uninstall
                read -rp "Press Enter to return to main menu..."
                return 0
                ;;
        esac
    done
}

# Menu: Diagnostics
menu_diagnostics() {
    while true; do
        clear_screen
        print_banner
        echo

        show_menu "Select diagnostic action" \
            "Run health check" \
            "Create diagnostics bundle" \
            "Cleanup orphaned resources" \
            "Run plugin function test"

        local choice
        local raw_choice

        # Read choice
        while true; do
            read -rp "Enter choice [0-4]: " raw_choice

            if [[ "$raw_choice" =~ ^[0-9]+$ ]] && [[ "$raw_choice" -ge 0 ]] && [[ "$raw_choice" -le 4 ]]; then
                choice="$raw_choice"
                break
            else
                # Move cursor up, clear to end of screen, show error, then re-prompt
                printf "\\033[1A\\033[J"
                echo ""
                echo "  ${c5}✗${c0} Invalid choice. Please enter a number between 0 and 4"
                echo ""
            fi
        done

        case $choice in
            0)
                return 0
                ;;
            1)
                # Run health check
                menu_health_check
                read -rp "Press Enter to return to diagnostics menu..."
                ;;
            2)
                # Create diagnostics bundle
                menu_create_diagnostics_bundle
                read -rp "Press Enter to return to diagnostics menu..."
                ;;
            3)
                # Cleanup orphans
                menu_cleanup_orphans
                read -rp "Press Enter to return to diagnostics menu..."
                ;;
            4)
                # Run plugin function test
                menu_plugin_test
                read -rp "Press Enter to return to diagnostics menu..."
                ;;
        esac
    done
}

# Menu: Plugin function test
menu_plugin_test() {
    clear_screen
    print_banner
    echo

    # Show description and warnings
    info "Plugin Function Test Suite"
    echo
    warning "This test will perform the following operations:"
    echo "  • Validate storage accessibility via Proxmox API"
    echo "  • Create test VMs with dynamic ID selection"
    echo "  • Test volume creation, snapshots, and clones"
    echo "  • Test volume resize operations"
    echo "  • Test VM start/stop lifecycle"
    echo "  • Cleanup test VMs automatically"
    echo

    if is_cluster_node; then
        info "Cluster detected - additional tests available:"
        echo "  • VM migration to remote nodes"
        echo "  • Cross-node VM cloning"
        echo
    fi

    warning "Important considerations:"
    echo "  • Test VMs will be created with IDs automatically selected from available range (990+)"
    echo "  • Storage must have at least 10GB free space"
    echo "  • Tests will take approximately 2-5 minutes to complete"
    echo "  • All test data will be cleaned up after completion"
    echo "  • Tests are non-destructive to production VMs and data"
    echo

    # Require typed confirmation
    info "Type ${c8}ACCEPT${c0} to continue or any other input to return to menu"
    local confirmation
    read -rp "Confirmation: " confirmation

    if [[ "$confirmation" != "ACCEPT" ]]; then
        warning "Test cancelled by user"
        return 0
    fi

    # Clear screen and show banner again for storage selection
    clear_screen
    print_banner
    echo

    # Show header
    info "Plugin Function Test"
    echo

    # List available TrueNAS storage
    info "Detecting TrueNAS storage configurations..."
    echo

    if [[ ! -f "$STORAGE_CFG" ]]; then
        error "Storage configuration file not found: $STORAGE_CFG"
        return 1
    fi

    local storages
    storages=$(grep "^truenasplugin:" "$STORAGE_CFG" 2>/dev/null | awk '{print $2}')

    if [[ -z "$storages" ]]; then
        warning "No TrueNAS storage configured"
        info "Please configure storage first from the main menu"
        return 1
    fi

    # Prompt for storage selection with retry loop
    local storage_name=""
    local storage_error=""
    local first_try=true

    while true; do
        # On retry, clear screen and reshow banner
        if [[ "$first_try" == "false" ]]; then
            clear_screen
            print_banner
            echo
            info "Plugin Function Test"
            echo
            info "Detecting TrueNAS storage configurations..."
            echo
        fi
        first_try=false

        # Show error if validation failed
        if [[ -n "$storage_error" ]]; then
            error "$storage_error"
            echo
            storage_error=""
        fi

        info "Available TrueNAS storage:"
        while IFS= read -r storage; do
            echo "  • $storage"
        done <<< "$storages"
        echo

        read -rp "Enter storage name to test (or press Enter for first): " storage_name

        if [[ -z "$storage_name" ]]; then
            storage_name=$(echo "$storages" | head -1)
            info "Using: $storage_name"
            break
        fi

        # Validate storage exists
        if echo "$storages" | grep -q "^${storage_name}$"; then
            break
        else
            storage_error="Storage '$storage_name' not found in configuration"
        fi
    done

    # Clear screen and show header for test execution
    clear_screen
    print_banner
    echo

    info "Plugin Function Test"
    echo

    info "Running plugin function test on storage: $storage_name"
    echo

    # Run the test suite
    run_plugin_test "$storage_name" || true

    return 0
}

# ============================================================================
# Diagnostics Bundle Functions
# ============================================================================

# Menu: Create diagnostics bundle
menu_create_diagnostics_bundle() {
    clear_screen
    print_banner
    echo

    print_header "Diagnostics Bundle"
    echo

    warning "This will capture the following for 10 minutes:"
    echo "  - System and plugin information"
    echo "  - All TrueNAS storage configurations (API keys redacted)"
    echo "  - strace of pvestatd (captures fork/socket activity)"
    echo "  - Crash logs and coredump info"
    echo "  - pvestatd journal logs"
    echo

    # Check pvestatd is running
    local pvestatd_pid
    pvestatd_pid=$(cat /var/run/pvestatd.pid 2>/dev/null)

    if [[ -z "$pvestatd_pid" ]] || [[ ! -d "/proc/$pvestatd_pid" ]]; then
        error "pvestatd is not running. Please start it first:"
        echo "  systemctl start pvestatd"
        return 1
    fi

    info "pvestatd found (PID: $pvestatd_pid)"
    echo

    warning "This capture will take 10 minutes."
    echo

    info "Type ${c8}CAPTURE${c0} to start or any other input to cancel"
    local confirmation
    read -rp "Confirmation: " confirmation

    if [[ "$confirmation" != "CAPTURE" ]]; then
        warning "Operation cancelled by user"
        return 0
    fi

    # Clear screen and show banner for capture phase
    clear_screen
    print_banner
    echo

    info "Diagnostics Bundle Capture"
    echo

    run_diagnostics_bundle "$pvestatd_pid"
}

# Run diagnostics bundle capture
run_diagnostics_bundle() {
    local pvestatd_pid="$1"
    local timestamp=$(date +%Y%m%d-%H%M%S)
    local logfile="/tmp/truenas-diag-${timestamp}.log"
    local strace_file="/tmp/truenas-strace-${timestamp}.log"
    local tarball="/tmp/truenas-diag-${timestamp}.tar.gz"
    local strace_duration=600  # 10 minutes
    local strace_pid=""
    local cleanup_done=false

    # Cleanup function for interrupts
    cleanup_diagnostics() {
        local sig="${1:-EXIT}"

        if [[ "${cleanup_done:-false}" == "true" ]]; then
            return 0
        fi
        cleanup_done=true

        # Disable further interrupts during cleanup
        trap '' INT TERM

        # Stop spinner if running
        stop_spinner 2>/dev/null || true

        # Kill strace if still running
        if [[ -n "${strace_pid:-}" ]] && kill -0 "$strace_pid" 2>/dev/null; then
            kill "$strace_pid" 2>/dev/null || true
            wait "$strace_pid" 2>/dev/null || true
        fi

        # Clean up temp files on interrupt (but not on normal exit)
        if [[ "$sig" == "INT" ]] || [[ "$sig" == "TERM" ]]; then
            rm -f "$logfile" "$strace_file" 2>/dev/null || true
            echo
            warning "Diagnostics bundle creation interrupted by user (CTRL+C)"
        fi

        # Restore the installer's traps instead of clearing them.
        if [[ -n "${DIAG_SAVED_EXIT:-}" ]]; then eval "$DIAG_SAVED_EXIT"; fi
        if [[ -n "${DIAG_SAVED_INT:-}" ]]; then eval "$DIAG_SAVED_INT"; fi
        if [[ -n "${DIAG_SAVED_TERM:-}" ]]; then eval "$DIAG_SAVED_TERM"; fi
    }

    # Preserve the installer's global traps. Diagnostics used to clear them,
    # which disabled the pveproxy deferral and the global cleanup for the rest
    # of the session after a bundle was created.
    DIAG_SAVED_EXIT=$(trap -p EXIT || true)
    DIAG_SAVED_INT=$(trap -p INT || true)
    DIAG_SAVED_TERM=$(trap -p TERM || true)

    # Set traps for cleanup
    trap 'cleanup_diagnostics INT' INT
    trap 'cleanup_diagnostics TERM' TERM
    trap 'cleanup_diagnostics EXIT' EXIT

    # Start strace in background
    timeout ${strace_duration} strace -f -tt -o "$strace_file" \
        -e trace=clone,fork,vfork,socket,close,connect,read,write,exit_group \
        -p "$pvestatd_pid" 2>/dev/null &
    strace_pid=$!

    sleep 2  # Let strace attach

    # Collect diagnostics to log file
    printf "%-30s " "Gathering system info:"
    start_spinner

    # Use subshell to disable pipefail for diagnostic collection
    # (prevents SIGPIPE errors when head/tail close pipes early)
    (
        set +o pipefail
        echo "========================================"
        echo "  TrueNAS Proxmox Plugin Diagnostics"
        echo "  Generated: $(date)"
        echo "========================================"
        echo

        # Section 1: Plugin version + MD5 checksum
        echo "=== Plugin Information ==="
        if [[ -f "$PLUGIN_FILE" ]]; then
            echo "Plugin path: $PLUGIN_FILE"
            plugin_version=$(grep -E "^our \\\$VERSION" "$PLUGIN_FILE" 2>/dev/null | head -1 || echo "unknown")
            echo "Version: $plugin_version"
            echo "MD5: $(md5sum "$PLUGIN_FILE" 2>/dev/null | awk '{print $1}')"
            echo "Size: $(ls -lh "$PLUGIN_FILE" 2>/dev/null | awk '{print $5}')"
        else
            echo "Plugin not found at $PLUGIN_FILE"
        fi
        echo

        # Section 2: Environment
        echo "=== Environment ==="
        echo "--- Perl Version ---"
        timeout 10 perl -v 2>&1 | head -5
        echo
        echo "--- IO::Socket::SSL ---"
        timeout 10 perl -MIO::Socket::SSL -e 'print "IO::Socket::SSL version: $IO::Socket::SSL::VERSION\n"' 2>&1 || echo "Not installed"
        echo
        echo "--- OpenSSL ---"
        timeout 10 openssl version 2>&1 || echo "Not available"
        echo
        echo "--- Proxmox Version ---"
        timeout 10 pveversion -v 2>&1 || echo "pveversion not available"
        echo

        # Section 3: Storage config (all TrueNAS storages, API keys redacted)
        echo "=== Storage Configuration (API keys redacted) ==="
        if [[ -f "$STORAGE_CFG" ]]; then
            grep -A 20 "^truenasplugin:" "$STORAGE_CFG" 2>/dev/null | sed 's/tn_api_key .*/tn_api_key [REDACTED]/g' || echo "No TrueNAS storages configured"
        else
            echo "Storage config not found at $STORAGE_CFG"
        fi
        echo

        # Section 4: pvestatd status at start
        echo "=== pvestatd Status (Start) ==="
        timeout 10 systemctl status pvestatd --no-pager 2>&1 | head -20
        echo
        echo "PID file: $(cat /var/run/pvestatd.pid 2>/dev/null || echo 'not found')"
        echo "Process check: $(timeout 5 ps -p "$pvestatd_pid" -o pid,ppid,stat,etime,cmd --no-headers 2>/dev/null || echo 'process not found')"
        echo

        # Section 5: Open file descriptors + socket connections
        echo "=== Open File Descriptors (pvestatd) ==="
        timeout 10 ls -la /proc/"$pvestatd_pid"/fd 2>/dev/null | head -50 || echo "Cannot read fd info"
        echo
        echo "--- Socket Connections ---"
        timeout 10 ss -tunap 2>/dev/null | grep -E "pvestatd|:443|:8006" | head -30 || echo "No relevant sockets found"
        echo

        # Section 6: Process tree
        echo "=== Process Tree ==="
        timeout 10 pstree -p "$pvestatd_pid" 2>/dev/null || echo "pstree not available"
        echo

        # Section 7: Existing coredumps
        echo "=== Existing Coredumps ==="
        timeout 10 coredumpctl list --no-pager 2>/dev/null | grep -E "pvestatd|perl" | tail -10 || echo "No relevant coredumps found"
        echo

        # Section 8: Kernel crash logs (last 7 days)
        echo "=== Kernel Crash Logs (last 7 days) ==="
        timeout 10 journalctl -k --no-pager --since "7 days ago" 2>/dev/null | grep -iE "segfault|oops|bug|panic|killed" | tail -20 || echo "No kernel crash logs found"
        echo

        # Section 9: pvestatd error logs (last 7 days)
        echo "=== pvestatd Error Logs (last 7 days) ==="
        timeout 10 journalctl -u pvestatd --no-pager --since "7 days ago" 2>/dev/null | grep -iE "error|fail|die|crash|segfault|warn" | tail -50 || echo "No error logs found"
        echo

        # Section 10: System info
        echo "=== System Information ==="
        echo "Hostname: $(hostname)"
        echo "Kernel: $(uname -r)"
        echo "Uptime: $(uptime)"
        echo "Memory:"
        timeout 10 free -h 2>/dev/null || echo "free not available"
        echo
        echo "CPU:"
        timeout 10 lscpu 2>/dev/null | grep -E "Model name|CPU\(s\)|Thread|Core" | head -5 || echo "lscpu not available"
        echo

    ) > "$logfile" 2>&1 || true

    stop_spinner
    echo -e "\r$(printf "%-30s " "Gathering system info:")${c2}✓${c0} Complete"

    # Wait for strace with progress bar
    local elapsed=0
    local crashed=false
    local bar_width=20

    # Show initial progress bar
    printf "%-30s " "Capturing strace (10 min):"

    while kill -0 $strace_pid 2>/dev/null && [[ $elapsed -lt $strace_duration ]]; do
        if [[ ! -d "/proc/$pvestatd_pid" ]]; then
            echo
            warning "*** PVESTATD CRASHED OR RESTARTED ***"
            info "Capturing post-crash state..."
            crashed=true
            break
        fi

        # Calculate progress
        local percent=$((elapsed * 100 / strace_duration))
        local filled=$((elapsed * bar_width / strace_duration))
        local empty=$((bar_width - filled))

        # Build progress bar
        local bar=""
        for ((i=0; i<filled; i++)); do bar+="█"; done
        for ((i=0; i<empty; i++)); do bar+="░"; done

        # Display progress bar with percentage
        printf "\r%-30s %s %3d%%" "Capturing strace (10 min):" "$bar" "$percent"

        sleep 10
        elapsed=$((elapsed + 10))
    done

    # Show completion (spaces clear residual progress bar characters)
    printf "\r%-30s ${c2}✓${c0} Complete                    \n" "Capturing strace (10 min):"

    # Collect post-capture state
    printf "%-30s " "Collecting final state:"
    start_spinner

    # Use subshell to disable pipefail for diagnostic collection
    (
        set +o pipefail
        echo
        echo "========================================"
        echo "  Post-Capture State"
        echo "  Captured at: $(date)"
        echo "========================================"
        echo

        # Section 11: Post-capture pvestatd status
        echo "=== pvestatd Status (End) ==="
        timeout 10 systemctl status pvestatd --no-pager 2>&1 | head -20
        echo
        new_pid=$(cat /var/run/pvestatd.pid 2>/dev/null || echo 'not found')
        echo "PID file: $new_pid"
        if [[ "$new_pid" != "$pvestatd_pid" ]]; then
            echo "*** WARNING: PID changed from $pvestatd_pid to $new_pid ***"
        fi
        echo

        # Section 12: New crash logs (if crash occurred during capture)
        if [[ "$crashed" == "true" ]]; then
            echo "=== Crash Detected During Capture ==="
            echo "--- Recent Coredumps ---"
            timeout 10 coredumpctl list --no-pager 2>/dev/null | tail -5 || echo "No coredumps"
            echo
            echo "--- Recent Kernel Messages ---"
            timeout 10 dmesg 2>/dev/null | tail -30 || timeout 10 journalctl -k --no-pager -n 30 2>/dev/null || echo "Cannot read kernel logs"
            echo
        fi

        # Section 13: Recent pvestatd logs
        echo "=== Recent pvestatd Logs ==="
        timeout 10 journalctl -u pvestatd --since "15 minutes ago" --no-pager 2>&1 | tail -100 || echo "No recent logs"
        echo

    ) >> "$logfile" 2>&1 || true

    stop_spinner
    echo -e "\r$(printf "%-30s " "Collecting final state:")${c2}✓${c0} Complete"

    # Wait for strace to finish if still running
    if kill -0 $strace_pid 2>/dev/null; then
        kill "$strace_pid" 2>/dev/null || true
        wait "$strace_pid" 2>/dev/null || true
    fi

    # Compress
    printf "%-30s " "Compressing bundle:"
    start_spinner

    cd /tmp
    tar -czf "$tarball" \
        "$(basename "$logfile")" \
        "$(basename "$strace_file")" \
        2>/dev/null

    rm -f "$logfile" "$strace_file" 2>/dev/null

    stop_spinner
    echo -e "\r$(printf "%-30s " "Compressing bundle:")${c2}✓${c0} Complete"

    # Restore the installer traps since we completed successfully
    if [[ -n "${DIAG_SAVED_EXIT:-}" ]]; then eval "$DIAG_SAVED_EXIT"; fi
    if [[ -n "${DIAG_SAVED_INT:-}" ]]; then eval "$DIAG_SAVED_INT"; fi
    if [[ -n "${DIAG_SAVED_TERM:-}" ]]; then eval "$DIAG_SAVED_TERM"; fi

    echo
    success "Diagnostics bundle created successfully"
    echo
    echo "  Output file: ${c8}${tarball}${c0}"
    echo "  File size:   $(du -h "$tarball" 2>/dev/null | cut -f1)"
    echo
    info "Please send this file for analysis."

    return 0
}

# ============================================================================
# Plugin Test Suite Functions
# ============================================================================

# Global test variables
NODE_NAME=$(hostname)
TEST_VM_BASE=990
TEST_VM_CLONE=991
TEST_API_TIMEOUT=60

# API wrapper function - uses pvesh to interact with Proxmox API
test_api_call() {
    local method="$1"
    local path="$2"
    shift 2
    local params=("$@")

    local output
    local exit_code

    # Build pvesh command
    case "$method" in
        GET)
            output=$(timeout $TEST_API_TIMEOUT pvesh get "$path" "${params[@]}" 2>&1)
            exit_code=$?
            ;;
        POST|CREATE)
            output=$(timeout $TEST_API_TIMEOUT pvesh create "$path" "${params[@]}" 2>&1)
            exit_code=$?
            ;;
        PUT|SET)
            output=$(timeout $TEST_API_TIMEOUT pvesh set "$path" "${params[@]}" 2>&1)
            exit_code=$?
            ;;
        DELETE)
            output=$(timeout $TEST_API_TIMEOUT pvesh delete "$path" "${params[@]}" 2>&1)
            exit_code=$?
            ;;
        *)
            return 1
            ;;
    esac

    # Filter out plugin warning messages
    output=$(echo "$output" | grep -v "Plugin.*older storage API" || echo "$output")

    echo "$output"
    return $exit_code
}

# Pick a bridge for the plugin-function-test VMs. Historically this
# script hardcoded `vmbr0` in every `qm create --net0 bridge=`
# invocation, which fails with `bridge 'vmbr0' does not exist` on
# hosts that use a different bridge naming scheme (issue #67). Hosts
# with multiple bridges also often have vmbr0 for public traffic and
# vmbr1+ for cluster/storage — the test only needs *any* bridge to
# attach the test VM's NIC to, not vmbr0 specifically.
#
# Resolution order:
#   1. TRUENAS_PLUGIN_TEST_BRIDGE env var, if set (operator override).
#   2. `vmbr0` if it actually exists (preserve legacy behavior).
#   3. The first `vmbr*` link found via `ip -o link show type bridge`.
#   4. Fall back to `vmbr0` and let the error surface as it did before.
test_pick_bridge() {
    if [ -n "${TRUENAS_PLUGIN_TEST_BRIDGE:-}" ]; then
        echo "$TRUENAS_PLUGIN_TEST_BRIDGE"
        return
    fi
    if ip -o link show vmbr0 >/dev/null 2>&1; then
        echo vmbr0
        return
    fi
    local first
    first=$(ip -o link show type bridge 2>/dev/null \
        | awk -F': ' '{print $2}' | awk '{print $1}' \
        | grep -E '^vmbr[0-9]+$' | head -1)
    if [ -n "$first" ]; then
        echo "$first"
        return
    fi
    echo vmbr0
}

# Function to find available VM IDs dynamically
test_find_available_vm_ids() {
    local base_id=${1:-990}
    local found_base=false
    local found_clone=false

    # Get list of existing VMs via API
    local existing_vms=$(test_api_call GET "/cluster/resources" --type vm 2>/dev/null | grep -oP 'vmid.*?\K[0-9]+' || echo "")

    # Search for two consecutive available VM IDs
    for candidate in $(seq $base_id $((base_id + 100))); do
        local next_id=$((candidate + 1))

        # Check if both candidate and next_id are available
        if ! echo "$existing_vms" | grep -qw "$candidate" && \
           ! echo "$existing_vms" | grep -qw "$next_id"; then
            TEST_VM_BASE=$candidate
            TEST_VM_CLONE=$next_id
            found_base=true
            found_clone=true
            break
        fi
    done

    if $found_base && $found_clone; then
        return 0
    else
        return 1
    fi
}

# Wait for task completion
test_wait_for_task() {
    local task_upid="$1"
    local max_wait="${2:-120}"
    local wait_count=0

    if [[ -z "$task_upid" ]]; then
        return 0
    fi

    while [ $wait_count -lt $max_wait ]; do
        # Get task status - API returns table format with "│ status │ stopped │"
        local output=$(test_api_call GET "/nodes/$NODE_NAME/tasks/$task_upid/status" 2>&1)

        # Check if task is stopped (look for "status" row with "stopped" value)
        if echo "$output" | grep -q "│ status.*│.*stopped"; then
            return 0
        fi

        sleep 1
        ((wait_count++))
    done

    return 1
}

# Test result formatter (matches health check style)
test_result() {
    local name="$1"
    local status="$2"
    local message="$3"

    printf "%-30s " "${name}:"
    case "$status" in
        PASS)
            echo -e "${c2}✓${c0} $message"
            ;;
        FAIL)
            echo -e "${c1}✗${c0} $message"
            ;;
        SKIP)
            echo -e "${c6}-${c0} $message"
            ;;
    esac
}

# Test 1: Storage Status
test_storage_status() {
    local storage_name="$1"

    printf "%-30s " "Storage accessibility:"
    start_spinner

    if test_api_call GET "/nodes/$NODE_NAME/storage/$storage_name/status" >/dev/null 2>&1; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Storage accessibility:")${c2}✓${c0} API responsive"
        return 0
    else
        stop_spinner
        echo -e "\r$(printf "%-30s " "Storage accessibility:")${c1}✗${c0} Not accessible"
        return 1
    fi
}

# Test 2: Volume Creation
test_volume_creation() {
    local storage_name="$1"

    printf "%-30s " "Create test VM:"
    start_spinner

    local test_bridge=$(test_pick_bridge)
    local output
    output=$(test_api_call POST "/nodes/$NODE_NAME/qemu" \
        --vmid "$TEST_VM_BASE" \
        --name "test-base-vm" \
        --memory 512 \
        --cores 1 \
        --net0 "virtio,bridge=$test_bridge" \
        --scsihw "virtio-scsi-pci" 2>&1)

    if [[ $? -ne 0 ]]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Create test VM:")${c1}✗${c0} Failed"
        return 1
    fi

    local task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" >/dev/null 2>&1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Create test VM:")${c2}✓${c0} VM $TEST_VM_BASE created"

    printf "%-30s " "Add 4GB disk to VM:"
    start_spinner
    output=$(test_api_call PUT "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/config" --scsi0 "$storage_name:4" 2>&1)
    if [ $? -ne 0 ]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Add 4GB disk to VM:")${c1}✗${c0} Failed"
        return 1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Add 4GB disk to VM:")${c2}✓${c0} Disk provisioned"
    return 0
}

# Test 3: Volume Listing
test_volume_listing() {
    local storage_name="$1"

    printf "%-30s " "List volumes on storage:"
    start_spinner
    if ! test_api_call GET "/nodes/$NODE_NAME/storage/$storage_name/content" >/dev/null 2>&1; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "List volumes on storage:")${c1}✗${c0} Failed"
        return 1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "List volumes on storage:")${c2}✓${c0} Listed successfully"

    printf "%-30s " "Get VM configuration:"
    start_spinner
    if ! test_api_call GET "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/config" >/dev/null 2>&1; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Get VM configuration:")${c1}✗${c0} Failed"
        return 1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Get VM configuration:")${c2}✓${c0} Retrieved successfully"
    return 0
}

# Test 4: Snapshot Operations
test_snapshot_operations() {
    local snapshot_name="test-snap-$(date +%s)"

    printf "%-30s " "Create VM snapshot:"
    start_spinner
    output=$(test_api_call POST "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/snapshot" \
        --snapname "$snapshot_name" \
        --description "Test snapshot via API" 2>&1)

    if [ $? -ne 0 ]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Create VM snapshot:")${c1}✗${c0} Failed"
        return 1
    fi

    task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 60 >/dev/null 2>&1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Create VM snapshot:")${c2}✓${c0} Snapshot created"

    printf "%-30s " "List VM snapshots:"
    start_spinner
    if ! test_api_call GET "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/snapshot" >/dev/null 2>&1; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "List VM snapshots:")${c1}✗${c0} Failed"
        return 1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "List VM snapshots:")${c2}✓${c0} Listed successfully"

    printf "%-30s " "Create clone base snapshot:"
    start_spinner
    local clone_snapshot="clone-base-$(date +%s)"
    output=$(test_api_call POST "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/snapshot" \
        --snapname "$clone_snapshot" \
        --description "Snapshot for clone test" 2>&1)

    task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 60 >/dev/null 2>&1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Create clone base snapshot:")${c2}✓${c0} Clone base ready"

    # Save snapshot name for clone test
    echo "$clone_snapshot" > /tmp/clone_snapshot_name

    return 0
}

# Test 4b: Multi-disk Snapshot Operations (tests snapshot consistency with multiple disks)
test_multidisk_snapshot_operations() {
    # This test creates a VM with multiple disks on the same storage and verifies
    # that snapshot creation properly validates all disks (fixes silent failures)
    local storage_name="$1"
    local multidisk_vm_id=$((TEST_VM_BASE + 100))
    local snapshot_name="multidisk-snap-$(date +%s)"

    printf "%-30s " "Create multi-disk VM:"
    start_spinner

    # Create VM with 2 disks on the same storage
    if ! test_api_call POST "/nodes/$NODE_NAME/qemu" \
        --vmid "$multidisk_vm_id" \
        --name "test-multidisk-vm" \
        --memory 512 \
        --cores 1 \
        --scsihw "virtio-scsi-pci" >/dev/null 2>&1; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Create multi-disk VM:")${c1}✗${c0} Failed"
        return 1
    fi

    # Add first disk
    if ! test_api_call PUT "/nodes/$NODE_NAME/qemu/$multidisk_vm_id/config" \
        --scsi0 "${storage_name}:5" >/dev/null 2>&1; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Create multi-disk VM:")${c1}✗${c0} Failed to add disk 0"
        return 1
    fi

    # Add second disk
    if ! test_api_call PUT "/nodes/$NODE_NAME/qemu/$multidisk_vm_id/config" \
        --scsi1 "${storage_name}:5" >/dev/null 2>&1; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Create multi-disk VM:")${c1}✗${c0} Failed to add disk 1"
        return 1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Create multi-disk VM:")${c2}✓${c0} VM created with 2 disks"

    printf "%-30s " "Snapshot multi-disk VM:"
    start_spinner

    # Create snapshot - both disks must succeed or fail atomically
    output=$(test_api_call POST "/nodes/$NODE_NAME/qemu/$multidisk_vm_id/snapshot" \
        --snapname "$snapshot_name" \
        --description "Multi-disk snapshot test" 2>&1)

    if [ $? -ne 0 ]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Snapshot multi-disk VM:")${c1}✗${c0} Snapshot creation failed"
        return 1
    fi

    task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 60 >/dev/null 2>&1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Snapshot multi-disk VM:")${c2}✓${c0} Snapshot created"

    printf "%-30s " "Delete multi-disk snapshot:"
    start_spinner

    # Verify deletion works correctly on both disks
    output=$(test_api_call DELETE "/nodes/$NODE_NAME/qemu/$multidisk_vm_id/snapshot/$snapshot_name" 2>&1)
    if [ $? -ne 0 ]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Delete multi-disk snapshot:")${c1}✗${c0} Failed"
        return 1
    fi

    task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 60 >/dev/null 2>&1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Delete multi-disk snapshot:")${c2}✓${c0} Deleted successfully"

    printf "%-30s " "Cleanup multi-disk VM:"
    start_spinner

    # Delete the test VM
    output=$(test_api_call DELETE "/nodes/$NODE_NAME/qemu/$multidisk_vm_id" 2>&1)
    if [ $? -ne 0 ]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Cleanup multi-disk VM:")${c1}⚠${c0} Could not delete VM"
        return 1
    fi

    task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 60 >/dev/null 2>&1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Cleanup multi-disk VM:")${c2}✓${c0} VM cleaned up"

    return 0
}

# Test 5: Clone Operations
test_clone_operations() {
    local clone_snapshot
    if [[ -f /tmp/clone_snapshot_name ]]; then
        clone_snapshot=$(cat /tmp/clone_snapshot_name)
    else
        test_result "Clone VM from snapshot" "FAIL" "No snapshot available"
        return 1
    fi

    printf "%-30s " "Clone VM from snapshot:"
    start_spinner

    output=$(test_api_call POST "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/clone" \
        --newid "$TEST_VM_CLONE" \
        --name "test-clone-vm" \
        --snapname "$clone_snapshot" 2>&1)

    if [[ $? -ne 0 ]]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Clone VM from snapshot:")${c1}✗${c0} Failed to create"
        return 1
    fi

    task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 300 >/dev/null 2>&1
    fi

    if ! test_api_call GET "/nodes/$NODE_NAME/qemu/$TEST_VM_CLONE/config" >/dev/null 2>&1; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Clone VM from snapshot:")${c1}✗${c0} Clone not verified"
        return 1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Clone VM from snapshot:")${c2}✓${c0} VM $TEST_VM_CLONE created"
    return 0
}

# Test 6: Volume Resize
test_volume_resize() {
    printf "%-30s " "Resize volume (+1GB):"
    start_spinner

    if ! test_api_call PUT "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/resize" --disk scsi0 --size "+1G" >/dev/null 2>&1; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Resize volume (+1GB):")${c1}✗${c0} Failed"
        return 1
    fi

    if ! test_api_call GET "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/config" >/dev/null 2>&1; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Resize volume (+1GB):")${c1}✗${c0} Verification failed"
        return 1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Resize volume (+1GB):")${c2}✓${c0} Resized successfully"
    return 0
}

# Test 7: VM Start/Stop
test_vm_start_stop() {
    printf "%-30s " "Start VM:"
    start_spinner

    local output=$(test_api_call POST "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/status/start" 2>&1)
    if [[ $? -ne 0 ]]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Start VM:")${c1}✗${c0} Failed to start"
        return 1
    fi

    local task_upid=$(echo "$output" | grep "UPID:" | head -1 | awk '{print $1}')
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 60 >/dev/null 2>&1
    fi

    sleep 2
    output=$(test_api_call GET "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/status/current" 2>&1)
    if ! echo "$output" | grep -q "│ status.*│.*running"; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Start VM:")${c1}✗${c0} Not running"
        return 1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Start VM:")${c2}✓${c0} VM started successfully"

    printf "%-30s " "Stop VM:"
    start_spinner
    output=$(test_api_call POST "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/status/stop" 2>&1)
    if [[ $? -ne 0 ]]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Stop VM:")${c1}✗${c0} Failed to stop"
        return 1
    fi

    task_upid=$(echo "$output" | grep "UPID:" | head -1 | awk '{print $1}')
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 60 >/dev/null 2>&1
    fi

    sleep 2
    output=$(test_api_call GET "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/status/current" 2>&1)
    if ! echo "$output" | grep -q "│ status.*│.*stopped"; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Stop VM:")${c1}✗${c0} Not stopped"
        return 1
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Stop VM:")${c2}✓${c0} VM stopped successfully"
    return 0
}

# Test 8: Volume Deletion
test_volume_deletion() {
    printf "%-30s " "Delete test VMs (--purge):"
    start_spinner

    if test_api_call GET "/nodes/$NODE_NAME/qemu/$TEST_VM_CLONE/status/current" >/dev/null 2>&1; then
        output=$(test_api_call DELETE "/nodes/$NODE_NAME/qemu/$TEST_VM_CLONE" --purge 1 2>&1)

        if [[ $? -ne 0 ]]; then
            stop_spinner
            echo -e "\r$(printf "%-30s " "Delete test VMs (--purge):")${c1}✗${c0} Failed to delete clone"
            return 1
        fi

        task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
        if [[ -n "$task_upid" ]]; then
            test_wait_for_task "$task_upid" 60 >/dev/null 2>&1
        fi
        sleep 3
    fi

    output=$(test_api_call DELETE "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE" --purge 1 2>&1)

    if [[ $? -ne 0 ]]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Delete test VMs (--purge):")${c1}✗${c0} Failed to delete base"
        return 1
    fi

    task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 60 >/dev/null 2>&1
    fi

    sleep 3
    stop_spinner
    echo -e "\r$(printf "%-30s " "Delete test VMs (--purge):")${c2}✓${c0} Volumes cleaned up"
    return 0
}

# Cluster Test 1: VM Migration
test_vm_migration() {
    local remote_nodes
    if ! remote_nodes=$(get_remote_cluster_nodes 2>/dev/null); then
        test_result "Migrate VM to remote node" "SKIP" "No remote nodes"
        return 0
    fi

    local target_node_info=$(echo "$remote_nodes" | head -1)
    local target_node="${target_node_info%%:*}"
    local target_ip="${target_node_info##*:}"

    if ! validate_ssh_to_node "$target_ip" 2>/dev/null; then
        test_result "Migrate VM to remote node" "SKIP" "SSH unavailable"
        return 0
    fi

    printf "%-30s " "Migrate VM to remote node:"
    start_spinner

    local migrate_vm_id=$((TEST_VM_BASE + 10))
    local existing_vms=$(test_api_call GET "/cluster/resources" --type vm 2>/dev/null | grep -oP 'vmid.*?\K[0-9]+' || echo "")
    while echo "$existing_vms" | grep -qw "$migrate_vm_id"; do
        migrate_vm_id=$((migrate_vm_id + 1))
    done

    local test_bridge=$(test_pick_bridge)
    local output
    output=$(test_api_call POST "/nodes/$NODE_NAME/qemu" \
        --vmid "$migrate_vm_id" \
        --name "test-migrate-vm" \
        --memory 256 \
        --cores 1 \
        --net0 "virtio,bridge=$test_bridge" 2>&1)

    if [[ $? -ne 0 ]]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Migrate VM to remote node:")${c6}-${c0} VM creation failed"
        return 0
    fi

    local task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" >/dev/null 2>&1
    fi

    output=$(test_api_call POST "/nodes/$NODE_NAME/qemu/$migrate_vm_id/migrate" \
        --target "$target_node" \
        --online 0 2>&1)

    if [[ $? -ne 0 ]]; then
        test_api_call DELETE "/nodes/$NODE_NAME/qemu/$migrate_vm_id" --purge 1 >/dev/null 2>&1
        stop_spinner
        echo -e "\r$(printf "%-30s " "Migrate VM to remote node:")${c6}-${c0} Migration failed"
        return 0
    fi

    task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 120 >/dev/null 2>&1
    fi

    test_api_call DELETE "/nodes/$target_node/qemu/$migrate_vm_id" --purge 1 >/dev/null 2>&1
    stop_spinner
    echo -e "\r$(printf "%-30s " "Migrate VM to remote node:")${c2}✓${c0} Migrated to $target_node"
    return 0
}

# Cluster Test 2: Cross-node Clone
test_cross_node_clone() {
    local storage_name="$1"

    local remote_nodes
    if ! remote_nodes=$(get_remote_cluster_nodes 2>/dev/null); then
        test_result "Clone VM to remote node" "SKIP" "No remote nodes"
        return 0
    fi

    local target_node_info=$(echo "$remote_nodes" | head -1)
    local target_node="${target_node_info%%:*}"
    local target_ip="${target_node_info##*:}"

    if ! validate_ssh_to_node "$target_ip" 2>/dev/null; then
        test_result "Clone VM to remote node" "SKIP" "SSH unavailable"
        return 0
    fi

    printf "%-30s " "Clone VM to remote node:"
    start_spinner

    local clone_source_vm=$((TEST_VM_BASE + 20))
    local existing_vms=$(test_api_call GET "/cluster/resources" --type vm 2>/dev/null | grep -oP 'vmid.*?\K[0-9]+' || echo "")
    while echo "$existing_vms" | grep -qw "$clone_source_vm"; do
        clone_source_vm=$((clone_source_vm + 1))
    done

    local test_bridge=$(test_pick_bridge)
    local output
    output=$(test_api_call POST "/nodes/$NODE_NAME/qemu" \
        --vmid "$clone_source_vm" \
        --name "test-clone-source" \
        --memory 256 \
        --cores 1 \
        --net0 "virtio,bridge=$test_bridge" \
        --scsihw "virtio-scsi-pci" 2>&1)

    if [[ $? -ne 0 ]]; then
        stop_spinner
        echo -e "\r$(printf "%-30s " "Clone VM to remote node:")${c6}-${c0} VM creation failed"
        return 0
    fi

    local task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" >/dev/null 2>&1
    fi

    test_api_call PUT "/nodes/$NODE_NAME/qemu/$clone_source_vm/config" --scsi0 "$storage_name:1" >/dev/null 2>&1

    local snapshot_name="cross-node-snap-$(date +%s)"
    output=$(test_api_call POST "/nodes/$NODE_NAME/qemu/$clone_source_vm/snapshot" \
        --snapname "$snapshot_name" \
        --description "Cross-node clone test" 2>&1)

    task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 60 >/dev/null 2>&1
    fi

    local clone_vm_id=$((clone_source_vm + 1))
    while echo "$existing_vms" | grep -qw "$clone_vm_id"; do
        clone_vm_id=$((clone_vm_id + 1))
    done

    output=$(test_api_call POST "/nodes/$NODE_NAME/qemu/$clone_source_vm/clone" \
        --newid "$clone_vm_id" \
        --name "test-clone-remote" \
        --snapname "$snapshot_name" \
        --target "$target_node" 2>&1)

    if [[ $? -ne 0 ]]; then
        test_api_call DELETE "/nodes/$NODE_NAME/qemu/$clone_source_vm" --purge 1 >/dev/null 2>&1
        stop_spinner
        echo -e "\r$(printf "%-30s " "Clone VM to remote node:")${c6}-${c0} Clone failed"
        return 0
    fi

    task_upid=$(echo "$output" | grep -oP 'UPID[^ ]*' | head -1)
    if [[ -n "$task_upid" ]]; then
        test_wait_for_task "$task_upid" 300 >/dev/null 2>&1
    fi

    test_api_call DELETE "/nodes/$NODE_NAME/qemu/$clone_source_vm" --purge 1 >/dev/null 2>&1
    test_api_call DELETE "/nodes/$target_node/qemu/$clone_vm_id" --purge 1 >/dev/null 2>&1
    stop_spinner
    echo -e "\r$(printf "%-30s " "Clone VM to remote node:")${c2}✓${c0} Cloned to $target_node"
    return 0
}

# Cleanup test VMs function
cleanup_test_vms() {
    info "Cleaning up any remaining test VMs..."

    # Try to delete both test VMs if they exist
    if test_api_call GET "/nodes/$NODE_NAME/qemu/$TEST_VM_CLONE/status/current" >/dev/null 2>&1; then
        echo "  Removing test VM $TEST_VM_CLONE..."
        test_api_call DELETE "/nodes/$NODE_NAME/qemu/$TEST_VM_CLONE" --purge 1 >/dev/null 2>&1
    fi

    if test_api_call GET "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE/status/current" >/dev/null 2>&1; then
        echo "  Removing test VM $TEST_VM_BASE..."
        test_api_call DELETE "/nodes/$NODE_NAME/qemu/$TEST_VM_BASE" --purge 1 >/dev/null 2>&1
    fi

    # Clean up temp files
    rm -f /tmp/clone_snapshot_name 2>/dev/null

    success "Cleanup complete"
}

# Main test execution function
run_plugin_test() {
    local storage_name="$1"
    local start_time=$(date +%s)

    # Track test results
    local tests_passed=0
    local tests_failed=0
    local tests_total=0

    # Pre-flight checks (silent)
    if ! command -v pvesh &> /dev/null; then
        error "pvesh command not found - cannot run tests"
        return 1
    fi

    if ! test_find_available_vm_ids; then
        error "Failed to find available VM IDs"
        return 1
    fi

    # Run local tests

    # Test 1: Storage Status
    ((tests_total++))
    if test_storage_status "$storage_name"; then
        ((tests_passed++))
    else
        ((tests_failed++))
        error "Storage status test failed - aborting test suite"
        return 1
    fi

    # Test 2: Volume Creation
    ((tests_total++))
    if test_volume_creation "$storage_name"; then
        ((tests_passed++))
    else
        ((tests_failed++))
        error "Volume creation test failed - attempting cleanup"
        cleanup_test_vms
        return 1
    fi

    # Test 3: Volume Listing
    ((tests_total++))
    if test_volume_listing "$storage_name"; then
        ((tests_passed++))
    else
        ((tests_failed++))
    fi

    # Test 4: Snapshot Operations
    ((tests_total++))
    if test_snapshot_operations; then
        ((tests_passed++))
    else
        ((tests_failed++))
    fi

    # Test 4b: Multi-disk Snapshot Operations
    ((tests_total++))
    if test_multidisk_snapshot_operations "$storage_name"; then
        ((tests_passed++))
    else
        ((tests_failed++))
    fi

    # Test 5: Clone Operations
    ((tests_total++))
    if test_clone_operations; then
        ((tests_passed++))
    else
        ((tests_failed++))
    fi

    # Test 6: Volume Resize
    ((tests_total++))
    if test_volume_resize; then
        ((tests_passed++))
    else
        ((tests_failed++))
    fi

    # Test 7: VM Start/Stop
    ((tests_total++))
    if test_vm_start_stop; then
        ((tests_passed++))
    else
        ((tests_failed++))
    fi

    # Test 8: Volume Deletion
    ((tests_total++))
    if test_volume_deletion; then
        ((tests_passed++))
    else
        ((tests_failed++))
    fi

    # Run cluster tests if in cluster
    if is_cluster_node; then
        echo
        info "Running cluster-specific tests..."
        echo

        # Cluster Test 1: VM Migration
        ((tests_total++))
        if test_vm_migration; then
            ((tests_passed++))
        else
            ((tests_failed++))
        fi

        # Cluster Test 2: Cross-node Clone
        ((tests_total++))
        if test_cross_node_clone "$storage_name"; then
            ((tests_passed++))
        else
            ((tests_failed++))
        fi
    fi

    # Generate summary
    local end_time=$(date +%s)
    local duration=$((end_time - start_time))
    local minutes=$((duration / 60))
    local seconds=$((duration % 60))

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo
    info "${c8}Plugin Function Test Summary${c0}"
    echo
    echo "  Total tests run:    $tests_total"
    echo "  Tests passed:       ${c2}$tests_passed${c0}"
    echo "  Tests failed:       ${c1}$tests_failed${c0}"
    echo "  Duration:           ${minutes}m ${seconds}s"
    echo
    echo "  Storage tested:     $storage_name"
    echo "  Node:               $NODE_NAME"
    if is_cluster_node; then
        echo "  Cluster mode:       Yes"
    else
        echo "  Cluster mode:       No"
    fi
    echo
    echo "  Log file:           $LOG_FILE"
    echo

    if [[ $tests_failed -eq 0 ]]; then
        success "All tests passed! ✓"
        echo
    else
        error "Some tests failed. Please check the log file for details."
        echo
    fi

    # Return status based on test results
    [[ $tests_failed -eq 0 ]] && return 0 || return 1
}

# Menu: Cleanup orphaned resources
menu_cleanup_orphans() {
    local storage_name

    clear_screen
    print_banner
    echo

    # List available TrueNAS storage
    info "Detecting TrueNAS storage configurations..."
    echo

    if [[ ! -f "$STORAGE_CFG" ]]; then
        warning "No storage.cfg found - please configure storage first"
        read -rp "Press Enter to continue..."
        return 1
    fi

    # Build array of storage names
    local -a storage_list=()
    while IFS= read -r storage; do
        [[ -n "$storage" ]] && storage_list+=("$storage")
    done < <(grep "^truenasplugin:" "$STORAGE_CFG" 2>/dev/null | awk '{print $2}')

    if [[ ${#storage_list[@]} -eq 0 ]]; then
        warning "No TrueNAS storage configured"
        info "Please configure storage first from the main menu"
        read -rp "Press Enter to continue..."
        return 1
    fi

    # Auto-select if only one storage exists
    if [[ ${#storage_list[@]} -eq 1 ]]; then
        storage_name="${storage_list[0]}"
        info "Using storage: $storage_name"
        echo
    else
        # Show numbered list for selection
        info "Select storage for orphan cleanup:"
        echo
        local i=1
        for storage in "${storage_list[@]}"; do
            local mode
            mode=$(get_storage_config_value "$storage" "tn_transport_mode" || true)
            [[ -z "$mode" ]] && mode="iscsi"
            echo "  $i) $storage ($mode)"
            ((i++))
        done
        echo "  0) Cancel"
        echo

        # Prompt for selection
        local choice
        while true; do
            read -rp "Enter choice [0-$((${#storage_list[@]}))]: " choice

            # Handle cancel
            if [[ "$choice" == "0" ]]; then
                info "Returning to main menu"
                return 0
            fi

            # Validate numeric input
            if [[ "$choice" =~ ^[0-9]+$ ]] && [[ "$choice" -ge 1 ]] && [[ "$choice" -le ${#storage_list[@]} ]]; then
                storage_name="${storage_list[$((choice-1))]}"
                break
            fi

            warning "Invalid choice - please enter a number between 0 and ${#storage_list[@]}"
        done
    fi

    # Clear screen after valid storage selection
    clear_screen
    print_banner
    echo

    # Get storage configuration
    local api_host api_key dataset api_insecure transport_mode
    api_host=$(get_storage_config_value "$storage_name" "tn_api_host" || true)
    api_key=$(get_storage_config_value "$storage_name" "tn_api_key" || true)
    dataset=$(get_storage_config_value "$storage_name" "tn_dataset" || true)
    api_insecure=$(get_storage_config_value "$storage_name" "tn_api_insecure" || true)
    transport_mode=$(get_storage_config_value "$storage_name" "tn_transport_mode" || true)
    TN_API_PORT="$(get_storage_config_value "$storage_name" "tn_api_port" 2>/dev/null || true)"
    TN_API_PORT="${TN_API_PORT:-443}"
    # Honor the storage's configured tn_api_insecure (blank/unset means
    # verify certs, matching the plugin's own default) for subsequent
    # tn_api_call/tn_api_call_write invocations in this function.
    TN_API_INSECURE="${api_insecure:-0}"

    # Default to iscsi if not specified
    [[ -z "$transport_mode" ]] && transport_mode="iscsi"

    echo
    info "Detecting orphaned resources for storage '$storage_name' (transport: $transport_mode)..."
    echo

    # Arrays to store orphan IDs
    # iSCSI uses local arrays populated within this function
    local -a iscsi_extent_orphans=()
    local -a iscsi_te_orphans=()
    local -a iscsi_zvol_orphans=()
    # NVMe uses global arrays populated by _detect_orphaned_resources_nvme
    declare -ga nvme_ns_orphans=()
    declare -ga zvol_orphans=()
    declare -ga nvme_subsys_orphans=()
    local orphan_count=0

    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        # NVMe/TCP mode - use WebSocket API via tn_api_call
        # Note: Call directly (not via $(...)) to preserve global array modifications
        # Temporarily disable errexit to capture non-zero orphan count without exiting
        info "Fetching NVMe namespaces and zvols..."
        set +e
        _detect_orphaned_resources_nvme "$api_host" "$api_key" "$dataset"
        orphan_count=$?
        set -e
        if [[ $orphan_count -eq 255 ]]; then
            error "Failed to detect orphaned NVMe resources"
            return 1
        fi
        echo
        info "Analyzing resources..."
        echo
    else
        # iSCSI mode - use WebSocket API via tn_api_call
        # Fetch data from TrueNAS API
        info "Fetching iSCSI extents..."
        local extents
        extents=$(tn_api_call "$api_host" "$api_key" "iscsi.extent.query" '[[]]' 2>&1) || {
            error "Failed to fetch extents from TrueNAS API"
            return 1
        }

        info "Fetching zvols..."
        local zvols
        zvols=$(tn_api_call "$api_host" "$api_key" "pool.dataset.query" '[[["type", "=", "VOLUME"]]]' 2>&1) || {
            error "Failed to fetch zvols from TrueNAS API"
            return 1
        }

        info "Fetching target-extent mappings..."
        local targetextents
        targetextents=$(tn_api_call "$api_host" "$api_key" "iscsi.targetextent.query" '[[]]' 2>&1) || {
            error "Failed to fetch targetextents from TrueNAS API"
            return 1
        }

        echo
        info "Analyzing resources..."
        echo

        # Check extents without zvols
        local extent_data
        extent_data=$(echo "$extents" | grep -o '"id": *[0-9]*' | sed 's/"id": *//' || true)

        for extent_id in $extent_data; do
            local extent_disk
            extent_disk=$(echo "$extents" | sed -n "/{/,/}/{ /\"id\": *${extent_id}/,/}/p }" | \
                         grep -o '"disk": *"zvol/[^"]*"' | sed 's/"disk": *"zvol\///' | sed 's/"$//' | head -1 || true)

            [[ -z "$extent_disk" ]] && continue

            # Check if zvol is under our dataset and exists
            if [[ "$extent_disk" == "$dataset/"* ]]; then
                # Use grep -c and capture first line only to avoid newline issues
                local zvol_match_count
                zvol_match_count=$(echo "$zvols" | grep -c "\"id\": *\"${extent_disk}\"" 2>/dev/null | head -1) || zvol_match_count=0
                if [[ "${zvol_match_count:-0}" -eq 0 ]]; then
                    iscsi_extent_orphans+=("$extent_id")
                    orphan_count=$((orphan_count + 1))
                fi
            fi
        done

        # Check targetextents without extents
        local te_data
        te_data=$(echo "$targetextents" | grep -o '"id": *[0-9]*' | sed 's/"id": *//' || true)

        for te_id in $te_data; do
            local extent_ref
            extent_ref=$(echo "$targetextents" | sed -n "/{/,/}/{ /\"id\": *${te_id}/,/}/p }" | \
                        grep -o '"extent": *[0-9]*' | sed 's/"extent": *//' | head -1 || true)

            [[ -z "$extent_ref" ]] && continue

            # Use grep -c and capture first line only to avoid newline issues
            local extent_match_count
            extent_match_count=$(echo "$extents" | grep -c "\"id\": *${extent_ref}" 2>/dev/null | head -1) || extent_match_count=0
            if [[ "${extent_match_count:-0}" -eq 0 ]]; then
                iscsi_te_orphans+=("$te_id")
                orphan_count=$((orphan_count + 1))
            # Also check if this target-extent references an orphan extent (zvol missing)
            elif [[ " ${iscsi_extent_orphans[*]} " == *" ${extent_ref} "* ]]; then
                iscsi_te_orphans+=("$te_id")
                orphan_count=$((orphan_count + 1))
            fi
        done

        # Check zvols without extents
        local zvol_ids
        zvol_ids=$(echo "$zvols" | { grep -B2 -A2 "\"type\": *\"VOLUME\"" || true; } | \
                  { grep "\"id\": *\"${dataset}/" || true; } | sed 's/.*"id": *"\([^"]*\)".*/\1/' || true)

        for zvol_id in $zvol_ids; do
            local zvol_disk="zvol/${zvol_id}"
            # Use grep -c and capture first line only to avoid newline issues
            local match_count
            match_count=$(echo "$extents" | grep -c "\"disk\": *\"${zvol_disk}\"" 2>/dev/null | head -1) || match_count=0
            if [[ "${match_count:-0}" -eq 0 ]]; then
                iscsi_zvol_orphans+=("$zvol_id")
                orphan_count=$((orphan_count + 1))
            fi
        done
    fi

    # Calculate storage-scoped vs global orphan counts
    local storage_orphan_count=0
    local global_orphan_count=0

    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        storage_orphan_count=$((${#nvme_ns_orphans[@]} + ${#zvol_orphans[@]}))
        global_orphan_count=${#nvme_subsys_orphans[@]}
    else
        storage_orphan_count=$((${#iscsi_extent_orphans[@]} + ${#iscsi_te_orphans[@]} + ${#iscsi_zvol_orphans[@]}))
        global_orphan_count=0
    fi

    # Report findings
    if [[ $orphan_count -eq 0 ]]; then
        success "No orphaned resources found"
        read -rp "Press Enter to continue..."
        return 0
    fi

    # Display orphans grouped by category with reasoning headers
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        # Storage-scoped orphans section
        if [[ $storage_orphan_count -gt 0 ]]; then
            info "Storage Orphans for '$storage_name' ($storage_orphan_count):"
            echo "  Scoped to dataset: $dataset"
            echo

            if [[ ${#nvme_ns_orphans[@]} -gt 0 ]]; then
                echo "  Orphaned Namespaces (${#nvme_ns_orphans[@]}):"
                echo "    These namespaces reference zvols that no longer exist."
                for ns_entry in "${nvme_ns_orphans[@]}"; do
                    local ns_id="${ns_entry%%:*}"
                    local ns_path="${ns_entry#*:}"
                    echo "    • ID: $ns_id, Path: $ns_path"
                done
                echo
            fi

            if [[ ${#zvol_orphans[@]} -gt 0 ]]; then
                echo "  Orphaned Zvols (${#zvol_orphans[@]}):"
                echo "    These zvols exist but have no NVMe namespace exposing them."
                for zvol_id in "${zvol_orphans[@]}"; do
                    echo "    • $zvol_id"
                done
                echo
            fi
        fi

        # Global orphans section (subsystems)
        if [[ ${#nvme_subsys_orphans[@]} -gt 0 ]]; then
            warning "Global Orphans (${#nvme_subsys_orphans[@]}):"
            echo "  These affect ALL storages on this TrueNAS server."
            echo

            echo "  Orphaned Subsystems (${#nvme_subsys_orphans[@]}):"
            echo "    Empty subsystems not referenced by any storage configuration."
            for subsys_entry in "${nvme_subsys_orphans[@]}"; do
                local subsys_id="${subsys_entry%%|*}"
                local rest="${subsys_entry#*|}"
                local subsys_name="${rest%%|*}"
                echo "    • ID: $subsys_id, Name: $subsys_name"
            done
            echo
        fi
    else
        # iSCSI orphans - all storage-scoped
        info "Storage Orphans for '$storage_name' ($storage_orphan_count):"
        echo "  Scoped to dataset: $dataset"
        echo

        if [[ ${#iscsi_extent_orphans[@]} -gt 0 ]]; then
            echo "  Orphaned Extents (${#iscsi_extent_orphans[@]}):"
            echo "    These extents reference zvols that no longer exist."
            for extent_id in "${iscsi_extent_orphans[@]}"; do
                echo "    • ID: $extent_id"
            done
            echo
        fi

        if [[ ${#iscsi_te_orphans[@]} -gt 0 ]]; then
            echo "  Orphaned Target-Extents (${#iscsi_te_orphans[@]}):"
            echo "    These target-extent mappings reference extents that no longer exist."
            for te_id in "${iscsi_te_orphans[@]}"; do
                echo "    • ID: $te_id"
            done
            echo
        fi

        if [[ ${#iscsi_zvol_orphans[@]} -gt 0 ]]; then
            echo "  Orphaned Zvols (${#iscsi_zvol_orphans[@]}):"
            echo "    These zvols exist but have no iSCSI extent exposing them."
            for zvol_id in "${iscsi_zvol_orphans[@]}"; do
                echo "    • $zvol_id"
            done
            echo
        fi
    fi

    # DRYRUN/DELETE prompt
    local action
    read -rp "Type DRYRUN to preview deletion details, or DELETE to remove now: " action

    if [[ "$action" == "DRYRUN" ]]; then
        # Show detailed dry run preview
        clear_screen
        print_banner
        echo
        info "=== DRY RUN PREVIEW ==="
        echo

        local op_num=0

        if [[ "$transport_mode" == "nvme-tcp" ]]; then
            # Storage-scoped operations
            if [[ $storage_orphan_count -gt 0 ]]; then
                echo "Storage-scoped operations (dataset: $dataset):"
                echo

                for ns_entry in "${nvme_ns_orphans[@]}"; do
                    local ns_id="${ns_entry%%:*}"
                    local ns_path="${ns_entry#*:}"
                    ((++op_num))
                    echo "  [$op_num] Delete NVMe namespace ID: $ns_id"
                    echo "      Reason: References $ns_path which no longer exists"
                    echo
                done

                for zvol_id in "${zvol_orphans[@]}"; do
                    ((++op_num))
                    echo "  [$op_num] Delete zvol: $zvol_id"
                    echo "      Reason: No NVMe namespace exposes this zvol"
                    echo
                done
            fi

            # Global operations (subsystems)
            if [[ ${#nvme_subsys_orphans[@]} -gt 0 ]]; then
                echo "Global operations (affects ALL storages on this TrueNAS):"
                echo

                for subsys_entry in "${nvme_subsys_orphans[@]}"; do
                    local subsys_id="${subsys_entry%%|*}"
                    local rest="${subsys_entry#*|}"
                    local subsys_name="${rest%%|*}"
                    ((++op_num))
                    echo "  [$op_num] Delete NVMe subsystem: $subsys_name (ID: $subsys_id)"
                    echo "      Reason: Subsystem is empty and not referenced in any storage.cfg"
                    echo
                done
            fi
        else
            # iSCSI - all storage-scoped
            echo "Storage-scoped operations (dataset: $dataset):"
            echo

            for te_id in "${iscsi_te_orphans[@]}"; do
                ((++op_num))
                echo "  [$op_num] Delete target-extent mapping ID: $te_id"
                echo "      Reason: References an extent that no longer exists"
                echo
            done

            for extent_id in "${iscsi_extent_orphans[@]}"; do
                ((++op_num))
                echo "  [$op_num] Delete extent ID: $extent_id"
                echo "      Reason: References a zvol that no longer exists"
                echo
            done

            for zvol_id in "${iscsi_zvol_orphans[@]}"; do
                ((++op_num))
                echo "  [$op_num] Delete zvol: $zvol_id"
                echo "      Reason: No iSCSI extent exposes this zvol"
                echo
            done
        fi

        info "=== END DRY RUN ($op_num operations) ==="
        echo

        # Post-preview prompt
        local confirm_action
        read -rp "Type DELETE to proceed, or press Enter to cancel: " confirm_action

        if [[ "$confirm_action" != "DELETE" ]]; then
            info "Cleanup cancelled - returning to main menu"
            return 0
        fi
        # Fall through to deletion
    elif [[ "$action" != "DELETE" ]]; then
        # Invalid option - return to menu
        info "Invalid option - returning to main menu"
        read -rp "Press Enter to continue..."
        return 0
    fi

    # Clear screen before deletion
    clear_screen
    print_banner
    echo
    info "Deleting Orphaned Resources"
    echo

    local delete_success=0
    local delete_failed=0

    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        # NVMe/TCP cleanup using WebSocket API with spinner progress

        # Storage-scoped deletions
        if [[ $storage_orphan_count -gt 0 ]]; then
            echo "Storage-scoped (dataset: $dataset):"

            # Delete namespaces first
            for ns_entry in "${nvme_ns_orphans[@]}"; do
                local ns_id="${ns_entry%%:*}"
                local ns_path="${ns_entry#*:}"
                printf "%-40s " "  Namespace $ns_id:"
                start_spinner
                local result rc=0
                result=$(tn_api_call_write "$api_host" "$api_key" "nvmet.namespace.delete" "[$ns_id]" 2>&1) || rc=$?
                stop_spinner
                if [[ $rc -eq 0 ]]; then
                    echo -e "\r\033[K$(printf "%-40s " "  Namespace $ns_id:")${COLOR_GREEN}✓${COLOR_RESET} Deleted"
                    ((++delete_success))
                else
                    echo -e "\r\033[K$(printf "%-40s " "  Namespace $ns_id:")${COLOR_RED}✗${COLOR_RESET} Failed"
                    ((++delete_failed))
                fi
            done

            # Delete orphaned zvols
            for zvol_id in "${zvol_orphans[@]}"; do
                local short_zvol="${zvol_id##*/}"
                printf "%-40s " "  Zvol $short_zvol:"
                start_spinner
                local result rc=0
                result=$(tn_api_call_write "$api_host" "$api_key" "pool.dataset.delete" "[\"$zvol_id\"]" 2>&1) || rc=$?
                stop_spinner
                if [[ $rc -eq 0 ]]; then
                    echo -e "\r\033[K$(printf "%-40s " "  Zvol $short_zvol:")${COLOR_GREEN}✓${COLOR_RESET} Deleted"
                    ((++delete_success))
                else
                    echo -e "\r\033[K$(printf "%-40s " "  Zvol $short_zvol:")${COLOR_RED}✗${COLOR_RESET} Failed"
                    ((++delete_failed))
                fi
            done
            echo
        fi

        # Global deletions (subsystems)
        if [[ ${#nvme_subsys_orphans[@]} -gt 0 ]]; then
            echo "Global (affects all storages):"

            for subsys_entry in "${nvme_subsys_orphans[@]}"; do
                local subsys_id="${subsys_entry%%|*}"
                local rest="${subsys_entry#*|}"
                local subsys_name="${rest%%|*}"
                printf "%-40s " "  Subsystem $subsys_name:"
                start_spinner
                local result rc=0
                # Use force=true to also remove port associations (subsystem is already empty per orphan detection)
                result=$(tn_api_call_write "$api_host" "$api_key" "nvmet.subsys.delete" "[$subsys_id, {\"force\": true}]" 2>&1) || rc=$?
                stop_spinner
                if [[ $rc -eq 0 ]]; then
                    echo -e "\r\033[K$(printf "%-40s " "  Subsystem $subsys_name:")${COLOR_GREEN}✓${COLOR_RESET} Deleted"
                    ((++delete_success))
                else
                    echo -e "\r\033[K$(printf "%-40s " "  Subsystem $subsys_name:")${COLOR_RED}✗${COLOR_RESET} Failed"
                    ((++delete_failed))
                fi
            done
        fi
    else
        # iSCSI cleanup using WebSocket API with spinner progress
        echo "Storage-scoped (dataset: $dataset):"

        # Delete targetextents first (they reference extents)
        for te_id in "${iscsi_te_orphans[@]}"; do
            printf "%-40s " "  Target-extent $te_id:"
            start_spinner
            local result rc=0
            result=$(tn_api_call_write "$api_host" "$api_key" "iscsi.targetextent.delete" "[$te_id]" 2>&1) || rc=$?
            stop_spinner
            if [[ $rc -eq 0 ]]; then
                echo -e "\r\033[K$(printf "%-40s " "  Target-extent $te_id:")${COLOR_GREEN}✓${COLOR_RESET} Deleted"
                ((++delete_success))
            else
                echo -e "\r\033[K$(printf "%-40s " "  Target-extent $te_id:")${COLOR_RED}✗${COLOR_RESET} Failed"
                ((++delete_failed))
            fi
        done

        # Delete extents
        for extent_id in "${iscsi_extent_orphans[@]}"; do
            printf "%-40s " "  Extent $extent_id:"
            start_spinner
            local result rc=0
            result=$(tn_api_call_write "$api_host" "$api_key" "iscsi.extent.delete" "[$extent_id]" 2>&1) || rc=$?
            stop_spinner
            if [[ $rc -eq 0 ]]; then
                echo -e "\r\033[K$(printf "%-40s " "  Extent $extent_id:")${COLOR_GREEN}✓${COLOR_RESET} Deleted"
                ((++delete_success))
            else
                echo -e "\r\033[K$(printf "%-40s " "  Extent $extent_id:")${COLOR_RED}✗${COLOR_RESET} Failed"
                ((++delete_failed))
            fi
        done

        # Delete zvols
        for zvol_id in "${iscsi_zvol_orphans[@]}"; do
            local short_zvol="${zvol_id##*/}"
            printf "%-40s " "  Zvol $short_zvol:"
            start_spinner
            local result rc=0
            result=$(tn_api_call_write "$api_host" "$api_key" "pool.dataset.delete" "[\"$zvol_id\"]" 2>&1) || rc=$?
            stop_spinner
            if [[ $rc -eq 0 ]]; then
                echo -e "\r\033[K$(printf "%-40s " "  Zvol $short_zvol:")${COLOR_GREEN}✓${COLOR_RESET} Deleted"
                ((++delete_success))
            else
                echo -e "\r\033[K$(printf "%-40s " "  Zvol $short_zvol:")${COLOR_RED}✗${COLOR_RESET} Failed"
                ((++delete_failed))
            fi
        done
    fi

    echo
    if [[ $delete_failed -eq 0 ]]; then
        success "Cleanup complete! Deleted $delete_success resource(s)"
    else
        warning "Cleanup finished with errors: $delete_success deleted, $delete_failed failed"
    fi
    read -rp "Press Enter to continue..."
    return 0
}

# Menu: Run health check
menu_health_check() {
    clear_screen
    print_banner
    echo

    # Show header
    info "Health Check"
    echo

    # List available TrueNAS storage
    info "Detecting TrueNAS storage configurations..."
    echo

    if [[ ! -f "$STORAGE_CFG" ]]; then
        warning "No storage.cfg found - please configure storage first"
        read -rp "Press Enter to continue..."
        return 1
    fi

    local storages
    storages=$(grep "^truenasplugin:" "$STORAGE_CFG" 2>/dev/null | awk '{print $2}')

    if [[ -z "$storages" ]]; then
        warning "No TrueNAS storage configured"
        info "Please configure storage first from the main menu"
        read -rp "Press Enter to continue..."
        return 1
    fi

    # Show available storage
    info "Available TrueNAS storage:"
    echo "$storages" | while read -r storage; do
        echo "  • $storage"
    done
    echo

    # Prompt for storage name
    local storage_name
    read -rp "Enter storage name to check (or press Enter for first): " storage_name

    if [[ -z "$storage_name" ]]; then
        storage_name=$(echo "$storages" | head -1)
        info "Using: $storage_name"
    fi

    # Verify storage exists
    if ! echo "$storages" | grep -q "^${storage_name}$"; then
        error "Storage '$storage_name' not found"
        read -rp "Press Enter to continue..."
        return 1
    fi

    # Clear screen and show header for health check execution
    clear_screen
    print_banner
    echo

    info "Health Check"
    echo

    info "Running health check on storage: $storage_name"
    echo

    # Run health check and capture exit code
    # Surface a failed check at the menu boundary but stay successful here:
    # the installer runs under `set -e`, so a nonzero return would abort it.
    local hc_status=0
    run_health_check "$storage_name" || hc_status=$?
    if [[ "$hc_status" -ne 0 ]]; then
        echo
        warning "Health check reported warnings or failures; review the output above"
    fi
    return 0
}

# Extract storage configuration block safely
get_storage_config_value() {
    local storage_name="$1"
    local param_name="$2"
    local config_block

    # Extract only the configuration block for this storage (stop at next storage entry)
    config_block=$(awk "/^truenasplugin: ${storage_name}\$/{flag=1; next} /^truenasplugin:/{flag=0} flag" "$STORAGE_CFG")

    # Extract parameter from block
    echo "$config_block" | grep "^\s*${param_name}" | awk '{print $2}' | head -1
}

# Detect orphaned resources (transport-aware)
detect_orphaned_resources() {
    local storage_name="$1"
    local transport_mode="$2"
    local api_host="$3"
    local api_key="$4"
    local dataset="$5"
    local api_insecure="$6"

    # Honor the storage's configured tn_api_insecure (blank/unset means
    # verify certs, matching the plugin's own default) for the
    # tn_api_call invocations below.
    TN_API_INSECURE="${api_insecure:-0}"

    local orphan_count=0

    if [[ "$transport_mode" == "iscsi" ]]; then
        # iSCSI orphan detection using WebSocket API

        # Fetch extents
        local extents
        extents=$(tn_api_call "$api_host" "$api_key" "iscsi.extent.query" '[[]]' 2>&1) || return 1

        # Fetch zvols
        local zvols
        zvols=$(tn_api_call "$api_host" "$api_key" "pool.dataset.query" '[[["type", "=", "VOLUME"]]]' 2>&1) || return 1

        # Extract extent IDs and disks using grep/sed
        # Parse JSON: look for "id": <number> and "disk": "zvol/..."
        local extent_data
        extent_data=$(echo "$extents" | grep -o '"id": *[0-9]*' | sed 's/"id": *//')

        for extent_id in $extent_data; do
            # Extract disk path for this extent ID
            local extent_disk
            extent_disk=$(echo "$extents" | sed -n "/{/,/}/{ /"'"'"id"'"'": *${extent_id}/,/}/p }" | \
                         grep -o '"disk": *"zvol/[^"]*"' | sed 's/"disk": *"zvol\///' | sed 's/"$//' | head -1)

            [[ -z "$extent_disk" ]] && continue

            # Check if zvol is under our dataset and exists
            if [[ "$extent_disk" == "$dataset/"* ]]; then
                if ! echo "$zvols" | grep -q "\"id\": *\"${extent_disk}\""; then
                    ((orphan_count++))
                fi
            fi
        done

        # Check for orphaned zvols (zvols without extents)
        # Extract zvol IDs that match our dataset and type VOLUME
        local zvol_ids
        zvol_ids=$(echo "$zvols" | grep -B2 -A2 "\"type\": *\"VOLUME\"" | \
                  grep "\"id\": *\"${dataset}/" | sed 's/.*"id": *"\([^"]*\)".*/\1/')

        for zvol_id in $zvol_ids; do
            local zvol_disk="zvol/${zvol_id}"
            if ! echo "$extents" | grep -q "\"disk\": *\"${zvol_disk}\""; then
                ((orphan_count++))
            fi
        done

    else
        # NVMe/TCP mode - delegate to NVMe-specific detection
        set +e
        _detect_orphaned_resources_nvme "$api_host" "$api_key" "$dataset"
        orphan_count=$?
        set -e
        if [[ $orphan_count -eq 255 ]]; then
            return 1
        fi
    fi

    echo "$orphan_count"
}

# Detect orphaned NVMe resources (namespaces without zvols, zvols without namespaces)
# Parameters: api_host, api_key, dataset
# Returns: Count of orphaned resources
# Side effects: Populates global arrays nvme_ns_orphans and zvol_orphans
_detect_orphaned_resources_nvme() {
    local api_host="$1"
    local api_key="$2"
    local dataset="$3"

    # Reset arrays (declared in menu_cleanup_orphans)
    nvme_ns_orphans=()
    zvol_orphans=()
    nvme_subsys_orphans=()
    local orphan_count=0

    # Fetch all zvols from the dataset
    log "INFO" "_detect_orphaned_resources_nvme: Fetching zvols from dataset $dataset"
    local zvols_response
    zvols_response=$(tn_api_call "$api_host" "$api_key" "pool.dataset.query" '[[["type", "=", "VOLUME"]]]' 2>&1)
    if [[ $? -ne 0 || -z "$zvols_response" ]]; then
        log "ERROR" "_detect_orphaned_resources_nvme: Failed to fetch zvols"
        return 255
    fi

    # Extract zvol IDs that are under our dataset and match plugin pattern (vm-XXX-disk-YYY)
    local zvol_ids=()
    while IFS= read -r zvol_id; do
        [[ -n "$zvol_id" ]] && zvol_ids+=("$zvol_id")
    done < <(echo "$zvols_response" | grep -oP '"id"\s*:\s*"'"$dataset"'/vm-[0-9]+-disk-[0-9]+"' | \
             sed 's/"id"\s*:\s*"//;s/"$//')

    log "INFO" "_detect_orphaned_resources_nvme: Found ${#zvol_ids[@]} plugin-managed zvols"

    # Fetch all NVMe namespaces
    log "INFO" "_detect_orphaned_resources_nvme: Fetching NVMe namespaces"
    local ns_response
    ns_response=$(tn_api_call "$api_host" "$api_key" "nvmet.namespace.query" '[[]]' 2>&1)
    if [[ $? -ne 0 || -z "$ns_response" ]]; then
        log "ERROR" "_detect_orphaned_resources_nvme: Failed to fetch namespaces"
        return 255
    fi

    # Parse namespaces into arrays using Perl for proper JSON handling
    # (regex-based parsing fails on nested objects like "subsys": {"id": ...})
    # Output format: ns_id TAB device_path TAB subsys_id
    local ns_ids=()
    local ns_device_paths=()
    local ns_subsys_ids=()
    local ns_parsed
    ns_parsed=$(echo "$ns_response" | perl -MJSON::PP -e '
        my $json = do { local $/; <STDIN> };
        my $data = eval { decode_json($json) } // [];
        for my $ns (@$data) {
            next unless ref($ns) eq "HASH" && defined $ns->{id} && defined $ns->{device_path};
            my $subsys_id = (ref($ns->{subsys}) eq "HASH") ? ($ns->{subsys}{id} // "") : "";
            print "$ns->{id}\t$ns->{device_path}\t$subsys_id\n";
        }
    ' 2>/dev/null)

    while IFS=$'\t' read -r ns_id ns_path ns_subsys; do
        [[ -n "$ns_id" && -n "$ns_path" ]] || continue
        ns_ids+=("$ns_id")
        ns_device_paths+=("$ns_path")
        ns_subsys_ids+=("$ns_subsys")
    done <<< "$ns_parsed"

    log "INFO" "_detect_orphaned_resources_nvme: Found ${#ns_ids[@]} namespaces"

    # Check for orphaned namespaces (namespace points to zvol that doesn't exist)
    for i in "${!ns_ids[@]}"; do
        local ns_id="${ns_ids[$i]}"
        local ns_path="${ns_device_paths[$i]:-}"

        # Skip if no device path
        [[ -z "$ns_path" ]] && continue

        # Extract zvol path from device_path (remove 'zvol/' prefix)
        local zvol_path="${ns_path#zvol/}"

        # Only check namespaces pointing to our dataset
        [[ "$zvol_path" != "$dataset/"* ]] && continue

        # Check if zvol exists in our zvol list
        local zvol_found=false
        for zvol_id in "${zvol_ids[@]}"; do
            if [[ "$zvol_id" == "$zvol_path" ]]; then
                zvol_found=true
                break
            fi
        done

        if [[ "$zvol_found" == "false" ]]; then
            # Namespace points to missing zvol - orphan
            nvme_ns_orphans+=("$ns_id:$ns_path")
            ((orphan_count++))
            log "INFO" "_detect_orphaned_resources_nvme: Orphan namespace id=$ns_id path=$ns_path"
        fi
    done

    # Check for orphaned zvols (zvol exists but no namespace points to it)
    for zvol_id in "${zvol_ids[@]}"; do
        local zvol_path="zvol/$zvol_id"
        local ns_found=false

        for ns_path in "${ns_device_paths[@]}"; do
            if [[ "$ns_path" == "$zvol_path" ]]; then
                ns_found=true
                break
            fi
        done

        if [[ "$ns_found" == "false" ]]; then
            # Zvol has no namespace pointing to it - orphan
            zvol_orphans+=("$zvol_id")
            ((orphan_count++))
            log "INFO" "_detect_orphaned_resources_nvme: Orphan zvol $zvol_id"
        fi
    done

    # Fetch all NVMe subsystems and detect orphans (empty subsystems not in storage.cfg)
    log "INFO" "_detect_orphaned_resources_nvme: Fetching NVMe subsystems"
    local subsys_response
    subsys_response=$(tn_api_call "$api_host" "$api_key" "nvmet.subsys.query" '[[]]' 2>&1)
    if [[ $? -eq 0 && -n "$subsys_response" ]]; then
        # Get list of subsystem NQNs configured in storage.cfg
        local configured_nqns=()
        while IFS= read -r nqn; do
            [[ -n "$nqn" ]] && configured_nqns+=("$nqn")
        done < <(grep -h "tn_subsystem_nqn" /etc/pve/storage.cfg 2>/dev/null | awk '{print $2}')

        log "INFO" "_detect_orphaned_resources_nvme: ${#configured_nqns[@]} subsystems configured in storage.cfg"

        # Get unique subsystem IDs that have namespaces (from earlier Perl parsing)
        local subsys_ids_with_ns=()
        for subsys_id in "${ns_subsys_ids[@]}"; do
            [[ -z "$subsys_id" ]] && continue
            # Check if already in array (dedup)
            local already_added=false
            for existing in "${subsys_ids_with_ns[@]}"; do
                [[ "$existing" == "$subsys_id" ]] && { already_added=true; break; }
            done
            [[ "$already_added" == "false" ]] && subsys_ids_with_ns+=("$subsys_id")
        done

        # Validate: if namespaces exist but no subsystem mappings found, skip subsystem orphan detection
        # This prevents false positives if the JSON structure changes or parsing fails
        if [[ ${#ns_ids[@]} -gt 0 && ${#subsys_ids_with_ns[@]} -eq 0 ]]; then
            log "WARN" "_detect_orphaned_resources_nvme: Found ${#ns_ids[@]} namespaces but could not map to subsystems, skipping subsystem orphan detection"
        else

        # Parse subsystems using Perl and check for orphans
        local subsys_parsed
        subsys_parsed=$(echo "$subsys_response" | perl -MJSON::PP -e '
            my $json = do { local $/; <STDIN> };
            my $data = eval { decode_json($json) } // [];
            for my $s (@$data) {
                next unless ref($s) eq "HASH" && defined $s->{id} && defined $s->{subnqn};
                my $name = $s->{name} // "";
                print "$s->{id}\t$name\t$s->{subnqn}\n";
            }
        ' 2>/dev/null)

        while IFS=$'\t' read -r subsys_id subsys_name subsys_nqn; do
            [[ -z "$subsys_id" || -z "$subsys_nqn" ]] && continue

            # Check if subsystem has any namespaces
            local has_namespaces=false
            for used_id in "${subsys_ids_with_ns[@]}"; do
                if [[ "$used_id" == "$subsys_id" ]]; then
                    has_namespaces=true
                    break
                fi
            done

            # Check if subsystem is configured in storage.cfg
            local is_configured=false
            for cfg_nqn in "${configured_nqns[@]}"; do
                if [[ "$cfg_nqn" == "$subsys_nqn" ]]; then
                    is_configured=true
                    break
                fi
            done

            # Orphan: no namespaces AND not configured
            if [[ "$has_namespaces" == "false" && "$is_configured" == "false" ]]; then
                nvme_subsys_orphans+=("$subsys_id|$subsys_name|$subsys_nqn")
                ((orphan_count++))
                log "INFO" "_detect_orphaned_resources_nvme: Orphan subsystem id=$subsys_id name=$subsys_name nqn=$subsys_nqn"
            fi
        done <<< "$subsys_parsed"
        fi  # End of namespace-to-subsystem mapping validation
    else
        log "WARN" "_detect_orphaned_resources_nvme: Failed to query subsystems, skipping subsystem orphan detection"
    fi

    log "INFO" "_detect_orphaned_resources_nvme: Found $orphan_count orphans (${#nvme_ns_orphans[@]} namespaces, ${#zvol_orphans[@]} zvols, ${#nvme_subsys_orphans[@]} subsystems)"
    # Return orphan count as exit code (0-254 valid, 255 = error)
    return "$orphan_count"
}

# Perform health check on a storage
run_health_check() {
    local storage_name="$1"
    local warnings=0
    local errors=0
    local checks_passed=0
    local checks_total=0
    local checks_skipped=0

    # Helper function for check output
    check_result() {
        local name="$1"
        local status="$2"
        local message="$3"

        printf "%-30s " "${name}:"
        case "$status" in
            OK)
                echo -e "${COLOR_GREEN}✓${COLOR_RESET} $message"
                ((checks_passed++))
                ((checks_total++))
                ;;
            WARNING)
                echo -e "${COLOR_YELLOW}⚠${COLOR_RESET} $message"
                ((warnings++))
                ((checks_total++))
                ;;
            CRITICAL)
                echo -e "${COLOR_RED}✗${COLOR_RESET} $message"
                ((errors++))
                ((checks_total++))
                ;;
            SKIP)
                echo -e "${COLOR_CYAN}-${COLOR_RESET} $message"
                ((checks_skipped++))
                ;;
        esac
    }

    # Check 1: Plugin file installed
    if [[ -f "$PLUGIN_FILE" ]]; then
        local version
        # dpkg keeps the full version including pre-release suffixes; the
        # module string is the fallback for raw installs.
        version=$(dpkg-query -W -f='${Version}' "$APT_PACKAGE_NAME" 2>/dev/null || true)
        if [[ -z "$version" ]]; then
            version=$(perl -ne 'print $1 if /VERSION\s*=\s*\x27([^\x27]+)\x27/' "$PLUGIN_FILE" 2>/dev/null | head -1)
        fi
        [[ -n "$version" ]] || version="unknown"
        check_result "Plugin file" "OK" "Installed v$version"
    else
        check_result "Plugin file" "CRITICAL" "Not installed"
    fi

    # Check 2: Storage configured
    if grep -q "^truenasplugin: ${storage_name}$" "$STORAGE_CFG" 2>/dev/null; then
        check_result "Storage configuration" "OK" "Configured"
    else
        check_result "Storage configuration" "CRITICAL" "Not configured"
        echo
        error "Storage '$storage_name' not found in configuration"
        return 2
    fi

    # Check 3: Storage status
    printf "%-30s " "Storage status:"
    start_spinner
    local space_result
    if pvesm status 2>/dev/null | grep -q "$storage_name.*active"; then
        local total_kb used_kb percent
        read -r total_kb used_kb percent < <(pvesm status 2>/dev/null | grep "$storage_name" | awk '{print $4, $5, $7}')
        # Sanitize values (remove any whitespace/newlines)
        total_kb=$(echo "$total_kb" | tr -d '\n ')
        used_kb=$(echo "$used_kb" | tr -d '\n ')
        percent=$(echo "$percent" | tr -d '\n ')
        # Convert KB to GB
        local used_gb=$(awk "BEGIN {printf \"%.2f\", $used_kb/1024/1024}")
        local total_gb=$(awk "BEGIN {printf \"%.2f\", $total_kb/1024/1024}")
        space_result="${COLOR_GREEN}✓${COLOR_RESET} Active (${used_gb}GB / ${total_gb}GB used, ${percent})"
        ((checks_passed++))
    else
        space_result="${COLOR_YELLOW}⚠${COLOR_RESET} Inactive or not accessible"
        ((warnings++))
    fi
    stop_spinner
    echo -e "\r$(printf "%-30s " "Storage status:")${space_result}"
    ((checks_total++))

    # Check 4: Content type
    local content
    content=$(get_storage_config_value "$storage_name" "content")
    if [[ "$content" == "images" || "$content" == "images,rootdir" || "$content" == "rootdir,images" ]]; then
        check_result "Content type" "OK" "$content"
    elif [[ -n "$content" ]]; then
        check_result "Content type" "WARNING" "$content (should include 'images' and optionally 'rootdir')"
    else
        check_result "Content type" "WARNING" "Not configured"
    fi

    # Check 5: TrueNAS API reachability
    local api_host
    api_host=$(get_storage_config_value "$storage_name" "tn_api_host")
    local api_port
    api_port=$(get_storage_config_value "$storage_name" "tn_api_port")
    api_port=${api_port:-443}
    TN_API_PORT="$api_port"
    # Honor the storage's configured tn_api_insecure (blank/unset means
    # verify certs, matching the plugin's own default) for the
    # tn_api_call invocations below.
    TN_API_INSECURE="$(get_storage_config_value "$storage_name" "tn_api_insecure")"
    TN_API_INSECURE="${TN_API_INSECURE:-0}"

    if [[ -n "$api_host" ]]; then
        printf "%-30s " "TrueNAS API:"
        start_spinner
        local api_result
        # bash's /dev/tcp does not understand bracketed IPv6 ("[::1]"); strip brackets for the probe
        local api_host_bare="${api_host#\[}"
        api_host_bare="${api_host_bare%\]}"
        local api_host_display="$api_host"
        [[ "$api_host_display" == *:* && "$api_host_display" != \[* ]] && api_host_display="[$api_host_display]"
        if timeout 5 bash -c ">/dev/tcp/$api_host_bare/$api_port" 2>/dev/null; then
            api_result="${COLOR_GREEN}✓${COLOR_RESET} Reachable on $api_host_display:$api_port"
            ((checks_passed++))
        else
            api_result="${COLOR_RED}✗${COLOR_RESET} Cannot reach $api_host_display:$api_port"
            ((errors++))
        fi
        stop_spinner
        echo -e "\r$(printf "%-30s " "TrueNAS API:")${api_result}"
        ((checks_total++))
    else
        check_result "TrueNAS API" "CRITICAL" "API host not configured"
    fi

    # Check 5b: API authentication
    #
    # Use auth.me (no role required) instead of system.info (needs
    # READONLY_ADMIN) or core.ping (which does not require auth at all
    # and would give a false green on a bogus/revoked API key). The
    # least-privilege role set documented in wiki/API-Permissions.md
    # deliberately does NOT include READONLY_ADMIN, so a system.info
    # probe rejects valid least-privilege keys with a misleading
    # "auth failed" message; core.ping accepts bogus keys because it
    # is no_auth_required. auth.me splits the difference: it requires
    # a real authenticated session but no role, so it works for every
    # valid API key (least-privilege or full-admin) and cleanly refuses
    # bogus/revoked ones. (issues #113, #93; matches the plugin's own
    # _preflight_check_alloc auth probe.)
    local api_key_early
    api_key_early=$(get_storage_config_value "$storage_name" "tn_api_key")
    if [[ -n "$api_host" ]] && [[ -n "$api_key_early" ]]; then
        printf "%-30s " "API authentication:"
        start_spinner
        local auth_result auth_err
        # Keep stderr (the error text) and discard stdout (the auth.me result).
        if auth_err=$(tn_api_call "$api_host" "$api_key_early" "auth.me" '[]' 2>&1 >/dev/null); then
            auth_result="${COLOR_GREEN}✓${COLOR_RESET} Authenticated"
            ((checks_passed++))
        else
            auth_result="${COLOR_RED}✗${COLOR_RESET} $(describe_api_error "$auth_err")"
            ((errors++))
        fi
        stop_spinner
        echo -e "\r\033[K$(printf "%-30s " "API authentication:")${auth_result}"
        ((checks_total++))
    elif [[ -n "$api_host" ]]; then
        check_result "API authentication" "CRITICAL" "No tn_api_key for $storage_name in /etc/pve/storage.cfg"
    else
        check_result "API authentication" "SKIP" "Cannot check (missing API config)"
    fi

    # Detect transport mode (needed for service check and later checks)
    local transport_mode
    transport_mode=$(get_storage_config_value "$storage_name" "tn_transport_mode")
    transport_mode=${transport_mode:-iscsi}  # Default to iscsi if not specified

    # Check 5c: TrueNAS target service status
    if [[ -n "$api_host" ]] && [[ -n "$api_key_early" ]]; then
        local service_name
        if [[ "$transport_mode" == "nvme-tcp" ]]; then
            service_name="nvmet"
        else
            service_name="iscsitarget"
        fi
        printf "%-30s " "TrueNAS $service_name service:"
        start_spinner
        local svc_result svc_response
        svc_response=$(tn_api_call "$api_host" "$api_key_early" "service.query" "[[[\"service\",\"=\",\"$service_name\"]]]" 2>/dev/null)
        if [[ -n "$svc_response" ]] && echo "$svc_response" | grep -q '"state"'; then
            local svc_state
            svc_state=$(echo "$svc_response" | grep -oP '"state"\s*:\s*"\K[^"]+' | head -1)
            if [[ "$svc_state" == "RUNNING" ]]; then
                svc_result="${COLOR_GREEN}✓${COLOR_RESET} Running"
                ((checks_passed++))
            else
                svc_result="${COLOR_RED}✗${COLOR_RESET} Not running (state: $svc_state)"
                ((errors++))
            fi
        else
            svc_result="${COLOR_YELLOW}⚠${COLOR_RESET} Could not query service status"
            ((warnings++))
        fi
        stop_spinner
        echo -e "\r\033[K$(printf "%-30s " "TrueNAS $service_name service:")${svc_result}"
        ((checks_total++))
    else
        check_result "TrueNAS service" "SKIP" "Cannot check (missing API config)"
    fi

    # Check 6: Dataset configuration
    local dataset
    dataset=$(get_storage_config_value "$storage_name" "tn_dataset")
    if [[ -n "$dataset" ]]; then
        check_result "Dataset" "OK" "$dataset"
    else
        check_result "Dataset" "CRITICAL" "Not configured"
    fi

    # Check 6.5: Dataset type validation (must be FILESYSTEM, not VOLUME)
    local api_key
    api_key=$(get_storage_config_value "$storage_name" "tn_api_key")
    local api_insecure
    api_insecure=$(get_storage_config_value "$storage_name" "tn_api_insecure")

    if [[ -n "$dataset" ]] && [[ -n "$api_host" ]] && [[ -n "$api_key" ]]; then
        printf "%-30s " "Dataset type:"
        start_spinner

        # Make WebSocket API call to fetch dataset
        local dataset_info
        dataset_info=$(tn_api_call "$api_host" "$api_key" "pool.dataset.query" "[[[\"id\",\"=\",\"$dataset\"]],{\"extra\":{\"retrieve_children\":false}}]" 2>/dev/null)
        local api_status=$?

        stop_spinner

        if [[ $api_status -ne 0 ]] || [[ -z "$dataset_info" ]]; then
            # API call failed - warn but don't fail critically
            local dataset_result="${COLOR_YELLOW}⚠${COLOR_RESET} Cannot validate (API error)"
            echo -e "\r$(printf "%-30s " "Dataset type:")${dataset_result}"
            ((warnings++))
            ((checks_total++))
        else
            # Parse JSON to extract dataset type
            local ds_type
            ds_type=$(echo "$dataset_info" | grep -A6 '"type"' | head -1 | sed -E 's/.*"type": *"([^"]+)".*/\1/')

            local dataset_result
            if [[ "$ds_type" == "FILESYSTEM" ]]; then
                dataset_result="${COLOR_GREEN}✓${COLOR_RESET} FILESYSTEM (correct)"
                ((checks_passed++))
            elif [[ "$ds_type" == "VOLUME" ]]; then
                dataset_result="${COLOR_RED}✗${COLOR_RESET} VOLUME (must be FILESYSTEM - zvols cannot have child zvols)"
                ((errors++))
            elif [[ -n "$ds_type" ]]; then
                dataset_result="${COLOR_YELLOW}⚠${COLOR_RESET} Unknown type: $ds_type"
                ((warnings++))
            else
                dataset_result="${COLOR_RED}✗${COLOR_RESET} Dataset not found on TrueNAS"
                ((errors++))
            fi

            echo -e "\r$(printf "%-30s " "Dataset type:")${dataset_result}"
            ((checks_total++))
        fi
    else
        check_result "Dataset type" "SKIP" "Missing dataset or API config"
    fi

    # Check 7: Transport-specific target/subsystem configuration
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        # Check for nvme-cli
        if check_nvme_cli; then
            check_result "nvme-cli" "OK" "Installed"
        else
            check_result "nvme-cli" "CRITICAL" "Not installed (required for NVMe/TCP)"
        fi

        # Check subsystem NQN
        local subsystem_nqn
        subsystem_nqn=$(get_storage_config_value "$storage_name" "tn_subsystem_nqn")
        if [[ -n "$subsystem_nqn" ]]; then
            check_result "Subsystem NQN" "OK" "$subsystem_nqn"
        else
            check_result "Subsystem NQN" "CRITICAL" "Not configured"
        fi

        # Check host NQN
        local hostnqn
        hostnqn=$(get_storage_config_value "$storage_name" "tn_hostnqn")
        if [[ -n "$hostnqn" ]]; then
            check_result "Host NQN" "OK" "$hostnqn"
        elif [[ -f /etc/nvme/hostnqn ]]; then
            local system_hostnqn
            system_hostnqn=$(cat /etc/nvme/hostnqn 2>/dev/null | tr -d '\n')
            check_result "Host NQN" "OK" "Using system: $system_hostnqn"
        else
            check_result "Host NQN" "WARNING" "Not configured (will use system default)"
        fi

        # Check NVMe namespace conflict (shared subsystem)
        if [[ -n "$subsystem_nqn" ]]; then
            local conflicting_storage
            if conflicting_storage=$(check_subsystem_in_use "$subsystem_nqn" "$storage_name"); then
                check_result "Namespace conflict" "CRITICAL" "Shares subsystem NQN with '${conflicting_storage}'"
            else
                check_result "Namespace conflict" "OK" "No conflicts"
            fi
        fi
    else
        # iSCSI mode - check target IQN
        local target_iqn
        target_iqn=$(get_storage_config_value "$storage_name" "tn_target_iqn")
        if [[ -n "$target_iqn" ]]; then
            check_result "Target IQN" "OK" "$target_iqn"
        else
            check_result "Target IQN" "CRITICAL" "Not configured"
        fi
    fi

    # Check 8: Discovery portal
    local discovery_portal
    discovery_portal=$(get_storage_config_value "$storage_name" "tn_discovery_portal")
    if [[ -n "$discovery_portal" ]]; then
        check_result "Discovery portal" "OK" "$discovery_portal"
    else
        check_result "Discovery portal" "CRITICAL" "Not configured"
    fi

    # Check 9: Sessions/Connections (transport-specific)
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        if [[ -n "$subsystem_nqn" ]]; then
            printf "%-30s " "NVMe connections:"
            start_spinner
            local nvme_result
            if check_nvme_cli && nvme list-subsys 2>/dev/null | grep -q "$subsystem_nqn"; then
                local path_count live_count
                path_count=$(nvme list-subsys 2>/dev/null | grep -A50 "$subsystem_nqn" | grep -c " tcp " || echo "0")
                live_count=$(nvme list-subsys 2>/dev/null | grep -A50 "$subsystem_nqn" | grep -c " live$" || echo "0")
                # Sanitize values (remove any whitespace/newlines)
                path_count=$(echo "$path_count" | head -1 | tr -d '\n ')
                live_count=$(echo "$live_count" | head -1 | tr -d '\n ')
                nvme_result="${COLOR_GREEN}✓${COLOR_RESET} Connected (${path_count} path(s), ${live_count} live)"
                ((checks_passed++))
            else
                nvme_result="${COLOR_YELLOW}⚠${COLOR_RESET} Not connected"
                ((warnings++))
            fi
            stop_spinner
            echo -e "\r\033[K$(printf "%-30s " "NVMe connections:")${nvme_result}"
            ((checks_total++))
        else
            check_result "NVMe connections" "SKIP" "Cannot check (no subsystem NQN)"
        fi

        # Check 9b: NVMe device files
        if [[ -n "$subsystem_nqn" ]]; then
            printf "%-30s " "NVMe device files:"
            start_spinner
            local dev_result
            local nvme_devs
            nvme_devs=$(nvme list 2>/dev/null | grep -c "^/dev/nvme" || echo "0")
            nvme_devs=$(echo "$nvme_devs" | head -1 | tr -d '\n ')
            if [[ "$nvme_devs" -gt 0 ]]; then
                dev_result="${COLOR_GREEN}✓${COLOR_RESET} $nvme_devs device(s) found"
                ((checks_passed++))
            else
                dev_result="${COLOR_YELLOW}⚠${COLOR_RESET} No NVMe devices found (namespaces may not be published)"
                ((warnings++))
            fi
            stop_spinner
            echo -e "\r\033[K$(printf "%-30s " "NVMe device files:")${dev_result}"
            ((checks_total++))
        fi
    else
        # iSCSI sessions check
        if [[ -n "$target_iqn" ]]; then
            printf "%-30s " "iSCSI sessions:"
            start_spinner
            local session_count
            session_count=$(iscsiadm -m session 2>/dev/null | grep -c "$target_iqn" || echo "0")
            session_count=$(echo "$session_count" | head -1 | tr -d '\n ')

            # Check node.startup configuration for all portals
            local auto_startup_count=0
            local total_nodes=0
            if command -v iscsiadm &> /dev/null; then
                while IFS= read -r line; do
                    # Format is: portal,tpgt iqn
                    local portal
                    portal=$(echo "$line" | awk '{print $1}')
                    local iqn
                    iqn=$(echo "$line" | awk '{print $2}')
                    if [[ "$iqn" == "$target_iqn" ]] && [[ -n "$portal" ]]; then
                        ((total_nodes++))
                        local startup_val
                        startup_val=$(iscsiadm -m node --targetname "$target_iqn" -p "$portal" -o show 2>/dev/null | grep "^node.startup" | awk '{print $NF}' | head -1)
                        if [[ "$startup_val" == "automatic" ]]; then
                            ((auto_startup_count++))
                        fi
                    fi
                done < <(iscsiadm -m node 2>/dev/null | grep "$target_iqn")
            fi

            local iscsi_result
            if [[ "$session_count" -gt 0 ]]; then
                iscsi_result="${COLOR_GREEN}✓${COLOR_RESET} $session_count active session(s)"
                ((checks_passed++))
            elif [[ "$auto_startup_count" -gt 0 ]]; then
                # No active sessions but auto-startup is configured - this is OK
                iscsi_result="${COLOR_GREEN}✓${COLOR_RESET} Configured (auto-reconnect: ${auto_startup_count}/${total_nodes} portals)"
                ((checks_passed++))
            elif [[ "$total_nodes" -gt 0 ]]; then
                # Nodes exist but no auto-startup configured
                iscsi_result="${COLOR_YELLOW}⚠${COLOR_RESET} Not configured for auto-startup"
                ((warnings++))
            else
                # No nodes configured at all
                iscsi_result="${COLOR_YELLOW}⚠${COLOR_RESET} No sessions or nodes configured"
                ((warnings++))
            fi
            stop_spinner
            echo -e "\r$(printf "%-30s " "iSCSI sessions:")${iscsi_result}"
            ((checks_total++))
        else
            check_result "iSCSI sessions" "SKIP" "Cannot check (no target IQN)"
        fi
    fi

    # Check 10: Multipath configuration (transport-specific)
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        # Check native NVMe multipath
        local portals
        portals=$(get_storage_config_value "$storage_name" "tn_portals")
        if [[ -n "$portals" ]]; then
            if [[ -f /sys/module/nvme_core/parameters/multipath ]]; then
                local nvme_mp
                nvme_mp=$(cat /sys/module/nvme_core/parameters/multipath 2>/dev/null)
                if [[ "$nvme_mp" == "Y" ]]; then
                    check_result "Native multipath" "OK" "Enabled (kernel)"
                else
                    check_result "Native multipath" "WARNING" "Disabled in kernel"
                fi
            else
                check_result "Native multipath" "WARNING" "Cannot detect (nvme_core not loaded)"
            fi
        else
            check_result "Native multipath" "SKIP" "No additional portals configured"
        fi
    else
        # iSCSI multipath check
        local use_multipath
        use_multipath=$(get_storage_config_value "$storage_name" "tn_use_multipath")
        if [[ "$use_multipath" == "1" ]]; then
            if command -v multipath &> /dev/null; then
                local mpath_count
                mpath_count=$(multipath -ll 2>/dev/null | grep -c "dm-" 2>/dev/null || echo "0")
                mpath_count=$(echo "$mpath_count" | head -1 | tr -d '\n ')
                if [[ "$mpath_count" -gt 0 ]]; then
                    check_result "Multipath" "OK" "$mpath_count device(s)"
                else
                    check_result "Multipath" "WARNING" "Enabled but no devices"
                fi
            else
                check_result "Multipath" "WARNING" "Enabled but multipath-tools not installed"
            fi
        else
            check_result "Multipath" "SKIP" "Not enabled"
        fi
    fi

    # Check 11: Orphaned resources (iSCSI only)
    if [[ "$transport_mode" == "iscsi" ]]; then
        local api_host
        api_host=$(get_storage_config_value "$storage_name" "tn_api_host")
        local api_key
        api_key=$(get_storage_config_value "$storage_name" "tn_api_key")
        local api_insecure
        api_insecure=$(get_storage_config_value "$storage_name" "tn_api_insecure")
        TN_API_PORT="$(get_storage_config_value "$storage_name" "tn_api_port" 2>/dev/null || true)"
        TN_API_PORT="${TN_API_PORT:-443}"

        if [[ -n "$api_host" ]] && [[ -n "$api_key" ]] && [[ -n "$dataset" ]]; then
            printf "%-30s " "Orphaned resources:"
            start_spinner
            local orphan_result
            local orphan_count
            orphan_count=$(detect_orphaned_resources "$storage_name" "$transport_mode" "$api_host" "$api_key" "$dataset" "$api_insecure" 2>/dev/null)

            if [[ $? -eq 0 ]] && [[ -n "$orphan_count" ]]; then
                if [[ "$orphan_count" -eq 0 ]]; then
                    orphan_result="${COLOR_GREEN}✓${COLOR_RESET} None found"
                    ((checks_passed++))
                else
                    orphan_result="${COLOR_YELLOW}⚠${COLOR_RESET} Found $orphan_count orphan(s) (use Diagnostics > Cleanup orphans)"
                    ((warnings++))
                fi
            else
                orphan_result="${COLOR_YELLOW}⚠${COLOR_RESET} Check skipped (API error)"
                ((warnings++))
            fi
            stop_spinner
            echo -e "\r$(printf "%-30s " "Orphaned resources:")${orphan_result}"
            ((checks_total++))
        else
            check_result "Orphaned resources" "SKIP" "Cannot check (missing API config)"
        fi
    else
        # NVMe/TCP mode - detect orphaned namespaces/zvols/subsystems
        local api_host_nvme
        api_host_nvme=$(get_storage_config_value "$storage_name" "tn_api_host")
        local api_key_nvme
        api_key_nvme=$(get_storage_config_value "$storage_name" "tn_api_key")
        local api_insecure_nvme
        api_insecure_nvme=$(get_storage_config_value "$storage_name" "tn_api_insecure")
        TN_API_PORT="$(get_storage_config_value "$storage_name" "tn_api_port" 2>/dev/null || true)"
        TN_API_PORT="${TN_API_PORT:-443}"
        # Honor the storage's configured tn_api_insecure (blank/unset
        # means verify certs, matching the plugin's own default).
        TN_API_INSECURE="${api_insecure_nvme:-0}"

        if [[ -n "$api_host_nvme" ]] && [[ -n "$api_key_nvme" ]] && [[ -n "$dataset" ]]; then
            printf "%-30s " "Orphaned resources:"
            start_spinner
            local orphan_result
            local orphan_count
            orphan_count=$(detect_orphaned_resources "$storage_name" "$transport_mode" "$api_host_nvme" "$api_key_nvme" "$dataset" "$api_insecure_nvme" 2>/dev/null)

            if [[ $? -eq 0 ]] && [[ -n "$orphan_count" ]]; then
                if [[ "$orphan_count" -eq 0 ]]; then
                    orphan_result="${COLOR_GREEN}✓${COLOR_RESET} None found"
                    ((checks_passed++))
                else
                    orphan_result="${COLOR_YELLOW}⚠${COLOR_RESET} Found $orphan_count orphan(s) (use Diagnostics > Cleanup orphans)"
                    ((warnings++))
                fi
            else
                orphan_result="${COLOR_YELLOW}⚠${COLOR_RESET} Check skipped (API error)"
                ((warnings++))
            fi
            stop_spinner
            echo -e "\r\033[K$(printf "%-30s " "Orphaned resources:")${orphan_result}"
            ((checks_total++))
        else
            check_result "Orphaned resources" "SKIP" "Cannot check (missing API config)"
        fi
    fi

    # Check 12: PVE daemon status
    if systemctl is-active --quiet pvedaemon; then
        check_result "PVE daemon" "OK" "Running"
    else
        check_result "PVE daemon" "CRITICAL" "Not running"
    fi

    # Check 12b: pvestatd status
    if systemctl is-active --quiet pvestatd; then
        check_result "PVE stat daemon" "OK" "Running"
    else
        check_result "PVE stat daemon" "CRITICAL" "Not running"
    fi

    # Check 13: Weight volume presence (iSCSI only)
    if [[ "$transport_mode" == "iscsi" ]]; then
        local weight_check_failed=0
        local weight_name=""

        # Get target IQN to derive weight volume name
        local target_iqn
        target_iqn=$(get_storage_config_value "$storage_name" "tn_target_iqn")

        # Derive weight name from IQN (same logic as plugin)
        # Extract suffix from IQN (e.g., "iqn.2005-10.org.freenas.ctl:proxmox" -> "proxmox")
        local target_suffix="$target_iqn"
        if [[ "$target_iqn" =~ :([^:]+)$ ]]; then
            target_suffix="${BASH_REMATCH[1]}"
        fi
        # Sanitize for zvol name (replace non-alphanumeric with dash)
        target_suffix=$(echo "$target_suffix" | sed 's/[^a-zA-Z0-9]/-/g; s/-\+/-/g; s/^-//; s/-$//')

        # Weight zvol naming has changed across releases. Check all three
        # historical names, newest first (issue #125 — reporter saw this
        # healthcheck flag a freshly provisioned storage as "Weight zvol
        # missing" because install.sh was only looking for the two
        # legacy forms while the plugin had been creating the canonical
        # name since v2.0.20).
        #
        #   canonical (v2.0.20+): pve-weight-<suffix>-<sha1(iqn)[0:8]>
        #   legacy    (pre-2.0.20): pve-weight-<suffix>
        #   very-old              : pve-plugin-weight
        #
        # The 8-char hash disambiguates sanitized-suffix collisions
        # (e.g. iqn ...:target.foo and ...:target-foo both sanitize to
        # "target-foo"). sha1sum is in GNU coreutils, present on PVE.
        local iqn_hash8
        iqn_hash8=$(printf '%s' "$target_iqn" | sha1sum | cut -c1-8)
        local weight_name_canonical="pve-weight-${target_suffix}-${iqn_hash8}"
        local weight_name_legacy="pve-weight-${target_suffix}"
        local weight_name_very_old="pve-plugin-weight"

        local weight_zvol_canonical="${dataset}/${weight_name_canonical}"
        local weight_zvol_legacy="${dataset}/${weight_name_legacy}"
        local weight_zvol_very_old="${dataset}/${weight_name_very_old}"

        local zvol_response
        zvol_response=$(tn_api_call "$api_host" "$api_key" "pool.dataset.query" "[[[\"id\",\"=\",\"$weight_zvol_canonical\"]]]" 2>/dev/null)
        if echo "$zvol_response" | grep -q '"id"'; then
            weight_name="$weight_name_canonical"
        else
            zvol_response=$(tn_api_call "$api_host" "$api_key" "pool.dataset.query" "[[[\"id\",\"=\",\"$weight_zvol_legacy\"]]]" 2>/dev/null)
            if echo "$zvol_response" | grep -q '"id"'; then
                weight_name="$weight_name_legacy"
            else
                zvol_response=$(tn_api_call "$api_host" "$api_key" "pool.dataset.query" "[[[\"id\",\"=\",\"$weight_zvol_very_old\"]]]" 2>/dev/null)
                if echo "$zvol_response" | grep -q '"id"'; then
                    weight_name="$weight_name_very_old"
                else
                    check_result "Weight volume presence" "WARNING" "Weight zvol missing"
                    weight_check_failed=1
                fi
            fi
        fi

        # Check if weight extent exists (only if zvol exists) - lookup by disk path
        if [[ $weight_check_failed -eq 0 ]] && [[ -n "$weight_name" ]]; then
            local weight_disk_path="zvol/${dataset}/${weight_name}"
            local extent_response
            extent_response=$(tn_api_call "$api_host" "$api_key" "iscsi.extent.query" "[[[\"disk\",\"=\",\"$weight_disk_path\"]]]" 2>/dev/null)

            if ! echo "$extent_response" | grep -q "\"disk\"[[:space:]]*:[[:space:]]*\"$weight_disk_path\""; then
                check_result "Weight volume presence" "WARNING" "Weight extent missing"
                weight_check_failed=1
            fi
        fi

        # If both exist, report OK
        if [[ $weight_check_failed -eq 0 ]]; then
            check_result "Weight volume presence" "OK" "Present ($weight_name)"
        fi
    else
        # NVMe/TCP mode - skip weight check (not applicable)
        check_result "Weight volume presence" "SKIP" "Not applicable for NVMe/TCP"
    fi

    # Check 14: Cluster parity — multipath/iscsid functional parity across
    # cluster nodes (#21). Read-only; per-node detail lines plus one
    # aggregate row. Never aborts the health check.
    local -a parity_nodes=()
    mapfile -t parity_nodes < <(get_cluster_nodes 2>/dev/null) || true
    if [[ ${#parity_nodes[@]} -le 1 ]]; then
        check_result "Cluster parity" "SKIP" "Not applicable (single node)"
    else
        local parity_kind parity_target
        if [[ "$transport_mode" == "nvme-tcp" ]]; then
            parity_kind="nvme"
            parity_target="${subsystem_nqn:-}"
        else
            parity_kind="iscsi"
            parity_target="${target_iqn:-}"
        fi
        if [[ -z "$parity_target" ]]; then
            check_result "Cluster parity" "SKIP" "No target configured"
        else
            # Gather: one local or ssh round-trip per node
            local -a p_names=() p_ips=() p_facts=() p_rcs=()
            local cur_node pname pip facts p_rc
            cur_node=$(get_current_node_name)
            printf "%-30s " "Cluster parity:"
            start_spinner
            for pip_full in "${parity_nodes[@]}"; do
                pname="${pip_full%%:*}"
                pip="${pip_full##*:}"
                if [[ "$pname" == "$cur_node" ]]; then
                    if facts=$(collect_parity_facts "$parity_kind" "$parity_target" "" 2>/dev/null); then
                        p_rc=0
                    else
                        p_rc=$?
                    fi
                else
                    if facts=$(collect_parity_facts "$parity_kind" "$parity_target" "$pip" 2>/dev/null); then
                        p_rc=0
                    else
                        p_rc=$?
                    fi
                fi
                p_names+=("$pname")
                p_ips+=("$pip")
                p_facts+=("$facts")
                p_rcs+=("$p_rc")
            done
            stop_spinner

            # Evaluate: cluster maxima + per-node verdicts
            local max_recs=0 max_sess=0 max_luns=0
            local -a p_recs=() p_sess=() p_luns=() p_status=()
            local i fr fs fl
            for i in "${!p_facts[@]}"; do
                if [[ "${p_facts[$i]}" =~ ^([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
                    fr="${BASH_REMATCH[1]}"
                    fs="${BASH_REMATCH[2]}"
                    fl="${BASH_REMATCH[3]}"
                else
                    fr=""
                    fs=""
                    fl=""
                fi
                p_recs[i]="$fr"
                p_sess[i]="$fs"
                p_luns[i]="$fl"
                if [[ -n "$fr" && "$fr" -gt "$max_recs" ]]; then max_recs="$fr"; fi
                if [[ -n "$fs" && "$fs" -gt "$max_sess" ]]; then max_sess="$fs"; fi
                if [[ -n "$fl" && "$fl" -gt "$max_luns" ]]; then max_luns="$fl"; fi
            done
            local parity_errors=0 parity_warnings=0
            for i in "${!p_facts[@]}"; do
                if [[ -z "${p_recs[$i]}" ]]; then
                    # Distinguish a collector that failed (SSH down, node
                    # unreachable, collector crashed) from one that ran but
                    # produced unparseable output.
                    if [[ "${p_rcs[$i]}" != "0" ]]; then
                        p_status[i]="WARN no data (collector failed -- node unreachable or SSH error)"
                    else
                        p_status[i]="WARN no data (collector returned malformed output)"
                    fi
                    ((parity_warnings++))
                elif [[ "$parity_kind" == "nvme" ]]; then
                    if [[ "${p_recs[$i]}" -eq 0 ]]; then
                        p_status[i]="CRIT subsystem not connected"
                        ((parity_errors++))
                    elif [[ "${p_luns[$i]}" -eq 0 && "$max_luns" -gt 0 ]]; then
                        p_status[i]="CRIT 0 live namespaces (cluster sees $max_luns)"
                        ((parity_errors++))
                    elif [[ "${p_luns[$i]}" -lt "$max_luns" ]]; then
                        p_status[i]="WARN only ${p_luns[$i]}/$max_luns live namespace(s)"
                        ((parity_warnings++))
                    else
                        p_status[i]="OK connected, ${p_luns[$i]} live namespace(s)"
                    fi
                else
                    if [[ "${p_recs[$i]}" -eq 0 ]]; then
                        p_status[i]="CRIT no node records for target"
                        ((parity_errors++))
                    elif [[ "${p_recs[$i]}" -lt "$max_recs" ]]; then
                        p_status[i]="WARN only ${p_recs[$i]}/$max_recs portal record(s)"
                        ((parity_warnings++))
                    elif [[ "${p_sess[$i]}" -eq 0 && "$max_sess" -gt 0 ]]; then
                        p_status[i]="WARN no active sessions (cluster sees $max_sess)"
                        ((parity_warnings++))
                    elif [[ "${p_sess[$i]}" -gt 0 && "${p_luns[$i]}" -eq 0 && "$max_luns" -gt 0 ]]; then
                        p_status[i]="CRIT session(s) active but 0 LUNs visible (cluster sees $max_luns)"
                        ((parity_errors++))
                    elif [[ "${p_sess[$i]}" -gt 0 && "${p_luns[$i]}" -lt "$max_luns" ]]; then
                        p_status[i]="WARN only ${p_luns[$i]}/$max_luns LUN(s) visible"
                        ((parity_warnings++))
                    elif [[ "${p_sess[$i]}" -gt 0 ]]; then
                        p_status[i]="OK ${p_recs[$i]} record(s), ${p_sess[$i]} session(s), ${p_luns[$i]} LUN(s)"
                    else
                        p_status[i]="OK ${p_recs[$i]} record(s), no active sessions (login on demand)"
                    fi
                fi
            done

            # Aggregate row, then per-node detail lines
            local parity_icon parity_msg
            if [[ $parity_errors -gt 0 ]]; then
                parity_icon="${COLOR_RED}✗"
                parity_msg="$parity_errors critical, $parity_warnings warning(s) across ${#p_facts[@]} nodes"
                ((errors++))
            elif [[ $parity_warnings -gt 0 ]]; then
                parity_icon="${COLOR_YELLOW}⚠"
                parity_msg="$parity_warnings of ${#p_facts[@]} node(s) inconsistent"
                ((warnings++))
            else
                parity_icon="${COLOR_GREEN}✓"
                parity_msg="All ${#p_facts[@]} nodes consistent"
                ((checks_passed++))
            fi
            ((checks_total++))
            echo -e "\r$(printf "%-30s " "Cluster parity:")${parity_icon}${COLOR_RESET} ${parity_msg} (${parity_kind})"
            for i in "${!p_facts[@]}"; do
                local lvl="${p_status[$i]%% *}"
                local detail="${p_status[$i]#* }"
                case "$lvl" in
                    OK)   printf "  %-28s ${COLOR_GREEN}✓${COLOR_RESET} %s\n" "${p_names[$i]} (${p_ips[$i]})" "$detail" ;;
                    WARN) printf "  %-28s ${COLOR_YELLOW}⚠${COLOR_RESET} %s\n" "${p_names[$i]} (${p_ips[$i]})" "$detail" ;;
                    *)    printf "  %-28s ${COLOR_RED}✗${COLOR_RESET} %s\n" "${p_names[$i]} (${p_ips[$i]})" "$detail" ;;
                esac
            done
        fi
    fi

    # Summary
    echo
    info "Health Summary:"
    if [[ $checks_skipped -gt 0 ]]; then
        echo "  Checks passed: $checks_passed/$checks_total ($checks_skipped not applicable)"
    else
        echo "  Checks passed: $checks_passed/$checks_total"
    fi

    if [[ $errors -gt 0 ]]; then
        error "Status: CRITICAL ($errors error(s), $warnings warning(s))"
        return 2
    elif [[ $warnings -gt 0 ]]; then
        warning "Status: WARNING ($warnings warning(s))"
        return 1
    else
        success "Status: HEALTHY"
        return 0
    fi
}

menu_view_versions() {
    clear_screen
    print_banner
    echo

    info "Fetching releases from GitHub..."
    local releases
    if ! releases=$(get_all_releases 2>/dev/null); then
        error "Failed to fetch releases"
        if [[ "${NON_INTERACTIVE:-}" != "true" ]]; then
            read -rp "Press Enter to continue..."
        fi
        return 0
    fi

    local -a version_array=()
    local -a prerelease_array=()

    local release_count=0
    local current_block=""
    local tag_name=""
    local is_prerelease=""
    local version=""

    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*\"url\":[[:space:]]*\"https://api.github.com ]]; then
            if [[ -n "$current_block" ]] && [[ $release_count -lt 20 ]]; then
                tag_name=$(echo "$current_block" | grep -Po '"tag_name":[[:space:]]*"\K[^"]+' 2>/dev/null || echo "")
                is_prerelease=$(echo "$current_block" | grep -Po '"prerelease":[[:space:]]*\K(true|false)' 2>/dev/null || echo "false")

                if [[ -n "$tag_name" ]]; then
                    version="${tag_name#v}"
                    version_array+=("$version")
                    prerelease_array+=("$is_prerelease")
                    release_count=$((release_count + 1))
                fi
            fi

            current_block="$line"
        elif [[ -n "$current_block" ]]; then
            current_block+=$'\n'"$line"

            if [[ "$line" =~ \"published_at\" ]]; then
                if [[ $release_count -lt 20 ]]; then
                    tag_name=$(echo "$current_block" | grep -Po '"tag_name":[[:space:]]*"\K[^"]+' 2>/dev/null || echo "")
                    is_prerelease=$(echo "$current_block" | grep -Po '"prerelease":[[:space:]]*\K(true|false)' 2>/dev/null || echo "false")

                    if [[ -n "$tag_name" ]]; then
                        version="${tag_name#v}"
                        version_array+=("$version")
                        prerelease_array+=("$is_prerelease")
                        release_count=$((release_count + 1))
                    fi
                fi
                current_block=""
            fi
        fi
    done <<< "$releases"

    if [[ ${#version_array[@]} -eq 0 ]]; then
        error "No versions found"
        if [[ "${NON_INTERACTIVE:-}" != "true" ]]; then
            read -rp "Press Enter to continue..."
        fi
        return 0
    fi

    echo
    info "Available versions:"
    echo

    local menu_indicator=""
    local i
    for i in "${!version_array[@]}"; do
        menu_indicator=""
        if [[ "${prerelease_array[$i]}" == "true" ]]; then
            menu_indicator=" ${c3}(Pre-Release)${c0}"
        fi
        echo "  - v${version_array[$i]}${menu_indicator}"
    done

    echo
    if [[ "${NON_INTERACTIVE:-}" != "true" ]]; then
        read -rp "Press Enter to continue..."
    fi
    return 0
}

# Menu: Install specific version
menu_install_specific_version() {
    clear_screen
    print_banner
    echo

    info "Fetching releases from GitHub..."
    local releases
    releases=$(get_all_releases) || {
        error "Failed to fetch releases"
        read -rp "Press Enter to continue..."
        return 1
    }

    # Parse versions and prerelease status into arrays
    local -a version_array=()
    local -a prerelease_array=()

    # Split releases JSON into individual release objects
    # Accumulate lines between release objects and process complete blocks
    local release_count=0
    local current_block=""
    local tag_name=""
    local is_prerelease=""
    local version=""

    while IFS= read -r line; do
        # Start of a new release object (when we see "url" field at object start)
        # Use [[ =~ ]] instead of grep -q to avoid set -e issues
        if [[ "$line" =~ ^[[:space:]]*\"url\":[[:space:]]*\"https://api.github.com ]]; then
            # Process previous block if it exists
            if [[ -n "$current_block" ]] && [[ $release_count -lt 20 ]]; then
                tag_name=$(echo "$current_block" | grep -Po '"tag_name":[[:space:]]*"\K[^"]+' 2>/dev/null || echo "")
                is_prerelease=$(echo "$current_block" | grep -Po '"prerelease":[[:space:]]*\K(true|false)' 2>/dev/null || echo "false")

                if [[ -n "$tag_name" ]]; then
                    version="${tag_name#v}"
                    version_array+=("$version")
                    prerelease_array+=("$is_prerelease")
                    release_count=$((release_count + 1))
                fi
            fi
            # Start new block
            current_block="$line"
        elif [[ -n "$current_block" ]]; then
            # Continue accumulating current block
            current_block+=$'\n'"$line"
            # Process block when we see "published_at" (end of metadata we need)
            if [[ "$line" =~ \"published_at\" ]]; then
                if [[ $release_count -lt 20 ]]; then
                    tag_name=$(echo "$current_block" | grep -Po '"tag_name":[[:space:]]*"\K[^"]+' 2>/dev/null || echo "")
                    is_prerelease=$(echo "$current_block" | grep -Po '"prerelease":[[:space:]]*\K(true|false)' 2>/dev/null || echo "false")

                    if [[ -n "$tag_name" ]]; then
                        version="${tag_name#v}"
                        version_array+=("$version")
                        prerelease_array+=("$is_prerelease")
                        release_count=$((release_count + 1))
                    fi
                fi
                current_block=""
            fi
        fi
    done <<< "$releases"

    if [[ ${#version_array[@]} -eq 0 ]]; then
        error "No versions found"
        read -rp "Press Enter to continue..."
        return 1
    fi

    # Build menu items with version info and pre-release indicators
    local -a menu_items=()
    local menu_version=""
    local menu_is_prerelease=""
    local menu_indicator=""

    for i in "${!version_array[@]}"; do
        menu_version="${version_array[$i]}"
        menu_is_prerelease="${prerelease_array[$i]}"
        menu_indicator=""

        if [[ "$menu_is_prerelease" == "true" ]]; then
            menu_indicator=" ${c3}(Pre-Release)${c0}"
        fi

        menu_items+=("v${menu_version}${menu_indicator}")
    done

    show_menu "Select version to install" "${menu_items[@]}"

    local choice
    choice=$(read_choice "${#version_array[@]}")

    if [[ "$choice" -eq 0 ]]; then
        return 0
    fi

    # Get selected version (adjust for 1-indexed menu)
    local selected_version="${version_array[$((choice-1))]}"

    # Check if this is a cluster node and prompt for installation scope
    local install_cluster_wide=false
    if is_cluster_node && [[ "$NON_INTERACTIVE" != "true" ]]; then
        echo
        info "Cluster detected"
        echo "  1) Install on local node only"
        echo "  2) Install on all cluster nodes"
        echo
        local scope_choice
        while true; do
            read -rp "Enter choice [1-2]: " scope_choice
            if [[ "$scope_choice" == "1" ]]; then
                install_cluster_wide=false
                break
            elif [[ "$scope_choice" == "2" ]]; then
                install_cluster_wide=true
                break
            else
                error "Invalid choice. Please enter 1 or 2"
            fi
        done
    fi

    # Perform installation based on scope
    local install_success=false
    if [[ "$install_cluster_wide" == "true" ]]; then
        if perform_cluster_wide_installation "$selected_version"; then
            install_success=true
        fi
    else
        if perform_installation "$selected_version"; then
            install_success=true
        fi
    fi

    # Post-installation actions
    if [[ "$install_success" == "true" ]]; then
        # Only prompt to configure storage for local installations
        # (cluster-wide shows next steps automatically)
        if [[ "$install_cluster_wide" == "false" ]] && [[ "$NON_INTERACTIVE" != "true" ]]; then
            echo
            read -rp "Would you like to configure storage now? [y/N]: " response
            if [[ "$response" =~ ^[Yy] ]]; then
                menu_configure_storage
            else
                info "You can configure storage later from the main menu"
            fi
        fi
        read -rp "Press Enter to continue..."
        return 0  # Return success
    else
        read -rp "Press Enter to continue..."
        return 1  # Return failure
    fi
}

# ============================================================================
# CONFIGURATION WIZARD
# ============================================================================

# List all TrueNAS plugin storage names
list_truenas_storages() {
    if [[ ! -f "$STORAGE_CFG" ]]; then
        return 1
    fi

    grep "^truenasplugin:" "$STORAGE_CFG" 2>/dev/null | awk '{print $2}'
}

# Get all configuration values for a storage
# Returns associative array-like output: "key=value" per line
get_all_storage_config_values() {
    local storage_name="$1"

    if [[ ! -f "$STORAGE_CFG" ]]; then
        return 1
    fi

    # Extract the entire configuration block for this storage
    awk "/^truenasplugin: ${storage_name}\$/{flag=1; next} /^[a-z].*:/{flag=0} flag" "$STORAGE_CFG" | \
    grep -v "^\s*$" | \
    sed 's/^\s*//' | \
    awk '{print $1 "=" $2}'
}

# Validate IP address format (IPv4 dotted-quad, or IPv6 bare/bracketed literal)
validate_ip() {
    local ip="$1"
    if [[ $ip =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
        local IFS='.'
        local -a octets=($ip)
        for octet in "${octets[@]}"; do
            if ((octet > 255)); then
                return 1
            fi
        done
        return 0
    fi
    # IPv6: strip optional brackets, then validate via Perl's inet_pton (avoids
    # a hand-rolled regex for zone IDs/compression/embedded-IPv4 edge cases)
    local ip6="${ip#\[}"
    ip6="${ip6%\]}"
    if [[ -n "$ip6" ]] && perl -MSocket -e 'exit(defined(Socket::inet_pton(Socket::AF_INET6(), $ARGV[0])) ? 0 : 1)' "$ip6" 2>/dev/null; then
        return 0
    fi
    return 1
}

# Validate IP or hostname (for TrueNAS API host — may be FQDN or IP)
validate_host() {
    local host="$1"
    # All-numeric dotted strings must be valid IPv4; otherwise reject.
    if [[ "$host" =~ ^[0-9.]+$ ]]; then
        validate_ip "$host" && return 0
        return 1
    fi
    # A colon means an IPv6 literal (bare or bracketed) - never a valid
    # hostname label, so validate as an IP rather than falling through
    # to the hostname regex below (which would reject the colon/brackets).
    if [[ "$host" == *:* ]]; then
        validate_ip "$host" && return 0
        return 1
    fi
    # Accept valid hostname: labels of [a-zA-Z0-9-], separated by dots, no leading/trailing hyphens
    [[ "$host" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ ]] && return 0
    return 1
}

# Validate storage name format (must match Proxmox PVE::JSONSchema::parse_id rules)
validate_storage_name() {
    local name="$1"
    # Must start with a lowercase letter, contain only lowercase letters/numbers/hyphens/underscores/dots,
    # end with a lowercase letter or number, and be at least 2 characters.
    # Uppercase is rejected: TrueNAS enforces lowercase-only for iSCSI target and NVMe
    # subsystem names, so an uppercase storage name would cause provisioning to fail at the API layer.
    if [[ ${#name} -lt 2 ]]; then
        return 1
    fi
    if [[ $name =~ ^[a-z][a-z0-9_.-]*[a-z0-9]$ ]]; then
        return 0
    fi
    return 1
}

# Check if storage name already exists
storage_name_exists() {
    local name="$1"
    if [[ -f "$STORAGE_CFG" ]]; then
        grep -q "^truenasplugin: ${name}$" "$STORAGE_CFG"
    else
        return 1
    fi
}

# Check if dataset is already in use by another storage entry
# Returns 0 (found) with conflicting storage name on stdout, 1 (not found)
check_dataset_in_use() {
    local dataset="$1"
    local exclude_name="${2:-}"
    local current_storage=""

    [[ -f "$STORAGE_CFG" ]] || return 1

    while IFS= read -r line; do
        if [[ "$line" =~ ^truenasplugin:\ (.+)$ ]]; then
            current_storage="${BASH_REMATCH[1]}"
            current_storage="$(echo "$current_storage" | xargs)"
        elif [[ -n "$current_storage" && "$line" =~ ^[[:space:]]+dataset[[:space:]]+(.+)$ ]]; then
            local ds="${BASH_REMATCH[1]}"
            ds="$(echo "$ds" | xargs)"
            if [[ "$ds" == "$dataset" && "$current_storage" != "$exclude_name" ]]; then
                echo "$current_storage"
                return 0
            fi
        elif [[ "$line" =~ ^[^[:space:]] ]]; then
            if [[ ! "$line" =~ ^truenasplugin: ]]; then
                current_storage=""
            fi
        fi
    done < "$STORAGE_CFG"

    return 1
}

# Check if iSCSI target IQN is already in use by another storage entry
# Returns 0 (found) with conflicting storage name on stdout, 1 (not found)
check_target_in_use() {
    local target_iqn="$1"
    local exclude_name="${2:-}"
    local current_storage=""

    [[ -f "$STORAGE_CFG" ]] || return 1

    while IFS= read -r line; do
        if [[ "$line" =~ ^truenasplugin:\ (.+)$ ]]; then
            current_storage="${BASH_REMATCH[1]}"
            current_storage="$(echo "$current_storage" | xargs)"
        elif [[ -n "$current_storage" && "$line" =~ ^[[:space:]]+target_iqn[[:space:]]+(.+)$ ]]; then
            local iqn="${BASH_REMATCH[1]}"
            iqn="$(echo "$iqn" | xargs)"
            if [[ "$iqn" == "$target_iqn" && "$current_storage" != "$exclude_name" ]]; then
                echo "$current_storage"
                return 0
            fi
        elif [[ "$line" =~ ^[^[:space:]] ]]; then
            if [[ ! "$line" =~ ^truenasplugin: ]]; then
                current_storage=""
            fi
        fi
    done < "$STORAGE_CFG"

    return 1
}

# Check if NVMe subsystem NQN is already in use by another storage entry
# Returns 0 (found) with conflicting storage name on stdout, 1 (not found)
check_subsystem_in_use() {
    local subsystem_nqn="$1"
    local exclude_name="${2:-}"
    local current_storage=""

    [[ -f "$STORAGE_CFG" ]] || return 1

    while IFS= read -r line; do
        if [[ "$line" =~ ^truenasplugin:\ (.+)$ ]]; then
            current_storage="${BASH_REMATCH[1]}"
            current_storage="$(echo "$current_storage" | xargs)"
        elif [[ -n "$current_storage" && "$line" =~ ^[[:space:]]+tn_subsystem_nqn[[:space:]]+(.+)$ ]]; then
            local nqn="${BASH_REMATCH[1]}"
            nqn="$(echo "$nqn" | xargs)"
            if [[ "$nqn" == "$subsystem_nqn" && "$current_storage" != "$exclude_name" ]]; then
                echo "$current_storage"
                return 0
            fi
        elif [[ "$line" =~ ^[^[:space:]] ]]; then
            if [[ ! "$line" =~ ^truenasplugin: ]]; then
                current_storage=""
            fi
        fi
    done < "$STORAGE_CFG"

    return 1
}

# Validate NQN format (must start with nqn.YYYY-MM.)
validate_nqn() {
    local nqn="$1"
    if [[ $nqn =~ ^nqn\.[0-9]{4}-[0-9]{2}\. ]]; then
        return 0
    fi
    return 1
}

# Check if nvme-cli is installed
check_nvme_cli() {
    if command -v nvme &> /dev/null; then
        return 0
    fi
    return 1
}

# Get or generate host NQN
get_hostnqn() {
    local hostnqn=""

    # Check if hostnqn file exists
    if [[ -f /etc/nvme/hostnqn ]]; then
        hostnqn=$(cat /etc/nvme/hostnqn 2>/dev/null | tr -d '\n')
        if [[ -n "$hostnqn" ]]; then
            info "Found existing host NQN: $hostnqn" >&2
            read -rp "Use this host NQN? [Y/n]: " use_existing
            if [[ ! "$use_existing" =~ ^[Nn] ]]; then
                echo "$hostnqn"
                return 0
            fi
        fi
    fi

    # Generate new hostnqn
    warning "No host NQN found or user declined existing one"
    read -rp "Generate new host NQN? [Y/n]: " gen_new
    if [[ ! "$gen_new" =~ ^[Nn] ]]; then
        if check_nvme_cli; then
            mkdir -p /etc/nvme
            if nvme gen-hostnqn > /etc/nvme/hostnqn 2>/dev/null; then
                hostnqn=$(cat /etc/nvme/hostnqn 2>/dev/null | tr -d '\n')
                if [[ -z "$hostnqn" ]]; then
                    error "Generated hostnqn file is empty"
                    return 1
                fi
                success "Generated new host NQN: $hostnqn"
                echo "$hostnqn"
                return 0
            else
                error "Failed to generate host NQN"
                return 1
            fi
        else
            error "nvme-cli not available to generate host NQN"
            return 1
        fi
    fi

    # Manual entry with validation
    while true; do
        read -rp "Enter host NQN manually (or press Enter to skip): " hostnqn
        if [[ -z "$hostnqn" ]]; then
            warning "No host NQN configured"
            return 1
        fi
        if ! validate_nqn "$hostnqn"; then
            error "Invalid NQN format. Must start with nqn.YYYY-MM."
            continue
        fi
        break
    done
    echo "$hostnqn"
    return 0
}

# Check NVMe native multipath status
check_nvme_multipath() {
    if [[ -f /sys/module/nvme_core/parameters/multipath ]]; then
        local nvme_mp
        nvme_mp=$(cat /sys/module/nvme_core/parameters/multipath 2>/dev/null)
        if [[ "$nvme_mp" == "Y" ]]; then
            info "Native NVMe multipath: ENABLED"
            return 0
        else
            warning "Native NVMe multipath: DISABLED (may reduce redundancy)"
            info "To enable: echo 'options nvme_core multipath=Y' > /etc/modprobe.d/nvme.conf"
            info "Then reboot or reload nvme_core module"
            return 1
        fi
    else
        warning "Cannot detect NVMe multipath status (nvme_core module not loaded)"
        return 1
    fi
}

# Test TrueNAS API connectivity
# Uses WebSocket-only API via TrueNASPlugin
#
# Auth is verified via auth.me (no role required), so a least-privilege
# API key configured per wiki/API-Permissions.md passes here even
# without READONLY_ADMIN. The TrueNAS version display is a best-effort
# secondary probe via system.info; the connectivity check does not
# require it to succeed. (issue #113)
test_truenas_api() {
    local ip="$1"
    local apikey="$2"

    local port_suffix=""
    [[ -n "${TN_API_PORT:-}" && "${TN_API_PORT:-}" != "443" ]] && port_suffix=":$TN_API_PORT"
    printf "  Testing connection to TrueNAS at %s%s..." "$ip" "$port_suffix"
    start_spinner

    # Authoritative auth check: auth.me. Requires a real authenticated
    # session (unlike core.ping which is no_auth_required and would give
    # a false green on a bogus/revoked key), but needs no role (unlike
    # system.info which requires READONLY_ADMIN and rejects the
    # least-privilege keys documented in wiki/API-Permissions.md). This
    # matches the plugin's own _preflight_check_alloc auth probe.
    # (issues #113, #93)
    local auth_response
    auth_response=$(tn_api_call "$ip" "$apikey" "auth.me" "[]" 2>/dev/null)
    local auth_exit=$?

    if [[ $auth_exit -ne 0 ]] || [[ -z "$auth_response" ]]; then
        stop_spinner
        printf "\r\033[K"  # Clear spinner line
        error "Failed to connect to TrueNAS API"
        return 1
    fi

    # Best-effort version display via system.info. Requires READONLY_ADMIN;
    # a least-privilege user gets no version string here (harmless).
    local response
    local version=""
    response=$(tn_api_call "$ip" "$apikey" "system.info" "[]" 2>/dev/null) || true
    if [[ -n "$response" ]] && echo "$response" | grep -q '"version"'; then
        version=$(echo "$response" | grep -Po '"version":\s*"\K[^"]+' 2>/dev/null)
    fi

    stop_spinner
    printf "\r\033[K"  # Clear spinner line
    if [[ -n "$version" ]]; then
        success "Connected to TrueNAS successfully (version: $version)"
    else
        success "Connected to TrueNAS successfully"
    fi
    return 0
}

# Verify dataset exists
# Uses WebSocket-only API via TrueNASPlugin
verify_dataset() {
    local ip="$1"
    local apikey="$2"
    local dataset="$3"

    printf "  Verifying dataset '%s'..." "$dataset"
    start_spinner

    # Use pool.dataset.query with filter for specific dataset
    local filter="[[[\"id\", \"=\", \"${dataset}\"]]]"
    local response
    response=$(tn_api_call "$ip" "$apikey" "pool.dataset.query" "$filter" 2>/dev/null)
    local exit_code=$?

    stop_spinner
    echo ""

    if [[ $exit_code -ne 0 ]]; then
        warning "Dataset '$dataset' not found or not accessible"
        return 1
    fi

    # Check if response contains the dataset (non-empty array)
    if [[ -n "$response" ]] && [[ "$response" != "[]" ]] && echo "$response" | grep -q "\"id\""; then
        success "Dataset '$dataset' verified"
        return 0
    else
        warning "Dataset '$dataset' not found or not accessible"
        return 1
    fi
}

# Discover available TrueNAS portals from network interfaces
discover_truenas_portals() {
    local ip="$1"
    local apikey="$2"
    local primary_ip="$3"

    # Use tn_query_interfaces which already uses WebSocket
    local response
    response=$(tn_query_interfaces "$ip" "$apikey")

    if [[ -z "$response" ]]; then
        return 1
    fi

    # Extract IP addresses from interfaces, excluding the primary IP
    # Parse JSON to find all "address" fields with IPv4 or IPv6 addresses
    local portals
    portals=$(echo "$response" | grep -Po '"address":\s*"\K[0-9a-fA-F.:]+' | grep -v "^127\." | grep -v -- "^::1$" | grep -vi -- "^fe80:" | grep -v -- "^${primary_ip}$" | sort -u)

    if [[ -z "$portals" ]]; then
        return 1
    fi

    echo "$portals"
    return 0
}

# Query TrueNAS network interfaces with detailed information
# Returns JSON with interface name, IP, speed, link state
# Uses WebSocket-only API via TrueNASPlugin
tn_query_interfaces() {
    local ip="$1"
    local apikey="$2"

    # Use WebSocket API call via TrueNASPlugin
    local response
    response=$(tn_api_call "$ip" "$apikey" "interface.query" "[]" 2>/dev/null)

    if [[ -z "$response" ]] || [[ "$response" == "null" ]]; then
        return 1
    fi

    echo "$response"
    return 0
}

# Parse link speed from TrueNAS active_media_subtype to human-readable format
# Input: "40000Mb/s Direct Attach Copper" or "10000baseT/Full" or "1000Mb/s"
# Output: "40 Gb" or "10 Gb" or "1 Gb"
parse_link_speed() {
    local media_subtype="$1"

    if [[ -z "$media_subtype" ]]; then
        echo "-"
        return
    fi

    # Pattern: "40000Mb/s..." -> extract number before "Mb/s"
    if [[ "$media_subtype" =~ ([0-9]+)Mb/s ]]; then
        local mbps="${BASH_REMATCH[1]}"
        if [[ $mbps -ge 1000 ]]; then
            echo "$((mbps / 1000)) Gb"
        else
            echo "${mbps} Mb"
        fi
    # Pattern: "10000baseT..." -> extract number before "base"
    elif [[ "$media_subtype" =~ ([0-9]+)base ]]; then
        local mbps="${BASH_REMATCH[1]}"
        if [[ $mbps -ge 1000 ]]; then
            echo "$((mbps / 1000)) Gb"
        else
            echo "${mbps} Mb"
        fi
    else
        echo "-"
    fi
}

# Query TrueNAS iSCSI service configuration for the listen port
# Returns: port number (e.g., "3260") or empty on failure
# Uses WebSocket-only API via TrueNASPlugin
tn_get_iscsi_port() {
    local ip="$1"
    local apikey="$2"

    local response
    response=$(tn_api_call "$ip" "$apikey" "iscsi.global.config" "[]" 2>/dev/null)

    if [[ -z "$response" ]] || [[ "$response" == "null" ]]; then
        return 1
    fi

    # Extract listen_port from response
    local port
    port=$(echo "$response" | grep -Po '"listen_port":\s*\K[0-9]+')

    if [[ -n "$port" ]]; then
        echo "$port"
        return 0
    fi

    return 1
}

# Global array populated by tn_check_existing_portals with all IPs that have portals configured
ISCSI_PORTAL_IPS=()

# Check for existing iSCSI portals matching selected IPs
# Returns: "exact:<portal_id>" if exact match, "partial:<portal_id>:<matched_ips>" if partial, "none" if no match
# Also populates global ISCSI_PORTAL_IPS array with all IPs that have existing portals
# Uses WebSocket-only API via TrueNASPlugin
tn_check_existing_portals() {
    local ip="$1"
    local apikey="$2"
    local selected_ips="$3"  # Space-separated list of IPs

    # Reset global array
    ISCSI_PORTAL_IPS=()

    # Use WebSocket API call via TrueNASPlugin
    local response
    response=$(tn_api_call "$ip" "$apikey" "iscsi.portal.query" "[]" 2>/dev/null)

    if [[ -z "$response" ]] || [[ "$response" == "[]" ]] || [[ "$response" == "null" ]]; then
        echo "none"
        return
    fi

    # Convert selected IPs to array for comparison
    local -a sel_ips
    read -ra sel_ips <<< "$selected_ips"
    local num_selected=${#sel_ips[@]}

    # Parse portals using awk to properly extract per-portal listen IPs
    # Portal format: [{"id":1,"listen":[{"ip":"10.20.30.20","port":3260},...]}, ...]
    # Note: Uses mawk-compatible syntax (no gawk-specific capture groups)
    local parsed_portals
    parsed_portals=$(echo "$response" | awk '
    # Extract numeric ID value after "id": pattern
    function extract_id(block,    pos, start, num, c, i) {
        # Try "id": with space
        pos = index(block, "\"id\": ")
        if (pos > 0) { start = pos + 6 }
        else {
            # Try "id": without space
            pos = index(block, "\"id\":")
            if (pos > 0) { start = pos + 5 }
            else { return "" }
        }
        # Extract digits
        num = ""
        for (i = start; i <= length(block); i++) {
            c = substr(block, i, 1)
            if (c >= "0" && c <= "9") { num = num c }
            else if (num != "") { break }
        }
        return num
    }

    # Find all IPv4 addresses from "ip":"X.X.X.X" patterns
    function find_ips(block, ips,    count, remainder, pos, addr, i, c) {
        count = 0
        remainder = block
        while (1) {
            pos = index(remainder, "\"ip\":")
            if (pos == 0) break
            remainder = substr(remainder, pos + 5)
            # Skip whitespace and opening quote
            while (substr(remainder, 1, 1) == " ") remainder = substr(remainder, 2)
            if (substr(remainder, 1, 1) != "\"") continue
            remainder = substr(remainder, 2)
            # Extract until closing quote
            addr = ""
            for (i = 1; i <= length(remainder); i++) {
                c = substr(remainder, i, 1)
                if (c == "\"") break
                addr = addr c
            }
            if (addr ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
                count++
                ips[count] = addr
            }
            remainder = substr(remainder, i + 1)
        }
        return count
    }

    BEGIN { RS=""; FS="" }
    {
        json = $0
        gsub(/\n/, " ", json)
        gsub(/  +/, " ", json)

        n = split(json, chars, "")
        depth = 0
        portal_start = 0
        in_top_array = 0

        for (i = 1; i <= n; i++) {
            c = chars[i]

            if (c == "[" && depth == 0) {
                in_top_array = 1
                continue
            }
            if (c == "{") {
                depth++
                if (depth == 1) {
                    portal_start = i
                }
            }
            if (c == "}") {
                depth--
                if (depth == 0 && portal_start > 0) {
                    # Extract portal block
                    portal_block = ""
                    for (j = portal_start; j <= i; j++) {
                        portal_block = portal_block chars[j]
                    }

                    # Extract portal ID
                    portal_id = extract_id(portal_block)

                    # Extract all IPs from listen array for this portal
                    if (portal_id != "") {
                        delete ip_list
                        ip_count = find_ips(portal_block, ip_list)
                        for (k = 1; k <= ip_count; k++) {
                            print portal_id "|" ip_list[k]
                        }
                    }

                    portal_start = 0
                }
            }
        }
    }')

    # Build associative arrays of portal IPs
    local best_match_count=0
    local best_portal_id=""
    local current_portal=""
    local -a current_ips=()

    # Process parsed output, grouping by portal ID
    while IFS='|' read -r portal_id portal_ip; do
        [[ -z "$portal_id" ]] && continue

        # Add to global array of all portal IPs (for per-IP display)
        ISCSI_PORTAL_IPS+=("$portal_ip")

        if [[ "$portal_id" != "$current_portal" ]]; then
            # Check previous portal if any
            if [[ -n "$current_portal" ]] && [[ ${#current_ips[@]} -gt 0 ]]; then
                local match_count=0
                for sel_ip in "${sel_ips[@]}"; do
                    for pip in "${current_ips[@]}"; do
                        if [[ "$sel_ip" == "$pip" ]]; then
                            ((match_count++))
                            break
                        fi
                    done
                done
                if [[ $match_count -gt $best_match_count ]]; then
                    best_match_count=$match_count
                    best_portal_id=$current_portal
                fi
            fi
            # Start new portal
            current_portal="$portal_id"
            current_ips=("$portal_ip")
        else
            current_ips+=("$portal_ip")
        fi
    done <<< "$parsed_portals"

    # Check last portal
    if [[ -n "$current_portal" ]] && [[ ${#current_ips[@]} -gt 0 ]]; then
        local match_count=0
        for sel_ip in "${sel_ips[@]}"; do
            for pip in "${current_ips[@]}"; do
                if [[ "$sel_ip" == "$pip" ]]; then
                    ((match_count++))
                    break
                fi
            done
        done
        if [[ $match_count -gt $best_match_count ]]; then
            best_match_count=$match_count
            best_portal_id=$current_portal
        fi
    fi

    if [[ $best_match_count -eq 0 ]]; then
        echo "none"
    elif [[ $best_match_count -eq $num_selected ]]; then
        echo "exact:${best_portal_id}"
    else
        echo "partial:${best_portal_id}:${best_match_count}/${num_selected}"
    fi
}

# Check for existing NVMe ports matching selected IPs
# Returns space-separated list: "ip:port_id ip:port_id" for existing, or "none"
# Uses WebSocket-only API via TrueNASPlugin
tn_check_existing_nvme_ports() {
    local ip="$1"
    local apikey="$2"
    local selected_ips="$3"  # Space-separated list of IPs

    # Use WebSocket API call via TrueNASPlugin
    local response
    response=$(tn_api_call "$ip" "$apikey" "nvmet.port.query" "[]" 2>/dev/null)

    if [[ -z "$response" ]] || [[ "$response" == "[]" ]] || [[ "$response" == "null" ]]; then
        echo "none"
        return
    fi

    # Convert selected IPs to array
    local -a sel_ips
    read -ra sel_ips <<< "$selected_ips"

    local existing_ports=""

    # Parse NVMe ports - format: {"id":1,"addr_traddr":"10.20.30.20","addr_trsvcid":4420,...}
    for sel_ip in "${sel_ips[@]}"; do
        # Check if this IP has an existing port
        local port_id
        port_id=$(echo "$response" | grep -Po '"id":\s*([0-9]+)[^}]*"addr_traddr":\s*"'"$sel_ip"'"' | grep -Po '"id":\s*\K[0-9]+' | head -1)
        if [[ -z "$port_id" ]]; then
            # Try alternate order in JSON
            port_id=$(echo "$response" | grep -Po '"addr_traddr":\s*"'"$sel_ip"'"[^}]*"id":\s*([0-9]+)' | grep -Po '"id":\s*\K[0-9]+' | head -1)
        fi
        if [[ -n "$port_id" ]]; then
            existing_ports+="${sel_ip}:${port_id} "
        fi
    done

    if [[ -z "$existing_ports" ]]; then
        echo "none"
    else
        echo "${existing_ports% }"  # Trim trailing space
    fi
}

# Display TrueNAS network interfaces in a formatted table
# Sets global arrays: IFACE_NAMES, IFACE_IPS, IFACE_SPEEDS, IFACE_STATES, IFACE_MGMT
display_interface_table() {
    local interfaces_json="$1"
    local transport_mode="$2"
    local api_host="$3"
    local apikey="$4"

    # TrueNAS reports interface addresses bracket-free; strip brackets from a
    # bracketed IPv6 api_host so the mgmt-interface match below compares like-for-like.
    local api_host_bare="${api_host#\[}"
    api_host_bare="${api_host_bare%\]}"

    # Initialize global arrays
    IFACE_NAMES=()
    IFACE_IPS=()
    IFACE_SPEEDS=()
    IFACE_STATES=()
    IFACE_MGMT=()

    # Check for existing portals/ports
    local existing_portals=""
    local existing_nvme_ports=""

    # Parse interfaces from JSON using awk to properly extract per-interface data
    # TrueNAS interface.query returns: [{name, aliases:[{address,...}], state:{link_state, active_media_subtype}}]
    # We use awk to parse JSON structure and output: name|ip|link_state|media_subtype (one line per IP)
    # Note: Uses mawk-compatible syntax (no gawk-specific capture groups)
    local parsed_interfaces
    parsed_interfaces=$(echo "$interfaces_json" | awk '
    # Helper function to extract quoted value after a key
    # Returns the value between quotes after "key": "value" or "key":"value"
    # Note: index() does literal matching, so we try both patterns
    function extract_value(block, key,    pattern, pos, start, end, val) {
        # Try "key":"value" (no space)
        pattern = "\"" key "\":\""
        pos = index(block, pattern)
        if (pos > 0) {
            start = pos + length(pattern)
            end = index(substr(block, start), "\"")
            if (end > 0) return substr(block, start, end - 1)
        }
        # Try "key": "value" (with space)
        pattern = "\"" key "\": \""
        pos = index(block, pattern)
        if (pos > 0) {
            start = pos + length(pattern)
            end = index(substr(block, start), "\"")
            if (end > 0) return substr(block, start, end - 1)
        }
        return ""
    }

    # Helper function to find all IPv4/IPv6 addresses in a block
    function find_ipv4_addresses(block, ips,    count, pos, remainder, addr, i, c, in_addr) {
        count = 0
        # Look for "address": "X.X.X.X" patterns
        remainder = block
        while (1) {
            pos = index(remainder, "\"address\":")
            if (pos == 0) break
            remainder = substr(remainder, pos + 10)  # Skip past "address":
            # Skip whitespace and opening quote
            while (substr(remainder, 1, 1) == " ") remainder = substr(remainder, 2)
            if (substr(remainder, 1, 1) != "\"") continue
            remainder = substr(remainder, 2)  # Skip opening quote
            # Extract until closing quote
            addr = ""
            for (i = 1; i <= length(remainder); i++) {
                c = substr(remainder, i, 1)
                if (c == "\"") break
                addr = addr c
            }
            # Check if it looks like IPv4 (digits and dots) or IPv6 (hex and colons)
            if (addr ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ || (addr ~ /:/ && addr ~ /^[0-9a-fA-F:]+$/)) {
                count++
                ips[count] = addr
            }
            remainder = substr(remainder, i + 1)
        }
        return count
    }

    BEGIN { RS=""; FS="" }
    {
        json = $0
        # Remove newlines and normalize whitespace
        gsub(/\n/, " ", json)
        gsub(/  +/, " ", json)

        # Track brace depth to find interface boundaries
        n = split(json, chars, "")
        depth = 0
        in_array = 0
        iface_start = 0
        current_name = ""
        current_link = "UP"
        current_speed = ""

        for (i = 1; i <= n; i++) {
            c = chars[i]

            if (c == "[" && depth == 0) {
                in_array = 1
                continue
            }
            if (c == "{") {
                depth++
                if (depth == 1) {
                    iface_start = i
                    current_name = ""
                    current_link = "UP"
                    current_speed = ""
                }
            }
            if (c == "}") {
                depth--
                if (depth == 0 && iface_start > 0) {
                    # Extract interface block
                    iface_block = ""
                    for (j = iface_start; j <= i; j++) {
                        iface_block = iface_block chars[j]
                    }

                    # Extract name using helper function
                    current_name = extract_value(iface_block, "name")

                    # Extract link_state from state object
                    link_val = extract_value(iface_block, "link_state")
                    if (link_val ~ /DOWN/) {
                        current_link = "DOWN"
                    } else {
                        current_link = "UP"
                    }

                    # Extract active_media_subtype from state object
                    current_speed = extract_value(iface_block, "active_media_subtype")

                    # Extract all IPv4/IPv6 addresses from aliases array
                    delete ip_list
                    ip_count = find_ipv4_addresses(iface_block, ip_list)
                    for (k = 1; k <= ip_count; k++) {
                        ip = ip_list[k]
                        # Skip loopback/link-local (v4 127.x, v6 ::1 and fe80::/10 - unusable for portals)
                        if (ip !~ /^127\./ && ip != "::1" && ip !~ /^[fF][eE]80:/) {
                            print current_name "|" ip "|" current_link "|" current_speed
                        }
                    }

                    iface_start = 0
                }
            }
        }
    }')

    # Process parsed output into arrays
    while IFS='|' read -r iface_name ipv4 link_state media_subtype; do
        [[ -z "$ipv4" ]] && continue

        # Skip if we already have this IP (shouldn't happen with proper parsing)
        local already_added=false
        for existing_ip in "${IFACE_IPS[@]}"; do
            if [[ "$existing_ip" == "$ipv4" ]]; then
                already_added=true
                break
            fi
        done
        [[ "$already_added" == "true" ]] && continue

        # Parse speed
        local speed
        speed=$(parse_link_speed "$media_subtype")

        # Check if this is the management interface
        local is_mgmt=""
        if [[ "$ipv4" == "$api_host_bare" ]]; then
            is_mgmt="mgmt"
        fi

        IFACE_NAMES+=("$iface_name")
        IFACE_IPS+=("$ipv4")
        IFACE_SPEEDS+=("$speed")
        IFACE_STATES+=("$link_state")
        IFACE_MGMT+=("$is_mgmt")
    done <<< "$parsed_interfaces"

    # Fallback: if awk parsing failed, try simple grep extraction
    if [[ ${#IFACE_IPS[@]} -eq 0 ]]; then
        local all_ips
        all_ips=$(echo "$interfaces_json" | grep -Po '"address":\s*"\K[0-9a-fA-F.:]+(?=")' | grep -v "^127\." | grep -v -- "^::1$" | grep -vi -- "^fe80:" | sort -u)
        local idx=1
        for ipv4 in $all_ips; do
            IFACE_NAMES+=("if${idx}")
            IFACE_IPS+=("$ipv4")
            IFACE_SPEEDS+=("-")
            IFACE_STATES+=("UP")
            if [[ "$ipv4" == "$api_host_bare" ]]; then
                IFACE_MGMT+=("mgmt")
            else
                IFACE_MGMT+=("")
            fi
            ((idx++))
        done
    fi

    if [[ ${#IFACE_IPS[@]} -eq 0 ]]; then
        error "No network interfaces with IPv4 or IPv6 addresses found on TrueNAS"
        return 1
    fi

    # Check if ALL interfaces are DOWN
    local all_down=true
    for state in "${IFACE_STATES[@]}"; do
        if [[ "$state" == "UP" ]]; then
            all_down=false
            break
        fi
    done

    if [[ "$all_down" == "true" ]]; then
        echo
        warning "All available interfaces are DOWN"
        warning "Storage may not be accessible until interfaces are active"
        read -rp "Continue anyway? [y/N]: " continue_down
        if [[ ! "$continue_down" =~ ^[Yy] ]]; then
            return 1
        fi
    fi

    # Get existing portal/port info for display
    local all_ips_space="${IFACE_IPS[*]}"
    if [[ "$transport_mode" == "iscsi" ]]; then
        existing_portals=$(tn_check_existing_portals "$api_host" "$apikey" "$all_ips_space")
    else
        existing_nvme_ports=$(tn_check_existing_nvme_ports "$api_host" "$apikey" "$all_ips_space")
    fi

    # Display header
    echo
    printf '%b%b%s%b\n' "${c6}" "${c8}" "TrueNAS Network Interfaces" "${c0}"
    printf '%b%s%b\n' "${c6}" "$(printf '─%.0s' {1..78})" "${c0}"

    local portal_col
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        portal_col="NVMe Port"
    else
        portal_col="Portal"
    fi
    printf "  %-3s %-14s %-30s %-8s %-6s %s\n" "#" "Interface" "IP Address" "Speed" "Link" "$portal_col"
    printf '%b%s%b\n' "${c6}" "$(printf '─%.0s' {1..78})" "${c0}"

    # Display each interface
    for ((i=0; i<${#IFACE_IPS[@]}; i++)); do
        local num=$((i+1))
        local name="${IFACE_NAMES[$i]}"
        local ip="${IFACE_IPS[$i]}"
        local speed="${IFACE_SPEEDS[$i]}"
        local state="${IFACE_STATES[$i]}"
        local mgmt="${IFACE_MGMT[$i]}"

        # Color for link state
        local state_color="${c2}"  # Green for UP
        if [[ "$state" == "DOWN" ]]; then
            state_color="${c1}"  # Red for DOWN
        fi

        # Portal/Port status - check per-IP
        local portal_status="-"
        if [[ "$mgmt" == "mgmt" ]]; then
            portal_status="${c3}⚠ Mgmt${c0}"
        elif [[ "$transport_mode" == "nvme-tcp" ]] && [[ "$existing_nvme_ports" != "none" ]]; then
            if echo "$existing_nvme_ports" | grep -q -- "^${ip}:"; then
                portal_status="${c2}✓ Exists${c0}"
            fi
        elif [[ "$transport_mode" == "iscsi" ]]; then
            # Check if this specific IP has an existing portal
            for portal_ip in "${ISCSI_PORTAL_IPS[@]}"; do
                if [[ "$portal_ip" == "$ip" ]]; then
                    portal_status="${c2}✓ Exists${c0}"
                    break
                fi
            done
        fi

        printf "  %-3s %-14s %-30s %-8s %b%-6s%b %b\n" \
            "$num" "$name" "$ip" "$speed" "$state_color" "$state" "${c0}" "$portal_status"
    done

    printf '%b%s%b\n' "${c6}" "$(printf '─%.0s' {1..78})" "${c0}"
    echo

    return 0
}

# Handle interface selection with validation
# Returns selected indices (1-based) in SELECTED_IFACE_INDICES array
select_interfaces() {
    local max_index="$1"

    SELECTED_IFACE_INDICES=()

    while true; do
        read -rp "Select interfaces (space-separated, e.g., '2 3'): " selection

        if [[ -z "$selection" ]]; then
            error "Must select at least 1 interface"
            continue
        fi

        local -a selected=()
        local -a invalid=()

        for num in $selection; do
            # Check if it's a number
            if [[ ! "$num" =~ ^[0-9]+$ ]]; then
                invalid+=("$num")
                continue
            fi

            # Check range
            if [[ $num -lt 1 ]] || [[ $num -gt $max_index ]]; then
                invalid+=("$num")
                continue
            fi

            # Check for duplicates
            local is_dup=false
            for s in "${selected[@]}"; do
                if [[ "$s" == "$num" ]]; then
                    is_dup=true
                    break
                fi
            done
            if [[ "$is_dup" == "false" ]]; then
                selected+=("$num")
            fi
        done

        if [[ ${#invalid[@]} -gt 0 ]]; then
            warning "Invalid selections: ${invalid[*]}"
        fi

        if [[ ${#selected[@]} -eq 0 ]]; then
            error "No valid interfaces selected"
            continue
        fi

        # Check for DOWN interfaces and warn
        local down_ifaces=""
        for idx in "${selected[@]}"; do
            local arr_idx=$((idx-1))
            if [[ "${IFACE_STATES[$arr_idx]}" == "DOWN" ]]; then
                down_ifaces+="${IFACE_NAMES[$arr_idx]} "
            fi
        done

        if [[ -n "$down_ifaces" ]]; then
            warning "Selected interface(s) are DOWN: ${down_ifaces}"
            read -rp "Continue with DOWN interfaces? [y/N]: " confirm_down
            if [[ ! "$confirm_down" =~ ^[Yy] ]]; then
                continue
            fi
        fi

        # Check for management interface
        for idx in "${selected[@]}"; do
            local arr_idx=$((idx-1))
            if [[ "${IFACE_MGMT[$arr_idx]}" == "mgmt" ]]; then
                warning "Interface ${IFACE_IPS[$arr_idx]} is the management interface"
                info "Using it for storage may impact API connectivity"
                read -rp "Include management interface? [y/N]: " confirm_mgmt
                if [[ ! "$confirm_mgmt" =~ ^[Yy] ]]; then
                    # Remove from selection
                    local new_selected=()
                    for s in "${selected[@]}"; do
                        if [[ "$s" != "$idx" ]]; then
                            new_selected+=("$s")
                        fi
                    done
                    selected=("${new_selected[@]}")
                fi
            fi
        done

        if [[ ${#selected[@]} -eq 0 ]]; then
            error "No interfaces selected after filtering"
            continue
        fi

        SELECTED_IFACE_INDICES=("${selected[@]}")
        break
    done

    # Display confirmation
    echo
    info "Selected interfaces:"
    for idx in "${SELECTED_IFACE_INDICES[@]}"; do
        local arr_idx=$((idx-1))
        printf "  • %-14s %-30s %s\n" "${IFACE_NAMES[$arr_idx]}" "${IFACE_IPS[$arr_idx]}" "${IFACE_SPEEDS[$arr_idx]}"
    done

    return 0
}

# ============================================================================
# TRUENAS API PROVISIONING FUNCTIONS
# ============================================================================
# These functions provide direct plugin invocation via perl -e for TrueNAS
# storage provisioning. They enable automated creation of datasets, iSCSI
# targets, portals, and NVMe/TCP subsystems from the installer.

# Rollback state management - tracks created resources for cleanup on failure
declare -a ROLLBACK_RESOURCES=()

# Register a resource for potential rollback
# Parameters: resource_type (dataset|portal|target|subsystem), resource_id
register_resource() {
    local resource_type="$1"
    local resource_id="$2"
    ROLLBACK_RESOURCES+=("${resource_type}:${resource_id}")
    log "INFO" "Registered resource for rollback: ${resource_type}:${resource_id}"
}

# Clear all registered rollback resources (call on success)
clear_rollback_state() {
    ROLLBACK_RESOURCES=()
    log "INFO" "Cleared rollback state"
}

# Get count of registered resources
get_rollback_resource_count() {
    echo "${#ROLLBACK_RESOURCES[@]}"
}

# Core wrapper that calls plugin's _api_call function via perl -e
# Parameters: host, api_key, ws_method, ws_params_json
# Returns: JSON output from TrueNAS API to stdout
# Exit code: 0 on success, 1 on error (error message on stderr)
tn_api_call() {
    local host="$1"
    local api_key="$2"
    local method="$3"
    local params="${4:-[]}"

    log "INFO" "tn_api_call: method=$method"

    local result
    local exit_code
    result=$(perl -e '
        use strict;
        use warnings;
        use lib "/usr/share/perl5";
        use PVE::Storage::Custom::TrueNASPlugin ();
        use JSON::PP;

        my ($host, $api_key, $method, $params_json, $api_port, $api_insecure) = @ARGV;

        # Build minimal scfg — tn_ prefix required since v2.1.0
        my $scfg = {
            tn_api_host => $host,
            tn_api_key  => $api_key,
            # Default to insecure (skip TLS verification) for backward
            # compatibility with self-signed TrueNAS certs, but honor an
            # explicit "0" (e.g. from the configured storage.cfg entry or
            # TN_API_INSECURE env var) so users with valid certs can opt
            # into verification.
            tn_api_insecure => (defined $api_insecure && $api_insecure eq '0') ? 0 : 1,
        };
        $scfg->{tn_api_port} = int($api_port) if $api_port;

        # Decode params
        my $params = eval { decode_json($params_json) } // [];

        # Make the API call
        my $result = eval {
            PVE::Storage::Custom::TrueNASPlugin::_api_call($scfg, $method, $params);
        };

        if ($@) {
            print STDERR "ERROR: $@";
            exit 1;
        }

        # Output result as JSON
        print encode_json($result) if defined $result;
    ' "$host" "$api_key" "$method" "$params" "${TN_API_PORT:-}" "${TN_API_INSECURE:-1}" 2>&1)
    exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        # Extract error message
        local error_msg
        error_msg=$(echo "$result" | grep -oP 'ERROR:\s*\K.*' || echo "$result")
        log "ERROR" "tn_api_call failed: $error_msg"
        echo "$error_msg" >&2
        return 1
    fi

    echo "$result"
    return 0
}

# Turn the error text from a failed tn_api_call into a one-line health-check
# message. The raw text is a Perl die string from the plugin or the broker;
# keep its reason and drop the source location. Without this the health
# check reported every failure as "Authentication failed (check API key)",
# including a missing key, a stopped broker and a refused connection (#172).
describe_api_error() {
    local err
    err=$(printf '%s\n' "$1" | sed -n '/[^[:space:]]/{p;q}' \
        | sed -E 's/ at \/[^ ]+ line [0-9]+.*$//; s/^ERROR: //; s/^JSON-RPC error: //; s/^broker: //; s/^\[TrueNAS\] //')
    case "$err" in
        *"scfg missing api_host/api_key"*)
            echo "No API key reached the broker (check tn_api_key in /etc/pve/storage.cfg)" ;;
        *"broker socket missing"*)
            echo "truenas-plugin-broker is not running (systemctl status truenas-plugin-broker)" ;;
        *"Rate Limit Exceeded"*)
            echo "TrueNAS refused the login: rate limit exceeded (wait a minute and run the check again)" ;;
        *ENOTAUTHENTICATED*|*"login error"*|*"login rejected"*|*"auth failed"*|*"authentication failed"*|*"Invalid API key"*)
            echo "Authentication failed (check API key): ${err:0:140}" ;;
        *"connect to"*"failed"*|*"handshake"*)
            echo "Could not connect to the TrueNAS API: ${err:0:140}" ;;
        "")
            echo "API call failed with no error text (see $LOG_FILE)" ;;
        *)
            echo "API call failed: ${err:0:140}" ;;
    esac
}

# Write operation wrapper (uses ephemeral connection)
# Parameters: host, api_key, ws_method, ws_params_json
# Returns: JSON output from TrueNAS API
# Exit code: 0 on success, 1 on error
tn_api_call_write() {
    local host="$1"
    local api_key="$2"
    local method="$3"
    local params="${4:-[]}"

    log "INFO" "tn_api_call_write: method=$method"

    local result
    local exit_code
    result=$(perl -e '
        use strict;
        use warnings;
        use lib "/usr/share/perl5";
        use PVE::Storage::Custom::TrueNASPlugin ();
        use JSON::PP;

        my ($host, $api_key, $method, $params_json, $api_port, $api_insecure) = @ARGV;

        # Build minimal scfg — tn_ prefix required since v2.1.0
        my $scfg = {
            tn_api_host => $host,
            tn_api_key  => $api_key,
            tn_api_insecure => (defined $api_insecure && $api_insecure eq '0') ? 0 : 1,
        };
        $scfg->{tn_api_port} = int($api_port) if $api_port;

        # Decode params - fail fast if JSON is invalid
        my $params = eval { decode_json($params_json) };
        if ($@ || !defined $params) {
            print STDERR "ERROR: Failed to decode params JSON: $@\n";
            print STDERR "Params received: $params_json\n";
            exit 1;
        }

        # Make the API call with ephemeral connection.
        # TrueNASPlugin.pm exposes _api_call and _api_call_mutate;
        # _api_call_write was a name that never landed on the .pm side,
        # so this wrapper needs to call _api_call_mutate to reach the
        # write path.
        my $result = eval {
            PVE::Storage::Custom::TrueNASPlugin::_api_call_mutate($scfg, $method, $params);
        };

        if ($@) {
            print STDERR "ERROR: $@";
            exit 1;
        }

        # Output result as JSON
        print encode_json($result) if defined $result;
    ' "$host" "$api_key" "$method" "$params" "${TN_API_PORT:-}" "${TN_API_INSECURE:-1}" 2>&1)
    exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        local error_msg
        error_msg=$(echo "$result" | grep -oP 'ERROR:\s*\K.*' || echo "$result")
        log "ERROR" "tn_api_call_write failed: $error_msg"
        echo "$error_msg" >&2
        return 1
    fi

    echo "$result"
    return 0
}

# JSON parsing helper - extract a field value from JSON
# Parameters: json_string, field_name
# Returns: Field value (unquoted)
parse_json_field() {
    local json="$1"
    local field="$2"

    # Handle both "field": "value" and "field": value (numbers, booleans)
    local value
    value=$(echo "$json" | grep -oP "\"${field}\":\s*\K(\"[^\"]*\"|[0-9]+|true|false|null)" | head -1)

    # Remove quotes if present
    value="${value%\"}"
    value="${value#\"}"

    echo "$value"
}

# Validate API connectivity by calling core.ping
# Parameters: host, api_key
# Returns: 0 if connected, 1 on failure
tn_validate_api() {
    local host="$1"
    local api_key="$2"

    log "INFO" "Validating API connectivity to $host"

    local result
    result=$(tn_api_call "$host" "$api_key" "core.ping" "[]" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "API validation failed: $result"
        return 1
    fi

    # core.ping returns "pong" on success
    if [[ "$result" == '"pong"' ]] || [[ "$result" == 'pong' ]]; then
        log "INFO" "API connectivity validated"
        return 0
    fi

    log "ERROR" "Unexpected response from core.ping: $result"
    return 1
}

# List available ZFS pools
# Parameters: host, api_key
# Returns: JSON array of pools
tn_list_pools() {
    local host="$1"
    local api_key="$2"

    log "INFO" "Listing ZFS pools"
    tn_api_call "$host" "$api_key" "pool.query" "[]"
}

# Check if a dataset exists
# Parameters: host, api_key, dataset_path (e.g., "tank/proxmox")
# Returns: JSON object if exists, empty if not found
# Exit code: 0 if exists, 1 if not found or error
tn_check_dataset() {
    local host="$1"
    local api_key="$2"
    local dataset="$3"

    log "INFO" "Checking if dataset exists: $dataset"

    local params
    # Use Python to construct JSON with proper escaping
    params=$(python3 -c "
import json, sys
data = [[['id', '=', sys.argv[1]]]]
print(json.dumps(data))
" "$dataset" 2>&1)

    if [[ $? -ne 0 ]]; then
        log "ERROR" "Failed to construct dataset query params: $params"
        return 1
    fi

    local result
    result=$(tn_api_call "$host" "$api_key" "pool.dataset.query" "$params" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "Dataset check failed: $result"
        return 1
    fi

    # Check if result is non-empty array
    if [[ "$result" == "[]" ]] || [[ -z "$result" ]]; then
        log "INFO" "Dataset does not exist: $dataset"
        return 1
    fi

    log "INFO" "Dataset exists: $dataset"
    echo "$result"
    return 0
}

# Create a ZFS dataset for Proxmox storage
# Parameters: host, api_key, parent_pool, dataset_name
# Returns: JSON with created dataset info
# Exit code: 0 on success, 1 on failure
tn_create_dataset() {
    local host="$1"
    local api_key="$2"
    local parent_pool="$3"
    local dataset_name="$4"

    local full_path="${parent_pool}/${dataset_name}"
    log "INFO" "Creating dataset: $full_path"

    # Create dataset with FILESYSTEM type (for zvol children).
    #
    # TrueNAS 25.10.x's legacy API shim leaves any omitted optional
    # field as an unresolved _NotRequired sentinel, which crashes
    # pool.dataset.create -- either during validation or during
    # audit-log JSON serialization AFTER a successful server-side
    # create. The post-create serialization crash is the dangerous
    # one: the client sees an error, retries, and gets "dataset
    # already exists", leaving the first (successful) dataset as
    # an orphan. To avoid this, send every optional field the
    # FILESYSTEM path expects. Values match the plugin-runtime fix
    # (PR #82, TrueNASPlugin.pm _tn_dataset_create and alloc_image).
    #
    # Note: this wrapper only creates FILESYSTEM datasets (the
    # parent for zvol children). Zvol (VOLUME) creates go through
    # the plugin's alloc_image path, which was already fixed in
    # PR #82. So only the FILESYSTEM field-set is inlined here.
    local params
    # Use Python to construct JSON with proper escaping
    params=$(python3 -c "
import json, sys
data = [{
    'name': sys.argv[1],
    'type': 'FILESYSTEM',
    'acltype': 'INHERIT',
    'aclmode': 'INHERIT',
    'atime':   'INHERIT',
    'recordsize': 'INHERIT',
    'snapdev':    'INHERIT',
    'casesensitivity': 'SENSITIVE',
    'quota':          0,
    'refquota':       0,
    'reservation':    0,
    'refreservation': 0,
    'special_small_block_size': 0,
}]
print(json.dumps(data))
" "$full_path" 2>&1)

    if [[ $? -ne 0 ]]; then
        log "ERROR" "Failed to construct dataset params JSON: $params"
        echo "Failed to construct JSON params" >&2
        return 1
    fi

    local result
    result=$(tn_api_call_write "$host" "$api_key" "pool.dataset.create" "$params" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "Dataset creation failed: $result"
        echo "$result" >&2
        return 1
    fi

    log "INFO" "Dataset created successfully: $full_path"
    echo "$result"
    return 0
}

# Delete a ZFS dataset
# Parameters: host, api_key, dataset_path
# Returns: 0 on success, 1 on failure
tn_delete_dataset() {
    local host="$1"
    local api_key="$2"
    local dataset="$3"

    log "INFO" "Deleting dataset: $dataset"

    local params
    # Use Python to construct JSON with proper escaping
    params=$(python3 -c "
import json, sys
data = [sys.argv[1], {'recursive': True, 'force': True}]
print(json.dumps(data))
" "$dataset" 2>&1)

    if [[ $? -ne 0 ]]; then
        log "ERROR" "Failed to construct dataset delete params: $params"
        echo "Failed to construct JSON params" >&2
        return 1
    fi

    local result
    result=$(tn_api_call_write "$host" "$api_key" "pool.dataset.delete" "$params" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "Dataset deletion failed: $result"
        echo "$result" >&2
        return 1
    fi

    log "INFO" "Dataset deleted successfully: $dataset"
    return 0
}

# Query existing iSCSI portals
# Parameters: host, api_key
# Returns: JSON array of portals
tn_query_portals() {
    local host="$1"
    local api_key="$2"

    log "INFO" "Querying iSCSI portals"
    tn_api_call "$host" "$api_key" "iscsi.portal.query" "[]"
}

# Find an existing iSCSI portal by IP and port
# Parameters: host, api_key, listen_ip, listen_port
# Returns: portal_id if found (empty string if not found)
tn_find_portal() {
    local host="$1"
    local api_key="$2"
    local listen_ip="$3"
    local listen_port="${4:-3260}"

    log "INFO" "Searching for existing iSCSI portal: $listen_ip:$listen_port"

    # Query all portals
    local portals_result
    portals_result=$(tn_api_call "$host" "$api_key" "iscsi.portal.query" "[]" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "WARNING" "Failed to query iSCSI portals: $portals_result"
        echo ""
        return 1
    fi

    # Find portal matching IP and port
    local portal_id
    portal_id=$(echo "$portals_result" | python3 -c "
import sys, json
try:
    portals = json.load(sys.stdin)
    for portal in portals:
        listen = portal.get('listen', [])
        for addr in listen:
            if (addr.get('ip') == '$listen_ip' and
                str(addr.get('port')) == '$listen_port'):
                print(portal.get('id', ''))
                sys.exit(0)
except:
    pass
" 2>/dev/null)

    if [[ -n "$portal_id" ]]; then
        log "INFO" "Found existing iSCSI portal ID: $portal_id"
    else
        log "INFO" "No existing iSCSI portal found for $listen_ip:$listen_port"
    fi

    echo "$portal_id"
    return 0
}

# Create a new iSCSI portal
# Parameters: host, api_key, listen_ip, listen_port
# Returns: JSON with created portal info
tn_create_portal() {
    local host="$1"
    local api_key="$2"
    local listen_ip="$3"
    local listen_port="${4:-3260}"

    # TrueNAS's iscsi.portal.create 'ip' field wants a bare address; strip
    # brackets in case an IPv6 literal arrived in [addr] display form.
    listen_ip="${listen_ip#\[}"
    listen_ip="${listen_ip%\]}"

    log "INFO" "Creating iSCSI portal: $listen_ip:$listen_port"

    local params
    # Use Python to construct JSON with proper escaping
    # Note: TrueNAS 25.10+ only accepts 'ip' in listen items, port is auto-assigned
    params=$(python3 -c "
import json, sys
data = [{'listen': [{'ip': sys.argv[1]}]}]
print(json.dumps(data))
" "$listen_ip" 2>&1)

    if [[ $? -ne 0 ]]; then
        log "ERROR" "Failed to construct portal params JSON: $params"
        echo "Failed to construct JSON params" >&2
        return 1
    fi

    local result
    result=$(tn_api_call_write "$host" "$api_key" "iscsi.portal.create" "$params" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "Portal creation failed: $result"
        echo "$result" >&2
        return 1
    fi

    log "INFO" "Portal created successfully"
    echo "$result"
    return 0
}

# Delete an iSCSI portal
# Parameters: host, api_key, portal_id
# Returns: 0 on success, 1 on failure
tn_delete_portal() {
    local host="$1"
    local api_key="$2"
    local portal_id="$3"

    log "INFO" "Deleting iSCSI portal: $portal_id"

    local params
    params=$(printf '[%s]' "$portal_id")

    local result
    result=$(tn_api_call_write "$host" "$api_key" "iscsi.portal.delete" "$params" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "Portal deletion failed: $result"
        echo "$result" >&2
        return 1
    fi

    log "INFO" "Portal deleted successfully"
    return 0
}

# Query existing iSCSI targets
# Parameters: host, api_key
# Returns: JSON array of targets
tn_query_targets() {
    local host="$1"
    local api_key="$2"

    log "INFO" "Querying iSCSI targets"
    tn_api_call "$host" "$api_key" "iscsi.target.query" "[]"
}

# Check if an iSCSI target with specific IQN exists
# Parameters: host, api_key, target_iqn
# Returns: JSON object if exists, exit 1 if not found
tn_check_target() {
    local host="$1"
    local api_key="$2"
    local target_iqn="$3"

    log "INFO" "Checking if iSCSI target exists: $target_iqn"

    # Extract short name for query - TrueNAS stores the short suffix, not full IQN
    local short_name
    short_name=$(iqn_to_short_name "$target_iqn")

    # Search by short name first, then full IQN for backward compatibility
    # with targets created by previous versions that stored full IQNs
    local search_names=("$short_name")
    if [[ "$short_name" != "$target_iqn" ]]; then
        search_names+=("$target_iqn")
    fi

    local result
    for name in "${search_names[@]}"; do
        local params
        # Use Python to construct JSON with proper escaping
        params=$(python3 -c "
import json, sys
data = [[['name', '=', sys.argv[1]]]]
print(json.dumps(data))
" "$name" 2>&1)

        if [[ $? -ne 0 ]]; then
            log "ERROR" "Failed to construct target query params: $params"
            return 1
        fi

        result=$(tn_api_call "$host" "$api_key" "iscsi.target.query" "$params" 2>&1)
        if [[ $? -ne 0 ]]; then
            log "ERROR" "Target check failed: $result"
            return 1
        fi

        if [[ "$result" != "[]" ]] && [[ -n "$result" ]]; then
            log "INFO" "Target exists: $target_iqn (matched by: $name)"
            echo "$result"
            return 0
        fi
    done

    log "INFO" "Target does not exist: $target_iqn"
    return 1
}

# Generate a standard IQN for iSCSI target
# Parameters: storage_name
# Returns: Generated IQN string
generate_iqn() {
    local storage_name="$1"
    local year_month
    year_month=$(date +%Y-%m)

    # Format: iqn.YYYY-MM.org.freenas.ctl:storage-name
    # Lowercase the suffix: TrueNAS enforces lowercase-only target names
    echo "iqn.${year_month}.org.freenas.ctl:${storage_name,,}"
}

# Extract the short target name from an IQN
# TrueNAS expects just the suffix (after the last colon) as the target name,
# not a full IQN. Passing a full IQN causes double-nesting when TrueNAS
# prepends its base name.
# e.g., iqn.2026-03.org.freenas.ctl:truenas-main -> truenas-main
# e.g., truenas-main -> truenas-main (no change if already short)
iqn_to_short_name() {
    local iqn="$1"
    echo "${iqn##*:}"
}

# Get the TrueNAS iSCSI base IQN name
# Parameters: host, api_key
# Returns: base IQN string (e.g., iqn.2005-10.org.freenas.ctl)
tn_get_base_iqn() {
    local host="$1"
    local api_key="$2"

    local result
    result=$(tn_api_call "$host" "$api_key" "iscsi.global.config" "[]" 2>&1)
    if [[ $? -ne 0 ]]; then
        log "WARNING" "Failed to get TrueNAS base IQN: $result"
        echo ""
        return 1
    fi

    echo "$result" | python3 -c "import json,sys; print(json.load(sys.stdin).get('basename',''))" 2>/dev/null
}

# Construct the correct full IQN for storage.cfg by combining
# TrueNAS's base IQN with the short target name extracted from user input.
# Parameters: host, api_key, target_iqn (user-provided full IQN or short name)
# Returns: correct full IQN (e.g., iqn.2005-10.org.freenas.ctl:truenas-main)
# Exits with error if base IQN cannot be retrieved
construct_full_iqn() {
    local host="$1"
    local api_key="$2"
    local target_iqn="$3"

    local short_name
    short_name=$(iqn_to_short_name "$target_iqn")

    local base_iqn
    base_iqn=$(tn_get_base_iqn "$host" "$api_key")
    if [[ -z "$base_iqn" ]]; then
        log "ERROR" "Cannot construct IQN: failed to retrieve TrueNAS base IQN"
        echo "$target_iqn"  # Fallback to user-provided value
        return 1
    fi

    echo "${base_iqn}:${short_name}"
}

# Create an iSCSI target with portal association
# Parameters: host, api_key, target_iqn, listen_ip, listen_port
# Returns: JSON with created target info (includes portal_id and portal_reused flag)
# Note: Automatically finds or creates portal matching the listen address
tn_create_target() {
    local host="$1"
    local api_key="$2"
    local target_iqn="$3"
    local listen_ip="$4"
    local listen_port="${5:-3260}"

    log "INFO" "Creating iSCSI target: $target_iqn for portal $listen_ip:$listen_port"

    local portal_id=""
    local portal_reused=false

    # Step 1: Check if portal already exists
    portal_id=$(tn_find_portal "$host" "$api_key" "$listen_ip" "$listen_port" 2>/dev/null)

    if [[ -n "$portal_id" ]]; then
        log "INFO" "Reusing existing iSCSI portal ID: $portal_id"
        portal_reused=true
    else
        # Create the portal
        local portal_params
        # Use Python to construct JSON with proper escaping
        # Note: TrueNAS 25.10+ only accepts 'ip' in listen items, port is auto-assigned
        portal_params=$(python3 -c "
import json, sys
data = [{'listen': [{'ip': sys.argv[1]}]}]
print(json.dumps(data))
" "$listen_ip" 2>&1)

        if [[ $? -ne 0 ]]; then
            log "ERROR" "Failed to construct portal params JSON: $portal_params"
            echo "Failed to construct JSON params" >&2
            return 1
        fi

        local portal_result
        portal_result=$(tn_api_call_write "$host" "$api_key" "iscsi.portal.create" "$portal_params" 2>&1)
        local exit_code=$?

        if [[ $exit_code -ne 0 ]]; then
            log "ERROR" "iSCSI portal creation failed: $portal_result"
            echo "$portal_result" >&2
            return 1
        fi

        # Extract portal ID from result
        portal_id=$(echo "$portal_result" | python3 -c "import sys, json; data = json.load(sys.stdin); print(data.get('id', ''))" 2>/dev/null)

        if [[ -z "$portal_id" ]]; then
            log "ERROR" "Failed to extract portal ID from result: $portal_result"
            echo "Failed to extract portal ID" >&2
            return 1
        fi

        log "INFO" "iSCSI portal created with ID: $portal_id"
    fi

    # Step 2: Create target with portal group association
    # Extract short name - TrueNAS expects just the suffix, not a full IQN.
    # Passing a full IQN causes double-nesting when TrueNAS prepends its base name.
    local short_name
    short_name=$(iqn_to_short_name "$target_iqn")

    local params
    # Use Python to construct JSON with proper escaping to prevent JSON injection
    params=$(python3 -c "
import json, sys
data = [{
    'name': sys.argv[1],
    'groups': [{
        'portal': int(sys.argv[2]),
        'authmethod': 'NONE',
        'auth': None
    }]
}]
print(json.dumps(data))
" "$short_name" "$portal_id" 2>&1)

    if [[ $? -ne 0 ]]; then
        log "ERROR" "Failed to construct target params JSON: $params"
        echo "Failed to construct JSON params" >&2
        return 1
    fi

    local result
    result=$(tn_api_call_write "$host" "$api_key" "iscsi.target.create" "$params" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "Target creation failed: $result"
        echo "$result" >&2
        return 1
    fi

    # Add reused flag to result for consistency with NVMe pattern
    if [[ "$portal_reused" == "true" ]]; then
        result=$(echo "$result" | python3 -c "
import sys, json
data = json.load(sys.stdin)
data['portal_reused'] = True
data['portal_id'] = $portal_id
print(json.dumps(data))
" 2>/dev/null || echo "$result")
    else
        result=$(echo "$result" | python3 -c "
import sys, json
data = json.load(sys.stdin)
data['portal_reused'] = False
data['portal_id'] = $portal_id
print(json.dumps(data))
" 2>/dev/null || echo "$result")
    fi

    log "INFO" "Target created successfully: $target_iqn"
    echo "$result"
    return 0
}

# Delete an iSCSI target
# Parameters: host, api_key, target_id
# Returns: 0 on success, 1 on failure
tn_delete_target() {
    local host="$1"
    local api_key="$2"
    local target_id="$3"

    log "INFO" "Deleting iSCSI target: $target_id"

    local params
    params=$(printf '[%s]' "$target_id")

    local result
    result=$(tn_api_call_write "$host" "$api_key" "iscsi.target.delete" "$params" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "Target deletion failed: $result"
        echo "$result" >&2
        return 1
    fi

    log "INFO" "Target deleted successfully"
    return 0
}

# Query existing NVMe subsystems
# Parameters: host, api_key
# Returns: JSON array of subsystems
tn_query_subsystems() {
    local host="$1"
    local api_key="$2"

    log "INFO" "Querying NVMe subsystems"
    tn_api_call "$host" "$api_key" "nvmet.subsys.query" "[]"
}

# Check if an NVMe subsystem with specific NQN exists
# Parameters: host, api_key, subsystem_nqn
# Returns: JSON object if exists, exit 1 if not found
tn_check_subsystem() {
    local host="$1"
    local api_key="$2"
    local subsystem_nqn="$3"

    log "INFO" "Checking if NVMe subsystem exists: $subsystem_nqn"

    local params
    # Use Python to construct JSON with proper escaping
    params=$(python3 -c "
import json, sys
data = [[['subnqn', '=', sys.argv[1]]]]
print(json.dumps(data))
" "$subsystem_nqn" 2>&1)

    if [[ $? -ne 0 ]]; then
        log "ERROR" "Failed to construct subsystem query params: $params"
        return 1
    fi

    local result
    result=$(tn_api_call "$host" "$api_key" "nvmet.subsys.query" "$params" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "Subsystem check failed: $result"
        return 1
    fi

    if [[ "$result" == "[]" ]] || [[ -z "$result" ]]; then
        log "INFO" "Subsystem does not exist: $subsystem_nqn"
        return 1
    fi

    log "INFO" "Subsystem exists: $subsystem_nqn"
    echo "$result"
    return 0
}

# Generate a standard NQN for NVMe subsystem
# Parameters: storage_name
# Returns: Generated NQN string
generate_nqn() {
    local storage_name="$1"
    local year_month
    year_month=$(date +%Y-%m)

    # Format: nqn.YYYY-MM.org.freenas.ctl:storage-name
    # Lowercase the suffix: TrueNAS enforces lowercase-only subsystem names
    echo "nqn.${year_month}.org.freenas.ctl:${storage_name,,}"
}

# Create an NVMe subsystem
# Parameters: host, api_key, subsystem_name, subsystem_nqn
# Returns: JSON with created subsystem info
tn_create_subsystem() {
    local host="$1"
    local api_key="$2"
    local subsystem_name="$3"
    local subsystem_nqn="$4"

    log "INFO" "Creating NVMe subsystem: $subsystem_nqn"

    # Create subsystem with allow_any_host=true (as per design non-goals)
    local params
    # Use Python to construct JSON with proper escaping
    params=$(python3 -c "
import json, sys
data = [{
    'name': sys.argv[1],
    'subnqn': sys.argv[2],
    'allow_any_host': True
}]
print(json.dumps(data))
" "$subsystem_name" "$subsystem_nqn" 2>&1)

    if [[ $? -ne 0 ]]; then
        log "ERROR" "Failed to construct subsystem params JSON: $params"
        echo "Failed to construct JSON params" >&2
        return 1
    fi

    local result
    result=$(tn_api_call_write "$host" "$api_key" "nvmet.subsys.create" "$params" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "Subsystem creation failed: $result"
        echo "$result" >&2
        return 1
    fi

    log "INFO" "Subsystem created successfully: $subsystem_nqn"
    echo "$result"
    return 0
}

# Delete an NVMe subsystem
# Parameters: host, api_key, subsystem_id
# Returns: 0 on success, 1 on failure
tn_delete_subsystem() {
    local host="$1"
    local api_key="$2"
    local subsystem_id="$3"

    log "INFO" "Deleting NVMe subsystem: $subsystem_id"

    local params
    params=$(printf '[%s]' "$subsystem_id")

    local result
    result=$(tn_api_call_write "$host" "$api_key" "nvmet.subsys.delete" "$params" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "Subsystem deletion failed: $result"
        echo "$result" >&2
        return 1
    fi

    log "INFO" "Subsystem deleted successfully"
    return 0
}

# Find existing NVMe port by address and transport
# Parameters: host, api_key, listen_ip, listen_port
# Returns: port ID if found, empty string if not found
tn_find_nvme_port() {
    local host="$1"
    local api_key="$2"
    local listen_ip="$3"
    local listen_port="${4:-4420}"

    # TrueNAS stores addr_traddr as a bare address; strip brackets so the
    # comparison below matches an IPv6 literal that arrived in [addr] form.
    listen_ip="${listen_ip#\[}"
    listen_ip="${listen_ip%\]}"

    log "INFO" "Searching for existing NVMe port: $listen_ip:$listen_port"

    # Query all ports
    local ports_result
    ports_result=$(tn_api_call "$host" "$api_key" "nvmet.port.query" "[]" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "WARNING" "Failed to query NVMe ports: $ports_result"
        echo ""
        return 1
    fi

    # Find port matching address and transport
    local port_id
    port_id=$(echo "$ports_result" | python3 -c "
import sys, json
try:
    ports = json.load(sys.stdin)
    for port in ports:
        if (port.get('addr_trtype') == 'TCP' and
            port.get('addr_traddr') == '$listen_ip' and
            str(port.get('addr_trsvcid')) == '$listen_port'):
            print(port.get('id', ''))
            break
except:
    pass
" 2>/dev/null)

    if [[ -n "$port_id" ]]; then
        log "INFO" "Found existing NVMe port with ID: $port_id"
        echo "$port_id"
        return 0
    fi

    log "INFO" "No existing NVMe port found for $listen_ip:$listen_port"
    echo ""
    return 1
}

# Create NVMe port for subsystem (or reuse existing port)
# Parameters: host, api_key, subsystem_id, listen_ip, listen_port
# Returns: JSON with port info (created or existing)
tn_create_nvme_port() {
    local host="$1"
    local api_key="$2"
    local subsystem_id="$3"
    local listen_ip="$4"
    local listen_port="${5:-4420}"

    # TrueNAS's nvmet.port addr_traddr field wants a bare address; strip
    # brackets in case an IPv6 literal arrived in [addr] display form.
    listen_ip="${listen_ip#\[}"
    listen_ip="${listen_ip%\]}"

    log "INFO" "Creating/finding NVMe port for subsystem $subsystem_id: $listen_ip:$listen_port"

    local port_id=""
    local port_result=""
    local port_reused=false

    # Step 1: Check if port already exists
    port_id=$(tn_find_nvme_port "$host" "$api_key" "$listen_ip" "$listen_port" 2>/dev/null)

    if [[ -n "$port_id" ]]; then
        log "INFO" "Reusing existing NVMe port ID: $port_id"
        port_reused=true
        # Create a JSON result for consistency
        port_result=$(python3 -c "
import json, sys
data = {'id': int(sys.argv[1]), 'addr_trtype': 'TCP', 'addr_traddr': sys.argv[2], 'addr_trsvcid': int(sys.argv[3]), 'reused': True}
print(json.dumps(data))
" "$port_id" "$listen_ip" "$listen_port" 2>&1)
    else
        # Create the port (TrueNAS 25.10+ uses separate port and subsystem association)
        local port_params
        # Use Python to construct JSON with proper escaping
        port_params=$(python3 -c "
import json, sys
data = [{'addr_trtype': 'TCP', 'addr_traddr': sys.argv[1], 'addr_trsvcid': int(sys.argv[2])}]
print(json.dumps(data))
" "$listen_ip" "$listen_port" 2>&1)

        if [[ $? -ne 0 ]]; then
            log "ERROR" "Failed to construct port params JSON: $port_params"
            echo "Failed to construct JSON params" >&2
            return 1
        fi

        port_result=$(tn_api_call_write "$host" "$api_key" "nvmet.port.create" "$port_params" 2>&1)
        local exit_code=$?

        if [[ $exit_code -ne 0 ]]; then
            log "ERROR" "NVMe port creation failed: $port_result"
            echo "$port_result" >&2
            return 1
        fi

        # Extract port ID from result
        port_id=$(echo "$port_result" | python3 -c "import sys, json; data = json.load(sys.stdin); print(data.get('id', ''))" 2>/dev/null)

        if [[ -z "$port_id" ]]; then
            log "ERROR" "Failed to extract port ID from result: $port_result"
            echo "Failed to extract port ID" >&2
            return 1
        fi

        log "INFO" "NVMe port created with ID: $port_id"
    fi

    # Step 2: Associate port with subsystem
    local assoc_params
    # Use Python to construct JSON (port_id and subsys_id are integers)
    assoc_params=$(python3 -c "
import json, sys
data = [{'port_id': int(sys.argv[1]), 'subsys_id': int(sys.argv[2])}]
print(json.dumps(data))
" "$port_id" "$subsystem_id" 2>&1)

    if [[ $? -ne 0 ]]; then
        log "ERROR" "Failed to construct association params JSON: $assoc_params"
        echo "Failed to construct JSON params" >&2
        return 1
    fi

    local assoc_result
    assoc_result=$(tn_api_call_write "$host" "$api_key" "nvmet.port_subsys.create" "$assoc_params" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        # Check if association already exists (common when reusing ports)
        if echo "$assoc_result" | grep -q "already"; then
            log "INFO" "Port-subsystem association already exists"
        else
            log "ERROR" "NVMe port-subsystem association failed: $assoc_result"
            echo "$assoc_result" >&2
            return 1
        fi
    fi

    if [[ "$port_reused" == "true" ]]; then
        log "INFO" "Reused existing NVMe port and associated with subsystem"
    else
        log "INFO" "NVMe port created and associated with subsystem successfully"
    fi

    echo "$port_result"
    return 0
}

# ============================================================================
# RESOURCE VALIDATION FUNCTIONS
# ============================================================================

# Validate dataset exists via API
# Parameters: host, api_key, dataset_path
# Returns: 0 if valid, 1 if invalid
validate_dataset_exists() {
    local host="$1"
    local api_key="$2"
    local dataset="$3"

    local result
    result=$(tn_check_dataset "$host" "$api_key" "$dataset" 2>/dev/null)
    local exit_code=$?

    if [[ $exit_code -eq 0 ]] && [[ -n "$result" ]]; then
        return 0
    fi
    return 1
}

# Validate iSCSI target is discoverable from Proxmox
# Parameters: portal_ip, portal_port, target_iqn
# Returns: 0 if discoverable, 1 if not
# Note: Retries for up to 10 seconds to allow iSCSI service to register new targets
validate_iscsi_discovery() {
    local portal_ip="$1"
    local portal_port="${2:-3260}"
    local target_iqn="$3"
    local max_attempts=10
    local attempt=1

    log "INFO" "Validating iSCSI discovery: $target_iqn at $portal_ip:$portal_port"

    # Check if iscsiadm is available
    if ! command -v iscsiadm &>/dev/null; then
        log "WARNING" "iscsiadm not found, skipping iSCSI discovery validation"
        return 0  # Don't fail if tool not available
    fi

    # Retry loop - wait up to 10 seconds for target to become discoverable
    while [[ $attempt -le $max_attempts ]]; do
        # Perform discovery
        local discovery_output
        discovery_output=$(iscsiadm -m discovery -t sendtargets -p "${portal_ip}:${portal_port}" 2>&1)
        local exit_code=$?

        if [[ $exit_code -eq 0 ]]; then
            # Check if target is in discovery output
            if echo "$discovery_output" | grep -q "$target_iqn"; then
                log "INFO" "iSCSI target discovered successfully: $target_iqn (attempt $attempt)"
                return 0
            fi
        fi

        # Wait 1 second before retry (except on last attempt)
        if [[ $attempt -lt $max_attempts ]]; then
            sleep 1
        fi
        ((attempt++))
    done

    log "ERROR" "Target not found in discovery after ${max_attempts}s: $target_iqn"
    return 1
}

# Validate NVMe subsystem is discoverable from Proxmox
# Parameters: portal_ip, portal_port, subsystem_nqn
# Returns: 0 if discoverable, 1 if not
validate_nvme_discovery() {
    local portal_ip="$1"
    local portal_port="${2:-4420}"
    local subsystem_nqn="$3"

    log "INFO" "Validating NVMe discovery: $subsystem_nqn at $portal_ip:$portal_port"

    # Check if nvme command is available
    if ! command -v nvme &>/dev/null; then
        log "WARNING" "nvme command not found, skipping NVMe discovery validation"
        return 0  # Don't fail if tool not available
    fi

    # Perform discovery
    local discovery_output
    discovery_output=$(nvme discover -t tcp -a "$portal_ip" -s "$portal_port" 2>&1)
    local exit_code=$?

    if [[ $exit_code -ne 0 ]]; then
        log "ERROR" "NVMe discovery failed: $discovery_output"
        return 1
    fi

    # Check if subsystem NQN is in discovery output
    if echo "$discovery_output" | grep -q "$subsystem_nqn"; then
        log "INFO" "NVMe subsystem discovered successfully: $subsystem_nqn"
        return 0
    fi

    log "ERROR" "Subsystem not found in discovery: $subsystem_nqn"
    return 1
}

# Combined validation orchestrator
# Parameters: host, api_key, transport_mode, dataset, target_or_nqn, portal_ip, portal_port
# Returns: 0 if all validations pass, 1 if any fail
validate_provisioning() {
    local host="$1"
    local api_key="$2"
    local transport_mode="$3"
    local dataset="$4"
    local target_or_nqn="$5"
    local portal_ip="$6"
    local portal_port="$7"

    local failures=0

    info "Validating provisioned resources..."
    echo

    # Validate dataset
    printf "  %-30s" "Dataset exists..."
    if validate_dataset_exists "$host" "$api_key" "$dataset"; then
        echo "${c2}OK${c0}"
    else
        echo "${c1}FAILED${c0}"
        ((failures++))
    fi

    # Validate transport-specific resources
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        printf "  %-30s" "NVMe subsystem discoverable..."
        if validate_nvme_discovery "$portal_ip" "$portal_port" "$target_or_nqn"; then
            echo "${c2}OK${c0}"
        else
            echo "${c1}FAILED${c0}"
            warning "NVMe discovery failed. Check:"
            warning "  - TrueNAS NVMe-oF service is running"
            warning "  - Firewall allows port $portal_port"
            warning "  - Network path to $portal_ip is available"
            ((failures++))
        fi
    else
        printf "  %-30s" "iSCSI target discoverable..."
        if validate_iscsi_discovery "$portal_ip" "$portal_port" "$target_or_nqn"; then
            echo "${c2}OK${c0}"
        else
            echo "${c1}FAILED${c0}"
            warning "iSCSI discovery failed. Check:"
            warning "  - TrueNAS iSCSI service is running"
            warning "  - Firewall allows port $portal_port"
            warning "  - Network path to $portal_ip is available"
            ((failures++))
        fi
    fi

    echo

    if [[ $failures -gt 0 ]]; then
        error "Validation failed with $failures error(s)"
        return 1
    fi

    success "All validations passed"
    return 0
}

# ============================================================================
# ROLLBACK FUNCTIONS
# ============================================================================

# Perform rollback of all registered resources
# Parameters: host, api_key
# Returns: 0 if all deleted, 1 if any failures
rollback_provisioning() {
    local host="$1"
    local api_key="$2"

    local resource_count=${#ROLLBACK_RESOURCES[@]}
    if [[ $resource_count -eq 0 ]]; then
        info "No resources to rollback"
        return 0
    fi

    echo
    warning "The following resources will be deleted:"
    for resource in "${ROLLBACK_RESOURCES[@]}"; do
        echo "  - $resource"
    done
    echo

    local confirm
    read -rp "Type 'DELETE' to confirm rollback: " confirm
    if [[ "$confirm" != "DELETE" ]]; then
        warning "Rollback cancelled"
        return 1
    fi

    local failures=0
    local failed_resources=()

    # Delete in reverse order (LIFO)
    info "Rolling back resources..."
    for ((i=${#ROLLBACK_RESOURCES[@]}-1; i>=0; i--)); do
        local resource="${ROLLBACK_RESOURCES[$i]}"
        local resource_type="${resource%%:*}"
        local resource_id="${resource#*:}"

        printf "  Deleting %s: %s..." "$resource_type" "$resource_id"

        local delete_result=0
        case "$resource_type" in
            dataset)
                tn_delete_dataset "$host" "$api_key" "$resource_id" >/dev/null 2>&1 || delete_result=1
                ;;
            portal)
                tn_delete_portal "$host" "$api_key" "$resource_id" >/dev/null 2>&1 || delete_result=1
                ;;
            target)
                tn_delete_target "$host" "$api_key" "$resource_id" >/dev/null 2>&1 || delete_result=1
                ;;
            subsystem)
                tn_delete_subsystem "$host" "$api_key" "$resource_id" >/dev/null 2>&1 || delete_result=1
                ;;
            *)
                warning "Unknown resource type: $resource_type"
                delete_result=1
                ;;
        esac

        if [[ $delete_result -eq 0 ]]; then
            echo " ${c2}OK${c0}"
        else
            echo " ${c1}FAILED${c0}"
            ((failures++))
            failed_resources+=("$resource")
        fi
    done

    # Clear state after rollback attempt
    clear_rollback_state

    if [[ $failures -gt 0 ]]; then
        echo
        error "Rollback completed with $failures failure(s)"
        warning "The following resources may need manual cleanup:"
        for resource in "${failed_resources[@]}"; do
            warning "  - $resource"
        done
        return 1
    fi

    echo
    success "Rollback completed successfully"
    return 0
}

# ============================================================================
# PROVISIONING MODE SELECTION
# ============================================================================

# Select provisioning mode
# Returns: "create" | "existing" | "cancel"
select_provisioning_mode() {
    # Output menu to stderr so it displays when captured with $()
    echo >&2
    printf '%b\n' "${c4}  How would you like to configure TrueNAS storage?${c0}" >&2
    echo "  1) Create new storage on TrueNAS (automated provisioning)" >&2
    echo "  2) Use existing storage (manual configuration)" >&2
    echo "  0) Cancel" >&2
    echo >&2

    local choice
    while true; do
        read -rp "Select option [0-2]: " choice
        case "$choice" in
            0) echo "cancel"; return 0 ;;
            1) echo "create"; return 0 ;;
            2) echo "existing"; return 0 ;;
            *) error "Invalid choice. Please enter 0, 1, or 2" ;;
        esac
    done
}

# ============================================================================
# PROVISIONING WORKFLOW - INPUT COLLECTION
# ============================================================================

# Global variables for provisioning configuration
PROV_POOL=""
PROV_DATASET_NAME=""
PROV_DATASET_PATH=""
PROV_DATASET_EXISTS="false"
PROV_NQN=""
PROV_IQN=""
PROV_TARGET_EXISTS="false"
PROV_PORTAL_IP=""
PROV_PORTAL_PORT=""
PROV_PORTAL_ID=""
PROV_PORTAL_IPS=()           # Array of selected portal IPs for multipath
PROV_USE_MULTIPATH=""        # "1" if multipath enabled
PROV_ADDITIONAL_PORTALS=""   # Comma-separated additional portals (IP:port)
PROV_BLOCKSIZE=""
PROV_SPARSE=""
PROV_HOSTNQN=""

# Show progressive summary of collected configuration
# Parameters: storage_name, transport_mode
show_progress_summary() {
    local storage_name="$1"
    local transport_mode="$2"

    echo
    printf "  ${c4}%-18s${c0} %s\n" "Storage Name:" "$storage_name"
    printf "  ${c4}%-18s${c0} %s\n" "Transport:" "$transport_mode"

    if [[ -n "$PROV_POOL" ]]; then
        printf "  ${c4}%-18s${c0} %s\n" "Pool:" "$PROV_POOL"
    fi

    if [[ -n "$PROV_DATASET_NAME" ]]; then
        local ds_status=""
        if [[ "$PROV_DATASET_EXISTS" == "true" ]]; then
            ds_status=" ${c3}(existing)${c0}"
        else
            ds_status=" ${c2}(new)${c0}"
        fi
        printf "  ${c4}%-18s${c0} %s%s\n" "Dataset:" "$PROV_DATASET_PATH" "$ds_status"
    fi

    if [[ -n "$PROV_NQN" ]]; then
        local tgt_status=""
        if [[ "$PROV_TARGET_EXISTS" == "true" ]]; then
            tgt_status=" ${c3}(existing)${c0}"
        else
            tgt_status=" ${c2}(new)${c0}"
        fi
        printf "  ${c4}%-18s${c0} %s%s\n" "Subsystem NQN:" "$PROV_NQN" "$tgt_status"
    fi

    if [[ -n "$PROV_IQN" ]]; then
        local tgt_status=""
        if [[ "$PROV_TARGET_EXISTS" == "true" ]]; then
            tgt_status=" ${c3}(existing)${c0}"
        else
            tgt_status=" ${c2}(new)${c0}"
        fi
        printf "  ${c4}%-18s${c0} %s%s\n" "Target IQN:" "$PROV_IQN" "$tgt_status"
    fi

    if [[ -n "$PROV_PORTAL_IP" ]]; then
        if [[ ${#PROV_PORTAL_IPS[@]} -gt 1 ]]; then
            # Multiple portals - show multipath
            printf "  ${c4}%-18s${c0} %s ${c2}(multipath: %d)${c0}\n" "Portals:" "${PROV_PORTAL_IPS[0]}:${PROV_PORTAL_PORT}" "${#PROV_PORTAL_IPS[@]}"
            for ((i=1; i<${#PROV_PORTAL_IPS[@]}; i++)); do
                printf "  ${c4}%-18s${c0} %s:%s\n" "" "${PROV_PORTAL_IPS[$i]}" "$PROV_PORTAL_PORT"
            done
        else
            printf "  ${c4}%-18s${c0} %s:%s\n" "Portal:" "$PROV_PORTAL_IP" "$PROV_PORTAL_PORT"
        fi
    fi

    echo
    echo "  ---"
    echo
}

# Collect all provisioning configuration upfront using progressive wizard
# Parameters: host, api_key, storage_name, transport_mode
# Returns: 0 on success (config collected), 1 on cancel/failure
# Sets: PROV_* global variables and updates WIZARD_* for display
collect_provisioning_config() {
    local host="$1"
    local api_key="$2"
    local storage_name="$3"
    local transport_mode="$4"

    # Reset all config variables
    PROV_POOL=""
    PROV_DATASET_NAME=""
    PROV_DATASET_PATH=""
    PROV_DATASET_EXISTS="false"
    PROV_NQN=""
    PROV_IQN=""
    PROV_TARGET_EXISTS="false"
    PROV_PORTAL_IP=""
    PROV_PORTAL_PORT=""
    PROV_PORTAL_IPS=()
    PROV_USE_MULTIPATH=""
    PROV_ADDITIONAL_PORTALS=""
    PROV_BLOCKSIZE=""
    PROV_SPARSE=""
    PROV_HOSTNQN=""

    # Fetch pools first (before showing UI)
    local pools_json
    pools_json=$(tn_list_pools "$host" "$api_key" 2>&1)
    if [[ $? -ne 0 ]]; then
        error "Failed to list pools: $pools_json"
        return 1
    fi

    local -a pool_names=()
    while IFS= read -r name; do
        [[ -n "$name" ]] && pool_names+=("$name")
    done < <(echo "$pools_json" | python3 -c "import sys, json; pools = json.load(sys.stdin); print('\n'.join(p['name'] for p in pools))" 2>/dev/null)

    if [[ ${#pool_names[@]} -eq 0 ]]; then
        error "No ZFS pools found on TrueNAS"
        return 1
    fi

    # --- Step 1: Pool Selection ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "pool"

    info "Select ZFS pool:"
    local idx=1
    for pool in "${pool_names[@]}"; do
        echo "  $idx) $pool"
        ((idx++))
    done
    echo

    local pool_choice
    while true; do
        read -rp "Select pool [1-${#pool_names[@]}]: " pool_choice
        if [[ "$pool_choice" =~ ^[0-9]+$ ]] && [[ "$pool_choice" -ge 1 ]] && [[ "$pool_choice" -le "${#pool_names[@]}" ]]; then
            PROV_POOL="${pool_names[$((pool_choice-1))]}"
            WIZARD_POOL="$PROV_POOL"
            break
        else
            error "Invalid selection"
        fi
    done

    # --- Step 2: Dataset Name ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "dataset"

    info "Enter dataset name (will be created under ${WIZARD_POOL}/):"
    while true; do
        read -rp "Dataset name (e.g., proxmox): " PROV_DATASET_NAME
        if [[ -z "$PROV_DATASET_NAME" ]]; then
            error "Dataset name cannot be empty"
            continue
        fi
        if [[ ! "$PROV_DATASET_NAME" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            error "Dataset name can only contain letters, numbers, hyphens, and underscores"
            continue
        fi

        # Check if dataset is already in use by another storage entry
        local full_dataset_check="${PROV_POOL}/${PROV_DATASET_NAME}"
        local conflicting_ds
        if conflicting_ds=$(check_dataset_in_use "$full_dataset_check" "$storage_name"); then
            echo
            printf "  ${c3}WARNING:${c0} Dataset '${full_dataset_check}' is already in use by storage '${conflicting_ds}'\n"
            printf "  ${c3}Sharing datasets between storage entries can cause volume collisions.${c0}\n"
            echo
            read -rp "  Continue anyway? [y/N]: " confirm_ds
            if [[ ! "$confirm_ds" =~ ^[Yy]$ ]]; then
                continue
            fi
        fi

        break
    done

    PROV_DATASET_PATH="${PROV_POOL}/${PROV_DATASET_NAME}"
    WIZARD_DATASET="$PROV_DATASET_NAME"
    WIZARD_DATASET_PATH="$PROV_DATASET_PATH"

    # Check if dataset exists with spinner
    echo
    printf "  %-30s" "Checking dataset..."
    start_spinner
    if tn_check_dataset "$host" "$api_key" "$PROV_DATASET_PATH" >/dev/null 2>&1; then
        PROV_DATASET_EXISTS="true"
        WIZARD_DATASET_EXISTS="true"
    else
        PROV_DATASET_EXISTS="false"
        WIZARD_DATASET_EXISTS="false"
    fi
    stop_spinner
    if [[ "$PROV_DATASET_EXISTS" == "true" ]]; then
        echo -e "\r  $(printf "%-30s" "Checking dataset...")${c3}EXISTS${c0} (will use existing)"
    else
        echo -e "\r  $(printf "%-30s" "Checking dataset...")${c2}OK${c0} (will create new)"
    fi
    sleep 1

    # --- Step 3: Target/Subsystem Configuration ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "target"

    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        # NVMe subsystem configuration
        local auto_nqn
        auto_nqn="nqn.$(date +%Y-%m).org.freenas.ctl:${storage_name}"

        while true; do
            info "NVMe Subsystem Configuration:"
            echo "  1) Use auto-generated NQN: $auto_nqn"
            echo "  2) Enter custom NQN"
            echo

            local nqn_choice
            read -rp "Select option [1-2] [1]: " nqn_choice
            nqn_choice=${nqn_choice:-1}

            case "$nqn_choice" in
                1) PROV_NQN="$auto_nqn" ;;
                2)
                    while true; do
                        read -rp "Enter NQN: " PROV_NQN
                        if [[ -z "$PROV_NQN" ]]; then
                            error "NQN cannot be empty"
                            continue
                        fi
                        break
                    done
                    ;;
                *) PROV_NQN="$auto_nqn" ;;
            esac

            # Check if NQN is already in use by another storage entry
            local conflicting_nqn
            if conflicting_nqn=$(check_subsystem_in_use "$PROV_NQN" "$storage_name"); then
                echo
                error "Subsystem NQN is already in use by storage '${conflicting_nqn}'"
                printf "  Sharing subsystems between storage entries causes namespace conflicts.\n"
                printf "  Please choose a different NQN.\n"
                echo
                continue
            fi

            break
        done

        WIZARD_TARGET="$PROV_NQN"

        # Check if subsystem exists with spinner
        echo
        printf "  %-30s" "Checking subsystem..."
        start_spinner
        if tn_check_subsystem "$host" "$api_key" "$PROV_NQN" >/dev/null 2>&1; then
            PROV_TARGET_EXISTS="true"
            WIZARD_TARGET_EXISTS="true"
        else
            PROV_TARGET_EXISTS="false"
            WIZARD_TARGET_EXISTS="false"
        fi
        stop_spinner
        if [[ "$PROV_TARGET_EXISTS" == "true" ]]; then
            echo -e "\r  $(printf "%-30s" "Checking subsystem...")${c3}EXISTS${c0} (will use existing)"
        else
            echo -e "\r  $(printf "%-30s" "Checking subsystem...")${c2}OK${c0} (will create new)"
        fi
        sleep 1
    else
        # iSCSI target configuration
        local auto_iqn
        auto_iqn="iqn.$(date +%Y-%m).org.freenas.ctl:${storage_name}"

        while true; do
            info "iSCSI Target Configuration:"
            echo "  1) Use auto-generated IQN: $auto_iqn"
            echo "  2) Enter custom IQN"
            echo

            local iqn_choice
            read -rp "Select option [1-2] [1]: " iqn_choice
            iqn_choice=${iqn_choice:-1}

            case "$iqn_choice" in
                1) PROV_IQN="$auto_iqn" ;;
                2)
                    while true; do
                        read -rp "Enter IQN: " PROV_IQN
                        if [[ -z "$PROV_IQN" ]]; then
                            error "IQN cannot be empty"
                            continue
                        fi
                        break
                    done
                    ;;
                *) PROV_IQN="$auto_iqn" ;;
            esac

            # Check if IQN is already in use by another storage entry
            local conflicting_iqn
            if conflicting_iqn=$(check_target_in_use "$PROV_IQN" "$storage_name"); then
                echo
                printf "  ${c3}WARNING:${c0} Target IQN is already in use by storage '${conflicting_iqn}'\n"
                printf "  ${c3}Sharing targets between storage entries causes cross-visibility of all block devices.${c0}\n"
                echo
                read -rp "  Continue anyway? [y/N]: " confirm_iqn
                if [[ ! "$confirm_iqn" =~ ^[Yy]$ ]]; then
                    echo
                    continue
                fi
            fi

            break
        done

        WIZARD_TARGET="$PROV_IQN"

        # Check if target exists with spinner
        echo
        printf "  %-30s" "Checking target..."
        start_spinner
        if tn_check_target "$host" "$api_key" "$PROV_IQN" >/dev/null 2>&1; then
            PROV_TARGET_EXISTS="true"
            WIZARD_TARGET_EXISTS="true"
        else
            PROV_TARGET_EXISTS="false"
            WIZARD_TARGET_EXISTS="false"
        fi
        stop_spinner
        if [[ "$PROV_TARGET_EXISTS" == "true" ]]; then
            echo -e "\r  $(printf "%-30s" "Checking target...")${c3}EXISTS${c0} (will use existing)"
        else
            echo -e "\r  $(printf "%-30s" "Checking target...")${c2}OK${c0} (will create new)"
        fi
        sleep 1
    fi

    # --- Step 4: Portal Configuration (Interface Selection) ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "portal"

    local default_port
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        info "NVMe Portal Configuration:"
        default_port="4420"
    else
        info "iSCSI Portal Configuration:"
        # Query TrueNAS for configured iSCSI port (may differ from default 3260)
        default_port=$(tn_get_iscsi_port "$host" "$api_key" 2>/dev/null)
        if [[ -z "$default_port" ]]; then
            default_port="3260"  # Fallback to standard port
        fi
    fi

    # Query TrueNAS network interfaces
    echo
    info "Querying TrueNAS network interfaces..."
    local interfaces_json
    interfaces_json=$(tn_query_interfaces "$host" "$api_key")

    local interface_selection_ok=false
    if [[ -n "$interfaces_json" ]] && [[ "$interfaces_json" != "[]" ]]; then
        # Display interface table and allow selection
        if display_interface_table "$interfaces_json" "$transport_mode" "$host" "$api_key"; then
            local num_interfaces=${#IFACE_IPS[@]}

            if [[ $num_interfaces -gt 0 ]]; then
                info "Select one or more interfaces for storage access"
                if [[ $num_interfaces -gt 1 ]]; then
                    info "Selecting multiple interfaces enables multipath for redundancy/performance"
                fi

                select_interfaces "$num_interfaces"

                if [[ ${#SELECTED_IFACE_INDICES[@]} -gt 0 ]]; then
                    interface_selection_ok=true

                    # Build portal IP array from selection
                    PROV_PORTAL_IPS=()
                    for idx in "${SELECTED_IFACE_INDICES[@]}"; do
                        local arr_idx=$((idx-1))
                        PROV_PORTAL_IPS+=("${IFACE_IPS[$arr_idx]}")
                    done

                    # Set primary portal from first selection
                    PROV_PORTAL_IP="${PROV_PORTAL_IPS[0]}"
                    PROV_PORTAL_PORT="$default_port"

                    # NVMe-specific: prompt for port number
                    if [[ "$transport_mode" == "nvme-tcp" ]]; then
                        echo
                        read -rp "NVMe port [${default_port}]: " nvme_port
                        nvme_port="${nvme_port:-$default_port}"
                        PROV_PORTAL_PORT="$nvme_port"
                    fi

                    # Handle multipath if multiple interfaces selected
                    if [[ ${#PROV_PORTAL_IPS[@]} -gt 1 ]]; then
                        # Build additional portals (all except first)
                        local additional=()
                        for ((i=1; i<${#PROV_PORTAL_IPS[@]}; i++)); do
                            additional+=("${PROV_PORTAL_IPS[$i]}:${PROV_PORTAL_PORT}")
                        done
                        PROV_ADDITIONAL_PORTALS=$(IFS=,; echo "${additional[*]}")

                        # Check for multipath support
                        if [[ "$transport_mode" == "iscsi" ]]; then
                            if ! command -v multipath &> /dev/null; then
                                warning "multipath-tools package is not installed"
                                info "Multipath requires: apt-get install multipath-tools"
                                read -rp "Continue configuring multipath anyway? [y/N]: " continue_mp
                                if [[ "$continue_mp" =~ ^[Yy] ]]; then
                                    PROV_USE_MULTIPATH="1"
                                else
                                    info "Using first interface only for storage access"
                                    PROV_PORTAL_IPS=("${PROV_PORTAL_IPS[0]}")
                                    PROV_ADDITIONAL_PORTALS=""
                                fi
                            else
                                PROV_USE_MULTIPATH="1"
                                info "Multipath enabled with ${#PROV_PORTAL_IPS[@]} interfaces"
                            fi
                        else
                            # NVMe/TCP uses native kernel multipath
                            info "NVMe/TCP will use native kernel multipath with ${#PROV_PORTAL_IPS[@]} interfaces"
                        fi
                    fi
                fi
            fi
        fi
    fi

    # Fallback to manual entry if interface selection failed
    if [[ "$interface_selection_ok" != "true" ]]; then
        warning "Could not query TrueNAS interfaces, using manual entry"
        while true; do
            read -rp "Portal IP address [${host}]: " PROV_PORTAL_IP
            PROV_PORTAL_IP=${PROV_PORTAL_IP:-$host}
            if validate_ip "$PROV_PORTAL_IP"; then
                break
            else
                error "Invalid IP address format"
            fi
        done
        PROV_PORTAL_PORT="$default_port"
        PROV_PORTAL_IPS=("$PROV_PORTAL_IP")
    fi

    WIZARD_PORTAL_IP="$PROV_PORTAL_IP"
    WIZARD_PORTAL_PORT="$PROV_PORTAL_PORT"
    WIZARD_PORTAL_IPS=("${PROV_PORTAL_IPS[@]}")
    WIZARD_USE_MULTIPATH="$PROV_USE_MULTIPATH"

    # --- Step 5: Block Size Configuration ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "blocksize"

    info "ZFS Block Size Configuration:"
    echo "  Recommended sizes based on workload:"
    echo "    4K  - Databases with small random I/O (PostgreSQL, MySQL)"
    echo "    8K  - General-purpose databases, mixed workloads"
    echo "    16K - Default, balanced for most VM workloads (Recommended)"
    echo "    32K - Large sequential I/O, media files"
    echo "    64K - Very large files, backup storage"
    echo "    128K - Maximum for large sequential workloads"
    echo

    while true; do
        read -rp "Block size [16K]: " PROV_BLOCKSIZE
        PROV_BLOCKSIZE="${PROV_BLOCKSIZE:-16K}"
        # Validate blocksize format (number followed by K or M)
        if [[ "$PROV_BLOCKSIZE" =~ ^[0-9]+[KkMm]$ ]]; then
            # Normalize to uppercase
            PROV_BLOCKSIZE="${PROV_BLOCKSIZE^^}"
            # Extract numeric part
            local bs_num="${PROV_BLOCKSIZE%[KM]}"
            local bs_unit="${PROV_BLOCKSIZE: -1}"
            # Convert to bytes for validation
            local bs_bytes
            if [[ "$bs_unit" == "K" ]]; then
                bs_bytes=$((bs_num * 1024))
            else
                bs_bytes=$((bs_num * 1024 * 1024))
            fi
            # Valid range: 512 bytes to 1M (ZFS limit)
            if [[ "$bs_bytes" -ge 512 ]] && [[ "$bs_bytes" -le 1048576 ]]; then
                # Must be power of 2
                if (( (bs_bytes & (bs_bytes - 1)) == 0 )); then
                    break
                else
                    error "Block size must be a power of 2 (e.g., 4K, 8K, 16K, 32K, 64K, 128K)"
                fi
            else
                error "Block size must be between 512 bytes and 1M"
            fi
        else
            error "Invalid format. Use number followed by K or M (e.g., 16K, 128K, 1M)"
        fi
    done
    WIZARD_BLOCKSIZE="$PROV_BLOCKSIZE"

    # --- Step 6: Sparse Volume Configuration ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "sparse"

    info "Sparse Volume Configuration:"
    echo "  Sparse volumes (thin provisioning) allocate space on-demand rather than"
    echo "  pre-allocating the full size. This saves storage space but may cause"
    echo "  slight fragmentation over time. Recommended for most use cases."
    echo

    while true; do
        read -rp "Enable sparse volumes? [Y/n]: " sparse_choice
        sparse_choice="${sparse_choice:-Y}"
        if [[ "$sparse_choice" =~ ^[Yy]$ ]]; then
            PROV_SPARSE="1"
            break
        elif [[ "$sparse_choice" =~ ^[Nn]$ ]]; then
            PROV_SPARSE="0"
            break
        else
            error "Please enter Y or N"
        fi
    done
    WIZARD_SPARSE="$PROV_SPARSE"

    # --- Step 7: Host NQN Configuration (NVMe only) ---
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        clear_screen
        print_banner
        echo
        print_header "Storage Provisioning"
        show_wizard_summary "hostnqn"

        info "Host NQN Configuration:"
        echo "  The Host NQN (NVMe Qualified Name) identifies this Proxmox host to the"
        echo "  TrueNAS storage system. It is used for access control and connection"
        echo "  tracking."
        echo

        # Check for existing host NQN
        local existing_hostnqn=""
        if [[ -f /etc/nvme/hostnqn ]]; then
            existing_hostnqn=$(cat /etc/nvme/hostnqn 2>/dev/null | tr -d '\n')
        fi

        if [[ -n "$existing_hostnqn" ]]; then
            success "Found existing host NQN:"
            echo "  $existing_hostnqn"
            echo
            while true; do
                read -rp "Use this host NQN? [Y/n]: " use_existing
                use_existing="${use_existing:-Y}"
                if [[ "$use_existing" =~ ^[Yy]$ ]]; then
                    PROV_HOSTNQN="$existing_hostnqn"
                    break
                elif [[ "$use_existing" =~ ^[Nn]$ ]]; then
                    echo
                    read -rp "Enter custom host NQN: " PROV_HOSTNQN
                    if [[ -z "$PROV_HOSTNQN" ]]; then
                        error "Host NQN cannot be empty"
                        continue
                    fi
                    break
                else
                    error "Please enter Y or N"
                fi
            done
        else
            warning "No existing host NQN found in /etc/nvme/hostnqn"
            echo
            echo "  You can:"
            echo "    1) Enter a custom NQN"
            echo "    2) Leave empty to use system default"
            echo
            read -rp "Host NQN (or press Enter for default): " PROV_HOSTNQN
        fi
        WIZARD_HOSTNQN="$PROV_HOSTNQN"
    fi

    return 0
}

# Show provisioning summary and get confirmation
# Parameters: storage_name, transport_mode
# Returns: 0 if confirmed, 1 if cancelled
show_provisioning_summary() {
    local storage_name="$1"
    local transport_mode="$2"

    # Clear screen and show summary header
    clear_screen
    print_banner
    print_header "Provisioning Summary"

    info "The following resources will be configured:"

    # Connection settings
    printf "  ${c2}✓${c0} %-20s %s\n" "Storage Name:" "$storage_name"
    printf "  ${c2}✓${c0} %-20s %s\n" "TrueNAS IP:" "$WIZARD_TRUENAS_IP"
    # API Key - show masked
    local masked_key="****${WIZARD_API_KEY: -4}"
    printf "  ${c2}✓${c0} %-20s %s\n" "API Key:" "$masked_key"
    printf "  ${c2}✓${c0} %-20s %s\n" "Transport Mode:" "$transport_mode"
    echo

    # Storage resources
    info "Storage Resources:"
    echo
    # Dataset
    if [[ "$PROV_DATASET_EXISTS" == "true" ]]; then
        printf "  ${c3}○${c0} %-20s %s %s\n" "Dataset:" "$PROV_DATASET_PATH" "${c3}(existing)${c0}"
    else
        printf "  ${c2}+${c0} %-20s %s %s\n" "Dataset:" "$PROV_DATASET_PATH" "${c2}(create new)${c0}"
    fi

    # Target/Subsystem
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        if [[ "$PROV_TARGET_EXISTS" == "true" ]]; then
            printf "  ${c3}○${c0} %-20s %s %s\n" "Subsystem NQN:" "$PROV_NQN" "${c3}(existing)${c0}"
        else
            printf "  ${c2}+${c0} %-20s %s %s\n" "Subsystem NQN:" "$PROV_NQN" "${c2}(create new)${c0}"
        fi
        printf "  ${c2}✓${c0} %-20s %s\n" "NVMe Port:" "${PROV_PORTAL_IP}:${PROV_PORTAL_PORT}"
    else
        if [[ "$PROV_TARGET_EXISTS" == "true" ]]; then
            printf "  ${c3}○${c0} %-20s %s %s\n" "Target IQN:" "$PROV_IQN" "${c3}(existing)${c0}"
        else
            printf "  ${c2}+${c0} %-20s %s %s\n" "Target IQN:" "$PROV_IQN" "${c2}(create new)${c0}"
        fi
        printf "  ${c2}✓${c0} %-20s %s\n" "iSCSI Portal:" "${PROV_PORTAL_IP}:${PROV_PORTAL_PORT}"
    fi
    echo

    # Volume settings
    info "Volume Settings:"
    echo
    printf "  ${c2}✓${c0} %-20s %s\n" "Block Size:" "$PROV_BLOCKSIZE"
    local sparse_display="Yes (thin provisioning)"
    [[ "$PROV_SPARSE" == "0" ]] && sparse_display="No (thick provisioning)"
    printf "  ${c2}✓${c0} %-20s %s\n" "Sparse Volumes:" "$sparse_display"

    # Host NQN (NVMe only)
    if [[ "$transport_mode" == "nvme-tcp" ]] && [[ -n "$PROV_HOSTNQN" ]]; then
        # Truncate long NQN for display
        local nqn_display="$PROV_HOSTNQN"
        if [[ ${#nqn_display} -gt 45 ]]; then
            nqn_display="${nqn_display:0:42}..."
        fi
        printf "  ${c2}✓${c0} %-20s %s\n" "Host NQN:" "$nqn_display"
    fi
    echo

    # Legend
    echo "  ${c2}✓${c0} = Validated  ${c2}+${c0} = Will create  ${c3}○${c0} = Existing"
    echo

    read -rp "Proceed with provisioning? [Y/n]: " confirm
    if [[ "$confirm" =~ ^[Nn] ]]; then
        info "Provisioning cancelled"
        return 1
    fi

    return 0
}

# Execute provisioning with progress display
# Parameters: host, api_key, storage_name, transport_mode
# Returns: 0 on success, 1 on failure
execute_provisioning() {
    local host="$1"
    local api_key="$2"
    local storage_name="$3"
    local transport_mode="$4"

    # Clear any previous rollback state
    clear_rollback_state

    # Reset provisioned resource variables
    PROVISIONED_DATASET=""
    PROVISIONED_TARGET_IQN=""
    PROVISIONED_SUBSYSTEM_NQN=""
    PROVISIONED_PORTAL_IP=""
    PROVISIONED_PORTAL_PORT=""
    PROVISIONED_PORTAL_ID=""

    # Clear screen and show execution header
    clear_screen
    print_banner
    echo
    print_header "Executing Provisioning"

    local errors=0

    # --- Create Dataset ---
    if [[ "$PROV_DATASET_EXISTS" == "true" ]]; then
        echo -e "$(printf "%-30s " "Dataset:")${c2}✓${c0} Using existing"
        PROVISIONED_DATASET="$PROV_DATASET_PATH"
    else
        printf "%-30s " "Dataset:"
        start_spinner
        local result
        result=$(tn_create_dataset "$host" "$api_key" "$PROV_POOL" "$PROV_DATASET_NAME" 2>&1)
        local exit_code=$?
        stop_spinner
        if [[ $exit_code -eq 0 ]]; then
            echo -e "\r$(printf "%-30s " "Dataset:")${c2}✓${c0} Created"
            register_resource "dataset" "$PROV_DATASET_PATH"
            PROVISIONED_DATASET="$PROV_DATASET_PATH"
        else
            echo -e "\r$(printf "%-30s " "Dataset:")${c1}✗${c0} Failed to create"
            echo "  $result"
            ((errors++))
        fi
    fi

    # --- Create Target/Subsystem ---
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        if [[ "$PROV_TARGET_EXISTS" == "true" ]]; then
            echo -e "$(printf "%-30s " "NVMe subsystem:")${c2}✓${c0} Using existing"
            PROVISIONED_SUBSYSTEM_NQN="$PROV_NQN"
            # Get subsystem ID for port association. Historically the two
            # 2>/dev/null suppressions on this pair of commands, combined
            # with `data.get('id', '')` returning an empty string on any
            # parse or lookup failure, let PROV_SUBSYSTEM_ID come back
            # empty without raising an error. The "NVMe port" block below
            # is gated on `[[ -n "$PROV_SUBSYSTEM_ID" ]]`, so it would
            # silently skip; PROVISIONED_PORTAL_IP and PROVISIONED_PORTAL_PORT
            # then stay unset and generate_storage_config wrote
            # `tn_discovery_portal :` (bare colon) to storage.cfg,
            # silently producing a broken config (issue #86 sub-item 1,
            # tracked in #93). Surface the failure loudly instead: the
            # errors gate below prevents the port block from running and
            # generate_storage_config's `[[ -n "$portal" ]]` guard keeps
            # the empty portal out of the file.
            local subsys_info
            subsys_info=$(tn_check_subsystem "$host" "$api_key" "$PROV_NQN" 2>&1)
            local subsys_lookup_rc=$?
            PROV_SUBSYSTEM_ID=$(echo "$subsys_info" | python3 -c "import sys, json; data = json.load(sys.stdin); print(data.get('id', ''))" 2>/dev/null)
            if [[ $subsys_lookup_rc -ne 0 ]] || [[ -z "$PROV_SUBSYSTEM_ID" ]]; then
                echo -e "$(printf "%-30s " "NVMe subsystem:")${c1}✗${c0} Could not resolve subsystem ID for '$PROV_NQN'"
                echo "  $subsys_info" | head -3 | sed 's/^/    /'
                echo "  Port association will be skipped, and 'tn_discovery_portal'"
                echo "  cannot be filled in. Verify the subsystem exists on TrueNAS,"
                echo "  the API key has 'nvmet.subsys.query' access, and the network"
                echo "  path to the middleware is up. Then re-run the wizard."
                ((errors++))
            fi
        else
            printf "%-30s " "NVMe subsystem:"
            start_spinner
            local result
            # Extract subsystem name from NQN (part after last colon)
            local subsys_name="${PROV_NQN##*:}"
            result=$(tn_create_subsystem "$host" "$api_key" "$subsys_name" "$PROV_NQN" 2>&1)
            local exit_code=$?
            stop_spinner
            if [[ $exit_code -eq 0 ]]; then
                echo -e "\r$(printf "%-30s " "NVMe subsystem:")${c2}✓${c0} Created"
                PROV_SUBSYSTEM_ID=$(echo "$result" | python3 -c "import sys, json; data = json.load(sys.stdin); print(data.get('id', ''))" 2>/dev/null)
                register_resource "subsystem" "$PROV_NQN"
                PROVISIONED_SUBSYSTEM_NQN="$PROV_NQN"
            else
                echo -e "\r$(printf "%-30s " "NVMe subsystem:")${c1}✗${c0} Failed to create"
                echo "  $result"
                ((errors++))
            fi
        fi

        # Create or reuse NVMe port
        if [[ $errors -eq 0 ]] && [[ -n "$PROV_SUBSYSTEM_ID" ]]; then
            printf "%-30s " "NVMe port:"
            start_spinner
            local result
            result=$(tn_create_nvme_port "$host" "$api_key" "$PROV_SUBSYSTEM_ID" "$PROV_PORTAL_IP" "$PROV_PORTAL_PORT" 2>&1)
            local exit_code=$?
            stop_spinner
            if [[ $exit_code -eq 0 ]]; then
                # Check if port was reused
                if echo "$result" | grep -q '"reused": true'; then
                    echo -e "\r$(printf "%-30s " "NVMe port:")${c2}✓${c0} Using existing"
                else
                    echo -e "\r$(printf "%-30s " "NVMe port:")${c2}✓${c0} Created"
                fi
                PROVISIONED_PORTAL_IP="$PROV_PORTAL_IP"
                PROVISIONED_PORTAL_PORT="$PROV_PORTAL_PORT"
            else
                echo -e "\r$(printf "%-30s " "NVMe port:")${c1}✗${c0} Failed to configure"
                echo "  $result"
                ((errors++))
            fi
        fi
    else
        # iSCSI provisioning
        if [[ "$PROV_TARGET_EXISTS" == "true" ]]; then
            echo -e "$(printf "%-30s " "iSCSI target:")${c2}✓${c0} Using existing"
            # Construct correct IQN using TrueNAS base name + short suffix
            PROVISIONED_TARGET_IQN=$(construct_full_iqn "$host" "$api_key" "$PROV_IQN")
        else
            printf "%-30s " "iSCSI target:"
            start_spinner
            local result
            result=$(tn_create_target "$host" "$api_key" "$PROV_IQN" "$PROV_PORTAL_IP" "$PROV_PORTAL_PORT" 2>&1)
            local exit_code=$?
            stop_spinner
            if [[ $exit_code -eq 0 ]]; then
                echo -e "\r$(printf "%-30s " "iSCSI target:")${c2}✓${c0} Created"
                register_resource "target" "$PROV_IQN"
                # Construct correct IQN using TrueNAS base name + short suffix
                PROVISIONED_TARGET_IQN=$(construct_full_iqn "$host" "$api_key" "$PROV_IQN")
                PROVISIONED_PORTAL_IP="$PROV_PORTAL_IP"
                PROVISIONED_PORTAL_PORT="$PROV_PORTAL_PORT"
            else
                echo -e "\r$(printf "%-30s " "iSCSI target:")${c1}✗${c0} Failed to create"
                echo "  $result"
                ((errors++))
            fi
        fi
    fi

    # --- Validation ---
    printf "%-30s " "Dataset validation:"
    start_spinner
    local dataset_valid=false
    validate_dataset_exists "$host" "$api_key" "$PROVISIONED_DATASET" && dataset_valid=true
    stop_spinner
    if [[ "$dataset_valid" == "true" ]]; then
        echo -e "\r$(printf "%-30s " "Dataset validation:")${c2}✓${c0} Verified"
    else
        echo -e "\r$(printf "%-30s " "Dataset validation:")${c1}✗${c0} Not found"
        ((errors++))
    fi

    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        printf "%-30s " "NVMe discovery:"
        start_spinner
        local discovery_valid=false
        validate_nvme_discovery "$PROV_PORTAL_IP" "$PROV_PORTAL_PORT" "$PROVISIONED_SUBSYSTEM_NQN" && discovery_valid=true
        stop_spinner
        if [[ "$discovery_valid" == "true" ]]; then
            echo -e "\r$(printf "%-30s " "NVMe discovery:")${c2}✓${c0} Subsystem visible"
        else
            echo -e "\r$(printf "%-30s " "NVMe discovery:")${c3}?${c0} May need service restart"
        fi
    else
        # For iSCSI, invoke the plugin's _ensure_target_visible to create weight volume
        # This makes the target discoverable via iscsiadm
        printf "%-30s " "Weight volume:"
        start_spinner
        local weight_result
        weight_result=$(perl -e '
            use lib "/usr/share/perl5";
            use PVE::Storage::Custom::TrueNASPlugin ();

            my $scfg = {
                tn_api_host        => $ARGV[0],
                tn_api_key         => $ARGV[1],
                # Default to insecure (skip TLS verification) since the
                # setup wizard does not yet collect a certificate-trust
                # choice and new storage.cfg entries default to
                # tn_api_insecure=1; honor an explicit "0" (e.g. from
                # TN_API_INSECURE env var) so it can be overridden.
                tn_api_insecure    => ($ARGV[5] // "1") eq "0" ? 0 : 1,
                tn_dataset         => $ARGV[2],
                tn_target_iqn      => $ARGV[3],
                tn_discovery_portal => $ARGV[4],
            };

            eval { PVE::Storage::Custom::TrueNASPlugin::_ensure_target_visible($scfg) };
            if ($@) {
                print "ERROR: $@";
                exit 1;
            }
            print "OK";
        ' "$host" "$api_key" "$PROVISIONED_DATASET" "$PROVISIONED_TARGET_IQN" "${PROV_PORTAL_IP}:${PROV_PORTAL_PORT}" "${TN_API_INSECURE:-1}" 2>&1)
        local weight_exit=$?
        stop_spinner

        if [[ $weight_exit -eq 0 ]]; then
            echo -e "\r$(printf "%-30s " "Weight volume:")${c2}✓${c0} Created"
        else
            echo -e "\r$(printf "%-30s " "Weight volume:")${c1}✗${c0} Failed"
            log "ERROR" "Weight volume creation failed: $weight_result"
        fi

        # Now verify with iscsiadm discovery
        printf "%-30s " "iSCSI discovery:"
        start_spinner
        local discovery_valid=false
        validate_iscsi_discovery "$PROV_PORTAL_IP" "$PROV_PORTAL_PORT" "$PROVISIONED_TARGET_IQN" && discovery_valid=true
        stop_spinner
        if [[ "$discovery_valid" == "true" ]]; then
            echo -e "\r$(printf "%-30s " "iSCSI discovery:")${c2}✓${c0} Target visible"
        else
            echo -e "\r$(printf "%-30s " "iSCSI discovery:")${c3}?${c0} May need service restart"
        fi
    fi

    echo
    if [[ $errors -gt 0 ]]; then
        error "Provisioning completed with $errors error(s)"
        echo
        echo "  1) Continue anyway"
        echo "  2) Rollback created resources"
        echo "  0) Cancel (keep resources)"
        echo

        local choice
        read -rp "Select option [0-2]: " choice
        case "$choice" in
            1)
                warning "Continuing with errors"
                clear_rollback_state
                return 0
                ;;
            2)
                rollback_provisioning "$host" "$api_key"
                return 1
                ;;
            *)
                clear_rollback_state
                return 1
                ;;
        esac
    fi

    success "Provisioning completed successfully!"
    echo
    read -rp "Press any key to continue..." -n1 _
    echo
    clear_rollback_state
    return 0
}

# Legacy function - deprecated, use collect_provisioning_config + execute_provisioning instead
provision_dataset() {
    error "provision_dataset: This function is deprecated"
    return 1
}

# Provision iSCSI resources (portal and target)
# Parameters: host, api_key, storage_name
# Returns: 0 on success, 1 on failure
# Sets: PROVISIONED_TARGET_IQN, PROVISIONED_PORTAL_IP, PROVISIONED_PORTAL_PORT, PROVISIONED_PORTAL_ID
provision_iscsi() {
    local host="$1"
    local api_key="$2"
    local storage_name="$3"

    echo
    print_header "iSCSI Configuration"

    # Query existing portals
    info "Fetching existing iSCSI portals..."
    local portals_json
    portals_json=$(tn_query_portals "$host" "$api_key" 2>&1)

    local -a portal_ids=()
    local -a portal_displays=()

    # Parse portals - extract id and listen info
    if [[ -n "$portals_json" ]] && [[ "$portals_json" != "[]" ]]; then
        while IFS= read -r line; do
            if [[ "$line" =~ \"id\":\ *([0-9]+) ]]; then
                local portal_id="${BASH_REMATCH[1]}"
                # Try to extract IP from the same portal block
                local portal_ip
                portal_ip=$(echo "$portals_json" | grep -oP "\"id\":\s*${portal_id}[^}]*\"ip\":\s*\"\K[^\"]+")
                portal_ids+=("$portal_id")
                portal_displays+=("Portal #$portal_id - $portal_ip:3260")
            fi
        done < <(echo "$portals_json" | grep -oP '"id":\s*[0-9]+')
    fi

    local portal_id
    local portal_ip
    local portal_port="3260"

    if [[ ${#portal_ids[@]} -gt 0 ]]; then
        echo
        info "Existing iSCSI portals:"
        local idx=1
        for display in "${portal_displays[@]}"; do
            echo "  $idx) $display"
            ((idx++))
        done
        echo "  $idx) Create new portal"
        echo "  0) Cancel"
        echo

        local portal_choice
        while true; do
            read -rp "Select portal [0-$idx]: " portal_choice
            if [[ "$portal_choice" == "0" ]]; then
                return 1
            elif [[ "$portal_choice" =~ ^[0-9]+$ ]] && [[ "$portal_choice" -ge 1 ]] && [[ "$portal_choice" -lt "$idx" ]]; then
                portal_id="${portal_ids[$((portal_choice-1))]}"
                # Extract IP from display
                portal_ip=$(echo "${portal_displays[$((portal_choice-1))]}" | grep -oP '\d+\.\d+\.\d+\.\d+')
                info "Using existing portal: $portal_ip:$portal_port (ID: $portal_id)"
                break
            elif [[ "$portal_choice" == "$idx" ]]; then
                # Create new portal
                portal_id=""
                break
            else
                error "Invalid selection"
            fi
        done
    fi

    # Create new portal if needed
    if [[ -z "$portal_id" ]]; then
        echo
        read -rp "Portal listen IP address (e.g., $host): " portal_ip
        portal_ip="${portal_ip:-$host}"

        if ! validate_ip "$portal_ip"; then
            error "Invalid IP address"
            return 1
        fi

        # Port is auto-assigned by TrueNAS (default 3260)
        portal_port="3260"

        info "Creating iSCSI portal: $portal_ip:$portal_port"
        local portal_result
        portal_result=$(tn_create_portal "$host" "$api_key" "$portal_ip" "$portal_port" 2>&1)
        local portal_exit=$?

        if [[ $portal_exit -ne 0 ]]; then
            error "Failed to create portal: $portal_result"
            return 1
        fi

        portal_id=$(echo "$portal_result" | grep -oP '"id":\s*\K[0-9]+')
        if [[ -z "$portal_id" ]]; then
            error "Failed to get portal ID from response"
            return 1
        fi

        register_resource "portal" "$portal_id"
        success "Portal created (ID: $portal_id)"
    fi

    # Target IQN
    echo
    local target_iqn
    local auto_iqn
    auto_iqn=$(generate_iqn "$storage_name")

    info "iSCSI Target Configuration"
    echo "  1) Generate IQN automatically: $auto_iqn"
    echo "  2) Enter custom IQN"
    echo

    local iqn_choice
    read -rp "Select option [1-2] [1]: " iqn_choice
    iqn_choice="${iqn_choice:-1}"

    case "$iqn_choice" in
        1)
            target_iqn="$auto_iqn"
            ;;
        2)
            read -rp "Enter target IQN: " target_iqn
            if [[ -z "$target_iqn" ]]; then
                error "IQN cannot be empty"
                return 1
            fi
            ;;
        *)
            target_iqn="$auto_iqn"
            ;;
    esac

    # Check if target exists
    if tn_check_target "$host" "$api_key" "$target_iqn" >/dev/null 2>&1; then
        echo
        warning "Target '$target_iqn' already exists"
        echo "  1) Use existing target"
        echo "  2) Enter a different IQN"
        echo "  0) Cancel"

        local exist_choice
        while true; do
            read -rp "Select option [0-2]: " exist_choice
            case "$exist_choice" in
                0)
                    return 1
                    ;;
                1)
                    info "Using existing target: $target_iqn"
                    # Construct correct IQN using TrueNAS base name + short suffix
                    PROVISIONED_TARGET_IQN=$(construct_full_iqn "$host" "$api_key" "$target_iqn")
                    PROVISIONED_PORTAL_IP="$portal_ip"
                    PROVISIONED_PORTAL_PORT="$portal_port"
                    PROVISIONED_PORTAL_ID="$portal_id"
                    return 0
                    ;;
                2)
                    read -rp "Enter new target IQN: " target_iqn
                    if [[ -z "$target_iqn" ]]; then
                        error "IQN cannot be empty"
                        return 1
                    fi
                    ;;
                *)
                    error "Invalid choice"
                    ;;
            esac
        done
    fi

    # Create target with portal association
    info "Creating iSCSI target: $target_iqn"
    local target_result
    target_result=$(tn_create_target "$host" "$api_key" "$target_iqn" "$portal_ip" "$portal_port" 2>&1)
    local target_exit=$?

    if [[ $target_exit -ne 0 ]]; then
        error "Failed to create target: $target_result"
        return 1
    fi

    local target_id
    target_id=$(echo "$target_result" | grep -oP '"id":\s*\K[0-9]+')
    if [[ -n "$target_id" ]]; then
        register_resource "target" "$target_id"
    fi

    success "Target created: $target_iqn"

    # Construct correct IQN using TrueNAS base name + short suffix
    PROVISIONED_TARGET_IQN=$(construct_full_iqn "$host" "$api_key" "$target_iqn")
    PROVISIONED_PORTAL_IP="$portal_ip"
    PROVISIONED_PORTAL_PORT="$portal_port"
    PROVISIONED_PORTAL_ID="$portal_id"

    return 0
}

# Provision NVMe/TCP resources (subsystem)
# Parameters: host, api_key, storage_name
# Returns: 0 on success, 1 on failure
# Sets: PROVISIONED_SUBSYSTEM_NQN, PROVISIONED_PORTAL_IP, PROVISIONED_PORTAL_PORT
provision_nvme() {
    local host="$1"
    local api_key="$2"
    local storage_name="$3"

    echo
    print_header "NVMe/TCP Configuration"

    # Subsystem NQN
    local subsystem_nqn
    local auto_nqn
    auto_nqn=$(generate_nqn "$storage_name")

    info "NVMe Subsystem Configuration"
    echo "  1) Generate NQN automatically: $auto_nqn"
    echo "  2) Enter custom NQN"
    echo

    local nqn_choice
    read -rp "Select option [1-2] [1]: " nqn_choice
    nqn_choice="${nqn_choice:-1}"

    case "$nqn_choice" in
        1)
            subsystem_nqn="$auto_nqn"
            ;;
        2)
            while true; do
                read -rp "Enter subsystem NQN: " subsystem_nqn
                if [[ -z "$subsystem_nqn" ]]; then
                    error "NQN cannot be empty"
                    continue
                fi
                if ! validate_nqn "$subsystem_nqn"; then
                    error "Invalid NQN format. Must start with nqn.YYYY-MM."
                    continue
                fi
                break
            done
            ;;
        *)
            subsystem_nqn="$auto_nqn"
            ;;
    esac

    # Check if subsystem exists
    if tn_check_subsystem "$host" "$api_key" "$subsystem_nqn" >/dev/null 2>&1; then
        echo
        warning "Subsystem '$subsystem_nqn' already exists"
        echo "  1) Use existing subsystem"
        echo "  2) Enter a different NQN"
        echo "  0) Cancel"

        local exist_choice
        while true; do
            read -rp "Select option [0-2]: " exist_choice
            case "$exist_choice" in
                0)
                    return 1
                    ;;
                1)
                    info "Using existing subsystem: $subsystem_nqn"
                    # Get portal info
                    read -rp "Portal IP address [$host]: " portal_ip
                    portal_ip="${portal_ip:-$host}"
                    read -rp "Portal port [4420]: " portal_port
                    portal_port="${portal_port:-4420}"

                    PROVISIONED_SUBSYSTEM_NQN="$subsystem_nqn"
                    PROVISIONED_PORTAL_IP="$portal_ip"
                    PROVISIONED_PORTAL_PORT="$portal_port"
                    return 0
                    ;;
                2)
                    while true; do
                        read -rp "Enter new subsystem NQN: " subsystem_nqn
                        if [[ -z "$subsystem_nqn" ]]; then
                            error "NQN cannot be empty"
                            continue
                        fi
                        if validate_nqn "$subsystem_nqn"; then
                            break
                        fi
                        error "Invalid NQN format"
                    done
                    ;;
                *)
                    error "Invalid choice"
                    ;;
            esac
        done
    fi

    # Get portal configuration
    echo
    local portal_ip
    local portal_port
    read -rp "Portal IP address for NVMe/TCP [$host]: " portal_ip
    portal_ip="${portal_ip:-$host}"

    if ! validate_ip "$portal_ip"; then
        error "Invalid IP address"
        return 1
    fi

    read -rp "Portal port [4420]: " portal_port
    portal_port="${portal_port:-4420}"

    # Create subsystem
    local subsystem_name="${storage_name}"
    info "Creating NVMe subsystem: $subsystem_nqn"

    local subsys_result
    subsys_result=$(tn_create_subsystem "$host" "$api_key" "$subsystem_name" "$subsystem_nqn" 2>&1)
    local subsys_exit=$?

    if [[ $subsys_exit -ne 0 ]]; then
        error "Failed to create subsystem: $subsys_result"
        return 1
    fi

    local subsystem_id
    subsystem_id=$(echo "$subsys_result" | grep -oP '"id":\s*\K[0-9]+')
    if [[ -z "$subsystem_id" ]]; then
        error "Failed to get subsystem ID from response"
        return 1
    fi

    register_resource "subsystem" "$subsystem_id"
    success "Subsystem created (ID: $subsystem_id)"

    # Create port for subsystem
    info "Creating NVMe port: $portal_ip:$portal_port"
    local port_result
    port_result=$(tn_create_nvme_port "$host" "$api_key" "$subsystem_id" "$portal_ip" "$portal_port" 2>&1)
    local port_exit=$?

    if [[ $port_exit -ne 0 ]]; then
        warning "Failed to create NVMe port: $port_result"
        warning "Port may need to be configured manually in TrueNAS"
        # Don't fail - subsystem was created successfully
    else
        success "NVMe port created"
    fi

    PROVISIONED_SUBSYSTEM_NQN="$subsystem_nqn"
    PROVISIONED_PORTAL_IP="$portal_ip"
    PROVISIONED_PORTAL_PORT="$portal_port"

    return 0
}

# Main provisioning orchestrator - new workflow
# Parameters: storage_name, host, api_key, transport_mode
# Returns: 0 on success, 1 on failure
# Uses three-phase approach: collect -> summary -> execute
provision_storage_resources() {
    local storage_name="$1"
    local host="$2"
    local api_key="$3"
    local transport_mode="$4"

    # Phase 1: Collect all configuration
    if ! collect_provisioning_config "$host" "$api_key" "$storage_name" "$transport_mode"; then
        return 1
    fi

    # Phase 2: Show summary and get confirmation
    if ! show_provisioning_summary "$storage_name" "$transport_mode"; then
        return 1
    fi

    # Phase 3: Execute provisioning with progress display
    if ! execute_provisioning "$host" "$api_key" "$storage_name" "$transport_mode"; then
        return 1
    fi

    return 0
}

# Handle provisioning errors with retry/skip/abort options
# Parameters: host, api_key
handle_provisioning_error() {
    local host="$1"
    local api_key="$2"

    echo
    error "Provisioning encountered an error"
    echo
    echo "  1) Retry the failed step"
    echo "  2) Rollback created resources and abort"
    echo "  3) Abort without rollback (keep partial resources)"
    echo

    local choice
    read -rp "Select option [1-3]: " choice
    case "$choice" in
        1)
            info "Retry not yet implemented for this step"
            return 1
            ;;
        2)
            rollback_provisioning "$host" "$api_key"
            return 1
            ;;
        3)
            warning "Aborting without rollback"
            warning "Partial resources may exist on TrueNAS"
            clear_rollback_state
            return 1
            ;;
        *)
            return 1
            ;;
    esac
}

# Backup storage.cfg
# Outputs: backup file path to stdout on success
backup_storage_cfg() {
    if [[ ! -f "$STORAGE_CFG" ]]; then
        log "INFO" "No storage.cfg to backup"
        return 0
    fi

    mkdir -p "$BACKUP_DIR"

    local timestamp
    timestamp=$(date '+%Y%m%d_%H%M%S')
    local backup_file="${BACKUP_DIR}/storage.cfg.backup.${timestamp}"

    cp "$STORAGE_CFG" "$backup_file" || {
        error "Failed to create storage.cfg backup" >&2
        return 1
    }

    log "INFO" "Storage config backed up: $backup_file"
    echo "$backup_file"  # Output path to stdout for capture
    return 0
}

# Prompt user to select which cluster nodes can access this storage.
# Sets the variable named by $1 (default: "nodes") to a comma-separated list
# of node names, or empty string for all nodes.
# Args: $1 = variable name to set (optional, default "nodes")
#       $2 = current nodes value for edit mode (optional)
prompt_node_selection() {
    local _var_name="${1:-nodes}"
    local _current="${2:-}"

    # Detect cluster nodes
    local -a cluster_entries=()
    local -a node_names=()
    mapfile -t cluster_entries < <(get_cluster_nodes 2>/dev/null)
    if [[ ${#cluster_entries[@]} -gt 1 ]]; then
        for entry in "${cluster_entries[@]}"; do
            node_names+=("${entry%%:*}")
        done
    else
        # Single node or no cluster - skip selection
        eval "$_var_name=''"
        return 0
    fi

    echo
    info "Node Restriction (limit which cluster nodes can access this storage):"
    if [[ -n "$_current" ]]; then
        echo "  Current: $_current"
    fi
    echo
    echo "  0) All nodes (no restriction) [default]"
    local i=1
    for name in "${node_names[@]}"; do
        local marker=""
        if [[ -n "$_current" ]] && [[ ",$_current," == *",$name,"* ]]; then
            marker=" ${c2}(currently selected)${c0}"
        fi
        echo -e "  $i) $name$marker"
        ((i++))
    done
    echo
    info "Enter node numbers separated by spaces (e.g., 1 3) or 0 for all:"

    local selection
    while true; do
        read -rp "Nodes [0]: " selection
        selection="${selection:-0}"

        if [[ "$selection" == "0" ]]; then
            eval "$_var_name=''"
            return 0
        fi

        # Parse space-separated numbers
        local -a selected_names=()
        local valid=true
        read -ra nums <<< "$selection"
        for num in "${nums[@]}"; do
            if [[ ! "$num" =~ ^[0-9]+$ ]] || [[ "$num" -lt 1 ]] || [[ "$num" -gt ${#node_names[@]} ]]; then
                error "Invalid selection: $num (must be 0-${#node_names[@]})"
                valid=false
                break
            fi
            selected_names+=("${node_names[$((num-1))]}")
        done

        if [[ "$valid" == "true" ]] && [[ ${#selected_names[@]} -gt 0 ]]; then
            # Join with commas
            local result=""
            for name in "${selected_names[@]}"; do
                if [[ -n "$result" ]]; then
                    result="${result},${name}"
                else
                    result="$name"
                fi
            done
            eval "$_var_name='$result'"
            return 0
        fi
    done
}

# Generate storage configuration block
generate_storage_config() {
    local name="$1"
    local ip="$2"
    local apikey="$3"
    local dataset="$4"
    local target_or_nqn="$5"  # target_iqn for iSCSI, subsystem_nqn for NVMe
    local portal="${6:-}"
    local blocksize="${7:-16K}"
    local sparse="${8:-1}"
    local use_multipath="${9:-}"
    local portals="${10:-}"
    local transport_mode="${11:-iscsi}"  # Default to iscsi for backward compatibility
    local hostnqn="${12:-}"
    local nodes="${13:-}"

    local api_port="${TN_API_PORT:-443}"

    cat <<EOF
truenasplugin: ${name}
	tn_api_host ${ip}
	tn_api_key ${apikey}
	tn_dataset ${dataset}
EOF

    # Add tn_api_port only when non-default
    if [[ "$api_port" != "443" ]]; then
        echo "	tn_api_port ${api_port}"
    fi

    # Add transport mode if not default iSCSI
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        echo "	tn_transport_mode nvme-tcp"
        echo "	tn_subsystem_nqn ${target_or_nqn}"
    else
        echo "	tn_target_iqn ${target_or_nqn}"
    fi

    echo "	tn_api_insecure 1"
    echo "	shared 1"

    if [[ -n "$portal" ]]; then
        # Defense in depth (issue #86 sub-item 1, tracked in #93): never write a
        # malformed portal (e.g. a bare ":" produced from an all-empty IP/port
        # pair, which the plain non-empty guard would happily accept). stdout is
        # the config, so warn on stderr and omit rather than fail the capture.
        local portal_ip="${portal%%:*}"
        local portal_port="${portal##*:}"
        if [[ -n "$portal_ip" && -n "$portal_port" ]]; then
            echo "	tn_discovery_portal ${portal}"
        else
            echo "WARNING: omitting malformed tn_discovery_portal '${portal}' (empty IP or port)" >&2
        fi
    fi

    if [[ -n "$blocksize" ]]; then
        echo "	tn_zvol_blocksize ${blocksize}"
    fi

    if [[ -n "$sparse" ]]; then
        echo "	tn_sparse ${sparse}"
    fi

    # Only add tn_use_multipath for iSCSI (NVMe uses native multipath)
    if [[ -n "$use_multipath" ]] && [[ "$transport_mode" == "iscsi" ]]; then
        echo "	tn_use_multipath ${use_multipath}"
    fi

    if [[ -n "$portals" ]]; then
        echo "	tn_portals ${portals}"
    fi

    # Add tn_hostnqn for NVMe if provided
    if [[ -n "$hostnqn" ]] && [[ "$transport_mode" == "nvme-tcp" ]]; then
        echo "	tn_hostnqn ${hostnqn}"
    fi

    # Add node restriction if specified (omit for all nodes)
    if [[ -n "$nodes" ]]; then
        echo "	nodes ${nodes}"
    fi

    # Always add content type
    echo "	content images"
}

# Add storage configuration to storage.cfg
add_storage_config() {
    local config="$1"

    # Backup first
    backup_storage_cfg || {
        error "Failed to backup storage.cfg"
        return 1
    }

    # Append configuration
    echo "" >> "$STORAGE_CFG"
    echo "$config" >> "$STORAGE_CFG"

    success "Storage configuration added to $STORAGE_CFG"
    log "INFO" "Storage configuration added"
    return 0
}

# Update existing storage configuration in storage.cfg
update_storage_config() {
    local storage_name="$1"
    local new_config="$2"

    if [[ ! -f "$STORAGE_CFG" ]]; then
        error "Storage configuration file not found: $STORAGE_CFG"
        return 1
    fi

    # Backup first
    backup_storage_cfg || {
        error "Failed to backup storage.cfg"
        return 1
    }

    # Create temporary file
    local temp_file="${STORAGE_CFG}.tmp.$$"

    # Remove old storage block and write everything except that storage
    awk -v storage="truenasplugin: ${storage_name}" '
        $0 ~ "^" storage "$" { skip=1; next }
        /^[a-z].*:/ { skip=0 }
        !skip { print }
    ' "$STORAGE_CFG" > "$temp_file"

    # Append new configuration
    echo "" >> "$temp_file"
    echo "$new_config" >> "$temp_file"

    # Replace original file
    if mv "$temp_file" "$STORAGE_CFG"; then
        success "Storage configuration updated in $STORAGE_CFG"
        log "INFO" "Storage '$storage_name' configuration updated"
        return 0
    else
        error "Failed to update storage configuration"
        rm -f "$temp_file"
        return 1
    fi
}

# Edit existing storage configuration
menu_edit_storage() {
    local storage_name="$1"

    print_header "Edit Storage Configuration: $storage_name"

    info "Loading existing configuration for '$storage_name'..."
    echo

    # Load all existing configuration values; strip tn_ prefix so keys
    # match the short names used throughout this function (e.g. "dataset",
    # "api_host"). Storage.cfg keys use tn_ since v2.1.0.
    declare -A config_values
    while IFS='=' read -r key value; do
        config_values["${key#tn_}"]="$value"
    done < <(get_all_storage_config_values "$storage_name")

    # Display immutable fields (read-only)
    info "Current Configuration (read-only fields):"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    # Transport mode (immutable)
    local transport_mode="${config_values[transport_mode]:-iscsi}"
    echo "  Transport mode:     $transport_mode ${c3}(cannot be changed)${c0}"

    # Dataset (immutable - changing would orphan volumes)
    local dataset="${config_values[dataset]}"
    echo "  Dataset:            $dataset ${c3}(cannot be changed)${c0}"

    # Block size (immutable - cannot change after volumes created)
    local blocksize="${config_values[zvol_blocksize]:-16K}"
    echo "  Block size:         $blocksize ${c3}(cannot be changed)${c0}"

    # Transport-specific immutable fields
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        local subsystem_nqn="${config_values[subsystem_nqn]}"
        echo "  Subsystem NQN:      $subsystem_nqn ${c3}(cannot be changed)${c0}"
    else
        local target_iqn="${config_values[target_iqn]}"
        echo "  Target IQN:         $target_iqn ${c3}(cannot be changed)${c0}"
    fi

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo

    warning "Note: Fields marked as 'cannot be changed' are immutable to prevent orphaning existing volumes"
    echo

    # Prompt for mutable fields with current values as defaults
    info "Editable Configuration:"
    echo

    # TrueNAS API settings
    local current_api_host="${config_values[api_host]}"
    local truenas_ip
    read -rp "TrueNAS IP/hostname [$current_api_host]: " truenas_ip
    truenas_ip="${truenas_ip:-$current_api_host}"

    if [[ -z "$truenas_ip" ]]; then
        error "TrueNAS IP address cannot be empty"
        return 1
    fi

    if ! validate_host "$truenas_ip"; then
        error "Invalid IP address or hostname"
        return 1
    fi

    # API Port
    local current_api_port="${config_values[api_port]:-443}"
    local api_port
    read -rp "API port [$current_api_port]: " api_port
    api_port="${api_port:-$current_api_port}"
    if [[ ! "$api_port" =~ ^[0-9]+$ ]] || [[ "$api_port" -lt 1 ]] || [[ "$api_port" -gt 65535 ]]; then
        error "Invalid port number (must be 1-65535)"
        return 1
    fi
    TN_API_PORT="$api_port"

    # API Key
    local current_api_key="${config_values[api_key]}"
    info "Current API key: ${current_api_key:0:20}... (hidden)"
    local api_key
    read -rp "New TrueNAS API key (press Enter to keep current): " api_key
    api_key="${api_key:-$current_api_key}"

    if [[ -z "$api_key" ]]; then
        error "API key cannot be empty"
        return 1
    fi

    # Test connectivity
    if ! test_truenas_api "$truenas_ip" "$api_key"; then
        error "Failed to connect to TrueNAS. Please check IP and API key."
        read -rp "Continue anyway? [y/N]: " choice
        [[ "$choice" =~ ^[Yy] ]] || return 1
    fi

    # Portal configuration
    local current_portal="${config_values[discovery_portal]}"
    local default_port
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        default_port="4420"
    else
        default_port="3260"
    fi

    local portal
    read -rp "Portal IP:port [$current_portal]: " portal
    portal="${portal:-$current_portal}"

    if [[ -z "$portal" ]]; then
        portal="${truenas_ip}:${default_port}"
    elif [[ ! "$portal" =~ : ]]; then
        portal="${portal}:${default_port}"
    fi

    # Sparse volumes
    local current_sparse="${config_values[sparse]:-1}"
    local sparse
    read -rp "Enable sparse volumes? (0/1) [$current_sparse]: " sparse
    sparse="${sparse:-$current_sparse}"

    # Multipath configuration
    echo
    info "Multipath Configuration:"
    local current_use_multipath="${config_values[use_multipath]:-0}"
    local current_portals="${config_values[portals]:-}"

    if [[ "$transport_mode" == "iscsi" ]]; then
        echo "  Current multipath setting: $current_use_multipath"
        if [[ -n "$current_portals" ]]; then
            echo "  Current portals: $current_portals"
        fi
        echo

        local use_multipath
        read -rp "Enable multipath I/O? (0/1) [$current_use_multipath]: " use_multipath
        use_multipath="${use_multipath:-$current_use_multipath}"

        local portals="$current_portals"
        if [[ "$use_multipath" == "1" ]]; then
            read -rp "Additional portals (comma-separated IP:port) [$current_portals]: " portals
            portals="${portals:-$current_portals}"
        else
            portals=""
        fi
    else
        # NVMe/TCP - only portals matter
        echo "  Current portals: ${current_portals:-none}"
        echo
        local portals
        read -rp "Portals for native multipath (comma-separated IP:port) [$current_portals]: " portals
        portals="${portals:-$current_portals}"
        use_multipath=""  # Not used for NVMe
    fi

    # Host NQN for NVMe (optional, can be changed)
    local hostnqn="${config_values[hostnqn]:-}"
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        echo
        info "Current host NQN: ${hostnqn:-system default}"
        read -rp "Update host NQN? [y/N]: " update_hostnqn
        if [[ "$update_hostnqn" =~ ^[Yy] ]]; then
            read -rp "New host NQN: " hostnqn
        fi
    fi

    # Node restriction
    local current_nodes="${config_values[nodes]:-}"
    local nodes=""
    prompt_node_selection nodes "$current_nodes"

    # Generate updated configuration
    echo
    info "Updated Configuration Summary:"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    local config
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        local subsystem_nqn="${config_values[subsystem_nqn]}"
        config=$(generate_storage_config "$storage_name" "$truenas_ip" "$api_key" "$dataset" "$subsystem_nqn" "$portal" "$blocksize" "$sparse" "$use_multipath" "$portals" "$transport_mode" "$hostnqn" "$nodes")
    else
        local target_iqn="${config_values[target_iqn]}"
        config=$(generate_storage_config "$storage_name" "$truenas_ip" "$api_key" "$dataset" "$target_iqn" "$portal" "$blocksize" "$sparse" "$use_multipath" "$portals" "$transport_mode" "" "$nodes")
    fi
    echo "$config"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo

    read -rp "Apply these changes to $STORAGE_CFG? [Y/n]: " confirm
    if [[ "$confirm" =~ ^[Nn] ]]; then
        warning "Configuration changes cancelled"
        return 1
    fi

    # Update configuration (remove old, add new)
    if update_storage_config "$storage_name" "$config"; then
        echo
        success "Storage configuration updated successfully!"
        info "Storage '$storage_name' has been reconfigured"
        echo
        info "Next steps:"
        echo "  1. Restart pvedaemon and pveproxy if needed"
        echo "  2. Check storage status: pvesm status"
        echo "  3. Verify connectivity with existing volumes"
        echo
        read -rp "Press Enter to continue..."
    else
        error "Failed to update configuration"
        return 1
    fi

    return 0
}

# ============================================================================
# PROGRESSIVE WIZARD FOR STORAGE CONFIGURATION
# ============================================================================

# Global wizard state variables
WIZARD_CONFIG_MODE=""        # "create" or "existing"
WIZARD_STORAGE_NAME=""
WIZARD_TRUENAS_IP=""
WIZARD_API_KEY=""
WIZARD_API_PORT="443"        # API port (default 443)
WIZARD_API_VALIDATED=""      # "true" if API connectivity confirmed
WIZARD_TRANSPORT_MODE=""     # "iscsi" or "nvme-tcp"
WIZARD_POOL=""               # ZFS pool name
WIZARD_DATASET=""            # Dataset name (without pool prefix)
WIZARD_DATASET_PATH=""       # Full dataset path (pool/dataset)
WIZARD_DATASET_EXISTS=""     # "true" if dataset already exists
WIZARD_TARGET=""             # IQN or NQN
WIZARD_TARGET_EXISTS=""      # "true" if target/subsystem already exists
WIZARD_PORTAL_IP=""          # Portal IP address
WIZARD_PORTAL_PORT=""        # Portal port
WIZARD_PORTAL_IPS=()         # Array of portal IPs for multipath
WIZARD_USE_MULTIPATH=""      # "1" if multipath enabled
WIZARD_BLOCKSIZE=""          # Block size (e.g., 16K)
WIZARD_SPARSE=""             # Sparse volume (0 or 1)
WIZARD_HOSTNQN=""            # Host NQN for NVMe/TCP
WIZARD_NODES=""              # Comma-separated node names (empty = all nodes)

# Display wizard progress summary with validated inputs
# Shows checkmarks for validated items
show_wizard_summary() {
    local current_step="$1"

    info "Configuration Progress:"

    # Configuration Mode
    if [[ -n "$WIZARD_CONFIG_MODE" ]]; then
        if [[ "$WIZARD_CONFIG_MODE" == "create" ]]; then
            echo -e "  ${c2}✓${c0} Configuration Mode:  Automated Provisioning"
        else
            echo -e "  ${c2}✓${c0} Configuration Mode:  Manual Configuration"
        fi
    elif [[ "$current_step" == "mode" ]]; then
        echo -e "  ${c6}▸${c0} Configuration Mode:  ${c6}(selecting...)${c0}"
    else
        echo -e "    Configuration Mode:  ${c6}(pending)${c0}"
    fi

    # Storage Name
    if [[ -n "$WIZARD_STORAGE_NAME" ]]; then
        echo -e "  ${c2}✓${c0} Storage Name:        $WIZARD_STORAGE_NAME"
    elif [[ "$current_step" == "name" ]]; then
        echo -e "  ${c6}▸${c0} Storage Name:        ${c6}(entering...)${c0}"
    elif [[ -n "$WIZARD_CONFIG_MODE" ]]; then
        echo -e "    Storage Name:        ${c6}(pending)${c0}"
    fi

    # TrueNAS IP
    if [[ -n "$WIZARD_TRUENAS_IP" ]]; then
        echo -e "  ${c2}✓${c0} TrueNAS IP:          $WIZARD_TRUENAS_IP"
    elif [[ "$current_step" == "ip" ]]; then
        echo -e "  ${c6}▸${c0} TrueNAS IP:          ${c6}(entering...)${c0}"
    elif [[ -n "$WIZARD_STORAGE_NAME" ]]; then
        echo -e "    TrueNAS IP:          ${c6}(pending)${c0}"
    fi

    # API Port (only show when non-default)
    if [[ "$WIZARD_API_PORT" != "443" ]]; then
        echo -e "  ${c2}✓${c0} API Port:            $WIZARD_API_PORT"
    elif [[ "$current_step" == "port" ]]; then
        echo -e "  ${c6}▸${c0} API Port:            ${c6}(entering...)${c0}"
    fi

    # API Key
    if [[ "$WIZARD_API_VALIDATED" == "true" ]]; then
        echo -e "  ${c2}✓${c0} API Key:             ****${WIZARD_API_KEY: -4} ${c2}(connected)${c0}"
    elif [[ -n "$WIZARD_API_KEY" ]]; then
        echo -e "  ${c3}?${c0} API Key:             ****${WIZARD_API_KEY: -4} ${c3}(unverified)${c0}"
    elif [[ "$current_step" == "apikey" ]]; then
        echo -e "  ${c6}▸${c0} API Key:             ${c6}(entering...)${c0}"
    elif [[ -n "$WIZARD_TRUENAS_IP" ]]; then
        echo -e "    API Key:             ${c6}(pending)${c0}"
    fi

    # Transport Mode (only for automated provisioning)
    if [[ "$WIZARD_CONFIG_MODE" == "create" ]]; then
        if [[ -n "$WIZARD_TRANSPORT_MODE" ]]; then
            if [[ "$WIZARD_TRANSPORT_MODE" == "nvme-tcp" ]]; then
                echo -e "  ${c2}✓${c0} Transport Mode:      NVMe/TCP"
            else
                echo -e "  ${c2}✓${c0} Transport Mode:      iSCSI"
            fi
        elif [[ "$current_step" == "transport" ]]; then
            echo -e "  ${c6}▸${c0} Transport Mode:      ${c6}(selecting...)${c0}"
        elif [[ "$WIZARD_API_VALIDATED" == "true" ]]; then
            echo -e "    Transport Mode:      ${c6}(pending)${c0}"
        fi

        # Pool (only shown after transport mode for automated)
        if [[ -n "$WIZARD_POOL" ]]; then
            echo -e "  ${c2}✓${c0} ZFS Pool:            $WIZARD_POOL"
        elif [[ "$current_step" == "pool" ]]; then
            echo -e "  ${c6}▸${c0} ZFS Pool:            ${c6}(selecting...)${c0}"
        elif [[ -n "$WIZARD_TRANSPORT_MODE" ]]; then
            echo -e "    ZFS Pool:            ${c6}(pending)${c0}"
        fi

        # Dataset
        if [[ -n "$WIZARD_DATASET_PATH" ]]; then
            local ds_status=""
            if [[ "$WIZARD_DATASET_EXISTS" == "true" ]]; then
                ds_status=" ${c3}(exists)${c0}"
            else
                ds_status=" ${c2}(new)${c0}"
            fi
            echo -e "  ${c2}✓${c0} Dataset:             $WIZARD_DATASET_PATH$ds_status"
        elif [[ "$current_step" == "dataset" ]]; then
            echo -e "  ${c6}▸${c0} Dataset:             ${c6}(entering...)${c0}"
        elif [[ -n "$WIZARD_POOL" ]]; then
            echo -e "    Dataset:             ${c6}(pending)${c0}"
        fi

        # Target/Subsystem
        if [[ -n "$WIZARD_TARGET" ]]; then
            local tgt_status=""
            if [[ "$WIZARD_TARGET_EXISTS" == "true" ]]; then
                tgt_status=" ${c3}(exists)${c0}"
            else
                tgt_status=" ${c2}(new)${c0}"
            fi
            if [[ "$WIZARD_TRANSPORT_MODE" == "nvme-tcp" ]]; then
                echo -e "  ${c2}✓${c0} Subsystem NQN:       $WIZARD_TARGET$tgt_status"
            else
                echo -e "  ${c2}✓${c0} Target IQN:          $WIZARD_TARGET$tgt_status"
            fi
        elif [[ "$current_step" == "target" ]]; then
            if [[ "$WIZARD_TRANSPORT_MODE" == "nvme-tcp" ]]; then
                echo -e "  ${c6}▸${c0} Subsystem NQN:       ${c6}(configuring...)${c0}"
            else
                echo -e "  ${c6}▸${c0} Target IQN:          ${c6}(configuring...)${c0}"
            fi
        elif [[ -n "$WIZARD_DATASET_PATH" ]]; then
            if [[ "$WIZARD_TRANSPORT_MODE" == "nvme-tcp" ]]; then
                echo -e "    Subsystem NQN:       ${c6}(pending)${c0}"
            else
                echo -e "    Target IQN:          ${c6}(pending)${c0}"
            fi
        fi

        # Portal (iSCSI) / Discovery (NVMe/TCP)
        local portal_label="Portal"
        local portals_label="Portals"
        if [[ "$WIZARD_TRANSPORT_MODE" == "nvme-tcp" ]]; then
            portal_label="Discovery"
            portals_label="Discovery"
        fi
        if [[ -n "$WIZARD_PORTAL_IP" ]]; then
            if [[ ${#WIZARD_PORTAL_IPS[@]} -gt 1 ]]; then
                echo -e "  ${c2}✓${c0} ${portals_label}:             ${WIZARD_PORTAL_IP}:${WIZARD_PORTAL_PORT} ${c2}(multipath: ${#WIZARD_PORTAL_IPS[@]})${c0}"
            else
                echo -e "  ${c2}✓${c0} ${portal_label}:              ${WIZARD_PORTAL_IP}:${WIZARD_PORTAL_PORT}"
            fi
        elif [[ "$current_step" == "portal" ]]; then
            echo -e "  ${c6}▸${c0} ${portal_label}:              ${c6}(configuring...)${c0}"
        elif [[ -n "$WIZARD_TARGET" ]]; then
            echo -e "    ${portal_label}:              ${c6}(pending)${c0}"
        fi

        # Block Size
        if [[ -n "$WIZARD_BLOCKSIZE" ]]; then
            echo -e "  ${c2}✓${c0} Block Size:          $WIZARD_BLOCKSIZE"
        elif [[ "$current_step" == "blocksize" ]]; then
            echo -e "  ${c6}▸${c0} Block Size:          ${c6}(configuring...)${c0}"
        elif [[ -n "$WIZARD_PORTAL_IP" ]]; then
            echo -e "    Block Size:          ${c6}(pending)${c0}"
        fi

        # Sparse Volumes
        if [[ -n "$WIZARD_SPARSE" ]]; then
            local sparse_display="Yes (thin)"
            [[ "$WIZARD_SPARSE" == "0" ]] && sparse_display="No (thick)"
            echo -e "  ${c2}✓${c0} Sparse Volumes:      $sparse_display"
        elif [[ "$current_step" == "sparse" ]]; then
            echo -e "  ${c6}▸${c0} Sparse Volumes:      ${c6}(configuring...)${c0}"
        elif [[ -n "$WIZARD_BLOCKSIZE" ]]; then
            echo -e "    Sparse Volumes:      ${c6}(pending)${c0}"
        fi

        # Host NQN (NVMe only)
        if [[ "$WIZARD_TRANSPORT_MODE" == "nvme-tcp" ]]; then
            if [[ -n "$WIZARD_HOSTNQN" ]]; then
                # Truncate long NQN for display
                local nqn_display="$WIZARD_HOSTNQN"
                if [[ ${#nqn_display} -gt 40 ]]; then
                    nqn_display="${nqn_display:0:37}..."
                fi
                echo -e "  ${c2}✓${c0} Host NQN:            $nqn_display"
            elif [[ "$current_step" == "hostnqn" ]]; then
                echo -e "  ${c6}▸${c0} Host NQN:            ${c6}(configuring...)${c0}"
            elif [[ -n "$WIZARD_SPARSE" ]]; then
                echo -e "    Host NQN:            ${c6}(pending)${c0}"
            fi
        fi

        # Node Restriction (only shown when explicitly set)
        if [[ -n "$WIZARD_NODES" ]]; then
            echo -e "  ${c2}✓${c0} Node Restriction:    $WIZARD_NODES"
        fi
    fi

    echo
}

# Reset wizard state
reset_wizard_state() {
    WIZARD_CONFIG_MODE=""
    WIZARD_STORAGE_NAME=""
    WIZARD_TRUENAS_IP=""
    WIZARD_API_KEY=""
    WIZARD_API_PORT="443"
    WIZARD_API_VALIDATED=""
    WIZARD_TRANSPORT_MODE=""
    WIZARD_POOL=""
    WIZARD_DATASET=""
    WIZARD_DATASET_PATH=""
    WIZARD_DATASET_EXISTS=""
    WIZARD_TARGET=""
    WIZARD_TARGET_EXISTS=""
    WIZARD_PORTAL_IP=""
    WIZARD_PORTAL_PORT=""
    WIZARD_PORTAL_IPS=()
    WIZARD_USE_MULTIPATH=""
    WIZARD_BLOCKSIZE=""
    WIZARD_SPARSE=""
    WIZARD_HOSTNQN=""
    WIZARD_NODES=""
}

# Progressive wizard for adding new storage
# Returns: 0 on success (config collected), 1 on cancel/failure
wizard_add_storage() {
    reset_wizard_state

    local can_provision=false
    if [[ -f "$PLUGIN_FILE" ]]; then
        can_provision=true
    fi

    # --- Step 1: Configuration Mode ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "mode"

    if [[ "$can_provision" == "true" ]]; then
        info "How would you like to configure TrueNAS storage?"
        echo "  1) Create new storage on TrueNAS (automated provisioning)"
        echo "  2) Use existing storage (manual configuration)"
        echo "  0) Cancel"
        echo

        local mode_choice
        while true; do
            read -rp "Select option [0-2]: " mode_choice
            case "$mode_choice" in
                0) info "Configuration cancelled"; return 1 ;;
                1) WIZARD_CONFIG_MODE="create"; break ;;
                2) WIZARD_CONFIG_MODE="existing"; break ;;
                *) error "Invalid choice. Please enter 0, 1, or 2" ;;
            esac
        done
    else
        info "Plugin not installed - using manual configuration mode"
        WIZARD_CONFIG_MODE="existing"
        sleep 1
    fi

    # --- Step 2: Storage Name ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "name"

    info "Enter a unique name for this storage configuration:"
    while true; do
        read -rp "Storage name (e.g., truenas-main): " WIZARD_STORAGE_NAME
        if [[ -z "$WIZARD_STORAGE_NAME" ]]; then
            error "Storage name cannot be empty"
            continue
        fi
        if ! validate_storage_name "$WIZARD_STORAGE_NAME"; then
            error "Invalid storage name. Must start with a lowercase letter, end with a lowercase letter or number, and contain only lowercase letters, numbers, hyphens, underscores, or dots (min 2 characters)"
            continue
        fi
        if storage_name_exists "$WIZARD_STORAGE_NAME"; then
            error "Storage name '$WIZARD_STORAGE_NAME' already exists"
            WIZARD_STORAGE_NAME=""
            continue
        fi
        break
    done

    # --- Step 3: TrueNAS IP/hostname ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "ip"

    info "Enter the IP address or hostname of your TrueNAS server:"
    while true; do
        read -rp "TrueNAS IP/hostname: " WIZARD_TRUENAS_IP
        if validate_host "$WIZARD_TRUENAS_IP"; then
            break
        else
            error "Invalid IP address or hostname"
            WIZARD_TRUENAS_IP=""
        fi
    done

    # --- Step 3b: API Port (optional) ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "port"

    info "Enter the HTTPS port for the TrueNAS API (default 443):"
    while true; do
        read -rp "API port [443]: " WIZARD_API_PORT
        WIZARD_API_PORT="${WIZARD_API_PORT:-443}"
        if [[ "$WIZARD_API_PORT" =~ ^[0-9]+$ ]] && [[ "$WIZARD_API_PORT" -ge 1 ]] && [[ "$WIZARD_API_PORT" -le 65535 ]]; then
            break
        else
            error "Invalid port number (must be 1-65535)"
            WIZARD_API_PORT="443"
        fi
    done
    TN_API_PORT="$WIZARD_API_PORT"

    # --- Step 4: API Key ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "apikey"

    info "Enter your TrueNAS API key:"
    info "(Generate one in TrueNAS: Settings → API Keys → Add)"
    echo
    while true; do
        read -rp "API key: " WIZARD_API_KEY
        if [[ -z "$WIZARD_API_KEY" ]]; then
            error "API key cannot be empty"
            continue
        fi
        break
    done

    # Test API connectivity
    echo
    printf "  %-30s" "Testing API connectivity..."
    start_spinner
    local api_test_result
    api_test_result=$(test_truenas_api "$WIZARD_TRUENAS_IP" "$WIZARD_API_KEY" 2>&1)
    local api_test_code=$?
    stop_spinner

    if [[ $api_test_code -eq 0 ]]; then
        echo -e "\r  $(printf "%-30s" "Testing API connectivity...")${c2}OK${c0}"
        WIZARD_API_VALIDATED="true"
    else
        echo -e "\r  $(printf "%-30s" "Testing API connectivity...")${c1}FAILED${c0}"
        echo
        warning "Could not connect to TrueNAS API"
        read -rp "Continue anyway? [y/N]: " continue_choice
        if [[ ! "$continue_choice" =~ ^[Yy] ]]; then
            return 1
        fi
        WIZARD_API_VALIDATED="false"
    fi

    # --- Step 5: Transport Mode (for automated provisioning) ---
    if [[ "$WIZARD_CONFIG_MODE" == "create" ]]; then
        clear_screen
        print_banner
        echo
        print_header "Storage Provisioning"
        show_wizard_summary "transport"

        info "Select transport protocol:"
        echo "  1) iSCSI (traditional, widely compatible)"
        echo "  2) NVMe/TCP (modern, lower latency)"
        echo

        local transport_choice
        while true; do
            read -rp "Transport mode [1-2]: " transport_choice
            case "$transport_choice" in
                1) WIZARD_TRANSPORT_MODE="iscsi"; break ;;
                2) WIZARD_TRANSPORT_MODE="nvme-tcp"; break ;;
                *) error "Invalid choice. Please enter 1 or 2" ;;
            esac
        done

        # Check nvme-cli for NVMe/TCP
        if [[ "$WIZARD_TRANSPORT_MODE" == "nvme-tcp" ]]; then
            if ! check_nvme_cli; then
                echo
                warning "nvme-cli package is not installed"
                info "NVMe/TCP requires nvme-cli for management"
                read -rp "Install nvme-cli now? [Y/n]: " install_nvme
                if [[ ! "$install_nvme" =~ ^[Nn] ]]; then
                    info "Installing nvme-cli..."
                    if apt-get update -qq && apt-get install -y -qq nvme-cli; then
                        success "nvme-cli installed successfully"
                    else
                        error "Failed to install nvme-cli"
                        return 1
                    fi
                fi
            fi
        fi
    fi

    # --- Final Summary ---
    clear_screen
    print_banner
    echo
    print_header "Storage Provisioning"
    show_wizard_summary "complete"

    return 0
}

# ============================================================================
# LVM GLOBAL FILTER (GitHub issue #4)
# ============================================================================
# The host's LVM stack scans TrueNAS-served NVMe/TCP namespaces. A guest VM
# whose disk lives on a TN namespace usually runs its own LVM; the host sees
# the guest's PV signatures and treats them as host-level PVs, producing
# duplicate-VG warning storms on every LVM call (pvesm, pvesh, qm, pvestatd
# polls). With many cloned namespaces this can push `pvesh get
# /nodes/<node>/storage` past the 596s API timeout, breaking Veeam and
# similar backup integrations, and fills /etc/lvm/archive with stale metadata.
#
# Fix: add a reject regex to LVM's global_filter matching the
# /dev/disk/by-id/nvme-TrueNAS_* symlinks that udev builds from the NVMe
# controller MODEL string. Local NVMe drives never match, so local LVM is
# unaffected. /dev/zd* and /dev/rbd* are already rejected by the existing
# filter, so we add only the TrueNAS-specific pattern.
#
# WHICH FILE: /etc/lvm/lvmlocal.conf is read AFTER /etc/lvm/lvm.conf and
# OVERRIDES it. On PVE hosts the effective global_filter usually lives in a
# "truenasplugin managed" devices { } block in lvmlocal.conf (which also
# restricts `scan` to /dev/disk/by-id). Editing lvm.conf alone would be
# silently overridden by that block, so we detect the EFFECTIVE filter via
# `lvm dumpconfig` and apply to the effective file (lvmlocal.conf when it
# carries a global_filter line, else lvm.conf). This matches where the filter
# already lives on hosts that have it, and stays idempotent.
#
# The regex + marker below are byte-identical to tools/truenas-plugin-lvm-filter
# so that script's --status / --uninstall keep working on an installer-applied
# filter. lvm.conf is a pve-manager conffile and lvmlocal.conf is operator-
# owned; we never edit either silently -- this always asks first and writes a
# timestamped backup.
#
# Offered for both transports (iSCSI and NVMe/TCP) per issue #4; the filter
# only matches NVMe/TCP namespaces, so for a pure-iSCSI setup it is harmless
# (no matching devices) and future-proofs a host that later adds NVMe.

readonly LVM_CONF_FILE="/etc/lvm/lvm.conf"
readonly LVM_LOCAL_CONF_FILE="/etc/lvm/lvmlocal.conf"
readonly LVM_FILTER_REGEX='"r|/dev/disk/by-id/nvme-TrueNAS_.*|"'
readonly LVM_FILTER_MARKER='truenas-proxmox-plugin issue #4'

# True if a REJECT pattern for nvme-TrueNAS_ namespaces is ALREADY ACTIVE in
# the effective LVM config (lvm.conf, lvmlocal.conf, or any override),
# regardless of which file it lives in or whether it is anchored (^...).
_lvm_filter_effective() {
    command -v lvm >/dev/null 2>&1 || return 1
    local cfg
    cfg=$(lvm dumpconfig 2>/dev/null) || return 1
    grep -qE 'r\|[^"]*nvme-TrueNAS_' <<<"$cfg"
}

# Echo the file whose global_filter line is in effect and return 0; return 1
# with no output if neither file has an active global_filter line. lvmlocal.conf
# wins over lvm.conf, so it is preferred when it carries a global_filter.
_lvm_filter_target_file() {
    local f
    for f in "$LVM_LOCAL_CONF_FILE" "$LVM_CONF_FILE"; do
        if [[ -f "$f" ]] && grep -qE "^[[:space:]]*global_filter[[:space:]]*=" "$f"; then
            echo "$f"
            return 0
        fi
    done
    return 1
}

# Note about /etc/lvm/archive bloat (stale LVM metadata archives) if present.
_lvm_archive_note() {
    local archive_dir="/etc/lvm/archive"
    [[ -d "$archive_dir" ]] || return 0
    local count
    count=$(find "$archive_dir" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d '[:space:]')
    if [[ "${count:-0}" -gt 50 ]]; then
        echo
        warning "$count stale metadata files in $archive_dir"
        echo "  LVM archives old metadata there on every change; a large pile slows scans."
        echo "  Safe to clear once no LVM rollback is pending:"
        echo "    rm -f $archive_dir/*"
    fi
    return 0
}

# Apply the filter: pick the effective file, timestamped backup, insert
# regex+marker into its existing global_filter array, verify LVM still parses,
# refresh LVM caches, restart lvm2-monitor, and note any /etc/lvm/archive
# bloat. Returns non-zero on failure (caller handles messaging).
_lvm_filter_apply() {
    local target
    if ! target=$(_lvm_filter_target_file); then
        echo "  No active global_filter line in lvm.conf or lvmlocal.conf -- refusing to create one."
        echo "  Add one inside a devices { ... } section, then re-run."
        return 1
    fi

    local backup="${target}.bak.$(date +%Y%m%d%H%M%S).truenas-plugin"
    if ! cp -a "$target" "$backup"; then
        echo "  Backup failed -- aborting without modifying $target."
        return 1
    fi
    echo "  Editing: $target"
    echo "  Backup:  $backup"

    # Insert the regex before the closing "]" of the global_filter array,
    # tagged with the marker comment. Identical edit to the helper.
    if ! perl -i -spe '
        if (/^(\s*global_filter\s*=\s*\[)(.*)(\])(\s*)$/) {
            my ($lead, $body, $close, $tail) = ($1, $2, $3, $4);
            $body =~ s/\s+$//;
            $body .= "," unless $body =~ /,\s*$/ || $body =~ /^\s*$/;
            $_ = "${lead}${body} ${r} ${close} # ${m}\n";
        }
    ' -- -r="$LVM_FILTER_REGEX" -m="$LVM_FILTER_MARKER" "$target"; then
        echo "  Failed to edit $target -- restore with: cp $backup $target"
        return 1
    fi

    # The perl edit is a silent no-op (exit 0) when the global_filter array
    # spans multiple lines or the closing ] carries a trailing comment -- the
    # parse check below cannot catch that because nothing changed. Verify the
    # marker actually landed before claiming success (marker is absent here:
    # the idempotency check ran first).
    if ! grep -qF "$LVM_FILTER_MARKER" "$target"; then
        echo "  Edit not applied -- global_filter is multi-line or has a trailing comment after ]."
        echo "  File unchanged (backup kept: $backup). Collapse the array to one line and re-run."
        return 1
    fi

    # Verify LVM still parses the (merged) config: lvm loads lvm.conf +
    # lvmlocal.conf for any command; a parse error exits non-zero.
    if command -v lvm >/dev/null 2>&1 && ! lvm dumpconfig >/dev/null 2>&1; then
        echo "  LVM config no longer parses -- restoring backup."
        cp -a "$backup" "$target" 2>/dev/null || true
        return 1
    fi

    success "LVM global filter installed"

    # Refresh LVM's device caches and restart the monitor daemon. All
    # best-effort under set -e (a cache hiccup must never fail the flow).
    rm -f /etc/lvm/cache/.cache 2>/dev/null || true
    command -v pvscan >/dev/null 2>&1 && pvscan --cache >/dev/null 2>&1 || true
    command -v vgscan >/dev/null 2>&1 && vgscan --cache >/dev/null 2>&1 || true
    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files lvm2-monitor.service >/dev/null 2>&1; then
        if systemctl restart lvm2-monitor >/dev/null 2>&1; then
            success "Restarted lvm2-monitor"
        else
            warning "Could not restart lvm2-monitor -- run: systemctl restart lvm2-monitor"
        fi
    fi

    _lvm_archive_note
    return 0
}

# Offer, and on consent apply, the LVM global filter for TrueNAS NVMe/TCP.
# Idempotent and non-fatal: no LVM, an already-effective filter, a declined
# prompt, or an edit error all just print a note and return 0, so this never
# breaks the surrounding storage flow. $1 = transport mode (for the message).
offer_lvm_filter() {
    local transport_mode="${1:-}"

    if [[ ! -f "$LVM_CONF_FILE" && ! -f "$LVM_LOCAL_CONF_FILE" ]]; then
        info "LVM not detected on this host -- skipping LVM filter step"
        return 0
    fi
    if _lvm_filter_effective; then
        info "LVM global_filter already rejects TrueNAS NVMe namespaces (effective config) -- nothing to do"
        return 0
    fi
    if [[ "${NON_INTERACTIVE:-}" == "true" ]]; then
        info "LVM filter for TrueNAS NVMe not active. Apply later with: truenas-plugin-lvm-filter --install"
        return 0
    fi

    echo
    warning "Host LVM is scanning TrueNAS NVMe/TCP namespaces (transport: ${transport_mode:-unknown})"
    echo "  A guest VM that runs LVM inside will cause duplicate-VG warning storms on"
    echo "  this host and can push storage-list API calls past the 596s timeout."
    echo
    echo "  Fix: add this reject regex to LVM's global_filter:"
    echo "      $LVM_FILTER_REGEX"
    echo "  (local /dev/zd* and /dev/rbd* are already rejected by the existing filter)"
    echo
    read -rp "Apply the LVM global filter now? [Y/n]: " lvm_confirm
    if [[ ! "$lvm_confirm" =~ ^[Nn] ]]; then
        _lvm_filter_apply || {
            warning "LVM filter was not applied (see above). You can run it later with:"
            echo "  truenas-plugin-lvm-filter --install"
        }
    else
        info "Skipped. Apply later with: truenas-plugin-lvm-filter --install"
    fi
    return 0
}

# Configuration wizard
menu_configure_storage() {
    clear_screen
    print_banner
    print_header "Storage Configuration Wizard"

    # Check for existing storage entries
    local existing_storages
    existing_storages=$(list_truenas_storages 2>/dev/null || true)

    local storage_name=""

    if [[ -n "$existing_storages" ]]; then
        # Count existing storages
        local storage_count
        storage_count=$(echo "$existing_storages" | wc -l)

        # Present menu (don't show storage list yet)
        echo -e "  Found ${c6}$storage_count${c0} existing TrueNAS storage configuration(s)"
        echo
        info "What would you like to do?"
        echo "  1) Edit an existing storage"
        echo "  2) Add a new storage"
        echo "  3) Delete a storage"
        echo "  0) Cancel"
        echo

        local menu_choice
        while true; do
            read -rp "Select option [0-3]: " menu_choice
            if [[ "$menu_choice" =~ ^[0-3]$ ]]; then
                break
            else
                error "Invalid choice. Please enter 0, 1, 2, or 3"
            fi
        done

        case "$menu_choice" in
            0)
                info "Configuration cancelled"
                return 0
                ;;
            1)
                # Edit mode - NOW show the storage list
                echo
                info "Available storage configurations:"
                local idx=1
                local -a storage_array=()
                while IFS= read -r storage; do
                    echo "  $idx) $storage"
                    storage_array+=("$storage")
                    ((idx++))
                done <<< "$existing_storages"
                echo

                local storage_idx
                while true; do
                    read -rp "Select storage to edit [1-${#storage_array[@]}] or 0 to cancel: " storage_idx
                    if [[ "$storage_idx" == "0" ]]; then
                        info "Configuration cancelled"
                        return 0
                    elif [[ "$storage_idx" =~ ^[0-9]+$ ]] && [[ "$storage_idx" -ge 1 ]] && [[ "$storage_idx" -le "${#storage_array[@]}" ]]; then
                        storage_name="${storage_array[$((storage_idx-1))]}"
                        # Call edit function and return
                        menu_edit_storage "$storage_name"
                        return $?
                    else
                        error "Invalid selection. Please enter a number between 1 and ${#storage_array[@]}"
                    fi
                done
                ;;
            2)
                # Add new storage mode - use progressive wizard
                if ! wizard_add_storage; then
                    return 1
                fi
                # Continue with provisioning using wizard-collected values
                ;;
            3)
                # Delete mode - clear screen and show storage list
                clear_screen
                print_banner
                print_header "Delete Storage Configuration"

                info "Available storage configurations:"
                local idx=1
                local -a storage_array=()
                while IFS= read -r storage; do
                    echo "  $idx) $storage"
                    storage_array+=("$storage")
                    ((idx++))
                done <<< "$existing_storages"
                echo

                local storage_idx
                while true; do
                    read -rp "Select storage to delete [1-${#storage_array[@]}] or 0 to cancel: " storage_idx
                    if [[ "$storage_idx" == "0" ]]; then
                        info "Deletion cancelled"
                        read -rp "Press any key to return to main menu..." -n1 _
                        echo
                        return 0
                    elif [[ "$storage_idx" =~ ^[0-9]+$ ]] && [[ "$storage_idx" -ge 1 ]] && [[ "$storage_idx" -le "${#storage_array[@]}" ]]; then
                        storage_name="${storage_array[$((storage_idx-1))]}"
                        break
                    else
                        error "Invalid selection. Please enter a number between 1 and ${#storage_array[@]}"
                    fi
                done

                # Clear screen and show warning
                clear_screen
                print_banner
                print_header "Delete Storage Configuration"

                warning "WARNING: Deleting storage configuration '${c1}$storage_name${c0}'"
                warning "This will remove the storage from Proxmox configuration."
                warning "VMs using disks on this storage will lose access until reconfigured."
                echo

                local confirm
                echo -en "Type storage name '${c1}$storage_name${c0}' to confirm deletion: "
                read -r confirm
                if [[ "$confirm" != "$storage_name" ]]; then
                    warning "Confirmation failed. Deletion cancelled."
                    read -rp "Press any key to return to main menu..." -n1 _
                    echo
                    return 0
                fi

                # Read config values BEFORE deletion (config will be gone after)
                local transport_mode api_host api_key subsystem_nqn
                transport_mode=$(get_storage_config_value "$storage_name" "tn_transport_mode" 2>/dev/null || echo "iscsi")
                api_host=$(get_storage_config_value "$storage_name" "tn_api_host" 2>/dev/null)
                api_key=$(get_storage_config_value "$storage_name" "tn_api_key" 2>/dev/null)
                subsystem_nqn=$(get_storage_config_value "$storage_name" "tn_subsystem_nqn" 2>/dev/null)
                TN_API_PORT="$(get_storage_config_value "$storage_name" "tn_api_port" 2>/dev/null || true)"
                TN_API_PORT="${TN_API_PORT:-443}"

                # Perform deletion
                echo
                printf "%-30s " "Removing from storage.cfg:"
                start_spinner
                local remove_result
                remove_result=$(remove_storage_config "$storage_name" 2>&1)
                local remove_exit=$?
                stop_spinner

                if [[ $remove_exit -eq 0 ]]; then
                    echo -e "\r$(printf "%-30s " "Removing from storage.cfg:")${c2}✓${c0} Removed"

                    # Verify removal from pvesm
                    printf "%-30s " "Verifying removal:"
                    start_spinner
                    sleep 1
                    local pvesm_check
                    pvesm_check=$(pvesm status 2>&1 | grep -E "^${storage_name}\s" || true)
                    stop_spinner

                    if [[ -z "$pvesm_check" ]]; then
                        echo -e "\r$(printf "%-30s " "Verifying removal:")${c2}✓${c0} Not in pvesm"
                    else
                        echo -e "\r$(printf "%-30s " "Verifying removal:")${c3}!${c0} May need service restart"
                    fi

                    echo
                    success "Storage '$storage_name' has been deleted"

                    # Offer to cleanup TrueNAS resources
                    if [[ -n "$api_host" && -n "$api_key" ]]; then
                        if [[ "$transport_mode" == "nvme-tcp" && -n "$subsystem_nqn" ]]; then
                            # NVMe/TCP: offer to delete the subsystem
                            echo
                            warning "The NVMe subsystem still exists on TrueNAS:"
                            echo "  Subsystem NQN: $subsystem_nqn"
                            echo
                            read -rp "Would you like to delete the NVMe subsystem on TrueNAS? [y/N]: " cleanup_response
                            if [[ "$cleanup_response" =~ ^[Yy] ]]; then
                                # Get subsystem ID by querying
                                printf "%-30s " "Looking up subsystem:"
                                start_spinner
                                local subsys_query subsys_id
                                subsys_query=$(tn_api_call "$api_host" "$api_key" "nvmet.subsys.query" '[[["subnqn", "=", "'"$subsystem_nqn"'"]]]' 2>&1)
                                subsys_id=$(echo "$subsys_query" | grep -oP '"id"\s*:\s*\K[0-9]+' | head -1)
                                stop_spinner

                                if [[ -n "$subsys_id" ]]; then
                                    echo -e "\r$(printf "%-30s " "Looking up subsystem:")${c2}✓${c0} Found (ID: $subsys_id)"

                                    printf "%-30s " "Deleting subsystem:"
                                    start_spinner
                                    local delete_result
                                    # Use force=true to handle port associations and any remaining namespaces
                                    delete_result=$(tn_api_call_write "$api_host" "$api_key" "nvmet.subsys.delete" "[$subsys_id, {\"force\": true}]" 2>&1)
                                    local delete_exit=$?
                                    stop_spinner

                                    if [[ $delete_exit -eq 0 ]]; then
                                        echo -e "\r$(printf "%-30s " "Deleting subsystem:")${c2}✓${c0} Deleted"
                                        success "NVMe subsystem deleted from TrueNAS"
                                    else
                                        echo -e "\r$(printf "%-30s " "Deleting subsystem:")${c1}✗${c0} Failed"
                                        error "Failed to delete subsystem: $delete_result"
                                        warning "The subsystem may have active namespaces. Use orphan cleanup to remove them first."
                                    fi
                                else
                                    echo -e "\r$(printf "%-30s " "Looking up subsystem:")${c3}!${c0} Not found"
                                    info "Subsystem may have already been deleted"
                                fi
                            fi
                        else
                            # iSCSI: Note about orphan cleanup
                            echo
                            info "Tip: Use Diagnostics > Cleanup orphaned resources to remove"
                            info "any remaining iSCSI extents, targets, or zvols on TrueNAS."
                        fi
                    fi
                else
                    echo -e "\r$(printf "%-30s " "Removing from storage.cfg:")${c1}✗${c0} Failed"
                    echo "  $remove_result"
                    error "Failed to delete storage configuration"
                fi

                read -rp "Press any key to return to main menu..." -n1 _
                echo
                return 0
                ;;
        esac
    fi

    # Continue with "Add New Storage" workflow
    # If wizard hasn't been run yet (no existing storages case), run it now
    if [[ -z "$WIZARD_CONFIG_MODE" ]]; then
        if ! wizard_add_storage; then
            return 1
        fi
    fi

    # Use wizard-collected values
    local storage_name="$WIZARD_STORAGE_NAME"
    local truenas_ip="$WIZARD_TRUENAS_IP"
    local api_key="$WIZARD_API_KEY"
    TN_API_PORT="$WIZARD_API_PORT"
    local provisioning_mode="$WIZARD_CONFIG_MODE"
    local transport_mode="$WIZARD_TRANSPORT_MODE"
    local nodes="$WIZARD_NODES"

    # Handle automated provisioning mode
    if [[ "$provisioning_mode" == "create" ]]; then
        # Run automated provisioning workflow
        if ! provision_storage_resources "$storage_name" "$truenas_ip" "$api_key" "$transport_mode"; then
            error "Automated provisioning failed"
            read -rp "Would you like to continue with manual configuration? [y/N]: " manual_choice
            if [[ ! "$manual_choice" =~ ^[Yy] ]]; then
                return 1
            fi
            # Fall through to manual workflow
            provisioning_mode="existing"
        else
            # Provisioning succeeded - use provisioned values and wizard settings
            local dataset="$PROVISIONED_DATASET"
            local target=""
            local subsystem_nqn=""
            local portal=""
            local hostnqn=""
            local blocksize="$PROV_BLOCKSIZE"
            local sparse="$PROV_SPARSE"
            local use_multipath="$PROV_USE_MULTIPATH"
            local portals="$PROV_ADDITIONAL_PORTALS"

            # Build the discovery portal only when BOTH IP and port resolved.
            # An all-empty pair would otherwise yield a bare ":" (issue #86
            # sub-item 1, tracked in #93) that the non-empty guard would write
            # to storage.cfg even after the subsystem-ID lookup fails and the
            # user chooses "Continue anyway".
            if [[ -n "$PROVISIONED_PORTAL_IP" && -n "$PROVISIONED_PORTAL_PORT" ]]; then
                portal="${PROVISIONED_PORTAL_IP}:${PROVISIONED_PORTAL_PORT}"
            fi

            if [[ "$transport_mode" == "nvme-tcp" ]]; then
                subsystem_nqn="$PROVISIONED_SUBSYSTEM_NQN"
                hostnqn="$PROV_HOSTNQN"
            else
                target="$PROVISIONED_TARGET_IQN"
            fi

            # Node restriction (cluster only)
            prompt_node_selection nodes

            # Generate configuration using wizard-collected values
            local config
            if [[ "$transport_mode" == "nvme-tcp" ]]; then
                config=$(generate_storage_config "$storage_name" "$truenas_ip" "$api_key" "$dataset" "$subsystem_nqn" "$portal" "$blocksize" "$sparse" "$use_multipath" "$portals" "$transport_mode" "$hostnqn" "$nodes")
            else
                config=$(generate_storage_config "$storage_name" "$truenas_ip" "$api_key" "$dataset" "$target" "$portal" "$blocksize" "$sparse" "$use_multipath" "$portals" "$transport_mode" "" "$nodes")
            fi

            # Show final configuration summary
            clear_screen
            print_banner
            print_header "Final Storage Configuration"

            echo "$config"
            echo "─────────────────────────────────────────────────────────"

            read -rp "Add this configuration to Proxmox? [Y/n]: " confirm
            if [[ "$confirm" =~ ^[Nn] ]]; then
                warning "Configuration cancelled"
                return 1
            fi

            # Clear screen and show finalization header
            clear_screen
            print_banner
            echo
            print_header "Finalizing Storage Configuration"

            local finalize_errors=0

            # Step 1: Backup storage.cfg
            printf "%-30s " "Configuration backup:"
            start_spinner
            local backup_path
            local backup_error
            ensure_install_tmpdir || true
            backup_path_file="${INSTALL_TMPDIR:-/tmp}/backup_path"
            backup_error=$(backup_storage_cfg 2>&1 1>"$backup_path_file")
            local backup_exit=$?
            backup_path=$(cat "$backup_path_file" 2>/dev/null)
            rm -f "$backup_path_file" 2>/dev/null
            stop_spinner
            if [[ $backup_exit -eq 0 ]] && [[ -n "$backup_path" ]]; then
                echo -e "\r$(printf "%-30s " "Configuration backup:")${c2}✓${c0} $backup_path"
            elif [[ $backup_exit -eq 0 ]]; then
                # No backup needed (no existing storage.cfg)
                echo -e "\r$(printf "%-30s " "Configuration backup:")${c2}✓${c0} Not needed"
            else
                echo -e "\r$(printf "%-30s " "Configuration backup:")${c1}✗${c0} Failed"
                echo "  $backup_error"
                ((finalize_errors++))
            fi

            # Step 2: Add storage configuration
            if [[ $finalize_errors -eq 0 ]]; then
                printf "%-30s " "Storage configuration:"
                start_spinner
                # Append configuration directly (backup already done)
                echo "" >> "$STORAGE_CFG" 2>/dev/null
                echo "$config" >> "$STORAGE_CFG" 2>/dev/null
                local config_exit=$?
                stop_spinner
                if [[ $config_exit -eq 0 ]]; then
                    echo -e "\r$(printf "%-30s " "Storage configuration:")${c2}✓${c0} Added to storage.cfg"
                    log "INFO" "Storage configuration added"
                else
                    echo -e "\r$(printf "%-30s " "Storage configuration:")${c1}✗${c0} Failed to write"
                    ((finalize_errors++))
                fi
            fi

            # Step 3: Validate storage with pvesm (retry for up to 10 seconds)
            if [[ $finalize_errors -eq 0 ]]; then
                printf "%-30s " "Storage validation:"
                start_spinner
                local pvesm_result=""
                local validation_timeout=10
                local validation_start=$SECONDS
                while [[ $((SECONDS - validation_start)) -lt $validation_timeout ]]; do
                    pvesm_result=$(pvesm status 2>&1 | grep -E "^${storage_name}\s" || true)
                    if [[ -n "$pvesm_result" ]]; then
                        break
                    fi
                    sleep 1
                done
                stop_spinner
                if [[ -n "$pvesm_result" ]]; then
                    echo -e "\r$(printf "%-30s " "Storage validation:")${c2}✓${c0} Valid"
                else
                    echo -e "\r$(printf "%-30s " "Storage validation:")${c3}!${c0} May need service restart"
                fi
            fi

            echo
            if [[ $finalize_errors -gt 0 ]]; then
                error "Storage configuration failed"
                return 1
            fi

            success "Storage '$storage_name' configured successfully!"

            offer_lvm_filter "$transport_mode"

            read -rp "Press any key to return to main menu..." -n1 _
            echo
            return 0
        fi
    fi

    # Manual workflow continues here (when provisioning_mode="existing")

    # Dataset
    local dataset
    while true; do
        read -rp "ZFS dataset path (e.g., tank/proxmox): " dataset
        if [[ -z "$dataset" ]]; then
            error "Dataset cannot be empty"
            continue
        fi

        # Verify dataset if API connection worked
        if ! verify_dataset "$truenas_ip" "$api_key" "$dataset"; then
            echo
            warning "Dataset verification failed. The dataset may not exist or may not be accessible."
            read -rp "Continue anyway? [y/N]: " continue_choice
            if [[ "$continue_choice" =~ ^[Yy] ]]; then
                warning "Proceeding with unverified dataset '$dataset'"
            else
                echo
                info "Please enter a different dataset name"
                continue
            fi
        fi

        # Check if dataset is already in use by another storage entry
        local conflicting_ds
        if conflicting_ds=$(check_dataset_in_use "$dataset" "$storage_name"); then
            echo
            printf "  ${c3}WARNING:${c0} Dataset '${dataset}' is already in use by storage '${conflicting_ds}'\n"
            printf "  ${c3}Sharing datasets between storage entries can cause volume collisions.${c0}\n"
            echo
            read -rp "  Continue anyway? [y/N]: " confirm_ds
            if [[ ! "$confirm_ds" =~ ^[Yy]$ ]]; then
                continue
            fi
        fi

        break
    done

    # Transport mode selection
    echo
    info "Select transport protocol:"
    echo "  1) iSCSI (traditional, widely compatible)"
    echo "  2) NVMe/TCP (modern, lower latency)"
    read -rp "Transport mode (1-2) [1]: " transport_choice
    transport_choice=${transport_choice:-1}

    local transport_mode
    case "$transport_choice" in
        1) transport_mode="iscsi" ;;
        2) transport_mode="nvme-tcp" ;;
        *)
            error "Invalid choice, defaulting to iSCSI"
            transport_mode="iscsi"
            ;;
    esac

    # Transport-specific configuration
    local target=""
    local subsystem_nqn=""
    local hostnqn=""

    if [[ "$transport_mode" == "iscsi" ]]; then
        # iSCSI Target
        while true; do
            read -rp "iSCSI target (e.g., iqn.2025-01.com.truenas:target0): " target
            if [[ -z "$target" ]]; then
                error "iSCSI target cannot be empty"
                continue
            fi

            # Check if IQN is already in use by another storage entry
            local conflicting_iqn
            if conflicting_iqn=$(check_target_in_use "$target" "$storage_name"); then
                echo
                printf "  ${c3}WARNING:${c0} Target IQN is already in use by storage '${conflicting_iqn}'\n"
                printf "  ${c3}Sharing targets between storage entries causes cross-visibility of all block devices.${c0}\n"
                echo
                read -rp "  Continue anyway? [y/N]: " confirm_iqn
                if [[ ! "$confirm_iqn" =~ ^[Yy]$ ]]; then
                    continue
                fi
            fi

            break
        done
    else
        # NVMe/TCP configuration
        # Check nvme-cli
        if ! check_nvme_cli; then
            warning "nvme-cli package is not installed"
            info "NVMe/TCP requires nvme-cli for management"
            read -rp "Install nvme-cli now? [Y/n]: " install_nvme
            if [[ ! "$install_nvme" =~ ^[Nn] ]]; then
                info "Installing nvme-cli..."
                if ! apt-get update; then
                    error "Failed to update package lists (check network/repositories)"
                    return 1
                fi
                if ! apt-get install -y nvme-cli; then
                    error "Failed to install nvme-cli package"
                    return 1
                fi
                if ! check_nvme_cli; then
                    error "nvme-cli installed but 'nvme' command not found in PATH"
                    info "Try running: hash -r  # to refresh PATH"
                    return 1
                fi
                success "nvme-cli installed successfully"
            else
                warning "Proceeding without nvme-cli (some features may not work)"
            fi
        fi

        # Subsystem NQN
        while true; do
            read -rp "NVMe subsystem NQN (e.g., nqn.2005-10.org.freenas.ctl:proxmox): " subsystem_nqn
            if [[ -z "$subsystem_nqn" ]]; then
                error "Subsystem NQN cannot be empty"
                continue
            fi
            if ! validate_nqn "$subsystem_nqn"; then
                error "Invalid NQN format. Must start with nqn.YYYY-MM."
                continue
            fi

            # Check if NQN is already in use by another storage entry
            local conflicting_nqn
            if conflicting_nqn=$(check_subsystem_in_use "$subsystem_nqn" "$storage_name"); then
                echo
                error "Subsystem NQN is already in use by storage '${conflicting_nqn}'"
                printf "  Sharing subsystems between storage entries causes namespace conflicts.\n"
                printf "  Please choose a different NQN.\n"
                echo
                continue
            fi

            break
        done

        # Host NQN
        hostnqn=$(get_hostnqn)
        if [[ -z "$hostnqn" ]]; then
            warning "No host NQN configured (plugin will use system default)"
        fi

        # Check native multipath
        echo
        check_nvme_multipath || true
    fi

    # Portal (optional) - set default port based on transport
    local portal
    local default_port
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        default_port="4420"
    else
        default_port="3260"
    fi

    while true; do
        read -rp "Portal IP (optional, press Enter to use TrueNAS IP): " portal
        if [[ -z "$portal" ]]; then
            # Bracket a bare IPv6 truenas_ip before appending :port (plain ":" would be ambiguous)
            local truenas_ip_disp="$truenas_ip"
            [[ "$truenas_ip_disp" == *:* && "$truenas_ip_disp" != \[* ]] && truenas_ip_disp="[$truenas_ip_disp]"
            portal="${truenas_ip_disp}:${default_port}"
            break
        else
            # Extract IP part and optional port. IPv6 addresses contain colons
            # themselves, so a port suffix is only unambiguous in two forms:
            # "[ipv6]:port" (bracketed) or "ipv4-or-host:port" (single colon).
            # A bare IPv6 literal (multiple colons, no brackets) can't carry a
            # port suffix at all - treat the whole string as the address.
            local portal_ip portal_port
            if [[ "$portal" =~ ^\[([0-9a-fA-F:]+)\](:([0-9]+))?$ ]]; then
                portal_ip="[${BASH_REMATCH[1]}]"
                portal_port="${BASH_REMATCH[3]}"
            elif [[ "$portal" == *:*:* ]]; then
                portal_ip="$portal"
                portal_port=""
            else
                portal_ip="${portal%%:*}"
                if [[ "$portal" == *:* ]]; then
                    portal_port="${portal##*:}"
                else
                    portal_port=""
                fi
            fi

            if ! validate_ip "$portal_ip"; then
                error "Invalid IP address format"
                continue
            fi
            if [[ -z "$portal_port" ]]; then
                # Add default port if not specified
                portal="${portal_ip}:${default_port}"
            else
                # Validate port number
                if ! [[ "$portal_port" =~ ^[0-9]+$ ]] || [[ "$portal_port" -lt 1 ]] || [[ "$portal_port" -gt 65535 ]]; then
                    error "Invalid port number (must be 1-65535)"
                    continue
                fi
                portal="${portal_ip}:${portal_port}"
            fi
            break
        fi
    done

    # Blocksize configuration
    echo
    info "ZFS Block Size Configuration:"
    echo "  Recommended sizes based on workload:"
    echo "    4K  - Databases with small random I/O (PostgreSQL, MySQL)"
    echo "    8K  - General-purpose databases, mixed workloads"
    echo "    16K - Default, balanced for most VM workloads (Recommended)"
    echo "    32K - Large sequential I/O, media files"
    echo "    64K - Very large files, backup storage"
    echo "    128K - Maximum for large sequential workloads"
    echo
    local blocksize
    while true; do
        read -rp "Block size [16K]: " blocksize
        blocksize="${blocksize:-16K}"
        # Validate blocksize format (number followed by K or M)
        if [[ "$blocksize" =~ ^[0-9]+[KkMm]$ ]]; then
            # Normalize to uppercase
            blocksize="${blocksize^^}"
            # Extract numeric part
            local bs_num="${blocksize%[KM]}"
            local bs_unit="${blocksize: -1}"
            # Convert to bytes for validation
            local bs_bytes
            if [[ "$bs_unit" == "K" ]]; then
                bs_bytes=$((bs_num * 1024))
            else
                bs_bytes=$((bs_num * 1024 * 1024))
            fi
            # Valid range: 512 bytes to 1M (ZFS limit)
            if [[ "$bs_bytes" -ge 512 ]] && [[ "$bs_bytes" -le 1048576 ]]; then
                # Must be power of 2
                if (( (bs_bytes & (bs_bytes - 1)) == 0 )); then
                    break
                else
                    error "Block size must be a power of 2 (e.g., 4K, 8K, 16K, 32K, 64K, 128K)"
                fi
            else
                error "Block size must be between 512 bytes and 1M"
            fi
        else
            error "Invalid format. Use number followed by K or M (e.g., 16K, 128K, 1M)"
        fi
    done

    # Sparse volume configuration
    echo
    info "Sparse Volume Configuration:"
    echo "  Sparse volumes (thin provisioning) allocate space on-demand rather than"
    echo "  pre-allocating the full size. This saves storage space but may cause"
    echo "  slight fragmentation over time. Recommended for most use cases."
    echo
    local sparse
    while true; do
        read -rp "Enable sparse volumes? [Y/n]: " sparse_choice
        sparse_choice="${sparse_choice:-Y}"
        if [[ "$sparse_choice" =~ ^[Yy]$ ]]; then
            sparse="1"
            break
        elif [[ "$sparse_choice" =~ ^[Nn]$ ]]; then
            sparse="0"
            break
        else
            error "Please enter Y or N"
        fi
    done

    # Multipath configuration
    echo
    info "Advanced Options:"
    local use_multipath=""
    local portals=""
    read -rp "Enable multipath I/O for redundancy/load balancing? [y/N]: " enable_mp

    if [[ "$enable_mp" =~ ^[Yy] ]]; then
        if [[ "$transport_mode" == "iscsi" ]]; then
            # Check for multipath-tools package (iSCSI only)
            if ! command -v multipath &> /dev/null; then
                warning "multipath-tools package is not installed"
                info "Multipath requires: apt-get install multipath-tools"
                read -rp "Continue configuring multipath anyway? [y/N]: " continue_mp
                if [[ ! "$continue_mp" =~ ^[Yy] ]]; then
                    info "Multipath disabled"
                else
                    use_multipath="1"
                fi
            else
                use_multipath="1"
            fi
        else
            # NVMe/TCP uses native multipath
            info "NVMe/TCP uses native kernel multipath (no dm-multipath required)"
            use_multipath=""  # Don't set use_multipath flag for NVMe
        fi

        # If multipath is enabled (or for NVMe), discover and select additional portals
        if [[ "$use_multipath" == "1" ]] || [[ "$transport_mode" == "nvme-tcp" ]]; then
            echo
            info "Discovering available portals from TrueNAS..."
            local discovered_portals
            discovered_portals=$(discover_truenas_portals "$truenas_ip" "$api_key" "$truenas_ip")

            if [[ -n "$discovered_portals" ]]; then
                success "Found available portal IPs:"
                local portal_array=()
                local idx=1
                while IFS= read -r ip; do
                    echo "  $idx) $ip"
                    portal_array+=("$ip")
                    ((idx++))
                done <<< "$discovered_portals"

                echo
                info "Select additional portals for multipath (space-separated numbers, e.g., '1 2')"
                info "Note: Portals should be on different subnets for proper multipath operation"
                read -rp "Portal numbers (or press Enter to skip): " portal_choices

                if [[ -n "$portal_choices" ]]; then
                    local selected_portals=()
                    local invalid_choices=()
                    for choice in $portal_choices; do
                        if [[ "$choice" =~ ^[0-9]+$ ]] && [[ "$choice" -ge 1 ]] && [[ "$choice" -lt "$idx" ]]; then
                            selected_portals+=("${portal_array[$((choice-1))]}:${default_port}")
                        elif [[ "$choice" =~ ^[0-9]+$ ]]; then
                            invalid_choices+=("$choice")
                        fi
                    done

                    if [[ ${#invalid_choices[@]} -gt 0 ]]; then
                        warning "Invalid selections ignored: ${invalid_choices[*]}"
                    fi

                    if [[ ${#selected_portals[@]} -gt 0 ]]; then
                        portals=$(IFS=,; echo "${selected_portals[*]}")
                        success "Selected portals: $portals"
                    else
                        warning "No valid portals selected"
                    fi
                fi
            else
                warning "Could not discover portals automatically"
                info "You can enter portals manually"
            fi

            # Fallback to manual entry
            if [[ -z "$portals" ]]; then
                echo
                info "Enter additional portals manually (comma-separated IP:port)"
                if [[ "$transport_mode" == "nvme-tcp" ]]; then
                    info "Example: 192.168.10.101:4420,192.168.10.102:4420"
                else
                    info "Example: 192.168.10.101:3260,192.168.10.102:3260"
                fi
                read -rp "Additional portals (or press Enter to skip): " portals

                # Validate manual portal entry format
                if [[ -n "$portals" ]]; then
                    local portal_valid=true
                    IFS=',' read -ra portal_list <<< "$portals"
                    for p in "${portal_list[@]}"; do
                        if [[ ! "$p" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}:[0-9]+$ ]]; then
                            warning "Invalid portal format: $p"
                            portal_valid=false
                        fi
                    done
                    if [[ "$portal_valid" == "false" ]]; then
                        warning "Clearing invalid portal entries"
                        portals=""
                    fi
                fi

                if [[ -z "$portals" ]]; then
                    if [[ "$transport_mode" == "iscsi" && "$use_multipath" == "1" ]]; then
                        warning "No additional portals configured - multipath will not function"
                        warning "You must configure multiple portals for multipath to work"
                    elif [[ "$transport_mode" == "nvme-tcp" ]]; then
                        info "Using single portal (you can add more later for native multipath redundancy)"
                    fi
                fi
            fi
        fi
    else
        use_multipath="0"
    fi

    # Node restriction (cluster only)
    prompt_node_selection nodes

    # Generate configuration
    local config
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        config=$(generate_storage_config "$storage_name" "$truenas_ip" "$api_key" "$dataset" "$subsystem_nqn" "$portal" "$blocksize" "$sparse" "$use_multipath" "$portals" "$transport_mode" "$hostnqn" "$nodes")
    else
        config=$(generate_storage_config "$storage_name" "$truenas_ip" "$api_key" "$dataset" "$target" "$portal" "$blocksize" "$sparse" "$use_multipath" "$portals" "$transport_mode" "" "$nodes")
    fi

    # Display summary with validation status
    echo
    echo "─────────────────────────────────────────────────────────"
    info "Configuration Summary"
    echo "─────────────────────────────────────────────────────────"
    echo
    # Storage name - validated for format
    printf "  ${c2}✓${c0} %-20s %s\n" "Storage Name:" "$storage_name"
    # TrueNAS IP - validated with validate_ip
    printf "  ${c2}✓${c0} %-20s %s\n" "TrueNAS IP:" "$truenas_ip"
    # API Key - show masked, validated via API test
    local masked_key="${api_key:0:8}...${api_key: -4}"
    printf "  ${c2}✓${c0} %-20s %s\n" "API Key:" "$masked_key"
    # Dataset - may or may not be verified
    printf "  ${c2}✓${c0} %-20s %s\n" "Dataset:" "$dataset"
    # Transport mode - validated via selection
    printf "  ${c2}✓${c0} %-20s %s\n" "Transport Mode:" "$transport_mode"
    # Target/Subsystem based on mode
    if [[ "$transport_mode" == "nvme-tcp" ]]; then
        printf "  ${c4}○${c0} %-20s %s\n" "Subsystem NQN:" "$subsystem_nqn"
        if [[ -n "$hostnqn" ]]; then
            printf "  ${c4}○${c0} %-20s %s\n" "Host NQN:" "$hostnqn"
        fi
    else
        printf "  ${c4}○${c0} %-20s %s\n" "Target IQN:" "$target"
    fi
    # Portal - validated for IP and port
    printf "  ${c2}✓${c0} %-20s %s\n" "Discovery Portal:" "$portal"
    # Block size - validated
    printf "  ${c2}✓${c0} %-20s %s\n" "Block Size:" "$blocksize"
    # Sparse - validated
    local sparse_display="Yes (thin provisioning)"
    [[ "$sparse" == "0" ]] && sparse_display="No (thick provisioning)"
    printf "  ${c2}✓${c0} %-20s %s\n" "Sparse Volumes:" "$sparse_display"
    # Multipath - display based on transport mode
    if [[ "$transport_mode" == "iscsi" ]]; then
        local mp_display="Disabled"
        [[ "$use_multipath" == "1" ]] && mp_display="Enabled"
        printf "  ${c2}✓${c0} %-20s %s\n" "Multipath:" "$mp_display"
    fi
    # Additional portals if configured
    if [[ -n "$portals" ]]; then
        printf "  ${c2}✓${c0} %-20s %s\n" "Additional Portals:" "$portals"
    fi
    # Node restriction if configured
    if [[ -n "$nodes" ]]; then
        printf "  ${c2}✓${c0} %-20s %s\n" "Node Restriction:" "$nodes"
    fi
    echo
    echo "  ${c2}✓${c0} = Validated    ${c4}○${c0} = User provided (not validated)"
    echo
    echo "─────────────────────────────────────────────────────────"
    echo "Raw configuration to be added:"
    echo "─────────────────────────────────────────────────────────"
    echo "$config"
    echo "─────────────────────────────────────────────────────────"
    echo

    read -rp "Add this configuration to $STORAGE_CFG? [Y/n]: " confirm
    if [[ "$confirm" =~ ^[Nn] ]]; then
        warning "Configuration cancelled"
        return 1
    fi

    # Add configuration
    if add_storage_config "$config"; then
        echo
        success "Storage configured successfully!"
        info "You can now use '$storage_name' storage in Proxmox"
        echo
        info "Next steps:"
        echo "  1. Test the storage by creating a VM disk:"
        echo "     qm create 999 --name test-vm && qm set 999 --scsi0 ${storage_name}:10"
        echo "  2. Check storage status: pvesm status"
        echo "  3. View storage details: pvesm list ${storage_name}"

        # Add multipath-specific next steps if enabled
        if [[ "$use_multipath" == "1" ]]; then
            echo "  4. Verify multipath configuration: multipath -ll"
            echo "  5. Check multipath service status: systemctl status multipathd"
            if ! command -v multipath &> /dev/null; then
                echo "  6. Install multipath-tools: apt-get install multipath-tools"
            fi
        fi
    else
        error "Failed to add configuration"
        return 1
    fi

    offer_lvm_filter "$transport_mode"

    read -rp "Press Enter to continue..."
}

# ============================================================================
# ROLLBACK FUNCTIONALITY
# ============================================================================

# Restore from a packaged .deb backup via `dpkg -i`. Unlike a raw .pm copy,
# this keeps dpkg state consistent with the on-disk plugin: afterwards `dpkg -l`
# reports the rolled-back version. The package's postinst runs (broker-socket
# wait + the deferred service restarts), so no separate restart is needed here.
restore_from_deb() {
    local deb_file="$1"

    if [[ ! -f "$deb_file" ]]; then
        error "Package backup not found: $deb_file"
        return 1
    fi

    if ! command -v dpkg >/dev/null 2>&1; then
        error "dpkg is required to restore from a .deb backup"
        return 1
    fi

    # Integrity check -- a corrupt archive would otherwise fail inside dpkg -i
    # with a confusing message.
    if ! dpkg-deb --info "$deb_file" >/dev/null 2>&1; then
        error "Package backup failed integrity check: $deb_file"
        return 1
    fi

    local ver
    ver=$(dpkg-deb -f "$deb_file" Version 2>/dev/null || echo "unknown")
    info "Restoring plugin from package backup via dpkg -i: $(basename "$deb_file") ($ver)"

    # Preserve the current version before replacing it (enables re-rollback).
    backup_plugin || warning "Could not backup current version"

    if ! dpkg -i "$deb_file"; then
        error "dpkg -i failed for $(basename "$deb_file")"
        return 1
    fi

    success "Plugin rolled back to $ver via dpkg (dpkg state consistent)"
    log "INFO" "Plugin restored from package: $deb_file ($ver)"
    return 0
}

# Restore from backup
restore_plugin_from_backup() {
    local backup_file="$1"

    if [[ ! -f "$backup_file" ]]; then
        error "Backup file not found: $backup_file"
        return 1
    fi

    info "Restoring plugin from backup..."

    # Validate backup before restoring
    if ! validate_plugin "$backup_file"; then
        error "Backup file validation failed"
        return 1
    fi

    # A raw .pm restore bypasses install_plugin_file, so apply the same
    # broker requirement here (issue #133).
    if plugin_file_requires_broker "$backup_file" && ! broker_unit_installed; then
        refuse_plugin_without_broker
        return 1
    fi

    # Create a backup of current version before rollback
    backup_plugin || warning "Could not backup current version"

    # Restore the backup
    cp "$backup_file" "$PLUGIN_FILE" || {
        error "Failed to restore backup"
        return 1
    }

    # Set correct permissions
    chown root:root "$PLUGIN_FILE"
    chmod 644 "$PLUGIN_FILE"

    success "Plugin restored from backup"
    log "INFO" "Plugin restored from: $backup_file"

    # Restart services
    restart_pve_services || warning "Services may need manual restart"

    # A raw .pm copy does not update dpkg state: on a dpkg-managed node
    # `dpkg -l` still reports the pre-rollback version -- exactly the #87
    # drift. Make it visible instead of silent, and point at the resync.
    if [[ "$(get_install_source)" == "apt" ]]; then
        warning "Raw .pm restore does not update dpkg state."
        warning "dpkg -l will report the pre-rollback version until you resync:"
        warning "  apt-get install --reinstall $APT_PACKAGE_NAME"
    fi

    return 0
}

# Roll back all REMOTE cluster nodes to the same artifact. $1 = local artifact
# path, $2 = kind ("deb" | "pm"). For each remote node: transfer the artifact to
# its BACKUP_DIR, then dpkg -i (deb) or raw .pm copy + service restart (pm).
# A failure on one node does not abort the others; per-node results are reported.
rollback_cluster_to_artifact() {
    local artifact="$1" kind="$2"
    local -a remotes
    mapfile -t remotes < <(get_remote_cluster_nodes 2>/dev/null || true)

    if [[ ${#remotes[@]} -eq 0 ]]; then
        warning "No remote cluster nodes to roll back"
        return 1
    fi

    local base
    base=$(basename "$artifact")
    local ok_count=0 fail_count=0

    # A broker-era module cannot work on a node that has no broker unit; the
    # local rollback and both .pm installers already refuse that combination.
    local pm_needs_broker=false
    if [[ "$kind" != "deb" ]] && plugin_file_requires_broker "$artifact"; then
        pm_needs_broker=true
    fi

    for entry in "${remotes[@]}"; do
        local node_name="${entry%%:*}"
        local node_ip="${entry##*:}"
        info "Rolling back $node_name ($node_ip) to $(basename "$artifact")..."

        if [[ "$pm_needs_broker" == "true" ]]; then
            local unit_rc=0
            ssh -n -o ConnectTimeout=10 -o BatchMode=yes "root@${node_ip}" \
                "test -f /usr/lib/systemd/system/truenas-plugin-broker.service" >/dev/null 2>&1 || unit_rc=$?
            if [[ $unit_rc -eq 1 ]]; then
                error "$node_name: this plugin version requires the truenas-plugin-broker service, which is not installed on that node; not restoring the module. Roll back to a package (.deb) backup instead."
                fail_count=$((fail_count + 1))
                continue
            elif [[ $unit_rc -ne 0 ]]; then
                error "$node_name: could not check for the broker unit over SSH"
                fail_count=$((fail_count + 1))
                continue
            fi
        fi

        if ! scp -o ConnectTimeout=10 -o BatchMode=yes "$artifact" "root@${node_ip}:${BACKUP_DIR}/${base}" >/dev/null 2>&1; then
            error "$node_name: failed to transfer artifact"
            fail_count=$((fail_count + 1))
            continue
        fi

        if [[ "$kind" == "deb" ]]; then
            # dpkg -i runs the postinst (broker wait + service restarts).
            if ssh -o ConnectTimeout=10 -o BatchMode=yes "root@${node_ip}" "dpkg -i '${BACKUP_DIR}/${base}'" >/dev/null 2>&1; then
                success "$node_name: rolled back via dpkg"
                ok_count=$((ok_count + 1))
            else
                error "$node_name: dpkg -i failed"
                fail_count=$((fail_count + 1))
            fi
        else
            # Raw .pm copy + immediate restart of the plugin-loading daemons.
            # dpkg state on that node goes stale (same caveat as a local raw restore).
            if ssh -o ConnectTimeout=10 -o BatchMode=yes "root@${node_ip}" \
                "cp '${BACKUP_DIR}/${base}' '$PLUGIN_FILE' && chown root:root '$PLUGIN_FILE' && chmod 644 '$PLUGIN_FILE' && systemctl restart pvedaemon pvestatd pvescheduler pveproxy" >/dev/null 2>&1; then
                warning "$node_name: rolled back via raw .pm copy (dpkg state stale on that node)"
                ok_count=$((ok_count + 1))
            else
                error "$node_name: raw .pm restore failed"
                fail_count=$((fail_count + 1))
            fi
        fi
    done

    echo
    if [[ $fail_count -eq 0 ]]; then
        success "Cluster rollback: $ok_count node(s) updated, 0 failed"
    else
        warning "Cluster rollback: $ok_count succeeded, $fail_count failed"
    fi
    [[ $fail_count -eq 0 ]]
}

# Menu: Rollback
menu_rollback() {
    print_header "Rollback to Previous Version"

    info "Searching for available backups..."
    local pm_backups deb_backups
    pm_backups=$(list_backups 2>/dev/null || true)
    deb_backups=$(list_deb_backups 2>/dev/null || true)

    if [[ -z "$pm_backups" && -z "$deb_backups" ]]; then
        warning "No backups found"
        info "Backups are stored in: $BACKUP_DIR"
        read -rp "Press Enter to continue..."
        return 1
    fi

    echo
    echo "Available rollback targets:"
    echo "─────────────────────────────────────────────────────────"

    local -a target_array=()
    local -a target_kind=()
    local index=1

    if [[ -n "$deb_backups" ]]; then
        echo "  Package backups  (dpkg-consistent restore via dpkg -i):"
        while IFS= read -r deb; do
            local dver
            dver=$(dpkg-deb -f "$deb" Version 2>/dev/null || echo "unknown")
            echo "    $index) $dver   [dpkg]   $(basename "$deb")"
            target_array+=("$deb")
            target_kind+=("deb")
            ((index++))
        done <<< "$deb_backups"
    fi

    if [[ -n "$pm_backups" ]]; then
        echo "  Plugin file backups  (raw .pm copy; dpkg state goes stale):"
        while IFS= read -r backup; do
            local filename version_timestamp version timestamp display_time
            filename=$(basename "$backup")
            # Format: TrueNASPlugin.pm.backup.VERSION.TIMESTAMP
            version_timestamp=$(echo "$filename" | sed 's/TrueNASPlugin\.pm\.backup\.//')
            version=$(echo "$version_timestamp" | sed 's/\.[0-9]*_[0-9]*$//')
            timestamp=$(echo "$version_timestamp" | sed 's/.*\.\([0-9]*_[0-9]*\)$/\1/')
            if [[ "$timestamp" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})_([0-9]{2})([0-9]{2})([0-9]{2})$ ]]; then
                display_time="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}"
            else
                display_time="$timestamp"
            fi
            echo "    $index) $version - $display_time   [raw]"
            target_array+=("$backup")
            target_kind+=("pm")
            ((index++))
        done <<< "$pm_backups"
    fi

    echo "  0) Cancel"
    echo "─────────────────────────────────────────────────────────"
    echo

    local choice
    choice=$(read_choice $((index - 1)))

    if [[ "$choice" -eq 0 ]]; then
        info "Rollback cancelled"
        return 0
    fi

    local selected="${target_array[$((choice - 1))]}"
    local kind="${target_kind[$((choice - 1))]}"

    echo
    if [[ "$kind" == "deb" ]]; then
        warning "This will reinstall the selected .deb via dpkg (dpkg-consistent)"
    else
        warning "This will replace the current plugin with the selected .pm backup"
    fi
    read -rp "Continue with rollback? [y/N]: " confirm

    if [[ ! "$confirm" =~ ^[Yy] ]]; then
        info "Rollback cancelled"
        read -rp "Press Enter to continue..."
        return 0
    fi

    local rollback_ok=false
    if [[ "$kind" == "deb" ]]; then
        if restore_from_deb "$selected"; then
            rollback_ok=true
        fi
    else
        if restore_plugin_from_backup "$selected"; then
            rollback_ok=true
        fi
    fi

    if [[ "$rollback_ok" == "true" ]]; then
        success "Rollback completed successfully"

        # Cluster-wide opt-in: offer to roll back the rest of the cluster to the
        # same artifact. Declining leaves the other nodes untouched.
        if is_cluster_node; then
            show_cluster_warning
            echo
            read -rp "Roll back all cluster nodes to this version too? [y/N]: " cluster_choice
            if [[ "$cluster_choice" =~ ^[Yy] ]]; then
                rollback_cluster_to_artifact "$selected" "$kind"
            fi
        fi
    else
        error "Rollback failed"
    fi

    read -rp "Press Enter to continue..."
}

# ============================================================================
# BACKUP MANAGEMENT
# ============================================================================

# View all backups with detailed information
view_all_backups() {
    print_header "Backup Files"

    local backups
    backups=$(list_backups 2>/dev/null || true)

    if [[ -z "$backups" ]]; then
        warning "No backups found"
        info "Backups are stored in: $BACKUP_DIR"
        return 1
    fi

    local stats
    stats=$(scan_backups)
    IFS=':' read -r count total_size oldest_age newest_age <<< "$stats"

    echo
    echo "Total: $count backup(s) - $(format_size "$total_size")"
    echo "─────────────────────────────────────────────────────────────────────────────"
    printf "%-6s %-15s %-20s %-12s %s\n" "No." "Version" "Created" "Size" "Age"
    echo "─────────────────────────────────────────────────────────────────────────────"

    local index=1
    while IFS= read -r backup; do
        local filename
        filename=$(basename "$backup")

        # Extract version and timestamp
        local version_timestamp
        version_timestamp=$(echo "$filename" | sed 's/TrueNASPlugin\.pm\.backup\.//')
        local version
        version=$(echo "$version_timestamp" | sed 's/\.[0-9]*_[0-9]*$//')
        local timestamp
        timestamp=$(echo "$version_timestamp" | sed 's/.*\.\([0-9]*_[0-9]*\)$/\1/')

        # Format timestamp for display
        local display_time
        if [[ "$timestamp" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})_([0-9]{2})([0-9]{2})([0-9]{2})$ ]]; then
            display_time="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}"
        else
            display_time="$timestamp"
        fi

        # Get file size
        local size
        size=$(stat -c %s "$backup" 2>/dev/null || stat -f %z "$backup" 2>/dev/null)

        # Get age
        local age
        age=$(backup_age_days "$backup")

        printf "%-6s %-15s %-20s %-12s %s\n" \
            "$index)" \
            "$version" \
            "$display_time" \
            "$(format_size "$size")" \
            "$(format_age "$age")"

        ((index++))
    done <<< "$backups"

    echo "─────────────────────────────────────────────────────────────────────────────"
    echo
}

# Delete old backups by age threshold
delete_old_backups() {
    print_header "Delete Old Backups"

    local backups
    backups=$(list_backups 2>/dev/null || true)

    if [[ -z "$backups" ]]; then
        warning "No backups found"
        return 1
    fi

    echo
    read -rp "Delete backups older than how many days? (default: 30): " age_threshold
    age_threshold=${age_threshold:-30}

    # Validate input
    if ! [[ "$age_threshold" =~ ^[0-9]+$ ]]; then
        error "Invalid input. Please enter a number."
        return 1
    fi

    # Find backups older than threshold
    local old_backups=()
    while IFS= read -r backup; do
        local age
        age=$(backup_age_days "$backup")
        if [[ "$age" -gt "$age_threshold" ]]; then
            old_backups+=("$backup")
        fi
    done <<< "$backups"

    if [[ "${#old_backups[@]}" -eq 0 ]]; then
        info "No backups older than $age_threshold days found"
        return 0
    fi

    echo
    warning "Found ${#old_backups[@]} backup(s) older than $age_threshold days:"
    echo
    for backup in "${old_backups[@]}"; do
        local age
        age=$(backup_age_days "$backup")
        echo "  • $(basename "$backup") - $(format_age "$age")"
    done
    echo

    read -rp "Delete these backups? [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy] ]]; then
        info "Deletion cancelled"
        return 0
    fi

    # Delete old backups
    local deleted=0
    local failed=0
    for backup in "${old_backups[@]}"; do
        if rm -f "$backup" 2>/dev/null; then
            ((deleted++))
            log "INFO" "Deleted old backup: $backup"
        else
            ((failed++))
            warning "Failed to delete: $(basename "$backup")"
        fi
    done

    if [[ "$deleted" -gt 0 ]]; then
        success "Deleted $deleted backup(s)"
    fi

    if [[ "$failed" -gt 0 ]]; then
        warning "Failed to delete $failed backup(s)"
    fi
}

# Keep only latest N backups
keep_latest_backups() {
    print_header "Keep Latest N Backups"

    local backups
    backups=$(list_backups 2>/dev/null || true)

    if [[ -z "$backups" ]]; then
        warning "No backups found"
        return 1
    fi

    local total_count
    total_count=$(echo "$backups" | wc -l)

    echo
    echo "Current backup count: $total_count"
    read -rp "How many backups would you like to keep? (default: 5): " keep_count
    keep_count=${keep_count:-5}

    # Validate input
    if ! [[ "$keep_count" =~ ^[0-9]+$ ]]; then
        error "Invalid input. Please enter a number."
        return 1
    fi

    if [[ "$keep_count" -ge "$total_count" ]]; then
        info "No backups need to be deleted (keeping $keep_count, have $total_count)"
        return 0
    fi

    local delete_count=$((total_count - keep_count))

    echo
    warning "This will delete $delete_count backup(s), keeping only the $keep_count most recent"
    read -rp "Continue? [y/N]: " confirm

    if [[ ! "$confirm" =~ ^[Yy] ]]; then
        info "Deletion cancelled"
        return 0
    fi

    # Get backups to delete (oldest ones)
    local -a backups_to_delete
    mapfile -t backups_to_delete < <(echo "$backups" | tail -n "$delete_count")

    # Delete backups
    local deleted=0
    local failed=0
    for backup in "${backups_to_delete[@]}"; do
        if rm -f "$backup" 2>/dev/null; then
            ((deleted++))
            log "INFO" "Deleted backup: $backup"
        else
            ((failed++))
            warning "Failed to delete: $(basename "$backup")"
        fi
    done

    if [[ "$deleted" -gt 0 ]]; then
        success "Deleted $deleted backup(s), kept $keep_count most recent"
    fi

    if [[ "$failed" -gt 0 ]]; then
        warning "Failed to delete $failed backup(s)"
    fi
}

# Delete all backups with strong confirmation
delete_all_backups() {
    print_header "Delete All Backups"

    local backups
    backups=$(list_backups 2>/dev/null || true)

    if [[ -z "$backups" ]]; then
        warning "No backups found"
        return 1
    fi

    local total_count
    total_count=$(echo "$backups" | wc -l)

    echo
    warning "This will permanently delete ALL $total_count backup(s)!"
    warning "This action cannot be undone!"
    echo
    echo "Type 'DELETE ALL' to confirm:"
    read -r confirm

    if [[ "$confirm" != "DELETE ALL" ]]; then
        info "Deletion cancelled"
        return 0
    fi

    # Delete all backups
    local deleted=0
    local failed=0
    while IFS= read -r backup; do
        if rm -f "$backup" 2>/dev/null; then
            ((deleted++))
            log "INFO" "Deleted backup: $backup"
        else
            ((failed++))
            warning "Failed to delete: $(basename "$backup")"
        fi
    done <<< "$backups"

    if [[ "$deleted" -gt 0 ]]; then
        success "Deleted all $deleted backup(s)"
    fi

    if [[ "$failed" -gt 0 ]]; then
        warning "Failed to delete $failed backup(s)"
    fi
}

# Backup management submenu
menu_manage_backups() {
    while true; do
        print_header "Manage Backups"

        local stats
        stats=$(scan_backups)
        IFS=':' read -r count total_size oldest_age newest_age <<< "$stats"

        if [[ "$count" -eq 0 ]]; then
            warning "No backups found"
            info "Backups are stored in: $BACKUP_DIR"
            read -rp "Press Enter to return to main menu..."
            return 0
        fi

        # Show backup statistics
        echo
        echo "Backup Statistics:"
        echo "─────────────────────────────────────────────────────────"
        echo "  Total backups: $count"
        echo "  Total size: $(format_size "$total_size")"
        echo "  Oldest backup: $(format_age "$oldest_age")"
        echo "  Newest backup: $(format_age "$newest_age")"
        echo "─────────────────────────────────────────────────────────"
        echo

        show_menu "Backup Management" \
            "View all backups" \
            "Delete old backups (by age)" \
            "Keep only latest N backups" \
            "Delete all backups"

        local choice
        choice=$(read_choice 4)

        case $choice in
            0)
                return 0
                ;;
            1)
                view_all_backups
                read -rp "Press Enter to continue..."
                ;;
            2)
                delete_old_backups
                read -rp "Press Enter to continue..."
                ;;
            3)
                keep_latest_backups
                read -rp "Press Enter to continue..."
                ;;
            4)
                delete_all_backups
                read -rp "Press Enter to continue..."
                ;;
        esac
    done
}

# ============================================================================
# UNINSTALLATION
# ============================================================================

# Remove storage configuration
remove_storage_config() {
    local storage_name="$1"

    if [[ ! -f "$STORAGE_CFG" ]]; then
        info "No storage.cfg file found"
        return 0
    fi

    # Backup first
    backup_storage_cfg || {
        error "Failed to backup storage.cfg"
        return 1
    }

    info "Removing storage '$storage_name' from configuration..."

    # Create temporary file
    local temp_file="${STORAGE_CFG}.tmp"

    # Remove the storage block (truenasplugin: line and all indented lines after it)
    awk -v storage="truenasplugin: ${storage_name}" '
        $0 ~ "^" storage "$" { skip=1; next }
        /^[^ \t]/ { skip=0 }
        !skip { print }
    ' "$STORAGE_CFG" > "$temp_file"

    mv "$temp_file" "$STORAGE_CFG"
    success "Storage configuration removed"
    return 0
}

# List all TrueNAS storage entries
list_truenas_storage() {
    if [[ ! -f "$STORAGE_CFG" ]]; then
        return 1
    fi

    grep "^truenas:" "$STORAGE_CFG" | sed 's/^truenas: //' || return 1
}

# Uninstall plugin
uninstall_plugin() {
    local remove_config="${1:-false}"

    print_header "Uninstalling TrueNAS Plugin"

    # Backup before removing
    backup_plugin || warning "Could not create backup before uninstallation"

    # Remove plugin file
    if [[ -f "$PLUGIN_FILE" ]]; then
        rm "$PLUGIN_FILE" || {
            error "Failed to remove plugin file"
            return 1
        }
        success "Plugin file removed"
    else
        info "Plugin file not found (already removed)"
    fi

    # If the plugin is dpkg-managed, remove the package too. Leaving it
    # registered makes the next "Install via APT" a no-op (apt reports
    # "already the newest version") and its verify step then fails with
    # "Plugin file not found" (issue #105, tracked in #93).
    if dpkg -s "$APT_PACKAGE_NAME" >/dev/null 2>&1; then
        if apt-get remove -y "$APT_PACKAGE_NAME"; then
            success "APT package $APT_PACKAGE_NAME removed"
        else
            warning "Failed to remove APT package $APT_PACKAGE_NAME — 'Install via APT' may report the plugin as already installed"
        fi
    fi

    # Handle storage configuration
    if [[ "$remove_config" == "true" ]]; then
        local storages
        storages=$(list_truenas_storage)

        if [[ -n "$storages" ]]; then
            echo
            info "Found TrueNAS storage configurations:"
            echo "$storages" | while read -r storage; do
                echo "  • $storage"
            done
            echo

            read -rp "Remove all TrueNAS storage configurations? [y/N]: " confirm
            if [[ "$confirm" =~ ^[Yy] ]]; then
                echo "$storages" | while read -r storage; do
                    remove_storage_config "$storage"
                done
            fi
        fi
    fi

    # Restart services
    restart_pve_services || warning "Services may need manual restart"

    echo
    success "TrueNAS Plugin uninstalled successfully"
    echo
    info "Important notes:"
    echo "  • Plugin backup saved in: $BACKUP_DIR"
    echo "  • Data on TrueNAS is NOT affected"
    echo "  • iSCSI extents and targets remain on TrueNAS"
    echo "  • You can reinstall the plugin at any time"

    if [[ "$remove_config" != "true" ]]; then
        echo
        info "Storage configuration remains in $STORAGE_CFG"
        info "Remove manually if no longer needed"
    fi

    return 0
}

# Menu: Uninstall
menu_uninstall() {
    clear_screen
    print_banner
    echo

    print_header "Uninstall TrueNAS Plugin"

    warning "This will remove the TrueNAS plugin from Proxmox"
    echo
    info "Important information:"
    echo "  • VMs using TrueNAS storage will lose disk access"
    echo "  • Data on TrueNAS will NOT be deleted"
    echo "  • A backup will be created before removal"
    echo "  • You can rollback using the backup if needed"
    echo

    read -rp "Are you sure you want to uninstall? [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy] ]]; then
        info "Uninstallation cancelled"
        return 0
    fi

    echo
    read -rp "Also remove storage configuration from $STORAGE_CFG? [y/N]: " remove_config_choice

    local remove_config=false
    [[ "$remove_config_choice" =~ ^[Yy] ]] && remove_config=true

    if uninstall_plugin "$remove_config"; then
        success "Uninstallation complete"
    else
        error "Uninstallation failed"
    fi
}

# ============================================================================
# MAIN ENTRY POINT
# ============================================================================

main() {
    # Parse arguments
    parse_arguments "$@"

    # Detect if stdin is not a TTY (piped from curl/wget) and redirect to terminal
    if [[ ! -t 0 ]] && [[ "$NON_INTERACTIVE" != "true" ]]; then
        # Try to reconnect stdin to the controlling terminal
        if [[ -c /dev/tty ]] && ( : </dev/tty ) 2>/dev/null; then
            # Test if /dev/tty is actually connected to a terminal
            if [[ -t /dev/tty ]] 2>/dev/null || ( [[ -c /dev/tty ]] && tty -s </dev/tty 2>/dev/null ); then
                # Successfully can use /dev/tty for interactive input
                exec 0</dev/tty
                log "INFO" "Redirected stdin from pipe to /dev/tty for interactive mode"
            else
                # /dev/tty exists but is not usable for interactive input
                echo
                echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
                echo "  TrueNAS Plugin Installer - Interactive Mode Not Available"
                echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
                echo
                echo "This installer was run in a non-interactive context (e.g., via SSH"
                echo "without a pseudo-terminal) and cannot access your terminal for prompts."
                echo
                echo "Please choose one of these methods instead:"
                echo
                echo "  ${COLOR_GREEN}1. SSH to Proxmox, then run installer (Recommended)${COLOR_RESET}"
                echo "     The installer installs the truenas-proxmox-plugin Debian package,"
                echo "     which supplies the plugin module, broker, SCRAM library and LVM filter helper."
                echo "     ssh root@your-proxmox-host"
                echo "     bash <(curl -sSL https://raw.githubusercontent.com/${GITHUB_REPO}/main/install.sh)"
                echo
                echo "  ${COLOR_GREEN}2. Download and Run${COLOR_RESET}"
                echo "     wget https://raw.githubusercontent.com/${GITHUB_REPO}/main/install.sh"
                echo "     chmod +x install.sh"
                echo "     ./install.sh"
                echo
                echo "  ${COLOR_YELLOW}3. Non-Interactive (For Automation)${COLOR_RESET}"
                echo "     curl -sSL https://raw.githubusercontent.com/${GITHUB_REPO}/main/install.sh | bash -s -- --non-interactive"
                echo
                echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
                echo
                exit $EXIT_ERROR
            fi
        else
            # Cannot redirect - show helpful error
            echo
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo "  TrueNAS Plugin Installer - Interactive Mode Not Available"
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo
            echo "This installer was piped from curl/wget but cannot access your"
            echo "terminal for interactive prompts."
            echo
            echo "Please choose one of these methods instead:"
            echo
            echo "  ${COLOR_GREEN}1. SSH to Proxmox, then run installer (Recommended)${COLOR_RESET}"
                echo "     The installer installs the truenas-proxmox-plugin Debian package,"
                echo "     which supplies the plugin module, broker, SCRAM library and LVM filter helper."
            echo "     ssh root@your-proxmox-host"
            echo "     bash <(curl -sSL https://raw.githubusercontent.com/${GITHUB_REPO}/main/install.sh)"
            echo
            echo "  ${COLOR_GREEN}2. Download and Run${COLOR_RESET}"
            echo "     wget https://raw.githubusercontent.com/${GITHUB_REPO}/main/install.sh"
            echo "     chmod +x install.sh"
            echo "     ./install.sh"
            echo
            echo "  ${COLOR_YELLOW}3. Non-Interactive (For Automation)${COLOR_RESET}"
            echo "     curl -sSL https://raw.githubusercontent.com/${GITHUB_REPO}/main/install.sh | bash -s -- --non-interactive"
            echo
            echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
            echo
            exit $EXIT_ERROR
        fi
    fi

    # Initialize logging
    if ! acquire_installer_lock; then
        exit $EXIT_ERROR
    fi

    init_logging

    # Clean up any orphaned processes from previous runs
    # This prevents accumulation of zombie spinners
    pkill -f "bash.*install\.sh.*while" 2>/dev/null || true
    :

    # Perform checks (with banner for non-interactive mode only)
    if [[ "$NON_INTERACTIVE" == "true" ]]; then
        print_banner
    fi

    info "Checking system requirements..."
    check_root
    check_dependencies
    success "System requirements satisfied"

    if [[ "${APT_INSTALL:-false}" == "true" ]]; then
        info "APT install mode enabled"
        apt_bootstrap_install
        exit $?
    fi

    # Main menu loop - re-detect state after certain operations
    while true; do
        # Get current installation state
        local install_state
        install_state=$(get_install_state)

        if [[ "$install_state" == "not_installed" ]]; then
            if [[ "$NON_INTERACTIVE" == "true" ]]; then
                # Non-interactive mode: install latest version
                info "Non-interactive mode: Installing latest version..."
                perform_installation "latest"
                exit $?
            else
                # Interactive mode: show menu (menu will handle banner and screen clearing)
                menu_not_installed
            fi
        else
            # Plugin is installed
            local current_version="${install_state#installed:}"

            if [[ "$NON_INTERACTIVE" == "true" ]]; then
                # Non-interactive mode: check for updates and install if available
                info "Non-interactive mode: Checking for updates..."
                if latest_version=$(check_for_updates "$current_version" 2>/dev/null); then
                    info "Update available: v${latest_version}"
                    perform_installation "latest"
                    exit $?
                else
                    success "Already on latest version"
                    exit 0
                fi
            else
                # Interactive mode: show menu (menu will handle banner and screen clearing)
                menu_installed "$current_version"
                # If menu returns, loop back to re-detect state
            fi
        fi
    done

    log "INFO" "Installer completed successfully"
}

if [[ "${BASH_SOURCE[0]-}" == "$0" ]]; then
    main "$@"
fi