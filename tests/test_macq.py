"""macq tests. Fake jobs only; nothing here builds or tests real code.

Every test uses its own MACQ_HOME and watches a made-up process name, so the
real queue and real builds on the machine are neither touched nor waited for.
"""
import importlib.machinery
import importlib.util
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "macq")
FAKE = "macqtest-builder-%d" % os.getpid()  # stands in for an outside build; unique per test process


def load_module():
    loader = importlib.machinery.SourceFileLoader("macq_mod", SCRIPT)
    spec = importlib.util.spec_from_loader("macq_mod", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


def wait_for(predicate, timeout=30, what="condition"):
    deadline = time.time() + timeout
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.02)
    raise AssertionError("timed out waiting for " + what)


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="macq-test-")
        self.home = os.path.join(self.tmp, "home")
        self.work = os.path.join(self.tmp, "proj")
        os.mkdir(self.work)
        self.env = dict(os.environ, MACQ_HOME=self.home, MACQ_POLL="0.05", MACQ_WATCH=FAKE)
        self.env.pop("MACQ_JOB", None)
        self.procs = []

    def tearDown(self):
        for p in self.procs:  # only processes this test started
            if p.poll() is None:
                p.kill()
            p.wait()
            for stream in (p.stdout, p.stderr):
                if stream:
                    stream.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def start(self, args, cwd=None, env=None, **kw):
        p = subprocess.Popen(
            [sys.executable, SCRIPT] + args, cwd=cwd or self.work, env=env or self.env,
            stdout=kw.pop("stdout", subprocess.PIPE), stderr=kw.pop("stderr", subprocess.PIPE),
            text=True, **kw)
        self.procs.append(p)
        return p

    def run_job(self, *cmd, **kw):
        return self.start(["run", "--"] + list(cmd), **kw)

    def finish(self, p, timeout=60):
        out, err = p.communicate(timeout=timeout)
        return p.returncode, out, err

    def status(self):
        rc, out, err = self.finish(self.start(["status"]))
        self.assertEqual(rc, 0, err)
        return out

    def state(self):
        try:
            with open(os.path.join(self.home, "state.json")) as f:
                return json.load(f)
        except FileNotFoundError:
            return {"jobs": [], "history": {}}

    def running(self):
        return [j for j in self.state()["jobs"] if j["status"] == "running"]

    def gate(self, name="gate"):
        """A job body that runs until the test creates the gate file."""
        path = os.path.join(self.tmp, name)
        return path, ["sh", "-c",
                      f"while [ ! -e '{path}' ] && [ -d '{self.tmp}' ]; do sleep 0.02; done"]

    def open_gate(self, path):
        open(path, "w").close()

    def hold_slot(self):
        path, cmd = self.gate("hold")
        p = self.run_job(*cmd)
        wait_for(self.running, what="holder running")
        return path, p

    def outside(self, seconds="30"):
        p = subprocess.Popen([FAKE, seconds], executable="/bin/sleep")
        self.procs.append(p)
        return p


class Running(Base):
    def test_returns_exit_code_output_and_runs_in_caller_directory(self):
        rc, out, _ = self.finish(self.run_job("sh", "-c", "pwd -P; exit 7"))
        self.assertEqual(rc, 7)
        self.assertEqual(out.strip(), os.path.realpath(self.work))

    def test_failing_command_leaves_queue_empty_and_records_no_duration(self):
        rc, _, _ = self.finish(self.run_job("false"))
        self.assertEqual(rc, 1)
        self.assertEqual(self.state()["jobs"], [])
        self.assertEqual(self.state()["history"], {})

    def test_missing_command_is_127_and_frees_the_slot(self):
        rc, _, err = self.finish(self.run_job("macqtest-no-such-command"))
        self.assertEqual(rc, 127)
        self.assertIn("macqtest-no-such-command", err)
        self.assertEqual(self.state()["jobs"], [])

    def test_command_killed_by_signal_is_128_plus_signal(self):
        rc, _, _ = self.finish(self.run_job("sh", "-c", "kill -TERM $$"))
        self.assertEqual(rc, 128 + signal.SIGTERM)

    def test_nested_run_inside_a_job_does_not_deadlock(self):
        rc, out, err = self.finish(self.run_job(
            sys.executable, SCRIPT, "run", "--", "echo", "inner"), timeout=20)
        self.assertEqual(rc, 0, err)
        self.assertEqual(out.strip(), "inner")

    def test_stale_job_variable_does_not_skip_the_queue(self):
        gate, holder = self.hold_slot()
        p = self.run_job("true", env=dict(self.env, MACQ_JOB="not-the-running-job"))
        time.sleep(0.5)
        self.assertIsNone(p.poll())
        self.open_gate(gate)
        self.assertEqual(self.finish(p)[0], 0)

    def test_usage_without_double_dash(self):
        rc, _, err = self.finish(self.start(["run", "true"]))
        self.assertEqual(rc, 2)
        self.assertIn("run -- ", err)


    def test_nested_command_gets_default_sigpipe(self):
        rc, out, err = self.finish(self.run_job(
            sys.executable, SCRIPT, "run", "--", "sh", "-c", "yes | head -n 1"), timeout=20)
        self.assertEqual(rc, 0, err)
        self.assertNotIn("Broken pipe", err)

    def test_history_drops_the_least_recently_used_command(self):
        m = load_module()
        history = {}
        for i in range(m.MAX_COMMANDS):
            m.record(history, str(i), 1)
        m.record(history, "0", 2)
        m.record(history, "new", 3)
        self.assertEqual(len(history), m.MAX_COMMANDS)
        self.assertEqual(history["0"], [1, 2])
        self.assertNotIn("1", history)


class Ordering(Base):
    def setUp(self):
        super().setUp()
        self.env["MACQ_POLL"] = "0.2"  # 20 waiters polling faster than this only fight for the lock

    def test_twenty_joining_together_get_unique_places_in_strict_order(self):
        gate, holder = self.hold_slot()
        log = os.path.join(self.tmp, "log")
        body = f"echo start $0 >> '{log}'; sleep 0.05; echo end $0 >> '{log}'"
        jobs = [self.run_job("sh", "-c", body, str(i), stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL) for i in range(20)]
        wait_for(lambda: len(self.state()["jobs"]) == 21, what="20 waiting")
        entries = sorted((j for j in self.state()["jobs"] if j["status"] == "waiting"),
                         key=lambda j: j["seq"])
        self.assertEqual(len({j["seq"] for j in entries}), 20)
        self.assertEqual(sorted(int(j["argv"][-1]) for j in entries), list(range(20)))
        expected = [j["argv"][-1] for j in entries]
        self.open_gate(gate)
        for p in jobs:
            self.assertEqual(p.wait(timeout=120), 0)
        with open(log) as f:
            lines = f.read().split("\n")[:-1]
        # never two at once: every start is followed by its own end
        self.assertEqual(lines, [f"{w} {n}" for n in expected for w in ("start", "end")])
        self.assertEqual(self.state()["jobs"], [])

    def test_first_come_first_served(self):
        gate, holder = self.hold_slot()
        log = os.path.join(self.tmp, "log")
        jobs = []
        for i in range(4):
            jobs.append(self.run_job("sh", "-c", f"echo {i} >> '{log}'"))
            wait_for(lambda: len(self.state()["jobs"]) == i + 2, what="join")
        self.open_gate(gate)
        for p in jobs:
            self.assertEqual(self.finish(p)[0], 0)
        with open(log) as f:
            self.assertEqual(f.read().split(), ["0", "1", "2", "3"])


class Reordering(Base):
    def setUp(self):
        super().setUp()
        self.log = os.path.join(self.tmp, "log")

    def waiting(self):
        return sorted((j for j in self.state()["jobs"] if j["status"] == "waiting"),
                      key=lambda j: j["seq"])

    def names(self):
        return [j["argv"][-1] for j in self.waiting()]

    def id_of(self, name):
        return next(j["id"] for j in self.waiting() if j["argv"][-1] == name)[:6]

    def said(self, name):
        with open(os.path.join(self.tmp, name + ".err")) as f:
            return f.read()

    def join(self, name, *flags):
        """Queue a job that writes its name to the log, and wait until it is in."""
        before = len(self.state()["jobs"])
        with open(os.path.join(self.tmp, name + ".err"), "w") as err:
            p = self.start(["run", *flags, "--", "sh", "-c", f"echo $0 >> '{self.log}'", name],
                           stderr=err)
        wait_for(lambda: len(self.state()["jobs"]) == before + 1, what="join " + name)
        return p

    def macq(self, *args):
        return self.finish(self.start(list(args)))

    def run_all(self, gate, jobs):
        self.open_gate(gate)
        for p in jobs:
            self.assertEqual(self.finish(p)[0], 0)
        with open(self.log) as f:
            return f.read().split()

    def test_run_next_goes_ahead_of_the_waiting_but_not_the_running_job(self):
        gate, holder = self.hold_slot()
        jobs = [self.join("a"), self.join("b"), self.join("quick", "--next")]
        jobs.append(self.join("c"))  # a plain join is still at the back
        self.assertEqual(self.names(), ["quick", "a", "b", "c"])
        self.assertIsNone(holder.poll(), "the running job was disturbed")
        self.assertEqual(len(self.running()), 1)
        self.assertEqual(self.run_all(gate, jobs), ["quick", "a", "b", "c"])

    def test_run_next_on_an_empty_queue_just_runs(self):
        rc, out, err = self.macq("run", "--next", "--", "echo", "hi")
        self.assertEqual((rc, out.strip()), (0, "hi"), err)

    def test_next_moves_a_waiting_job_to_the_front(self):
        gate, holder = self.hold_slot()
        jobs = [self.join(n) for n in "abc"]
        rc, out, err = self.macq("next", self.id_of("c"))
        self.assertEqual(rc, 0, err)
        self.assertIn("now at place 1", out)
        self.assertEqual(self.run_all(gate, jobs), ["c", "a", "b"])

    def test_move_puts_a_job_at_a_place_and_keeps_the_others_in_order(self):
        gate, holder = self.hold_slot()
        jobs = [self.join(n) for n in "abcd"]
        self.assertEqual(self.macq("move", self.id_of("a"), "3")[0], 0)
        self.assertEqual(self.names(), ["b", "c", "a", "d"])
        rc, out, _ = self.macq("move", self.id_of("b"), "99")  # past the end: last
        self.assertEqual(rc, 0)
        self.assertIn("now at place 4", out)
        self.assertEqual(self.run_all(gate, jobs), ["c", "a", "d", "b"])

    def test_the_running_job_cannot_be_moved(self):
        gate, holder = self.hold_slot()
        jobs = [self.join("a")]
        rc, _, err = self.macq("next", self.running()[0]["id"][:6])
        self.assertEqual(rc, 1)
        self.assertIn("running", err)
        self.run_all(gate, jobs)

    def test_bad_reorder_requests_change_nothing(self):
        gate, holder = self.hold_slot()
        jobs = [self.join("a"), self.join("b")]
        for args, code in ((["next", "zzzzzz"], 1), (["next", "2"], 1),
                           (["move", self.id_of("b"), "0"], 2),
                           (["move", self.id_of("b"), "first"], 2),
                           (["next"], 2), (["move", self.id_of("b")], 2)):
            self.assertEqual(self.macq(*args)[0], code, args)
        self.assertEqual(self.names(), ["a", "b"])
        self.run_all(gate, jobs)

    def test_status_shows_ids_order_and_which_job_was_moved(self):
        gate, holder = self.hold_slot()
        jobs = [self.join("a"), self.join("b")]
        ids = {n: self.id_of(n) for n in "ab"}
        self.macq("next", ids["b"])
        lines = [line for line in self.status().splitlines() if re.match(r"  \d+\. ", line)]
        self.assertTrue(lines[0].startswith("  1. [%s]" % ids["b"]), lines)
        self.assertIn("(moved)", lines[0])
        self.assertTrue(lines[1].startswith("  2. [%s]" % ids["a"]), lines)
        self.assertNotIn("(moved)", lines[1])
        self.run_all(gate, jobs)

    def test_bumped_job_says_its_new_place(self):
        gate, holder = self.hold_slot()
        a = self.join("a")
        wait_for(lambda: "waiting, place 1" in self.said("a"), what="place 1")
        quick = self.join("quick", "--next")
        wait_for(lambda: "waiting, place 2" in self.said("a"), what="place 2")
        self.run_all(gate, [a, quick])

    def test_new_order_survives_a_job_being_put_back(self):
        gate, holder = self.hold_slot()
        jobs = [self.join(n) for n in "abc"]
        self.macq("next", self.id_of("c"))
        for place, name in enumerate("cab", 1):
            wait_for(lambda: "place %d;" % place in self.said(name), what="new place of " + name)
        # lose the waiting records but not the running one, so none can start early
        m = load_module()
        m.HOME = self.home
        with m.locked_state() as state:
            state["jobs"] = [j for j in state["jobs"] if j["status"] == "running"]
        wait_for(lambda: len(self.state()["jobs"]) == 4, what="all restored")
        self.assertEqual(self.names(), ["c", "a", "b"])
        self.assertEqual(self.run_all(gate, jobs), ["c", "a", "b"])

    def test_reorder_works_when_two_jobs_hold_the_same_number(self):
        gate, holder = self.hold_slot()
        jobs = [self.join(n) for n in "ab"]
        m = load_module()
        m.HOME = self.home
        with m.locked_state() as state:  # what two waiters putting themselves back can leave
            first, second = m.waiting(state)
            second["seq"] = first["seq"]
        self.assertEqual(self.macq("next", self.id_of("b"))[0], 0)
        self.assertEqual(self.names(), ["b", "a"])
        self.assertEqual(len({j["seq"] for j in self.waiting()}), 2)
        self.assertEqual(self.run_all(gate, jobs), ["b", "a"])

    def test_a_huge_place_means_last(self):
        gate, holder = self.hold_slot()
        jobs = [self.join(n) for n in "ab"]
        rc, out, err = self.macq("move", self.id_of("a"), "9" * 30)
        self.assertEqual(rc, 0, err)
        self.assertIn("now at place 2", out)
        self.assertEqual(self.run_all(gate, jobs), ["b", "a"])

    def test_a_job_that_did_not_change_place_is_not_marked_moved(self):
        gate, holder = self.hold_slot()
        jobs = [self.join("a", "--next")]
        self.assertEqual(self.macq("next", self.id_of("a"))[0], 0)
        self.assertNotIn("(moved)", self.status())
        self.run_all(gate, jobs)

    def test_concurrent_reorders_lose_nothing(self):
        gate, holder = self.hold_slot()
        jobs = [self.join(str(i)) for i in range(5)]
        ids = [self.id_of(str(i)) for i in range(5)]
        places = [j["seq"] for j in self.waiting()]
        moves = [self.start(["move", ids[i % 5], str(i % 3 + 1)]) for i in range(15)]
        for p in moves:
            self.assertEqual(self.finish(p)[0], 0)
        self.assertEqual([j["seq"] for j in self.waiting()], places)  # same places, reshuffled
        order = self.names()
        self.assertEqual(sorted(order), list("01234"))
        self.assertEqual(self.run_all(gate, jobs), order)


class DeadOwners(Base):
    def test_killed_waiter_is_removed(self):
        gate, holder = self.hold_slot()
        first = self.run_job("true")
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="first join")
        second = self.run_job("true")
        wait_for(lambda: len(self.state()["jobs"]) == 3, what="second join")
        first.kill()
        first.wait()
        self.open_gate(gate)
        self.assertEqual(self.finish(second)[0], 0)
        self.assertEqual(self.state()["jobs"], [])

    def test_killed_owner_of_running_job_frees_slot_once_its_command_is_gone(self):
        gate, cmd = self.gate()
        holder = self.run_job(*cmd, start_new_session=True)
        job = wait_for(self.running, what="running")[0]
        wait_for(lambda: self.running()[0].get("child_pid"), what="child recorded")
        os.killpg(holder.pid, signal.SIGKILL)  # our own job and its command
        holder.wait()
        rc, _, err = self.finish(self.run_job("true"))
        self.assertEqual(rc, 0, err)
        self.assertNotIn(job["id"], [j["id"] for j in self.state()["jobs"]])

    def test_command_that_outlives_its_owner_still_holds_the_slot(self):
        gate, cmd = self.gate()
        holder = self.run_job(*cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        wait_for(lambda: self.running() and self.running()[0].get("child_pid"), what="child")
        holder.kill()  # macq only; the command keeps going
        holder.wait()
        p = self.run_job("true")
        time.sleep(0.6)
        self.assertIsNone(p.poll(), "started while the orphaned command was still running")
        self.assertIn("owner", self.status())
        self.open_gate(gate)
        self.assertEqual(self.finish(p)[0], 0)

    def test_reused_pid_with_different_start_time_counts_as_dead(self):
        os.makedirs(self.home)
        stale = {"id": "old", "seq": 1, "pid": os.getpid(), "pid_start": "Mon Jan  1 00:00:00 2001",
                 "status": "running", "project": "x", "argv": ["x"], "key": "x", "cwd": "/",
                 "commit": None, "dirty": None, "joined_at": 0, "started_at": 0}
        with open(os.path.join(self.home, "state.json"), "w") as f:
            json.dump({"next_seq": 2, "jobs": [stale], "history": {}}, f)
        self.assertEqual(self.finish(self.run_job("true"))[0], 0)

    def test_interrupted_waiter_leaves_the_queue(self):
        gate, holder = self.hold_slot()
        p = self.run_job("true")
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="join")
        p.send_signal(signal.SIGTERM)
        self.assertEqual(self.finish(p)[0], 128 + signal.SIGTERM)
        self.assertEqual(len(self.state()["jobs"]), 1)
        self.open_gate(gate)

    def test_terminating_macq_passes_the_signal_to_its_own_command(self):
        gate, cmd = self.gate()
        p = self.run_job(*cmd)
        wait_for(lambda: self.running() and self.running()[0].get("child_pid"), what="child")
        p.send_signal(signal.SIGTERM)
        self.assertEqual(self.finish(p)[0], 128 + signal.SIGTERM)
        self.assertEqual(self.state()["jobs"], [])

    def test_corrupt_state_is_set_aside(self):
        os.makedirs(self.home)
        with open(os.path.join(self.home, "state.json"), "w") as f:
            f.write("{half")
        self.assertEqual(self.finish(self.run_job("true"))[0], 0)
        self.assertTrue(os.path.exists(os.path.join(self.home, "state.json.corrupt")))


class Robustness(Base):
    def test_signal_reaches_the_whole_command_tree_and_slot_waits_for_it(self):
        ready = os.path.join(self.tmp, "ready")
        done = os.path.join(self.tmp, "done")
        # the grandchild takes a moment to shut down after TERM
        inner = (f"trap 'sleep 0.8; echo > {done}; exit 0' TERM; echo > {ready}; "
                 f"while [ -d {self.tmp} ]; do sleep 0.02; done")
        p = self.run_job("sh", "-c", f"sh -c \"{inner}\"; true")
        wait_for(lambda: os.path.exists(ready), what="grandchild")
        p.send_signal(signal.SIGTERM)
        self.assertEqual(self.finish(p)[0], 128 + signal.SIGTERM)
        self.assertTrue(os.path.exists(done), "slot freed before the grandchild had gone")

    def test_running_job_restores_itself_after_a_state_reset(self):
        gate, holder = self.hold_slot()
        job = self.running()[0]
        os.remove(os.path.join(self.home, "state.json"))
        wait_for(lambda: [j["id"] for j in self.running()] == [job["id"]], timeout=10,
                 what="restored")
        p = self.run_job("true")
        time.sleep(0.5)
        self.assertIsNone(p.poll())
        self.open_gate(gate)
        self.assertEqual(self.finish(p)[0], 0)

    def test_places_never_go_backwards_after_a_reset(self):
        self.assertEqual(self.finish(self.run_job("true"))[0], 0)
        before = self.state()["next_seq"]
        os.remove(os.path.join(self.home, "state.json"))
        gate, holder = self.hold_slot()
        self.assertGreaterEqual(self.running()[0]["seq"], before)
        self.open_gate(gate)


class OutsideRuns(Base):
    def test_waits_for_outside_build_and_never_stops_it(self):
        other = self.outside()
        p = self.run_job("true")
        time.sleep(0.6)
        self.assertIsNone(p.poll())
        out = self.status()
        self.assertIn("Outside the queue", out)
        self.assertIn(FAKE, out)
        self.assertIn("unknown", out)
        self.assertIsNone(other.poll(), "outside process was disturbed")
        other.kill()  # the test's own fake
        other.wait()
        rc, _, err = self.finish(p)
        self.assertEqual(rc, 0, err)
        self.assertIn(FAKE, err)

    def test_called_from_inside_an_outside_build_does_not_wait_on_it(self):
        script = f"'{sys.executable}' '{SCRIPT}' run -- echo inner; true"
        p = subprocess.Popen([FAKE, "-c", script], executable="/bin/sh", cwd=self.work,
                             env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             text=True)
        self.procs.append(p)
        rc, out, err = self.finish(p, timeout=20)
        self.assertEqual(rc, 0, err)
        self.assertEqual(out.strip(), "inner")

    def test_outside_build_during_a_queued_job_is_shown_and_makes_estimate_unknown(self):
        gate, cmd = self.gate("hold")
        os.makedirs(self.home)
        with open(os.path.join(self.home, "state.json"), "w") as f:
            json.dump({"next_seq": 1, "jobs": [],
                       "history": {json.dumps(["proj", cmd]): [500]}}, f)
        self.run_job(*cmd)
        wait_for(self.running, what="running")
        self.run_job("true")
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="join")
        self.assertNotIn("Outside the queue", self.status())
        self.outside()
        out = self.status()
        self.assertIn("Outside the queue", out)
        self.assertIn("expected start: unknown", out)
        self.open_gate(gate)

    def test_matcher_recognises_real_builds_only(self):
        m = load_module()
        watch = m.DEFAULT_WATCH
        x = "/Applications/Xcode.app/Contents/Developer/usr/bin/"
        yes = [
            (x + "xcodebuild", x + "xcodebuild test -scheme A"),
            ("xcodebuild", "xcodebuild -version"),
            (x + "swift-test", x + "swift-test --parallel"),
            ("swift", "swift test --filter Foo"),
            (x + "swift-driver", x + "swift-driver test"),
            ("bash", "bash scripts/ci-local.sh"),
            ("/bin/bash", "/bin/bash -e /Users/a/My Repo/scripts/ci-local.sh --skip-xcode"),
            ("/a/b/ci-local.sh", "/a/b/ci-local.sh"),
            ("bash", "bash -o pipefail scripts/ci-local.sh"),
            ("bash", "bash -eo pipefail /a/scripts/ci-local.sh"),
        ]
        no = [
            ("/bin/zsh", "/bin/zsh -c until ! pgrep -f ci-local.sh; do sleep 5; done"),
            ("bash", "bash -c scripts/ci-local.sh"),
            ("grep", "grep xcodebuild log"),
            ("vim", "vim scripts/ci-local.sh"),
            ("swift", "swift build"),
            ("python3", "python3 /x/macq run -- xcodebuild test"),
            ("bash", "bash other.sh ci-local.sh"),
            ("bash", "bash -o pipefail -c while pgrep -f scripts/ci-local.sh; do sleep 5; done"),
            ("bash", "bash some-wrapper scripts/ci-local.sh"),
            ("bash", "bash /x/wrap.py /y/ci-local.sh"),
            ("bash", "bash /x/wrap --log /y/ci-local.sh"),
        ]
        for comm, command in yes:
            self.assertTrue(m.watched_name(comm, command, watch), command)
        for comm, command in no:
            self.assertFalse(m.watched_name(comm, command, watch), command)


class CodeChanges(Base):
    def git(self, *args):
        subprocess.run(["git", "-C", self.work, "-c", "user.name=t", "-c", "user.email=t@t",
                        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + list(args),
                       check=True, capture_output=True)

    def commit(self, text):
        with open(os.path.join(self.work, "f"), "w") as f:
            f.write(text)
        self.git("add", "f")
        self.git("commit", "-m", text)

    def queue_then(self, change):
        self.git("init", "-q")
        self.commit("one")
        other = os.path.join(self.tmp, "other")
        os.mkdir(other)
        gate, cmd = self.gate("hold")
        self.run_job(*cmd, cwd=other)
        wait_for(self.running, what="holder")
        p = self.run_job("true")
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="join")
        change()
        self.open_gate(gate)
        rc, _, err = self.finish(p)
        self.assertEqual(rc, 0, err)
        return err

    def test_says_so_when_commit_moved(self):
        err = self.queue_then(lambda: self.commit("two"))
        self.assertIn("CODE CHANGED", err)
        self.assertIn("commit", err)

    def test_says_so_when_tree_became_dirty(self):
        def edit():
            with open(os.path.join(self.work, "f"), "w") as f:
                f.write("edited")
        err = self.queue_then(edit)
        self.assertIn("CODE CHANGED", err)
        self.assertIn("clean", err)
        self.assertIn("dirty", err)

    def test_quiet_when_nothing_changed(self):
        self.assertNotIn("CODE CHANGED", self.queue_then(lambda: None))

    def test_status_shows_project_and_commit(self):
        self.git("init", "-q")
        self.commit("one")
        head = subprocess.run(["git", "-C", self.work, "rev-parse", "--short=8", "HEAD"],
                              capture_output=True, text=True).stdout.strip()
        gate, holder = self.hold_slot()
        out = self.status()
        self.assertIn("proj", out)
        self.assertIn(head, out)
        self.open_gate(gate)


class Estimates(Base):
    def seed(self, key, durations):
        os.makedirs(self.home, exist_ok=True)
        with open(os.path.join(self.home, "state.json"), "w") as f:
            json.dump({"next_seq": 1, "jobs": [], "history": {key: durations}}, f)

    def waiting_line(self, out):
        return [line for line in out.splitlines() if line.strip().startswith("1.")][0]

    def test_unknown_without_history(self):
        gate, holder = self.hold_slot()
        self.run_job("true")
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="join")
        self.assertIn("expected start: unknown", self.waiting_line(self.status()))
        self.open_gate(gate)

    def test_median_of_recent_runs_gives_expected_start(self):
        gate, cmd = self.gate("hold")
        key = json.dumps(["proj", cmd])
        self.seed(key, [100, 600, 5000])
        self.run_job(*cmd)
        wait_for(self.running, what="running")
        self.run_job("true")
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="join")
        line = self.waiting_line(self.status())
        self.assertRegex(line, r"expected start: \d\d:\d\d \(in about (9m|10m)")
        self.open_gate(gate)

    def test_successful_runs_are_recorded_and_capped(self):
        for _ in range(3):
            self.assertEqual(self.finish(self.run_job("true"))[0], 0)
        (durations,) = self.state()["history"].values()
        self.assertEqual(len(durations), 3)
        m = load_module()
        self.assertEqual(m.KEEP_DURATIONS, 10)

    def test_overrunning_job_makes_estimate_unknown(self):
        gate, cmd = self.gate("hold")
        self.seed(json.dumps(["proj", cmd]), [0.01])
        self.run_job(*cmd)
        wait_for(self.running, what="running")
        self.run_job("true")
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="join")
        time.sleep(0.2)
        self.assertIn("expected start: unknown", self.waiting_line(self.status()))
        self.open_gate(gate)


if __name__ == "__main__":
    unittest.main()
