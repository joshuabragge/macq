"""release.sh tests. Nothing here uses a real certificate, keychain or Apple's service.

The unsigned image is really built and mounted. The signed path runs against stand-ins for
the signing tools and the compiler, to check what is asked of them and in what order.
"""
import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CERT = "0" * 39 + "1"  # not a real certificate: even the real codesign could do nothing with it

STAND_INS = {
    "security": """
i=0; while [ $i -lt "${FAKE_CERTS:-1}" ]; do i=$((i+1))
  echo "  $i) %s$i \\"Developer ID Application: Test (0000000000)\\""; done""" % ("0" * 39),
    "codesign": "",
    "spctl": "",
    "git": '[ "${FAKE_DIRTY:-}" = 1 ] && exit 1',
    "xcrun": """
case "$1 $2" in
  "notarytool history") [ "${FAKE_LOGIN:-}" = bad ] && exit 1 ;;
  "notarytool submit") echo "  id: 1234"; echo "  status: ${FAKE_VERDICT:-Accepted}" ;;
  "stapler "*) ;;
  *) exec /usr/bin/xcrun "$@" ;;
esac""",
    "swiftc": 'while [ $# -gt 0 ]; do [ "$1" = -o ] && : > "$2"; shift; done',
    "lipo": 'while [ $# -gt 0 ]; do [ "$1" = -output ] && : > "$2"; shift; done',
}


def stand_in_env(folder, **extra):
    """An environment in which the tools above only write down how they were called."""
    log = os.path.join(folder, "calls")
    for name, body in STAND_INS.items():
        path = os.path.join(folder, name)
        with open(path, "w") as f:
            f.write(f'#!/bin/sh\necho "{name} $*" >> "{log}"\n{body}\nexit 0\n')
        os.chmod(path, 0o755)
    env = dict(os.environ, PATH=folder + os.pathsep + os.environ["PATH"],
               NOTARY_PROFILE="macq-test-none", **extra)
    env.pop("SIGN_IDENTITY", None)
    return env


def release(args, env=None):
    return subprocess.run(["sh", os.path.join(ROOT, "release.sh"), *args], env=env,
                          capture_output=True, text=True, timeout=900)


class SignedRelease(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="macq-release-test-")
        self.out = os.path.join(self.tmp, "out")

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def release(self, *args, **fakes):
        done = release(args or ("--out", self.out, "9.9.9"), stand_in_env(self.tmp, **fakes))
        with open(os.path.join(self.tmp, "calls"), "a+") as f:
            f.seek(0)
            self.calls = f.read().splitlines()
        return done

    def position(self, *words):
        """Where the one call that has all these words comes."""
        found = [i for i, call in enumerate(self.calls) if all(w in call for w in words)]
        self.assertEqual(len(found), 1, (words, self.calls))
        return found[0]

    def assert_nothing_signed(self, done):
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertEqual([c for c in self.calls if c.startswith("codesign")], [])
        self.assertFalse(os.path.exists(self.out) and os.listdir(self.out))

    def test_signs_inside_out_then_notarizes_and_staples(self):
        done = self.release()
        self.assertEqual(done.returncode, 0, done.stderr)
        inner = self.position("codesign", CERT, "--options runtime", "--timestamp",
                              "--entitlements", "Contents/Resources/macq")
        self.assertTrue(self.calls[inner].endswith("Contents/Resources/macq"))
        signing = {c.rsplit("/", 1)[-1]: i for i, c in enumerate(self.calls)
                   if c.startswith("codesign --force") and CERT in c}
        outer, image = signing["macq menu.app"], signing["macq-9.9.9.dmg"]
        submit = self.position("notarytool submit", "--keychain-profile macq-test-none", "--wait")
        staple = self.position("stapler staple", ".dmg")
        self.assertEqual([inner, outer, image, submit, staple],
                         sorted([inner, outer, image, submit, staple]))
        self.assertIn("--timestamp", self.calls[outer])
        self.assertIn("--options runtime", self.calls[outer])
        self.assertEqual(os.listdir(self.out), ["macq-9.9.9.dmg"])

    def test_a_rejected_submission_fails_and_leaves_no_image(self):
        done = self.release(FAKE_VERDICT="Invalid")
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("notarytool log", done.stderr)
        self.assertFalse(any("stapler staple" in c for c in self.calls))
        self.assertFalse(os.path.exists(self.out) and os.listdir(self.out))

    def test_a_login_apple_refuses_stops_before_anything_is_signed(self):
        done = self.release(FAKE_LOGIN="bad")
        self.assert_nothing_signed(done)
        self.assertIn("store-credentials", done.stderr)

    def test_uncommitted_changes_are_not_released(self):
        done = self.release(FAKE_DIRTY="1")
        self.assert_nothing_signed(done)
        self.assertIn("commit", done.stderr)

    def test_needs_exactly_one_certificate(self):
        for count in ("0", "2"):
            done = self.release(FAKE_CERTS=count)
            self.assert_nothing_signed(done)
            self.assertIn("SIGN_IDENTITY", done.stderr)

    def test_bad_arguments_do_nothing(self):
        for args in (["--out", self.out], ["one"], ["1.0", "2.0"], ["--unsigned"], ["--bogus", "1.0"]):
            done = self.release(*args)
            self.assertEqual(done.returncode, 2, (args, done.stderr))
            self.assertIn("usage:", done.stderr)
            self.assertEqual(self.calls, [])


class UnsignedImage(unittest.TestCase):
    """A real build, as released but signed ad hoc."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = os.path.realpath(tempfile.mkdtemp(prefix="macq-release-image-"))
        cls.mount = os.path.join(cls.tmp, "mount")
        cls.addClassCleanup(shutil.rmtree, cls.tmp, ignore_errors=True)
        done = release(["--unsigned", "--out", cls.tmp, "9.9.9"])
        if done.returncode:
            raise AssertionError(done.stdout + done.stderr)
        image = os.path.join(cls.tmp, "macq-9.9.9-unsigned.dmg")
        subprocess.run(["hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", cls.mount,
                        image], check=True, capture_output=True)
        cls.addClassCleanup(subprocess.run, ["hdiutil", "detach", "-force", cls.mount],
                            capture_output=True)  # before the folder goes
        cls.app = os.path.join(cls.mount, "macq menu.app")
        cls.menu = os.path.join(cls.app, "Contents", "MacOS", "macq-menu")
        cls.macq = os.path.join(cls.app, "Contents", "Resources", "macq")

    def test_holds_the_app_and_a_way_to_applications(self):
        self.assertEqual(os.readlink(os.path.join(self.mount, "Applications")), "/Applications")
        self.assertEqual(sorted(n for n in os.listdir(self.mount) if not n.startswith(".")),
                         ["Applications", "macq menu.app"])

    def test_has_the_version_and_an_icon(self):
        with open(os.path.join(self.app, "Contents", "Info.plist"), "rb") as f:
            info = plistlib.load(f)
        self.assertEqual((info["CFBundleShortVersionString"], info["CFBundleVersion"]),
                         ("9.9.9", "9.9.9"))
        icon = os.path.join(self.app, "Contents", "Resources", info["CFBundleIconFile"] + ".icns")
        with open(icon, "rb") as f:
            self.assertEqual(f.read(4), b"icns")

    def test_runs_on_both_kinds_of_mac(self):
        for binary in (self.menu, self.macq):
            done = subprocess.run(["lipo", "-archs", binary], capture_output=True, text=True,
                                  check=True)
            self.assertEqual(sorted(done.stdout.split()), ["arm64", "x86_64"], binary)

    def test_signed_for_the_hardened_runtime(self):
        subprocess.run(["codesign", "--verify", "--deep", "--strict", self.app], check=True)
        for binary in (self.app, self.macq):
            done = subprocess.run(["codesign", "-dv", binary], capture_output=True, text=True,
                                  check=True)
            self.assertRegex(done.stderr, r"flags=0x\w+\([\w,-]*runtime")

    def test_the_commands_it_runs_get_the_whole_environment(self):
        # the hardened runtime drops DYLD_ variables unless told otherwise
        source = os.path.join(self.tmp, "show.c")
        show = os.path.join(self.tmp, "show")
        with open(source, "w") as f:
            f.write('#include <stdio.h>\n#include <stdlib.h>\n'
                    'int main(void) { char *v = getenv("DYLD_LIBRARY_PATH");'
                    ' puts(v ? v : "gone"); return 0; }\n')
        subprocess.run(["cc", "-o", show, source], check=True)
        env = dict(os.environ, MACQ_HOME=os.path.join(self.tmp, "queue"),
                   MACQ_WATCH="macqtest-none", DYLD_LIBRARY_PATH="/macqtest/lib")
        env.pop("MACQ_JOB", None)
        done = subprocess.run([self.macq, "run", "--", show], env=env, cwd=self.tmp,
                              capture_output=True, text=True, timeout=120)
        self.assertEqual(done.stdout.strip(), "/macqtest/lib", done.stderr)


if __name__ == "__main__":
    unittest.main()
