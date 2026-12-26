"""Menu bar app tests. Every test points the app at a fake macq; the real queue is never read."""
import json
import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = None
APP = None
BINARY = None


def setUpModule():
    global BUILD, APP, BINARY
    BUILD = tempfile.mkdtemp(prefix="macq-menu-build-")
    subprocess.run(["sh", os.path.join(ROOT, "menubar", "install.sh"), "--build-only", BUILD],
                   check=True)
    APP = os.path.join(BUILD, "macq menu.app")
    BINARY = os.path.join(APP, "Contents", "MacOS", "macq-menu")


def tearDownModule():
    shutil.rmtree(BUILD, ignore_errors=True)


def snap(running=None, waiting=(), outside=(), recent=()):
    return {"version": 1, "generated_at": 50000, "running": running, "waiting": list(waiting),
            "outside": None if outside is None else list(outside), "recent": list(recent)}


def run_job(**over):
    job = {"id": "r" * 32, "project": "Alpha", "argv": ["scripts/ci-local.sh"], "cwd": "/x/alpha",
           "running_seconds": 240, "usual_seconds": 1560, "owner_gone": False}
    job.update(over)
    return job


def wait_job(place, **over):
    job = {"id": "%032d" % place, "place": place, "project": "Alpha",
           "argv": ["scripts/ci-local.sh"], "cwd": "/x/alpha", "starts_in_seconds": None}
    job.update(over)
    return job


def done(outcome, ended_at=45120, ran_seconds=60, **over):
    job = {"id": "d" * 32, "project": "Alpha", "argv": ["scripts/ci-local.sh"], "cwd": "/x/alpha",
           "outcome": outcome, "started_at": ended_at - 60, "ended_at": ended_at,
           "ran_seconds": ran_seconds}
    job.update(over)
    return job


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="macq-menu-test-")
        self.fake = os.path.join(self.tmp, "macq")

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def script(self, body):
        with open(self.fake, "w") as f:
            f.write("#!/bin/sh\n" + body + "\n")
        os.chmod(self.fake, 0o755)

    def app(self, *args):
        env = dict(os.environ, MACQ_BIN=self.fake, TZ="UTC")
        return subprocess.run([BINARY] + list(args), env=env, capture_output=True, text=True,
                              timeout=60)

    def raw(self, text, code=0, args=()):
        data = os.path.join(self.tmp, "status")
        with open(data, "w") as f:
            f.write(text)
        self.script('cat "%s"; exit %d' % (data, code))
        done = self.app("--render", *args)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.splitlines()

    def render(self, status, *args):
        return self.raw(json.dumps(status), args=args)


class Status(Base):
    def test_idle(self):
        out = self.render(snap())
        self.assertEqual(out[:2], ["icon: idle", "title: "])
        self.assertIn("  Nothing running", out)

    def test_running_with_queue(self):
        out = self.render(snap(run_job(), [
            wait_job(1, project="Beta", argv=["swift", "test"], starts_in_seconds=1320),
            wait_job(2)]))
        self.assertEqual(out[:3], ["icon: busy", "title: 22m · 2", "tooltip: about 22m left"])
        self.assertIn("  ci-local.sh · 4m of about 26m", out)
        self.assertIn("  1  Beta · swift test  in 22m [front off]", out)
        self.assertIn("  2  Alpha · ci-local.sh [front]", out)

    def test_unknown_and_overdue(self):
        self.assertIn("title: 4m", self.render(snap(run_job(usual_seconds=None))))
        out = self.render(snap(run_job(running_seconds=1860)))
        self.assertIn("title: 31m", out)
        self.assertIn("  ci-local.sh · 31m so far, usually 26m", out)

    def test_outside_blocks_queue(self):
        out = self.render(snap(waiting=[wait_job(1)],
                               outside=[{"pid": 1, "name": "xcodebuild", "cwd": "/x/driver"}]))
        self.assertIn("title: 1", out)
        self.assertIn("  xcodebuild in driver (queue is waiting on it)", out)

    def test_outside_unknown(self):
        self.assertIn("  could not list processes", self.render(snap(outside=None)))

    def test_program_labels(self):
        for argv, label in [(["env", "A=1", "scripts/ci-local.sh"], "ci-local.sh"),
                            (["bash", "/tmp/x/job3.sh"], "job3.sh"),
                            (["bash", "-c", "echo a\necho b"], "bash"),
                            (["xcodebuild", "-scheme", "A", "build"], "xcodebuild build"),
                            (["python3", "-m", "unittest", "t"], "python3 unittest")]:
            self.assertIn("  %s · 4m of about 26m" % label,
                          self.render(snap(run_job(argv=argv))))

    def test_long_argv_tooltip(self):
        out = self.render(snap(run_job(argv=["bash", "-c", "a\n" * 1000])))
        tips = [line for line in out if line.startswith("    ? ")]
        self.assertLess(len(tips[0]), 400)

    def test_errors(self):
        for text, code, row in [("usage", 2, "Cannot read macq status"),
                                ("{not json", 0, "Cannot read macq status"),
                                ('{"version": 2}', 0, "macq status version 2 is not supported")]:
            out = self.raw(text, code)
            self.assertEqual(out[:2], ["icon: error", "title: "])
            self.assertIn("  " + row, out)
        os.remove(self.fake)
        out = self.app("--render").stdout.splitlines()
        self.assertEqual(out[0], "icon: error")
        self.assertIn("  Cannot run macq at " + self.fake, out)

    def test_recent(self):
        out = self.render(snap(recent=[done("passed"), done("timed_out"), done("brand_new")]
                               + [done("passed")] * 4))
        self.assertIn("  ✓ Alpha · ci-local.sh  1m  12:32", out)
        self.assertEqual(sum(line.startswith(("  ✓", "  ✕", "  –")) for line in out), 5)
        self.assertTrue(any(line.startswith("    ? timed out") for line in out))

    def test_recent_without_a_duration(self):
        out = self.render(snap(recent=[done("cancelled", started_at=None, ran_seconds=None),
                                       done("lost", ran_seconds=None)]))
        self.assertIn("  – Alpha · ci-local.sh  did not run  12:32", out)
        self.assertIn("  ✕ Alpha · ci-local.sh  time unknown  12:32", out)

    def test_failure_mark_until_seen(self):
        status = snap(recent=[done("failed", ended_at=1000)])
        self.assertEqual(self.render(status, "--seen", "999")[0], "icon: failed")
        self.assertEqual(self.render(status, "--seen", "1001")[0], "icon: idle")

    def test_outside_build_is_not_idle(self):
        build = [{"pid": 1, "name": "xcodebuild", "cwd": "/x/driver"}]
        for status in (snap(outside=build), snap(waiting=[wait_job(1)], outside=build)):
            out = self.render(status)
            self.assertEqual(out[0], "icon: busy")
            self.assertEqual(out[2], "tooltip: xcodebuild running outside the queue")

    def test_unknown_outside_is_not_called_nothing(self):
        self.assertEqual(self.render(snap(outside=None))[2], "tooltip: could not list processes")

    def test_labels_stay_one_short_line(self):
        long = "p" * 200
        out = self.render(snap(
            run_job(project="a\nb", argv=["a\nb"]),
            [wait_job(1, argv=["cd x\n" + long]), wait_job(2, argv=["bash", "/x/a\nb.sh"])],
            outside=[{"pid": 1, "name": "xcodebuild", "cwd": "/x/a\n" + long}]))
        self.assertIn("  a b", out)
        self.assertIn("  a b · 4m of about 26m", out)
        self.assertIn("  2  Alpha · a b.sh [front]", out)
        rows = [line for line in out[5:] if not line.startswith("    ? ")]
        self.assertLess(max(map(len, rows)), 110)
        self.assertTrue(all(line == "Running" or line == "Waiting" or line == "Outside the queue"
                            or line.startswith("  ") for line in rows), rows)

    def test_seen_is_the_time_of_the_status_shown(self):
        self.assertIn("as of: 50000", self.render(snap()))


class Actions(Base):
    def act(self, body, *args):
        self.script(body)
        done_run = self.app("--act", *args)
        return done_run.returncode, done_run.stdout.strip()

    def test_action_calls_macq(self):
        for action in ("next", "cancel"):
            self.assertEqual(self.act('echo "$@" > "$0.args"', action, "abc123"), (0, ""))
            with open(self.fake + ".args") as f:
                self.assertEqual(f.read().strip(), action + " abc123")

    def test_refusal_is_reported(self):
        code, out = self.act(
            'echo "macq: abc123 is already running; a running job is never moved" >&2; exit 1',
            "next", "abc123")
        self.assertEqual((code, out),
                         (1, "abc123 is already running; a running job is never moved"))

    def test_missing_macq_is_reported(self):
        done_run = self.app("--act", "cancel", "abc123")
        self.assertEqual((done_run.returncode, done_run.stdout.strip()),
                         (1, "Cannot run macq at " + self.fake))


class Bundle(unittest.TestCase):
    def test_bundle(self):
        with open(os.path.join(APP, "Contents", "Info.plist"), "rb") as f:
            info = plistlib.load(f)
        self.assertTrue(info["LSUIElement"])
        self.assertEqual(info["CFBundleIdentifier"], "io.github.joshuabragge.macq-menu")
        subprocess.run(["codesign", "--verify", APP], check=True)


if __name__ == "__main__":
    unittest.main()
