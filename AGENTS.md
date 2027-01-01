# VPS Bootstrap Agent Policy

> [!IMPORTANT] Scope Directive
> Minimal Day-0 Ubuntu 24.04 and 26.04 VPS bootstrap only (`NyssaAI/vps-bootstrap`). This public repository prepares the initial password-required `sudo` administrator account, UFW `22/tcp` SSH firewall baseline, and scoped `deb822` Tailscale installation before `NyssaAI/nyssa-vps-fleet` Ansible takes over full host and application convergence.

## Boundaries and Security Rules

`NyssaAI/vps-bootstrap` stops once Day-0 SSH, UFW, and Tailscale readiness are in place. All subsequent packages, toolchains, services, vaults, deploy queues, and agent skills are converged over Tailscale from an operator workstation using `NyssaAI/nyssa-vps-fleet` (`ansible-playbook -K`).

1. **Zero secrets or token storage**: Never prompt for GitHub PATs, write `/root/.secrets/`, configure Git credential helpers, or place secrets, fleet IP addresses, or private domains in code, tests, logs, or commits.
2. **Zero `/root` repository checkouts**: Never clone operational or application repositories into `/root` or install developer toolchains in Day-0 bootstrap.
3. **Lockout-safe passworded `sudo`**: Keep port `22/tcp` allowed before enabling UFW, and never remove cloud-init `NOPASSWD` drop-ins (`/etc/sudoers.d/90-cloud-init-users`) until the administrator account belongs to `sudo`, `passwd -S` confirms an active `P` password, and `visudo -cf /etc/sudoers` succeeds.
4. **Isolated testing only**: Never execute live Day-0 mutations on an active host as a test. Use `--dry-run` or isolated temporary fixtures in `test/test_bootstrap.py`.

## Pre-Publish Verification

Run syntax checks and the unit test suite before opening a pull request or tagging a release:

```bash
bash -n bootstrap.sh check-prereqs.sh
python3 -m unittest discover -s test -v
```
