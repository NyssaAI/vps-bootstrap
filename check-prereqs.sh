#!/bin/bash
# Day-0 Ubuntu 24.04+ VPS Readiness Checker and Bootstrap Launcher
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOOTSTRAP_SCRIPT="${SCRIPT_DIR}/bootstrap.sh"
BOOTSTRAP_URL="https://raw.githubusercontent.com/NyssaAI/vps-bootstrap/v0.1.0/bootstrap.sh"

OS_RELEASE_FILE="/etc/os-release"
HOME_BASE="/home"
CLOUD_INIT_SUDOERS="/etc/sudoers.d/90-cloud-init-users"
TTY_DEVICE="/dev/tty"

ADMIN_USER="jeremy"
CHECK_ONLY=false

if [[ -t 1 ]]; then
    GREEN=$'\033[32m'
    RED=$'\033[31m'
    YELLOW=$'\033[33m'
    BOLD=$'\033[1m'
    RESET=$'\033[0m'
else
    GREEN=""
    RED=""
    YELLOW=""
    BOLD=""
    RESET=""
fi

TOTAL_COUNT=0
READY_COUNT=0
PENDING_COUNT=0

usage() {
    cat <<'EOF'
Usage: check-prereqs.sh [options]

Inspect Day-0 Ubuntu 24.04+ readiness (base packages, passworded sudo admin
account, UFW SSH baseline, and Tailscale) before running bootstrap.sh or
converging via NyssaAI/nyssa-vps-fleet.

Options:
  --check, --status, -c     Display the Day-0 readiness checklist and exit.
  --admin-user <user>       Administrator POSIX username to inspect (default: jeremy).
  --dry-run                 Launch bootstrap.sh --dry-run for the selected admin user.
  -h, --help                Show this help message and exit.
EOF
}

validate_admin_user() {
    local candidate="$1"
    if [[ -z "$candidate" || "$candidate" == "root" || ! "$candidate" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        printf '[check-prereqs] ERROR: invalid --admin-user '\''%s'\''\n' "$candidate" >&2
        exit 1
    fi
}

package_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -qx 'install ok installed'
}

has_command() {
    command -v "$1" >/dev/null 2>&1
}

record_item() {
    local state="$1"
    local label="$2"
    local detail="$3"
    TOTAL_COUNT=$((TOTAL_COUNT + 1))
    case "$state" in
        ok)
            READY_COUNT=$((READY_COUNT + 1))
            printf '  [%sOK%s]   %-28s %s\n' "$GREEN" "$RESET" "$label" "$detail"
            ;;
        warn)
            PENDING_COUNT=$((PENDING_COUNT + 1))
            printf '  [%sWARN%s] %-28s %s\n' "$YELLOW" "$RESET" "$label" "$detail"
            ;;
        *)
            PENDING_COUNT=$((PENDING_COUNT + 1))
            printf '  [%sMISS%s] %-28s %s\n' "$RED" "$RESET" "$label" "$detail"
            ;;
    esac
}

check_ubuntu_release() {
    if [[ ! -r "$OS_RELEASE_FILE" ]]; then
        record_item "miss" "Ubuntu 24.04+" "cannot read ${OS_RELEASE_FILE}"
        return
    fi
    local os_id="" os_ver="" os_code="" line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[A-Z0-9_]+= ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        val="${val%\"}"
        val="${val#\"}"
        val="${val%\'}"
        val="${val#\'}"
        case "$key" in
            ID) os_id="$val" ;;
            VERSION_ID) os_ver="$val" ;;
            VERSION_CODENAME) os_code="$val" ;;
        esac
    done <"$OS_RELEASE_FILE"

    if [[ "$os_id" == "ubuntu" && "$os_ver" =~ ^([0-9]+)\.([0-9]+)$ ]]; then
        local num=$(( 10#${BASH_REMATCH[1]} * 100 + 10#${BASH_REMATCH[2]} ))
        if (( num >= 2404 )); then
            record_item "ok" "Ubuntu 24.04+" "Ubuntu ${os_ver} (${os_code:-unknown})"
            return
        fi
    fi
    record_item "miss" "Ubuntu 24.04+" "detected ${os_id:-unknown} ${os_ver:-unknown}"
}

display_status() {
    TOTAL_COUNT=0
    READY_COUNT=0
    PENDING_COUNT=0

    printf '\n%s=== Day-0 VPS Bootstrap Readiness (%s) ===%s\n' "$BOLD" "$ADMIN_USER" "$RESET"

    check_ubuntu_release

    local pkg
    for pkg in ca-certificates curl ufw sudo python3; do
        if package_installed "$pkg"; then
            record_item "ok" "Package: ${pkg}" "installed"
        else
            record_item "miss" "Package: ${pkg}" "missing"
        fi
    done

    if id -u "$ADMIN_USER" >/dev/null 2>&1; then
        if id -nG "$ADMIN_USER" 2>/dev/null | tr ' ' '\n' | grep -qx 'sudo'; then
            record_item "ok" "Admin user: ${ADMIN_USER}" "present in group sudo"
        else
            record_item "miss" "Admin user: ${ADMIN_USER}" "exists, missing group sudo"
        fi
    else
        record_item "miss" "Admin user: ${ADMIN_USER}" "account not created"
    fi

    local admin_home="${HOME_BASE}/${ADMIN_USER}"
    if id -u "$ADMIN_USER" >/dev/null 2>&1; then
        local pw_home
        pw_home="$(getent passwd "$ADMIN_USER" 2>/dev/null | cut -d: -f6 || true)"
        [[ -z "$pw_home" ]] || admin_home="$pw_home"
    fi
    if [[ ${EUID} -ne 0 && ! -r "${admin_home}/.ssh" ]]; then
        record_item "warn" "Admin SSH authorized_keys" "run with sudo to inspect ${admin_home}/.ssh/authorized_keys"
    elif [[ -s "${admin_home}/.ssh/authorized_keys" ]]; then
        record_item "ok" "Admin SSH authorized_keys" "${admin_home}/.ssh/authorized_keys present"
    else
        record_item "miss" "Admin SSH authorized_keys" "missing or empty"
    fi

    local pw_status
    pw_status="$(passwd -S "$ADMIN_USER" 2>/dev/null | awk '{print $2}' || true)"
    if [[ "$pw_status" == "P" ]]; then
        record_item "ok" "Admin active password" "passwd -S reports P"
    elif [[ -z "$pw_status" && ${EUID} -ne 0 ]]; then
        record_item "warn" "Admin active password" "run with sudo to inspect passwd -S ${ADMIN_USER}"
    else
        record_item "miss" "Admin active password" "status '${pw_status:-unset}' (P required)"
    fi

    local sudoers_dir
    sudoers_dir="$(dirname "$CLOUD_INIT_SUDOERS")"
    if [[ ${EUID} -ne 0 && ! -r "$sudoers_dir" ]]; then
        record_item "warn" "Zero cloud-init NOPASSWD" "run with sudo to inspect ${CLOUD_INIT_SUDOERS}"
    elif [[ -f "$CLOUD_INIT_SUDOERS" ]] && grep -Eq '^[[:space:]]*[^#].*\bNOPASSWD\b' "$CLOUD_INIT_SUDOERS" 2>/dev/null; then
        record_item "miss" "Zero cloud-init NOPASSWD" "NOPASSWD rule still present in ${CLOUD_INIT_SUDOERS}"
    else
        record_item "ok" "Zero cloud-init NOPASSWD" "no cloud-init NOPASSWD rule active"
    fi

    if has_command tailscale || package_installed tailscale; then
        record_item "ok" "Tailscale package" "installed"
    else
        record_item "miss" "Tailscale package" "not installed"
    fi

    printf '%s====================================================%s\n' "$BOLD" "$RESET"
    printf 'Summary: %s%d/%d ready%s' "$GREEN" "$READY_COUNT" "$TOTAL_COUNT" "$RESET"
    if [[ $PENDING_COUNT -gt 0 ]]; then
        printf ' (%s%d pending or unverified%s)\n\n' "$YELLOW" "$PENDING_COUNT" "$RESET"
    else
        printf ' (all Day-0 checks verified)\n\n'
    fi
}

launch_bootstrap() {
    local extra_args=("$@")
    if [[ -f "$BOOTSTRAP_SCRIPT" ]]; then
        if [[ ${EUID} -eq 0 || " ${extra_args[*]} " == *" --dry-run "* ]]; then
            exec bash "$BOOTSTRAP_SCRIPT" --admin-user "$ADMIN_USER" "${extra_args[@]}"
        else
            exec sudo bash "$BOOTSTRAP_SCRIPT" --admin-user "$ADMIN_USER" "${extra_args[@]}"
        fi
    else
        if [[ ${EUID} -eq 0 || " ${extra_args[*]} " == *" --dry-run "* ]]; then
            exec bash -c 'curl -fsSL "$1" | bash -s -- "${@:2}"' _ "$BOOTSTRAP_URL" --admin-user "$ADMIN_USER" "${extra_args[@]}"
        else
            exec bash -c 'curl -fsSL "$1" | sudo bash -s -- "${@:2}"' _ "$BOOTSTRAP_URL" --admin-user "$ADMIN_USER" "${extra_args[@]}"
        fi
    fi
}

prompt_menu() {
    printf 'Next action:\n'
    printf '  1) Preview Day-0 bootstrap (--dry-run)\n'
    printf '  2) Run Day-0 bootstrap for %s\n' "$ADMIN_USER"
    printf '  3) Exit\n\n'
    printf 'Select [1-3] (default: 3): '

    local choice=""
    if { : <"$TTY_DEVICE"; } 2>/dev/null; then
        IFS= read -r choice <"$TTY_DEVICE" || choice="3"
    else
        IFS= read -r choice || choice="3"
    fi
    choice="${choice:-3}"

    case "$choice" in
        1|dry-run|preview)
            launch_bootstrap --dry-run
            ;;
        2|run|apply|bootstrap)
            launch_bootstrap
            ;;
        3|exit|Exit|quit|Quit|q|Q|n|N|no|NO)
            printf '[check-prereqs] Exiting.\n'
            exit 0
            ;;
        *)
            printf '[check-prereqs] Invalid selection: %s\n' "$choice" >&2
            exit 1
            ;;
    esac
}

main() {
    local run_dry=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --check|--status|-c)
                CHECK_ONLY=true
                shift
                ;;
            --admin-user)
                [[ $# -ge 2 ]] || { printf '[check-prereqs] ERROR: --admin-user requires a value\n' >&2; exit 1; }
                ADMIN_USER="$2"
                shift 2
                ;;
            --admin-user=*)
                ADMIN_USER="${1#*=}"
                shift
                ;;
            --dry-run)
                run_dry=true
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                printf '[check-prereqs] ERROR: unknown argument: %s\n' "$1" >&2
                exit 1
                ;;
        esac
    done

    validate_admin_user "$ADMIN_USER"

    if [[ "$run_dry" == true ]]; then
        launch_bootstrap --dry-run
    fi

    display_status

    if [[ "$CHECK_ONLY" == true ]]; then
        exit 0
    fi

    if [[ ! -t 0 ]] && ! { : <"$TTY_DEVICE"; } 2>/dev/null; then
        exit 0
    fi

    prompt_menu
}

if [[ ${#BASH_SOURCE[@]} -eq 0 || ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
