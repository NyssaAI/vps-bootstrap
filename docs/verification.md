# Day-0 Bootstrap Verification

Automated validation runs inside isolated temporary directories with mocked system commands and synthetic OpenSSH keys. No host accounts, `/etc` files, firewall rules, APT sources, or secrets are read or modified during unit tests.

```bash
bash -n bootstrap.sh check-prereqs.sh
python3 -m unittest discover -s test -v
```

## Fresh Ubuntu 24.04+ Smoke Test

Run this verification on a disposable Ubuntu 24.04 or 26.04 cloud VM from your own SSH terminal:

1. Preview the Day-0 plan first with `--dry-run` and confirm zero files change:

```bash
./bootstrap.sh --dry-run
./check-prereqs.sh --check
```

2. Run `sudo ./bootstrap.sh` in your primary SSH session. Set a strong local password for `jeremy` (or your `--admin-user` account) when prompted by `passwd`.
3. Enroll the node in Tailscale with `sudo tailscale up --advertise-tags=tag:vps`.
4. Keep the primary SSH session open, open a second external terminal, and verify Tailscale SSH login plus password-required `sudo`:

```bash
ssh jeremy@<tailscale-fqdn>
sudo -n true   # expected to fail (zero NOPASSWD)
sudo -k && sudo true
sudo ufw status verbose
```

5. Rerun `sudo ./check-prereqs.sh --check` and confirm every Day-0 readiness item reports `[OK]`, then converge the node from your workstation with `NyssaAI/nyssa-vps-fleet` (`ansible-playbook playbooks/site.yml --limit <host> -K`).

## Lockout-Safe Failure Signals

`bootstrap.sh` fails closed before altering sudoers or enabling UFW whenever a safety precondition is missing:

- Non-root execution (`EUID != 0`) or Ubuntu releases older than 24.04 stop before acquiring `/run/vps-bootstrap.lock`.
- Missing, unreadable, symlinked, or malformed SSH public key sources stop before modifying `~/.ssh/authorized_keys`.
- Locked or unset admin passwords (`passwd -S` status `L` or `NP`) without an interactive TTY stop immediately and leave `/etc/sudoers.d/90-cloud-init-users` untouched.
- Any `visudo -cf /etc/sudoers` validation failure preserves existing sudoers drop-ins without deleting cloud-init rules.
