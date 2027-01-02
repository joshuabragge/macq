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
        self.assertIn("summary: Idle", out)
        self.assertIn("Queue is clear", out)
        self.assertIn("glyph: 0.00 0", out)

    def test_running_with_queue(self):
        out = self.render(snap(run_job(), [
            wait_job(1, project="Beta", argv=["swift", "test"], starts_in_seconds=1320),
            wait_job(2)]))
        self.assertEqual(out[:3], ["icon: busy", "title: 22m · 2", "tooltip: about 22m left"])
        self.assertIn("  alpha  ·  22m left, usually", out)
        self.assertIn("  Alpha · ci-local.sh", out)
        self.assertIn("  4m so far · usual run 26m", out)
        self.assertIn("glyph: 0.15 2", out)
        self.assertIn("  1  alpha — Beta · swift test  14:15  in 22m [front off]", out)
        self.assertIn("  2  alpha — Alpha · ci-local.sh [front]", out)

    def test_rows_are_named_for_their_worktree(self):
        out = self.render(snap(
            run_job(cwd="/r/app/.claude/worktrees/store-shots"),
            [wait_job(1, cwd="/r/app/.claude/worktrees/paywall/ios"), wait_job(2, cwd=None)]))
        self.assertIn("  store-shots  ·  22m left, usually", out)
        self.assertIn("  1  paywall — Alpha · ci-local.sh [front off]", out)
        self.assertIn("  2  Alpha — Alpha · ci-local.sh [front]", out)

    def test_summary_says_when_the_last_job_starts(self):
        out = self.render(snap(run_job(), [wait_job(1, starts_in_seconds=60),
                                           wait_job(2, starts_in_seconds=1320)]))
        self.assertIn("summary: Last starts about 14:15", out)
        out = self.render(snap(run_job(), [wait_job(1)]))
        self.assertIn("summary: 1 waiting", out)
        self.assertIn("summary: Running", self.render(snap(run_job())))

    def test_unknown_and_overdue(self):
        out = self.render(snap(run_job(usual_seconds=None)))
        self.assertIn("title: 4m", out)
        self.assertIn("  alpha  ·  4m so far", out)
        out = self.render(snap(run_job(running_seconds=1860)))
        self.assertIn("title: 31m+", out)
        self.assertIn("  alpha  ·  31m so far", out)
        self.assertIn("  past the usual time · usual run 26m", out)
        self.assertIn("glyph: 1.00 0", out)

    def several(self, *jobs):
        status = snap(jobs[0])
        status["running_all"] = list(jobs)
        return self.render(status)

    def test_every_running_job_has_a_card_in_start_order(self):
        out = self.several(
            run_job(cwd="/x/first", using=[{"label": "sim", "choice": "iPhone 16"}]),
            run_job(id="s" * 32, cwd="/x/second", running_seconds=60, usual_seconds=600))
        first = out.index("  first  ·  22m left, usually")
        self.assertLess(first, out.index("  second  ·  9m left, usually"))
        self.assertIn("  Alpha · ci-local.sh · sim=iPhone 16", out)
        self.assertIn("summary: 2 running", out)

    def test_the_menu_bar_follows_the_job_closest_to_finishing(self):
        slow, quick = run_job(), run_job(id="s" * 32, running_seconds=60, usual_seconds=120)
        unknown = run_job(id="u" * 32, usual_seconds=None)
        late = run_job(id="l" * 32, running_seconds=130, usual_seconds=120)
        out = self.several(unknown, slow, quick)
        self.assertEqual(out[1], "title: 1m")
        self.assertIn("glyph: 0.50 0", out)
        out = self.several(quick, late)
        self.assertEqual(out[1], "title: 2m+")
        self.assertIn("glyph: 1.00 0", out)

    def test_outside_blocks_queue(self):
        out = self.render(snap(waiting=[wait_job(1)],
                               outside=[{"pid": 1, "name": "xcodebuild", "cwd": "/x/driver"}]))
        self.assertIn("title: 1", out)
        self.assertIn("Notice: Waiting on xcodebuild", out)
        self.assertIn("  Started without macq in driver. 1 job starts when it ends.", out)

    def test_outside_beside_a_running_job_is_listed(self):
        out = self.render(snap(run_job(),
                               outside=[{"pid": 1, "name": "xcodebuild", "cwd": "/x/driver"}]))
        self.assertIn("Outside the queue", out)
        self.assertIn("  xcodebuild in driver", out)

    def test_outside_unknown(self):
        out = self.render(snap(outside=None))
        self.assertIn("Notice: Could not list processes", out)
        self.assertNotIn("Queue is clear", out)

    def test_program_labels(self):
        for argv, label in [(["env", "A=1", "scripts/ci-local.sh"], "ci-local.sh"),
                            (["bash", "/tmp/x/job3.sh"], "job3.sh"),
                            (["bash", "-c", "echo a\necho b"], "bash"),
                            (["xcodebuild", "-scheme", "A", "build"], "xcodebuild build"),
                            (["python3", "-m", "unittest", "t"], "python3 unittest")]:
            self.assertIn("  Alpha · %s" % label, self.render(snap(run_job(argv=argv))))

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
            self.assertIn("Notice: " + row, out)
            self.assertNotIn("Queue is clear", out)
        os.remove(self.fake)
        out = self.app("--render").stdout.splitlines()
        self.assertEqual(out[0], "icon: error")
        self.assertIn("Notice: Cannot run macq at " + self.fake, out)

    def test_recent_shows_three(self):
        out = self.render(snap(recent=[done("passed"), done("timed_out"), done("brand_new")]
                               + [done("passed")] * 4), "--seen", "99999")
        self.assertIn("  ✓ alpha — Alpha  1m · 12:32", out)
        self.assertIn("  ✕ alpha — Alpha  timed out · 12:32", out)
        self.assertIn("  – alpha — Alpha  brand new · 12:32", out)
        self.assertEqual(sum(line.startswith(("  ✓", "  ✕", "  –")) for line in out), 3)

    def test_an_unseen_failure_is_never_pushed_off(self):
        status = snap(recent=[done("passed")] * 4 + [done("failed", project="Zed")])
        out = self.render(status, "--seen", "0")
        self.assertIn("  ✕ alpha — Zed  failed · 12:32", out)
        self.assertEqual(sum(line.startswith(("  ✓", "  ✕")) for line in out), 3)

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
            run_job(project="a\nb", argv=["a\nb"], cwd="/x/" + long),
            [wait_job(1, argv=["cd x\n" + long]), wait_job(2, argv=["bash", "/x/a\nb.sh"])],
            outside=[{"pid": 1, "name": "xcodebuild", "cwd": "/x/a\n" + long}]))
        self.assertIn("  a b · a b", out)
        self.assertIn("  2  alpha — Alpha · a b.sh [front]", out)
        rows = [line for line in out[6:] if not line.startswith("    ? ")]
        self.assertLess(max(map(len, rows)), 120)

    def test_an_old_status_says_when_it_was_read(self):
        def header(now):
            return [line for line in self.render(snap(), "--now", str(now))
                    if line.startswith("header: ")]
        self.assertEqual(header(50020), [])  # two checks apart is normal
        self.assertEqual(header(50021), ["header: Checked 13:53"])

    def test_seen_is_the_time_of_the_status_shown(self):
        self.assertIn("as of: 50000", self.render(snap()))


class Announcements(Base):
    """Which results get a banner. `through` is the end time of the newest result already handled."""

    def announce(self, recent, choice, through=None):
        data = os.path.join(self.tmp, "status")
        with open(data, "w") as f:
            json.dump(snap(recent=recent), f)
        self.script('cat "%s"' % data)
        args = ["--announce", choice] + ([] if through is None else [str(through)])
        done_run = self.app(*args)
        self.assertEqual(done_run.returncode, 0, done_run.stderr)
        lines = done_run.stdout.splitlines()
        return lines[1:], int(lines[0].split()[1])

    def test_every_new_result_gets_a_banner_oldest_first(self):
        recent = [done("failed", 3000, cwd="/x/c"), done("lost", 2000, cwd="/x/b"),
                  done("timed_out", 1000, cwd="/x/a")]  # newest first, as macq sends them
        banners, through = self.announce(recent, "failures", 500)
        self.assertEqual([b.split(" | ")[0] for b in banners],
                         ["a: timed out", "b: lost", "c: failed"])
        self.assertEqual(through, 3000)

    def test_all_includes_failures(self):
        recent = [done("passed", 2000), done("failed", 1000)]
        banners, _ = self.announce(recent, "all", 500)
        self.assertEqual([b.split(" | ")[0] for b in banners], ["alpha: failed", "alpha: passed"])

    def test_failures_leaves_out_the_rest(self):
        recent = [done("passed", 3000), done("cancelled", 2000), done("failed", 1000)]
        banners, _ = self.announce(recent, "failures", 500)
        self.assertEqual([b.split(" | ")[0] for b in banners], ["alpha: failed"])

    def test_a_result_the_choice_left_out_is_not_announced_later(self):
        recent = [done("passed", 2000)]
        banners, through = self.announce(recent, "failures", 500)
        self.assertEqual((banners, through), ([], 2000))
        self.assertEqual(self.announce(recent, "all", through), ([], 2000))

    def test_off_says_nothing_but_keeps_up(self):
        self.assertEqual(self.announce([done("failed", 2000)], "off", 500), ([], 2000))

    def test_the_first_look_is_silent(self):
        recent = [done("failed", 2000), done("passed", 1000)]
        self.assertEqual(self.announce(recent, "all"), ([], 2000))
        self.assertEqual(self.announce([], "all"), ([], 0))

    def test_an_older_status_does_not_move_the_mark_back(self):
        self.assertEqual(self.announce([done("failed", 2000)], "all", 2500), ([], 2500))

    def test_banner_text_is_the_panel_names_not_the_command(self):
        job = done("failed", 1000, cwd="/r/app/.claude/worktrees/paywall", project="App",
                   argv=["xcodebuild", "-scheme", "Secret", "test"])
        banners, _ = self.announce([job], "failures", 500)
        self.assertEqual(banners, ["paywall: failed | App · xcodebuild test | sound"])

    def test_only_failures_make_a_sound(self):
        banners, _ = self.announce([done("passed", 1000)], "all", 500)
        self.assertEqual(banners, ["alpha: passed | Alpha · ci-local.sh | silent"])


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


class CommandLineTool(unittest.TestCase):
    """Install Command Line Tool, against a made-up home folder."""

    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp(prefix="macq-menu-home-"))
        self.link = os.path.join(self.home, ".local", "bin", "macq")
        app = os.path.join(self.home, "Applications", "macq menu.app")
        shutil.copytree(APP, app, symlinks=True)
        self.binary = os.path.join(app, "Contents", "MacOS", "macq-menu")
        self.bundled = os.path.join(app, "Contents", "Resources", "macq")

    def tearDown(self):
        shutil.rmtree(self.home)

    def install(self, *args, binary=None):
        env = dict(os.environ, HOME=self.home)
        env.pop("MACQ_BIN", None)
        done_run = subprocess.run([binary or self.binary, "--install-cli", *args], env=env,
                                  capture_output=True, text=True, timeout=60)
        return done_run.returncode, done_run.stdout.strip()

    def occupy(self):
        os.makedirs(os.path.dirname(self.link))
        with open(self.link, "w") as f:
            f.write("someone else's")

    def test_links_to_the_copy_inside_the_app(self):
        self.assertEqual(self.install()[0], 0)
        self.assertEqual(os.readlink(self.link), self.bundled)
        self.assertEqual(self.install()[0], 0)  # again changes nothing

    def test_asks_before_replacing_what_is_there(self):
        self.occupy()
        code, out = self.install()
        self.assertEqual(code, 3, out)
        with open(self.link) as f:
            self.assertEqual(f.read(), "someone else's")
        self.assertEqual(self.install("--replace")[0], 0)
        self.assertEqual(os.readlink(self.link), self.bundled)

    def test_never_replaces_a_folder(self):
        os.makedirs(self.link)
        code, out = self.install("--replace")
        self.assertEqual(code, 1, out)
        self.assertTrue(os.path.isdir(self.link))

    def test_refuses_from_outside_the_applications_folder(self):
        code, out = self.install(binary=BINARY)  # as when run from the disk image
        self.assertEqual(code, 1)
        self.assertIn("Applications", out)
        self.assertFalse(os.path.lexists(self.link))

    def test_the_app_reads_the_queue_with_its_own_macq(self):
        env = dict(os.environ, HOME=self.home, MACQ_HOME=os.path.join(self.home, "queue"),
                   MACQ_WATCH="macqtest-none")
        env.pop("MACQ_BIN", None)
        done_run = subprocess.run([self.binary, "--render"], env=env, capture_output=True,
                                  text=True, timeout=60)
        self.assertIn("Queue is clear", done_run.stdout)

    def test_agent_instructions(self):
        done_run = subprocess.run([BINARY, "--agent-instructions"], capture_output=True,
                                  text=True, timeout=60)
        self.assertEqual(done_run.returncode, 0)
        self.assertIn("macq run -- <command>", done_run.stdout)
        with open(os.path.join(ROOT, "README.md")) as f:
            readme = " ".join(f.read().replace("\n> ", " ").split())
        self.assertIn(" ".join(done_run.stdout.split()), readme)


class Bundle(unittest.TestCase):
    def test_bundle(self):
        with open(os.path.join(APP, "Contents", "Info.plist"), "rb") as f:
            info = plistlib.load(f)
        self.assertTrue(info["LSUIElement"])
        self.assertEqual(info["CFBundleIdentifier"], "io.github.joshuabragge.macq-menu")
        subprocess.run(["codesign", "--verify", "--deep", "--strict", APP], check=True)
        bundled = os.path.join(APP, "Contents", "Resources", "macq")
        subprocess.run([bundled, "--help"], check=True, capture_output=True)


if __name__ == "__main__":
    unittest.main()
