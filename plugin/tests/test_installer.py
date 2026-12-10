"""scripts/install-plugin.sh against a throwaway HERMES_HOME with stub `hermes` / `tailscale` commands."""
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

import hermes_bootstrap

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "install-plugin.sh"
# Stub hermes: `plugins enable` / `config set platform_toolsets.hermes-app` write once, like the real CLI.
HERMES_STUB = """#!/bin/sh
if [ "$1 $2" = "plugins enable" ] && ! grep -q '^  - hermes-app$' "$HERMES_HOME/config.yaml"; then
  printf 'plugins:\\n  enabled:\\n  - hermes-app\\n' >> "$HERMES_HOME/config.yaml"
fi
if [ "$1 $2 $3" = "config set platform_toolsets.hermes-app" ] && ! grep -q '^  hermes-app:' "$HERMES_HOME/config.yaml"; then
  printf 'platform_toolsets:\\n  hermes-app: %s\\n' "$4" >> "$HERMES_HOME/config.yaml"
fi
if [ "$1 $2" = "config set" ]; then
  echo "$3" >> "$HERMES_HOME/config-sets.log"
  echo "$3=$4" >> "$HERMES_HOME/config-values.log"
fi
if [ "$1 $2 $3" = "config set display.platforms.hermes-app.tool_progress" ] && ! grep -q 'tool_progress' "$HERMES_HOME/config.yaml"; then
  printf 'display:\\n  platforms:\\n    hermes-app:\\n      tool_progress: false\\n' >> "$HERMES_HOME/config.yaml"
fi
"""


class InstallerTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = pathlib.Path(tmp.name) / "hermes"
        self.home.mkdir()
        bin_dir = pathlib.Path(tmp.name) / "bin"
        bin_dir.mkdir()
        for name, body in (("hermes", HERMES_STUB), ("tailscale", "#!/bin/sh\nexit 0\n")):
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        (self.home / "config.yaml").write_text("streaming:\n  enabled: true\n")
        (self.home / ".env").write_text("OTHER=1\n")
        self.env = {**os.environ, "HERMES_HOME": str(self.home), "PATH": f"{bin_dir}:{os.environ['PATH']}",
                    "HPY": sys.executable,
                    "HERMES_APP_APNS_ENV": str(self.home / "no-apns.env"),
                    "HERMES_SRC": str(pathlib.Path(hermes_bootstrap.__file__).parent)}

    def _install(self, *args):
        r = subprocess.run(["bash", str(SCRIPT), *args], env=self.env, capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return r

    def _backups(self):
        return sorted(p.name for p in self.home.glob("*.bak-hermes-app-*"))

    def test_first_run_backs_up_changed_files_with_original_content(self):
        self._install()
        backups = self._backups()
        self.assertEqual(len(backups), 2, backups)
        env_bak = next(self.home.glob(".env.bak-hermes-app-*"))
        self.assertEqual(env_bak.read_text(), "OTHER=1\n")
        cfg_bak = next(self.home.glob("config.yaml.bak-hermes-app-*"))
        self.assertEqual(cfg_bak.read_text(), "streaming:\n  enabled: true\n")
        env = (self.home / ".env").read_text()
        for key in ("HERMES_APP_TOKEN=", "HERMES_APP_PORT=8643", "HERMES_APP_ALLOWED_USERS=owner",
                    "HERMES_APP_HOME_CHANNEL=inbox"):
            self.assertEqual(env.count(key), 1, key)
        self.assertIn("hermes-app:", (self.home / "config.yaml").read_text())
        self.assertTrue((self.home / "plugins" / "hermes-app" / "plugin.yaml").exists())

    def test_apns_keys_added_from_env_file_once(self):
        apns = self.home / "apns.env"
        apns.write_text("APNS_KEY_ID=ABC123\nAPNS_TEAM_ID=TEAM42\nAPNS_KEY_PATH=/keys/AuthKey_ABC123.p8\n")
        self.env["HERMES_APP_APNS_ENV"] = str(apns)
        self._install()
        self._install()
        env = (self.home / ".env").read_text()
        for key in ("HERMES_APP_APNS_KEY_ID=ABC123", "HERMES_APP_APNS_TEAM_ID=TEAM42",
                    "HERMES_APP_APNS_KEY_PATH=/keys/AuthKey_ABC123.p8"):
            self.assertEqual(env.count(key), 1, key)

    def test_no_apns_env_file_adds_no_apns_keys(self):
        self._install()
        self.assertNotIn("HERMES_APP_APNS_", (self.home / ".env").read_text())

    def test_install_sets_tool_progress_off(self):
        self._install()
        cfg = (self.home / "config.yaml").read_text()
        self.assertEqual(cfg.count("tool_progress:"), 1)
        self.assertIn("hermes-app:\n      tool_progress: false", cfg)
        keys = (self.home / "config-sets.log").read_text().split()
        self.assertIn("display.platforms.hermes-app.tool_progress", keys)
        self.assertNotIn("display.tool_progress", keys)  # only the hermes-app scope; the global setting is left alone

    def test_install_hides_core_reasoning_for_hermes_app_only(self):
        self._install()
        values = (self.home / "config-values.log").read_text().split()
        self.assertIn("display.platforms.hermes-app.show_reasoning=false", values)
        self.assertNotIn("display.show_reasoning", [v.split("=")[0] for v in values])

    def test_install_reasoning_flag_only_with_option(self):
        self._install()
        self.assertNotIn("plugins.stream_reasoning_deltas", (self.home / "config-sets.log").read_text())
        (self.home / "config-sets.log").unlink()
        self._install("--stream-reasoning")
        self.assertIn("plugins.stream_reasoning_deltas=true", (self.home / "config-values.log").read_text().split())
        self._install("--stream-reasoning")  # idempotent: a re-run sets the same value again
        r = subprocess.run(["bash", str(SCRIPT), "--bogus"], env=self.env, capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)

    def test_noop_rerun_creates_no_backup_and_changes_nothing(self):
        self._install()
        before = self._backups()
        snapshot = {n: (self.home / n).read_bytes() for n in ("config.yaml", ".env")}
        self._install()
        self.assertEqual(self._backups(), before)
        self.assertEqual({n: (self.home / n).read_bytes() for n in snapshot}, snapshot)

    def test_only_the_changed_file_is_backed_up(self):
        self._install()
        before = set(self._backups())
        env = (self.home / ".env").read_text().replace("HERMES_APP_PORT=8643\n", "")
        (self.home / ".env").write_text(env)
        self._install()
        new = set(self._backups()) - before
        self.assertEqual(len(new), 1, new)
        self.assertTrue(next(iter(new)).startswith(".env.bak-hermes-app-"))


if __name__ == "__main__":
    unittest.main()
