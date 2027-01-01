"""Unit tests for Minimal Day-0 NyssaAI/vps-bootstrap (v0.1.0).

All tests execute inside isolated temporary directories with stubbed system
commands, touching zero live host accounts, firewall rules, APT sources, or secrets.
"""
from __future__ import annotations

import os
from pathlib import Path
import pty
import select
import shlex
import subprocess
import tempfile
import time
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
BOOTSTRAP_SCRIPT = REPO_ROOT / "bootstrap.sh"
CHECK_PREREQS_SCRIPT = REPO_ROOT / "check-prereqs.sh"

SYNTHETIC_PUBKEY = (
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJbSyntheticDayZeroBootstrapTestKeyOnly "
    "day0-test@example.invalid\n"
)


class Day0BootstrapTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.root.chmod(0o755)

        self.os_release = self.root / "os-release"
        self.os_release.write_text(
            'ID=ubuntu\nVERSION_ID="24.04"\nVERSION_CODENAME=noble\n',
            encoding="utf-8",
        )

        self.lock_file = self.root / "run" / "vps-bootstrap.lock"
        self.root_ssh_dir = self.root / "root" / ".ssh"
        self.root_ssh_dir.mkdir(parents=True, mode=0o700)
        self.root_auth_keys = self.root_ssh_dir / "authorized_keys"
        self.root_auth_keys.write_text(SYNTHETIC_PUBKEY, encoding="utf-8")
        self.root_auth_keys.chmod(0o600)

        self.home_base = self.root / "home"
        self.home_base.mkdir(mode=0o755)

        self.etc_dir = self.root / "etc"
        self.sudoers_d = self.etc_dir / "sudoers.d"
        self.sudoers_d.mkdir(parents=True, mode=0o750)
        self.sudoers_file = self.etc_dir / "sudoers"
        self.sudoers_file.write_text(
            "Defaults env_reset\n%sudo ALL=(ALL:ALL) ALL\n",
            encoding="utf-8",
        )
        self.cloud_init_sudoers = self.sudoers_d / "90-cloud-init-users"
        self.cloud_init_sudoers.write_text(
            "# Created by cloud-init\nubuntu ALL=(ALL) NOPASSWD:ALL\n",
            encoding="utf-8",
        )

        self.keyrings_dir = self.root / "usr" / "share" / "keyrings"
        self.sources_dir = self.etc_dir / "apt" / "sources.list.d"
        self.tailscale_keyring = self.keyrings_dir / "tailscale-archive-keyring.gpg"
        self.tailscale_sources = self.sources_dir / "tailscale.sources"
        self.tailscale_legacy_list = self.sources_dir / "tailscale.list"

        self.state_dir = self.root / "mock-state"
        self.state_dir.mkdir(mode=0o755)
        self.cmd_log = self.state_dir / "commands.log"
        self.cmd_log.write_text("", encoding="utf-8")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _fixture_harness(
        self,
        *,
        as_root: bool = True,
        user_exists_initially: bool = False,
        user_in_sudo_initially: bool = False,
        initial_passwd_status: str = "P",
        passwd_prompt_sets_active: bool = True,
        has_tty: bool = False,
        visudo_ok: bool = True,
        tailscale_preinstalled: bool = False,
        missing_packages: tuple[str, ...] = (),
    ) -> str:
        users_file = self.state_dir / "users.txt"
        groups_file = self.state_dir / "groups.txt"
        passwd_file = self.state_dir / "passwd_status.txt"

        users_file.write_text("jeremy\n" if user_exists_initially else "", encoding="utf-8")
        groups_file.write_text(
            "jeremy:jeremy sudo\n"
            if (user_exists_initially and user_in_sudo_initially)
            else ("jeremy:jeremy\n" if user_exists_initially else ""),
            encoding="utf-8",
        )
        passwd_file.write_text(initial_passwd_status, encoding="utf-8")

        missing_set = " ".join(shlex.quote(p) for p in missing_packages)
        ts_flag = "true" if tailscale_preinstalled else "false"
        root_ret = "0" if as_root else "1"
        tty_ret = "0" if has_tty else "1"
        visudo_ret = "0" if visudo_ok else "1"
        pw_after = "P" if passwd_prompt_sets_active else "L"

        tty_sink = self.state_dir / "fake-tty"
        tty_sink.write_text("", encoding="utf-8")

        return f"""
source {shlex.quote(str(BOOTSTRAP_SCRIPT))}
OS_RELEASE_FILE={shlex.quote(str(self.os_release))}
LOCK_FILE={shlex.quote(str(self.lock_file))}
ROOT_AUTHORIZED_KEYS={shlex.quote(str(self.root_auth_keys))}
HOME_BASE={shlex.quote(str(self.home_base))}
SUDOERS_FILE={shlex.quote(str(self.sudoers_file))}
CLOUD_INIT_SUDOERS={shlex.quote(str(self.cloud_init_sudoers))}
TAILSCALE_KEYRING={shlex.quote(str(self.tailscale_keyring))}
TAILSCALE_SOURCES={shlex.quote(str(self.tailscale_sources))}
TAILSCALE_LEGACY_LIST={shlex.quote(str(self.tailscale_legacy_list))}
TTY_DEVICE={shlex.quote(str(tty_sink))}

CMD_LOG={shlex.quote(str(self.cmd_log))}
USERS_FILE={shlex.quote(str(users_file))}
GROUPS_FILE={shlex.quote(str(groups_file))}
PASSWD_STATUS_FILE={shlex.quote(str(passwd_file))}
MISSING_PKGS=({missing_set})
TS_PREINSTALLED={ts_flag}

record_cmd() {{ printf '%s\\n' "$*" >> "$CMD_LOG"; }}

is_root_euid() {{ return {root_ret}; }}
has_controlling_tty() {{ return {tty_ret}; }}

has_command() {{
    if [[ "$1" == "tailscale" ]]; then
        [[ "$TS_PREINSTALLED" == "true" ]]
        return
    fi
    command -v "$1" >/dev/null 2>&1
}}

package_installed() {{
    local target="$1" item
    if [[ "$target" == "tailscale" ]]; then
        [[ "$TS_PREINSTALLED" == "true" ]]
        return
    fi
    for item in "${{MISSING_PKGS[@]:-}}"; do
        if [[ "$item" == "$target" ]]; then
            return 1
        fi
    done
    return 0
}}

apt-get() {{
    record_cmd "apt-get $*"
    if [[ "$*" == *"tailscale"* ]]; then
        TS_PREINSTALLED=true
    fi
    MISSING_PKGS=()
    return 0
}}

id() {{
    if [[ "$1" == "-u" ]]; then
        grep -qx "$2" "$USERS_FILE" 2>/dev/null
        return
    fi
    if [[ "$1" == "-nG" ]]; then
        local line
        line="$(grep "^$2:" "$GROUPS_FILE" 2>/dev/null || true)"
        [[ -n "$line" ]] || return 1
        printf '%s\\n' "${{line#*:}}"
        return 0
    fi
    command id "$@"
}}

getent() {{
    if [[ "$1" == "passwd" ]]; then
        if grep -qx "$2" "$USERS_FILE" 2>/dev/null; then
            printf '%s:x:1000:1000::%s/%s:/bin/bash\\n' "$2" "$HOME_BASE" "$2"
            return 0
        fi
        return 2
    fi
    command getent "$@"
}}

useradd() {{
    record_cmd "useradd $*"
    local u="${{@: -1}}"
    printf '%s\\n' "$u" >> "$USERS_FILE"
    if [[ "$*" == *"sudo"* ]]; then
        printf '%s:%s sudo\\n' "$u" "$u" >> "$GROUPS_FILE"
    else
        printf '%s:%s\\n' "$u" "$u" >> "$GROUPS_FILE"
    fi
    mkdir -p "$HOME_BASE/$u"
}}

usermod() {{
    record_cmd "usermod $*"
    local u="${{@: -1}}"
    if [[ "$*" == *"-aG sudo"* ]]; then
        local tmp_g="$GROUPS_FILE.tmp"
        grep -v "^$u:" "$GROUPS_FILE" > "$tmp_g" 2>/dev/null || true
        printf '%s:%s sudo\\n' "$u" "$u" >> "$tmp_g"
        mv "$tmp_g" "$GROUPS_FILE"
    fi
}}

chown() {{
    record_cmd "chown $*"
}}

passwd() {{
    if [[ "$1" == "-S" ]]; then
        local st
        st="$(cat "$PASSWD_STATUS_FILE")"
        printf '%s %s 2027-01-01 0 99999 7 -1\\n' "$2" "$st"
        return 0
    fi
    record_cmd "passwd $*"
    printf '%s' "{pw_after}" > "$PASSWD_STATUS_FILE"
    return 0
}}

visudo() {{
    record_cmd "visudo $*"
    return {visudo_ret}
}}

ufw() {{
    record_cmd "ufw $*"
}}

curl() {{
    record_cmd "curl $*"
    local prev="" arg out=""
    for arg in "$@"; do
        if [[ "$prev" == "-o" ]]; then
            out="$arg"
        fi
        prev="$arg"
    done
    if [[ -n "$out" ]]; then
        printf 'SYNTHETIC_TAILSCALE_OPENPGP_KEYRING_BYTES' > "$out"
    fi
}}

systemctl() {{
    record_cmd "systemctl $*"
}}

tailscale() {{
    record_cmd "tailscale $*"
}}
"""

    def run_fixture(self, args: list[str], **harness_kwargs: object) -> subprocess.CompletedProcess[str]:
        harness = self._fixture_harness(**harness_kwargs)
        quoted_args = " ".join(shlex.quote(a) for a in args)
        script = f"{harness}\nmain {quoted_args}\n"
        return subprocess.run(
            ["bash", "-c", script],
            text=True,
            capture_output=True,
            stdin=subprocess.DEVNULL,
            check=False,
        )

    def logged_commands(self) -> list[str]:
        return [line for line in self.cmd_log.read_text(encoding="utf-8").splitlines() if line]

    def test_help_displays_all_supported_flags_and_exits_zero(self) -> None:
        for flag in ("-h", "--help"):
            with self.subTest(flag=flag):
                res = subprocess.run(
                    ["bash", str(BOOTSTRAP_SCRIPT), flag],
                    text=True,
                    capture_output=True,
                    check=False,
                )
                self.assertEqual(res.returncode, 0, res.stderr)
                for expected in (
                    "--admin-user <user>",
                    "--ssh-pubkey-file <path>",
                    "--tailscale-up",
                    "--dry-run",
                    "--help",
                ):
                    self.assertIn(expected, res.stdout)

    def test_argument_validation_rejects_bad_flags_and_invalid_admin_users(self) -> None:
        bad_invocations = [
            ["--unknown-flag"],
            ["positional-arg"],
            ["--admin-user"],
            ["--admin-user", ""],
            ["--admin-user", "root"],
            ["--admin-user", " UpperCase"],
            ["--admin-user", "bad/user"],
            ["--admin-user", "-dashstart"],
            ["--ssh-pubkey-file"],
            ["--ssh-pubkey-file", ""],
            ["--ssh-pubkey-file", str(self.root / "missing.pub")],
        ]
        for argv in bad_invocations:
            with self.subTest(argv=argv):
                res = subprocess.run(
                    ["bash", str(BOOTSTRAP_SCRIPT), *argv],
                    text=True,
                    capture_output=True,
                    stdin=subprocess.DEVNULL,
                    check=False,
                )
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("ERROR:", res.stderr)

        invalid_key = self.root / "not-a-pubkey.pub"
        invalid_key.write_text("not-an-openssh-public-key\n", encoding="utf-8")
        res = subprocess.run(
            ["bash", str(BOOTSTRAP_SCRIPT), "--dry-run", "--ssh-pubkey-file", str(invalid_key)],
            text=True,
            capture_output=True,
            stdin=subprocess.DEVNULL,
            check=False,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("no valid OpenSSH public keys", res.stderr)

    def test_non_root_execution_is_rejected_before_any_mutation(self) -> None:
        res = self.run_fixture([], as_root=False)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("must run as root (EUID == 0)", res.stderr)
        self.assertEqual(self.logged_commands(), [])
        self.assertFalse(self.lock_file.exists())
        self.assertTrue(self.cloud_init_sudoers.exists())

        # Also verify real subprocess EUID != 0 rejection without function stubs.
        run_kwargs: dict[str, object] = {
            "text": True,
            "capture_output": True,
            "stdin": subprocess.DEVNULL,
            "check": False,
        }
        if os.geteuid() == 0:
            run_kwargs["user"] = "nobody"
        real_res = subprocess.run(["bash", str(BOOTSTRAP_SCRIPT)], **run_kwargs)
        self.assertNotEqual(real_res.returncode, 0)
        self.assertIn("EUID == 0", real_res.stderr)

    def test_rejects_non_ubuntu_or_ubuntu_older_than_24_04(self) -> None:
        for content, expected_err in [
            ('ID=debian\nVERSION_ID="12"\nVERSION_CODENAME=bookworm\n', "unsupported OS"),
            ('ID=ubuntu\nVERSION_ID="22.04"\nVERSION_CODENAME=jammy\n', "older than 24.04"),
        ]:
            with self.subTest(content=content):
                self.os_release.write_text(content, encoding="utf-8")
                res = self.run_fixture([])
                self.assertNotEqual(res.returncode, 0)
                self.assertIn(expected_err, res.stderr)
                self.assertEqual(self.logged_commands(), [])

    def test_accepts_ubuntu_26_04_and_writes_resolute_deb822_source(self) -> None:
        self.os_release.write_text(
            'ID=ubuntu\nVERSION_ID="26.04"\nVERSION_CODENAME=resolute\n',
            encoding="utf-8",
        )
        res = self.run_fixture([])
        self.assertEqual(res.returncode, 0, res.stderr)
        sources_text = self.tailscale_sources.read_text(encoding="utf-8")
        self.assertIn("Suites: resolute", sources_text)
        self.assertIn(f"Signed-By: {self.tailscale_keyring}", sources_text)

    def test_dry_run_previews_plan_and_mutates_nothing(self) -> None:
        custom_pubkey = self.root / "operator.pub"
        custom_pubkey.write_text(SYNTHETIC_PUBKEY, encoding="utf-8")

        res = self.run_fixture(
            [
                "--dry-run",
                "--admin-user",
                "opsadmin",
                "--ssh-pubkey-file",
                str(custom_pubkey),
                "--tailscale-up",
            ],
            as_root=False,
            missing_packages=("ufw", "curl"),
            tailscale_preinstalled=False,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.logged_commands(), [])
        self.assertFalse(self.lock_file.exists())
        self.assertFalse((self.home_base / "opsadmin").exists())
        self.assertFalse(self.tailscale_sources.exists())
        self.assertFalse(self.tailscale_keyring.exists())
        self.assertTrue(self.cloud_init_sudoers.exists())

        for expected in (
            "[DRY-RUN]",
            "useradd --create-home --shell /bin/bash --groups sudo opsadmin",
            "ufw default deny incoming",
            "ufw default allow outgoing",
            "ufw allow 22/tcp comment 'SSH operator access'",
            "ufw --force enable",
            "systemctl enable --now tailscaled.service",
            "tailscale up --advertise-tags=tag:vps",
            "ssh opsadmin@<tailscale-fqdn>",
            "sudo -k && sudo true",
            "ansible-playbook playbooks/site.yml --limit <host> -K",
        ):
            self.assertIn(expected, res.stdout)

    def test_password_before_nopasswd_removal_safety_invariant(self) -> None:
        # 1. Locked password + non-interactive (no TTY) -> MUST fail closed and preserve 90-cloud-init-users!
        res_headless = self.run_fixture(
            [],
            user_exists_initially=True,
            user_in_sudo_initially=True,
            initial_passwd_status="L",
            has_tty=False,
        )
        self.assertNotEqual(res_headless.returncode, 0)
        self.assertIn("lacks an active password", res_headless.stderr)
        self.assertTrue(
            self.cloud_init_sudoers.exists(),
            "cloud-init NOPASSWD file must NEVER be removed when admin password is not active (P)",
        )
        self.assertIn("NOPASSWD", self.cloud_init_sudoers.read_text(encoding="utf-8"))

        # 2. Locked password + TTY available, but interactive passwd leaves account locked -> MUST still preserve!
        self.cmd_log.write_text("", encoding="utf-8")
        res_still_locked = self.run_fixture(
            [],
            user_exists_initially=True,
            user_in_sudo_initially=True,
            initial_passwd_status="NP",
            passwd_prompt_sets_active=False,
            has_tty=True,
        )
        self.assertNotEqual(res_still_locked.returncode, 0)
        self.assertTrue(self.cloud_init_sudoers.exists())
        self.assertIn("passwd jeremy", self.logged_commands())

        # 3. Active password, but visudo validation fails -> MUST preserve 90-cloud-init-users!
        self.cmd_log.write_text("", encoding="utf-8")
        res_bad_visudo = self.run_fixture(
            [],
            user_exists_initially=True,
            user_in_sudo_initially=True,
            initial_passwd_status="P",
            visudo_ok=False,
        )
        self.assertNotEqual(res_bad_visudo.returncode, 0)
        self.assertTrue(self.cloud_init_sudoers.exists())

        # 4. Locked password + TTY available + interactive passwd succeeds -> removes 90-cloud-init-users cleanly!
        self.cmd_log.write_text("", encoding="utf-8")
        res_ok = self.run_fixture(
            [],
            user_exists_initially=True,
            user_in_sudo_initially=False,
            initial_passwd_status="L",
            passwd_prompt_sets_active=True,
            has_tty=True,
        )
        self.assertEqual(res_ok.returncode, 0, res_ok.stderr)
        cmds = self.logged_commands()
        self.assertIn("usermod -aG sudo jeremy", cmds)
        self.assertIn("passwd jeremy", cmds)
        self.assertFalse(
            self.cloud_init_sudoers.exists(),
            "cloud-init NOPASSWD drop-in should be removed once sudo group, P password, and visudo are verified",
        )

    def test_full_day0_convergence_ufw_sequence_deb822_and_permissions(self) -> None:
        self.sources_dir.mkdir(parents=True, mode=0o755)
        self.tailscale_legacy_list.write_text("deb https://pkgs.tailscale.com/stable/ubuntu noble main\n")

        res = self.run_fixture(
            ["--tailscale-up"],
            user_exists_initially=False,
            initial_passwd_status="P",
            missing_packages=("ufw",),
            tailscale_preinstalled=False,
        )
        self.assertEqual(res.returncode, 0, res.stderr)

        # Verify SSH authorized_keys permissions (0700 dir / 0600 file) and content.
        admin_ssh = self.home_base / "jeremy" / ".ssh"
        admin_keys = admin_ssh / "authorized_keys"
        self.assertTrue(admin_keys.is_file())
        self.assertEqual(admin_ssh.stat().st_mode & 0o777, 0o700)
        self.assertEqual(admin_keys.stat().st_mode & 0o777, 0o600)
        self.assertEqual(admin_keys.read_text(encoding="utf-8"), SYNTHETIC_PUBKEY)

        # Verify exact UFW Day-0 SSH baseline sequence (22/tcp allowed BEFORE --force enable).
        cmds = self.logged_commands()
        ufw_cmds = [c for c in cmds if c.startswith("ufw ")]
        self.assertEqual(
            ufw_cmds,
            [
                "ufw default deny incoming",
                "ufw default allow outgoing",
                "ufw allow 22/tcp comment SSH operator access",
                "ufw --force enable",
            ],
        )

        # Verify scoped deb822 Tailscale APT configuration and 0644 permissions.
        self.assertTrue(self.tailscale_keyring.is_file())
        self.assertEqual(self.tailscale_keyring.stat().st_mode & 0o777, 0o644)
        self.assertTrue(self.tailscale_sources.is_file())
        self.assertEqual(self.tailscale_sources.stat().st_mode & 0o777, 0o644)
        self.assertFalse(self.tailscale_legacy_list.exists())
        self.assertEqual(
            self.tailscale_sources.read_text(encoding="utf-8"),
            "Types: deb\n"
            "URIs: https://pkgs.tailscale.com/stable/ubuntu\n"
            "Suites: noble\n"
            "Components: main\n"
            f"Signed-By: {self.tailscale_keyring}\n",
        )
        self.assertIn("systemctl enable --now tailscaled.service", cmds)
        self.assertIn("tailscale up --advertise-tags=tag:vps", cmds)

        # Verify exact operator handoff checklist output.
        self.assertIn("sudo tailscale up --advertise-tags=tag:vps", res.stdout)
        self.assertIn("ssh jeremy@<tailscale-fqdn>", res.stdout)
        self.assertIn("sudo -k && sudo true", res.stdout)
        self.assertIn("ansible-playbook playbooks/site.yml --limit <host> -K", res.stdout)

    def test_zero_pat_prompts_zero_secret_files_and_zero_legacy_repo_references(self) -> None:
        res = self.run_fixture([])
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertFalse((self.root / "root" / ".secrets").exists())

        for script_path in (BOOTSTRAP_SCRIPT, CHECK_PREREQS_SCRIPT):
            source = script_path.read_text(encoding="utf-8")
            for forbidden in (
                "gh_pat.txt",
                "/root/.secrets",
                "git-credential-vps",
                "jamaynor/vps-operations",
                "jamaynor/vps-services",
                "jamaynor/vps-bootstrap",
                "GitHub PAT",
            ):
                self.assertNotIn(
                    forbidden,
                    source,
                    f"{script_path.name} must not contain legacy secret/checkout reference '{forbidden}'",
                )

    def test_check_prereqs_status_and_interactive_exit(self) -> None:
        for flag in ("--check", "--status", "-c", "--help"):
            with self.subTest(flag=flag):
                res = subprocess.run(
                    ["bash", str(CHECK_PREREQS_SCRIPT), flag],
                    text=True,
                    capture_output=True,
                    stdin=subprocess.DEVNULL,
                    check=False,
                )
                self.assertEqual(res.returncode, 0, res.stderr)

        bad_res = subprocess.run(
            ["bash", str(CHECK_PREREQS_SCRIPT), "--admin-user", "root", "--check"],
            text=True,
            capture_output=True,
            stdin=subprocess.DEVNULL,
            check=False,
        )
        self.assertNotEqual(bad_res.returncode, 0)

        pid, fd = pty.fork()
        if pid == 0:
            os.execv("/bin/bash", ["bash", str(CHECK_PREREQS_SCRIPT)])
        output = b""
        sent = False
        deadline = time.monotonic() + 10
        try:
            while time.monotonic() < deadline:
                if select.select([fd], [], [], 0.1)[0]:
                    try:
                        chunk = os.read(fd, 4096)
                    except OSError:
                        break
                    if not chunk:
                        break
                    output += chunk
                    if b"Select [1-3]" in output and not sent:
                        os.write(fd, b"3\n")
                        sent = True
            else:
                os.kill(pid, 9)
                self.fail("check-prereqs interactive menu timed out")
            _, status = os.waitpid(pid, 0)
            self.assertEqual(os.waitstatus_to_exitcode(status), 0, output.decode(errors="replace"))
        finally:
            os.close(fd)
        self.assertIn(b"Exiting.", output)


if __name__ == "__main__":
    unittest.main()
