# NyssaAI VPS Bootstrap

Version **0.1.0**

`NyssaAI/vps-bootstrap` provides a minimal Day-0 bootstrap script for fresh Ubuntu 24.04 and 26.04 VPS nodes. It configures the named administrator account with password-required `sudo`, locks down UFW to port `22/tcp`, and installs Tailscale using a scoped `deb822` APT source so `NyssaAI/nyssa-vps-fleet` Ansible can converge the rest of the server over Tailscale.

> [!IMPORTANT] Scope Directive
> Minimal Day-0 Ubuntu 24.04 and 26.04 VPS bootstrap only. This script never prompts for GitHub PATs, never writes `/root/.secrets/`, and never clones repositories under `/root`. Once Day-0 completes and Tailscale is enrolled, `NyssaAI/nyssa-vps-fleet` (`ansible-playbook -K` from a workstation) owns 100% of host and application convergence.

## Quick Start

Run `bootstrap.sh` from an interactive root or `sudo` SSH session on a fresh Ubuntu 24.04+ VPS. Pin the tag (`v0.1.0`) so you execute an immutable reviewed release:

```bash
curl -fsSL https://raw.githubusercontent.com/NyssaAI/vps-bootstrap/v0.1.0/bootstrap.sh | sudo bash
```

Preview every planned verification and mutation without changing the host by passing `--dry-run`:

```bash
curl -fsSL https://raw.githubusercontent.com/NyssaAI/vps-bootstrap/v0.1.0/bootstrap.sh | bash -s -- --dry-run
```

Inspect current Day-0 readiness at any time with `check-prereqs.sh`:

```bash
curl -fsSL https://raw.githubusercontent.com/NyssaAI/vps-bootstrap/v0.1.0/check-prereqs.sh | sudo bash -s -- --check
```

## CLI Options

`bootstrap.sh` accepts explicit options and refuses unknown flags:

| Option | Default | Description |
| :--- | :--- | :--- |
| `--admin-user <user>` | `jeremy` | Non-root POSIX administrator account to create or verify in group `sudo`. |
| `--ssh-pubkey-file <path>` | `/root/.ssh/authorized_keys` | OpenSSH public key file copied to `/home/<admin_user>/.ssh/authorized_keys` if missing. |
| `--tailscale-up` | disabled | Run `tailscale up --advertise-tags=tag:vps` right after enabling `tailscaled.service`. |
| `--dry-run` | disabled | Print all planned Day-0 checks, commands, and handoff steps with zero host writes. |
| `-h`, `--help` | disabled | Print CLI usage and exit. |

## What Day-0 Bootstrap Configures

`bootstrap.sh` executes four deterministic stages in order:

1. **OS, privilege, and base package check**: Verifies `EUID == 0` and Ubuntu 24.04 or newer via `/etc/os-release`, acquires an exclusive lock at `/run/vps-bootstrap.lock`, and installs any missing base packages (`ca-certificates`, `curl`, `ufw`, `sudo`, `python3`).
2. **Lockout-safe administrator account**: Creates or verifies `<admin_user>` in POSIX group `sudo` (preserving existing supplemental groups), seeds `/home/<admin_user>/.ssh/authorized_keys` (`0700` directory, `0600` file, `<admin_user>:<admin_user>`) if missing, requires an active password (`passwd -S <admin_user>` status `P`, prompting via `passwd` on an interactive TTY or failing closed when headless), validates `visudo -cf /etc/sudoers`, and removes cloud-init `NOPASSWD` rules in `/etc/sudoers.d/90-cloud-init-users` only after all three sudo preconditions pass.
3. **UFW Day-0 SSH baseline**: Sets `ufw default deny incoming`, `ufw default allow outgoing`, `ufw allow 22/tcp comment 'SSH operator access'`, and `ufw --force enable` in sequence so SSH stays reachable when the firewall activates.
4. **Scoped `deb822` Tailscale installation**: Downloads the distribution keyring to `/usr/share/keyrings/tailscale-archive-keyring.gpg` (`0644`), writes `/etc/apt/sources.list.d/tailscale.sources` (`0644`) if Tailscale is not yet installed, enables `tailscaled.service`, optionally runs `tailscale up --advertise-tags=tag:vps`, and prints the workstation Ansible handoff checklist.

## Operator Handoff Checklist

Keep your original Day-0 root SSH terminal open until you verify external access through Tailscale:

1. Enroll the node in Tailscale (if you did not pass `--tailscale-up`):

```bash
sudo tailscale up --advertise-tags=tag:vps
```

2. Open a second external terminal and confirm SSH login and password-required `sudo`:

```bash
ssh jeremy@<tailscale-fqdn>
sudo -k && sudo true
```

3. Converge the full host and application stack from your PC workstation using `NyssaAI/nyssa-vps-fleet`:

```bash
ansible-playbook playbooks/site.yml --limit <host> -K
```

## Verification and License

Run local shell syntax checks and isolated Python unit tests without modifying your machine:

```bash
bash -n bootstrap.sh check-prereqs.sh
python3 -m unittest discover -s test -v
```

See [docs/verification.md](docs/verification.md) for the fresh-Ubuntu smoke test procedure and recovery checks. Licensed under the [Apache License 2.0](LICENSE).
