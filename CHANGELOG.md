# Changelog

## 0.1.0 - 2027-01-01

- Publish minimal Day-0 `bootstrap.sh` for Ubuntu 24.04 and 26.04 VPS nodes (`--admin-user`, `--ssh-pubkey-file`, `--tailscale-up`, `--dry-run`, `--help`) with zero GitHub PAT prompts, zero `/root/.secrets/` persistence, and zero `/root` Git checkouts.
- Enforce lockout-safe administrator account setup by verifying POSIX group `sudo`, `0700`/`0600` `~/.ssh/authorized_keys`, active `passwd -S` (`P`) password status, and `visudo -cf /etc/sudoers` before removing cloud-init `NOPASSWD` rules in `/etc/sudoers.d/90-cloud-init-users`.
- Configure the UFW Day-0 `22/tcp` SSH baseline (`default deny incoming`, `default allow outgoing`, `allow 22/tcp`, `--force enable`), scoped `deb822` `/etc/apt/sources.list.d/tailscale.sources` + `/usr/share/keyrings/tailscale-archive-keyring.gpg` (`0644`), `tailscaled.service` activation, and the `NyssaAI/nyssa-vps-fleet` workstation Ansible handoff checklist.
- Add `check-prereqs.sh` Day-0 readiness inspector, isolated `unittest` coverage in `test/test_bootstrap.py`, `docs/verification.md`, and `.github/workflows/validate.yml` CI validation on `ubuntu-latest`.
