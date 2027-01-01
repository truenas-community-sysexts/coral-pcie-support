"""Run restore.sh with simulated kernel modules and no access to host commands."""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

RESTORE = Path(__file__).resolve().parents[1] / "scripts" / "restore.sh"
PERMANENT = "gasket 135168 0 [permanent], Live 0x0 (OE)"


class RestoreTests(unittest.TestCase):
    def restore(self, modules, *args, fail_unload="", lsmod=None):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Only these two external commands are needed. In particular, never
            # let the test invoke the host's rm, rmmod, systemd-sysext or midclt.
            for name in ("awk", "dirname"):
                (root / name).symlink_to(shutil.which(name))
            (root / "modules").write_text(modules + "\n")
            (root / "pool/.config/coral").mkdir(parents=True)
            script = RESTORE.read_text().replace("/proc/modules", "modules")
            script = script.replace("/mnt/*/", "./*/").replace("/run/extensions/", "./extensions/")
            (root / "restore.sh").write_text(script)
            (root / "coral-lib.sh").write_text("""
lsmod() { echo "$LSMOD"; }
rmmod() { echo "rmmod $*"; [ "$1" != "$FAIL_UNLOAD" ]; }
rm() { echo "rm $*"; }
systemd-sysext() { echo "sysext $*"; }
coral_init_script_lookup() { echo '5|coral-preinit'; }
midclt() { echo "midclt $*"; }
""")
            return subprocess.run(
                [shutil.which("bash"), "restore.sh", *args], cwd=root,
                env={"PATH": tmp, "LSMOD": modules if lsmod is None else lsmod,
                     "FAIL_UNLOAD": fail_unload},
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=10)

    def test_permanent_gasket_finishes_cleanup_without_force(self):
        result = self.restore("apex 32768 0 - Live 0x0\n" + PERMANENT, fail_unload="gasket")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("rmmod apex", result.stdout)
        self.assertNotIn("rmmod gasket", result.stdout)
        self.assertIn("rm -f ./extensions/coral.raw", result.stdout)
        self.assertIn("sysext unmerge", result.stdout)
        self.assertIn("midclt call initshutdownscript.delete 5", result.stdout)
        self.assertIn("rm -rf ./pool/.config/coral", result.stdout)
        self.assertIn("A REBOOT IS REQUIRED", result.stdout)
        self.assertNotIn("still in use", result.stdout)

    def test_ordinary_modules_unload_in_order_without_reboot(self):
        result = self.restore("apex 32768 0 - Live 0x0\ngasket 135168 0 - Live 0x0")
        self.assertEqual(result.returncode, 0, result.stdout)
        calls = [line for line in result.stdout.splitlines() if line.startswith("rmmod ")]
        self.assertEqual(calls, ["rmmod apex", "rmmod gasket"])
        self.assertNotIn("REBOOT", result.stdout)

    def test_busy_modules_block_cleanup(self):
        for modules in ("apex 32768 1 - Live 0x0\n" + PERMANENT,
                        "gasket 135168 1 other,[permanent], Live 0x0"):
            with self.subTest(modules=modules):
                result = self.restore(modules)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn("Refusing to remove", result.stdout)
                self.assertNotIn("sysext unmerge", result.stdout)

    def test_force_still_allows_cleanup_of_busy_gasket(self):
        result = self.restore("gasket 135168 1 other,[permanent], Live 0x0", "--force")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertNotIn("rmmod gasket", result.stdout)
        self.assertIn("sysext unmerge", result.stdout)
        self.assertIn("A REBOOT IS REQUIRED", result.stdout)

    def test_only_live_unused_permanent_gasket_can_skip_a_failed_unload(self):
        # The reference count can change between lsmod and reading /proc/modules.
        for record in ("gasket 135168 1 [permanent], Live 0x0",
                       "gasket 135168 0 [permanent], Loading 0x0",
                       "gasket 135168 0 - Live 0x0", ""):
            with self.subTest(record=record):
                result = self.restore(record, lsmod="gasket 135168 0", fail_unload="gasket")
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn("Cannot unload module", result.stdout)
                self.assertNotIn("sysext unmerge", result.stdout)
