#!/bin/bash
# Minimal Day-0 Ubuntu 24.04+ VPS bootstrap for NyssaAI/vps-bootstrap.
# Scope: base packages, passworded sudo admin account, UFW 22/tcp baseline,
# and scoped deb822 Tailscale installation before NyssaAI/nyssa-vps-fleet Ansible convergence.
set +x +v
set -Eeuo pipefail
umask 022
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

BOOTSTRAP_VERSION="0.1.0"

OS_RELEASE_FILE="/etc/os-release"
LOCK_FILE="/run/vps-bootstrap.lock"
ROOT_AUTHORIZED_KEYS="/root/.ssh/authorized_keys"
HOME_BASE="/home"
SUDOERS_FILE="/etc/sudoers"
CLOUD_INIT_SUDOERS="/etc/sudoers.d/90-cloud-init-users"
TAILSCALE_KEYRING="/usr/share/keyrings/tailscale-archive-keyring.gpg"
TAILSCALE_SOURCES="/etc/apt/sources.list.d/tailscale.sources"
TAILSCALE_LEGACY_LIST="/etc/apt/sources.list.d/tailscale.list"
TTY_DEVICE="/dev/tty"

REQUIRED_PACKAGES=(ca-certificates curl ufw sudo python3)

ADMIN_USER="jeremy"
SSH_PUBKEY_FILE=""
TAILSCALE_UP=false
DRY_RUN=false
OS_ID=""
OS_VERSION_ID=""
OS_CODENAME=""

log() { printf '[vps-bootstrap] %s\n' "$*"; }
fail() { printf '[vps-bootstrap] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: bootstrap.sh [options]

Minimal Day-0 Ubuntu 24.04+ VPS bootstrap (v0.1.0).
Configures the administrator account with password-required sudo, enables the
UFW 22/tcp SSH baseline, and installs Tailscale via scoped deb822 APT sources
before workstation Ansible convergence with NyssaAI/nyssa-vps-fleet.

Options:
  --admin-user <user>       Administrator POSIX username (default: jeremy).
  --ssh-pubkey-file <path>  Authorized SSH public key file (default: /root/.ssh/authorized_keys).
  --tailscale-up            Run 'tailscale up --advertise-tags=tag:vps' after enabling tailscaled.
  --dry-run                 Preview all Day-0 checks and mutations without changing the host.
  -h, --help                Show this help message and exit.
EOF
}

is_root_euid() {
    [[ ${EUID} -eq 0 ]]
}

has_command() {
    command -v "$1" >/dev/null 2>&1
}

package_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -qx 'install ok installed'
}

has_controlling_tty() {
    [[ -t 1 || -t 2 ]] && { : <"$TTY_DEVICE" >"$TTY_DEVICE"; } 2>/dev/null
}

validate_admin_user() {
    local candidate="$1"
    [[ -n "$candidate" ]] || fail "--admin-user must not be empty"
    [[ "$candidate" != "root" ]] || fail "--admin-user must be a non-root POSIX account"
    [[ "$candidate" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
        fail "invalid --admin-user '${candidate}': expected lowercase POSIX username"
}

validate_pubkey_file() {
    local key_file="$1"
    [[ -n "$key_file" ]] || fail "SSH public key file path must not be empty"
    [[ ! -L "$key_file" ]] || fail "SSH public key file '${key_file}' must not be a symlink"
    [[ -f "$key_file" && -r "$key_file" ]] ||
        fail "SSH public key file '${key_file}' is missing or unreadable"
    grep -Eq '^[[:space:]]*([^#[:space:]].*[[:space:]])?(ssh-(ed25519|rsa)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+' "$key_file" ||
        fail "SSH public key file '${key_file}' contains no valid OpenSSH public keys"
}

parse_args() {
    ADMIN_USER="jeremy"
    SSH_PUBKEY_FILE=""
    TAILSCALE_UP=false
    DRY_RUN=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --admin-user)
                [[ $# -ge 2 ]] || fail "--admin-user requires a username value"
                ADMIN_USER="$2"
                shift 2
                ;;
            --admin-user=*)
                ADMIN_USER="${1#*=}"
                shift
                ;;
            --ssh-pubkey-file)
                [[ $# -ge 2 && -n "$2" ]] || fail "--ssh-pubkey-file requires a non-empty file path"
                SSH_PUBKEY_FILE="$2"
                shift 2
                ;;
            --ssh-pubkey-file=*)
                SSH_PUBKEY_FILE="${1#*=}"
                [[ -n "$SSH_PUBKEY_FILE" ]] || fail "--ssh-pubkey-file requires a non-empty file path"
                shift
                ;;
            --tailscale-up)
                TAILSCALE_UP=true
                shift
                ;;
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                fail "unknown argument: $1 (see --help)"
                ;;
        esac
    done

    validate_admin_user "$ADMIN_USER"
    if [[ -n "$SSH_PUBKEY_FILE" ]]; then
        validate_pubkey_file "$SSH_PUBKEY_FILE"
    fi
}

check_root() {
    if ! is_root_euid; then
        if [[ "$DRY_RUN" == true ]]; then
            log "[DRY-RUN] root check: live execution requires EUID == 0 (current EUID=${EUID})"
            return 0
        fi
        fail "must run as root (EUID == 0); invoke via root SSH or 'sudo bash bootstrap.sh'"
    fi
}

verify_ubuntu_release() {
    [[ -r "$OS_RELEASE_FILE" ]] || fail "cannot read ${OS_RELEASE_FILE}; Ubuntu 24.04 or newer is required"

    OS_ID=""
    OS_VERSION_ID=""
    OS_CODENAME=""
    local os_ubuntu_codename="" line key val

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[A-Z0-9_]+= ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        val="${val%\"}"
        val="${val#\"}"
        val="${val%\'}"
        val="${val#\'}"
        case "$key" in
            ID) OS_ID="$val" ;;
            VERSION_ID) OS_VERSION_ID="$val" ;;
            VERSION_CODENAME) OS_CODENAME="$val" ;;
            UBUNTU_CODENAME) os_ubuntu_codename="$val" ;;
        esac
    done <"$OS_RELEASE_FILE"

    if [[ -z "$OS_CODENAME" ]]; then
        OS_CODENAME="$os_ubuntu_codename"
    fi

    [[ "$OS_ID" == "ubuntu" ]] ||
        fail "unsupported OS '${OS_ID:-unknown}'; Ubuntu 24.04 or newer is required"
    [[ "$OS_VERSION_ID" =~ ^([0-9]+)\.([0-9]+)$ ]] ||
        fail "unrecognized Ubuntu VERSION_ID '${OS_VERSION_ID:-unknown}'; Ubuntu 24.04 or newer is required"

    local major="${BASH_REMATCH[1]}"
    local minor="${BASH_REMATCH[2]}"
    local version_num=$(( 10#${major} * 100 + 10#${minor} ))
    (( version_num >= 2404 )) ||
        fail "Ubuntu ${OS_VERSION_ID} is older than 24.04; Ubuntu 24.04 or newer is required"

    [[ "$OS_CODENAME" =~ ^[a-z][a-z0-9-]+$ ]] ||
        fail "missing or invalid Ubuntu VERSION_CODENAME in ${OS_RELEASE_FILE}"

    log "verified Ubuntu ${OS_VERSION_ID} (${OS_CODENAME})"
}

ensure_base_packages() {
    local missing=()
    local pkg
    for pkg in "${REQUIRED_PACKAGES[@]}"; do
        if ! package_installed "$pkg"; then
            missing+=("$pkg")
        fi
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
        log "verified required base packages: ${REQUIRED_PACKAGES[*]}"
        return 0
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log "[DRY-RUN] apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ${missing[*]}"
        return 0
    fi

    log "installing missing base packages: ${missing[*]}"
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
}

user_exists() {
    id -u "$1" >/dev/null 2>&1
}

admin_in_sudo_group() {
    id -nG "$ADMIN_USER" 2>/dev/null | tr ' ' '\n' | grep -qx 'sudo'
}

admin_has_active_password() {
    local status_line status_code
    status_line="$(passwd -S "$ADMIN_USER" 2>/dev/null || true)"
    status_code="$(awk '{print $2}' <<<"$status_line")"
    [[ "$status_code" == "P" ]]
}

resolve_admin_home() {
    local entry_home=""
    if user_exists "$ADMIN_USER"; then
        entry_home="$(getent passwd "$ADMIN_USER" 2>/dev/null | cut -d: -f6 || true)"
    fi
    if [[ -z "$entry_home" ]]; then
        entry_home="${HOME_BASE}/${ADMIN_USER}"
    fi
    [[ -n "$entry_home" && "$entry_home" == /* && "$entry_home" != "/" ]] ||
        fail "invalid home directory '${entry_home}' for ${ADMIN_USER}"
    printf '%s\n' "$entry_home"
}

ensure_admin_account() {
    local pubkey_src="${SSH_PUBKEY_FILE:-$ROOT_AUTHORIZED_KEYS}"

    if ! user_exists "$ADMIN_USER"; then
        if [[ "$DRY_RUN" == true ]]; then
            log "[DRY-RUN] useradd --create-home --shell /bin/bash --groups sudo ${ADMIN_USER}"
        else
            log "creating administrator account '${ADMIN_USER}' in group sudo"
            useradd --create-home --shell /bin/bash --groups sudo "$ADMIN_USER"
        fi
    elif ! admin_in_sudo_group; then
        if [[ "$DRY_RUN" == true ]]; then
            log "[DRY-RUN] usermod -aG sudo ${ADMIN_USER}"
        else
            log "adding existing account '${ADMIN_USER}' to group sudo"
            usermod -aG sudo "$ADMIN_USER"
        fi
    else
        log "verified account '${ADMIN_USER}' exists in group sudo"
    fi

    local admin_home ssh_dir auth_keys
    admin_home="$(resolve_admin_home)"
    ssh_dir="${admin_home}/.ssh"
    auth_keys="${ssh_dir}/authorized_keys"

    if [[ "$DRY_RUN" == true ]]; then
        log "[DRY-RUN] ensure ${ssh_dir} (0700) and ${auth_keys} (0600, ${ADMIN_USER}:${ADMIN_USER}) from ${pubkey_src} if missing"
        log "[DRY-RUN] verify 'passwd -S ${ADMIN_USER}' reports active password 'P' (prompt interactively via 'passwd ${ADMIN_USER}' if TTY available, else fail closed)"
        log "[DRY-RUN] validate 'visudo -cf ${SUDOERS_FILE}' and remove cloud-init NOPASSWD rules from ${CLOUD_INIT_SUDOERS} only after confirming '${ADMIN_USER}' is in sudo with active password 'P'"
        return 0
    fi

    [[ ! -L "$admin_home" ]] || fail "admin home directory '${admin_home}' must not be a symlink"
    if [[ ! -d "$admin_home" ]]; then
        mkdir -p "$admin_home"
        chmod 0750 "$admin_home"
        chown "${ADMIN_USER}:${ADMIN_USER}" "$admin_home"
    fi

    [[ ! -L "$ssh_dir" ]] || fail "SSH directory '${ssh_dir}' must not be a symlink"
    mkdir -p "$ssh_dir"
    chmod 0700 "$ssh_dir"
    chown "${ADMIN_USER}:${ADMIN_USER}" "$ssh_dir"

    [[ ! -L "$auth_keys" ]] || fail "authorized_keys '${auth_keys}' must not be a symlink"
    if [[ ! -s "$auth_keys" ]]; then
        validate_pubkey_file "$pubkey_src"
        local tmp_keys
        tmp_keys="$(mktemp "${ssh_dir}/.authorized_keys.XXXXXX")"
        cp -- "$pubkey_src" "$tmp_keys"
        chown "${ADMIN_USER}:${ADMIN_USER}" "$tmp_keys"
        chmod 0600 "$tmp_keys"
        mv -T -- "$tmp_keys" "$auth_keys"
        log "copied SSH authorized_keys to ${auth_keys} (0700/0600, ${ADMIN_USER}:${ADMIN_USER})"
    else
        validate_pubkey_file "$auth_keys"
        chown "${ADMIN_USER}:${ADMIN_USER}" "$auth_keys"
        chmod 0600 "$auth_keys"
        log "verified existing SSH authorized_keys at ${auth_keys} (0700/0600)"
    fi

    if ! admin_has_active_password; then
        if ! has_controlling_tty; then
            fail "account '${ADMIN_USER}' lacks an active password (passwd -S != P) and no interactive TTY is available; set a password before rerunning"
        fi
        log "account '${ADMIN_USER}' lacks an active password; prompting via passwd"
        passwd "$ADMIN_USER" <"$TTY_DEVICE" >"$TTY_DEVICE"
        admin_has_active_password ||
            fail "account '${ADMIN_USER}' still lacks an active password (passwd -S != P); preserving existing sudoers"
    fi
    log "verified active password (P) for '${ADMIN_USER}'"

    # Hard safety invariant: verify sudo group membership, active password (P),
    # and valid /etc/sudoers BEFORE touching cloud-init NOPASSWD rules.
    admin_in_sudo_group ||
        fail "safety check failed: '${ADMIN_USER}' is not in group sudo; preserving ${CLOUD_INIT_SUDOERS}"
    admin_has_active_password ||
        fail "safety check failed: '${ADMIN_USER}' lacks an active password (P); preserving ${CLOUD_INIT_SUDOERS}"
    visudo -cf "$SUDOERS_FILE" >/dev/null ||
        fail "visudo validation failed for ${SUDOERS_FILE}; preserving ${CLOUD_INIT_SUDOERS}"

    [[ ! -L "$CLOUD_INIT_SUDOERS" ]] || fail "${CLOUD_INIT_SUDOERS} must not be a symlink"
    if [[ -f "$CLOUD_INIT_SUDOERS" ]] && grep -Eq '^[[:space:]]*[^#].*\bNOPASSWD\b' "$CLOUD_INIT_SUDOERS"; then
        if grep -Ev '^[[:space:]]*(#|$)' "$CLOUD_INIT_SUDOERS" | grep -Eqv '\bNOPASSWD\b'; then
            local sudoers_dir tmp_sudoers
            sudoers_dir="$(dirname "$CLOUD_INIT_SUDOERS")"
            tmp_sudoers="$(mktemp "${sudoers_dir}/.cloud-init-sudoers.XXXXXX")"
            grep -Ev '^[[:space:]]*[^#].*\bNOPASSWD\b' "$CLOUD_INIT_SUDOERS" >"$tmp_sudoers"
            chmod 0440 "$tmp_sudoers"
            chown root:root "$tmp_sudoers"
            if ! visudo -cf "$tmp_sudoers" >/dev/null; then
                rm -f -- "$tmp_sudoers"
                fail "filtered ${CLOUD_INIT_SUDOERS} failed visudo check; original preserved"
            fi
            mv -T -- "$tmp_sudoers" "$CLOUD_INIT_SUDOERS"
            log "removed cloud-init NOPASSWD rules from ${CLOUD_INIT_SUDOERS}"
        else
            rm -f -- "$CLOUD_INIT_SUDOERS"
            log "removed cloud-init NOPASSWD drop-in ${CLOUD_INIT_SUDOERS}"
        fi
        visudo -cf "$SUDOERS_FILE" >/dev/null ||
            fail "post-update visudo check failed for ${SUDOERS_FILE}"
    else
        log "no cloud-init NOPASSWD rules present in ${CLOUD_INIT_SUDOERS}"
    fi
}

configure_ufw_baseline() {
    if [[ "$DRY_RUN" == true ]]; then
        log "[DRY-RUN] ufw default deny incoming"
        log "[DRY-RUN] ufw default allow outgoing"
        log "[DRY-RUN] ufw allow 22/tcp comment 'SSH operator access'"
        log "[DRY-RUN] ufw --force enable"
        return 0
    fi

    log "configuring UFW Day-0 SSH baseline (22/tcp)"
    ufw default deny incoming
    ufw default allow outgoing
    ufw allow 22/tcp comment 'SSH operator access'
    ufw --force enable
}

tailscale_installed() {
    has_command tailscale || package_installed tailscale
}

ensure_tailscale() {
    local keyring_url="https://pkgs.tailscale.com/stable/ubuntu/${OS_CODENAME}.noarmor.gpg"

    if ! tailscale_installed; then
        if [[ "$DRY_RUN" == true ]]; then
            log "[DRY-RUN] download ${keyring_url} -> ${TAILSCALE_KEYRING} (0644)"
            log "[DRY-RUN] write deb822 ${TAILSCALE_SOURCES} (0644) for suite '${OS_CODENAME}' signed by ${TAILSCALE_KEYRING}"
            log "[DRY-RUN] apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y tailscale"
        else
            log "configuring scoped deb822 Tailscale APT repository for Ubuntu ${OS_CODENAME}"
            local keyring_dir sources_dir tmp_key tmp_src
            keyring_dir="$(dirname "$TAILSCALE_KEYRING")"
            sources_dir="$(dirname "$TAILSCALE_SOURCES")"
            mkdir -p "$keyring_dir" "$sources_dir"
            chmod 0755 "$keyring_dir" "$sources_dir"

            [[ ! -L "$TAILSCALE_KEYRING" ]] || fail "${TAILSCALE_KEYRING} must not be a symlink"
            [[ ! -L "$TAILSCALE_SOURCES" ]] || fail "${TAILSCALE_SOURCES} must not be a symlink"

            tmp_key="$(mktemp "${keyring_dir}/.tailscale-keyring.XXXXXX")"
            curl -fsSL "$keyring_url" -o "$tmp_key"
            if [[ ! -s "$tmp_key" ]]; then
                rm -f -- "$tmp_key"
                fail "downloaded empty Tailscale archive keyring from ${keyring_url}"
            fi
            chown root:root "$tmp_key"
            chmod 0644 "$tmp_key"
            mv -T -- "$tmp_key" "$TAILSCALE_KEYRING"

            tmp_src="$(mktemp "${sources_dir}/.tailscale-sources.XXXXXX")"
            cat >"$tmp_src" <<EOF
Types: deb
URIs: https://pkgs.tailscale.com/stable/ubuntu
Suites: ${OS_CODENAME}
Components: main
Signed-By: ${TAILSCALE_KEYRING}
EOF
            chown root:root "$tmp_src"
            chmod 0644 "$tmp_src"
            mv -T -- "$tmp_src" "$TAILSCALE_SOURCES"

            if [[ -f "$TAILSCALE_LEGACY_LIST" && ! -L "$TAILSCALE_LEGACY_LIST" ]]; then
                rm -f -- "$TAILSCALE_LEGACY_LIST"
            fi

            apt-get update
            DEBIAN_FRONTEND=noninteractive apt-get install -y tailscale
        fi
    else
        log "Tailscale package is already installed"
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log "[DRY-RUN] systemctl enable --now tailscaled.service"
    else
        log "enabling tailscaled.service"
        systemctl enable --now tailscaled.service
    fi

    if [[ "$TAILSCALE_UP" == true ]]; then
        if [[ "$DRY_RUN" == true ]]; then
            log "[DRY-RUN] tailscale up --advertise-tags=tag:vps"
        else
            log "enrolling node in Tailscale with tag:vps"
            tailscale up --advertise-tags=tag:vps
        fi
    fi
}

print_handoff_checklist() {
    cat <<EOF

=== Day-0 Bootstrap Operator Handoff (v${BOOTSTRAP_VERSION}) ===
1. Enroll this VPS in Tailscale (if not already completed with --tailscale-up):
     sudo tailscale up --advertise-tags=tag:vps

2. Open a second external terminal (keep this session open) and verify Tailscale SSH + password-required sudo:
     ssh ${ADMIN_USER}@<tailscale-fqdn>
     sudo -k && sudo true

3. Converge the full host and application stack from your PC workstation using NyssaAI/nyssa-vps-fleet:
     ansible-playbook playbooks/site.yml --limit <host> -K
======================================================
EOF
}

main() {
    parse_args "$@"
    check_root
    verify_ubuntu_release

    if [[ "$DRY_RUN" == false ]]; then
        ulimit -c 0
        mkdir -p "$(dirname "$LOCK_FILE")"
        exec 9>"$LOCK_FILE"
        flock -n 9 || fail "another vps-bootstrap instance is already running"
    fi

    ensure_base_packages
    ensure_admin_account
    configure_ufw_baseline
    ensure_tailscale
    print_handoff_checklist

    if [[ "$DRY_RUN" == true ]]; then
        log "Day-0 bootstrap dry-run complete (zero host changes made)."
    else
        log "Day-0 bootstrap complete. Proceed with the operator handoff checklist above."
    fi
}

if [[ ${#BASH_SOURCE[@]} -eq 0 || ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
