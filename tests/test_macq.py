"""macq tests. Fake jobs only; nothing here builds or tests real code.

They run macq as a command: MACQ_UNDER_TEST if set (tests/run.sh sets it), else a fresh build.

Every test uses its own MACQ_HOME and watches a made-up process name, so the
real queue and real builds on the machine are neither touched nor waited for.
"""
import atexit
import contextlib
import fcntl
import json
import os
import pty
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def under_test():
    path = os.environ.get("MACQ_UNDER_TEST")
    if not path:
        build = tempfile.mkdtemp(prefix="macq-build-")
        atexit.register(shutil.rmtree, build, ignore_errors=True)
        path = os.path.join(build, "macq")
        subprocess.run(["sh", os.path.join(ROOT, "cli", "build.sh"), path], check=True)
    path = os.path.abspath(path)
    with open(path, "rb") as f:
        first = f.readline()
    return [sys.executable, path] if b"python" in first else [path]


MACQ = under_test()

# Started with nohup or `&`, as a queued run often is, we inherit ignored signals, and so would
# every macq under test.
for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    if signal.getsignal(signum) is signal.SIG_IGN:
        signal.signal(signum, signal.SIG_DFL)
FAKE = "macqtest-builder-%d" % os.getpid()  # stands in for an outside build; unique per test process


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
            MACQ + args, cwd=cwd or self.work, env=env or self.env,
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

    @contextlib.contextmanager
    def edit_state(self):
        """Change the state file the way another macq would: under its lock."""
        path = os.path.join(self.home, "state.json")
        with open(os.path.join(self.home, "lock"), "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with open(path) as f:
                state = json.load(f)
            yield state
            with open(path + ".test", "w") as f:
                json.dump(state, f)
            os.replace(path + ".test", path)

    def seed_state(self, **fields):
        os.makedirs(self.home, exist_ok=True)
        with open(os.path.join(self.home, "state.json"), "w") as f:
            json.dump(dict({"next_seq": 1, "jobs": [], "history": {}}, **fields), f)

    def fake_ps(self, body):
        """Stand in for ps. The body sees the arguments; falling through runs the real one."""
        path = os.path.join(self.tmp, "ps")
        with open(path, "w") as f:
            f.write(f'#!/bin/sh\n{body}\nexec /bin/ps "$@"\n')
        os.chmod(path, 0o755)
        return dict(self.env, MACQ_PS=path)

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
            *MACQ, "run", "--", "echo", "inner"), timeout=20)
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
            *MACQ, "run", "--", "sh", "-c", "yes | head -n 1"), timeout=20)
        self.assertEqual(rc, 0, err)
        self.assertNotIn("Broken pipe", err)

    def test_history_drops_the_least_recently_used_command(self):
        used = json.dumps(["proj", ["true"]])
        history = {used: [1]}  # the oldest entry, until it is used again
        history.update({str(i): [1] for i in range(199)})
        self.seed_state(history=history)
        self.assertEqual(self.finish(self.run_job("true"))[0], 0)
        self.assertEqual(list(self.state()["history"])[-1], used)
        self.assertEqual(self.finish(self.run_job("echo"))[0], 0)  # one command too many
        history = self.state()["history"]
        self.assertEqual(len(history), 200)
        self.assertIn(used, history)
        self.assertNotIn("0", history)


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

    def join(self, name, *flags, env=None):
        """Queue a job that writes its name to the log, and wait until it is in."""
        before = len(self.state()["jobs"])
        with open(os.path.join(self.tmp, name + ".err"), "w") as err:
            p = self.start(["run", *flags, "--", "sh", "-c", f"echo $0 >> '{self.log}'", name],
                           stderr=err, env=env)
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
        with self.edit_state() as state:
            state["jobs"] = [j for j in state["jobs"] if j["status"] == "running"]
        wait_for(lambda: len(self.state()["jobs"]) == 4, what="all restored")
        self.assertEqual(self.names(), ["c", "a", "b"])
        self.assertEqual(self.run_all(gate, jobs), ["c", "a", "b"])

    def test_reorder_works_when_two_jobs_hold_the_same_number(self):
        gate, holder = self.hold_slot()
        jobs = [self.join(n) for n in "ab"]
        with self.edit_state() as state:  # what two waiters putting themselves back can leave
            first, second = sorted((j for j in state["jobs"] if j["status"] == "waiting"),
                                   key=lambda j: j["seq"])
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


class Cancelling(Reordering):
    def test_cancel_drops_a_waiting_job_and_the_rest_run_in_order(self):
        gate, holder = self.hold_slot()
        a, b, c = [self.join(n) for n in "abc"]
        rc, out, err = self.macq("cancel", self.id_of("a"))  # the job that was next
        self.assertEqual(rc, 0, err)
        self.assertIn("cancelled", out)
        self.assertEqual(self.finish(a)[0], 125)  # without waiting for the running job
        self.assertEqual(self.said("a").splitlines()[-1],
                         "macq: finished, exit 125, cancelled before it ran")
        self.assertIsNone(holder.poll(), "the running job was disturbed")
        self.assertEqual(self.names(), ["b", "c"])
        self.assertEqual(self.run_all(gate, [b, c]), ["b", "c"])

    def test_the_running_job_cannot_be_cancelled(self):
        gate, holder = self.hold_slot()
        jobs = [self.join("a")]
        rc, _, err = self.macq("cancel", self.running()[0]["id"][:6])
        self.assertEqual(rc, 1)
        self.assertIn("running", err)
        self.assertEqual(len(self.running()), 1)
        self.run_all(gate, jobs)
        self.assertEqual(self.finish(holder)[0], 0)

    def test_bad_cancel_requests_change_nothing(self):
        gate, holder = self.hold_slot()
        jobs = [self.join("a")]
        for args, code in ((["cancel", "zzzzzz"], 1), (["cancel", "ab"], 1), (["cancel"], 2)):
            self.assertEqual(self.macq(*args)[0], code, args)
        self.assertEqual(self.names(), ["a"])
        self.run_all(gate, jobs)

    def test_a_cancelled_job_cannot_be_moved_or_cancelled_again(self):
        gate, holder = self.hold_slot()
        # it looks only every 3s, so its record is still there, marked cancelled
        a = self.join("a", env=dict(self.env, MACQ_POLL="3"))
        job_id = self.id_of("a")
        self.assertEqual(self.macq("cancel", job_id)[0], 0)
        for args in (["cancel", job_id], ["next", job_id]):
            rc, _, err = self.macq(*args)
            self.assertEqual(rc, 1, args)
            self.assertIn("no job", err)
        self.assertIn("Waiting: 0", self.status())
        self.assertEqual(self.finish(a)[0], 125)
        self.open_gate(gate)

    def test_joining_says_the_id_to_cancel_with(self):
        gate, holder = self.hold_slot()
        a = self.join("a")
        wait_for(lambda: "[%s]" % self.id_of("a") in self.said("a"), what="id in the join line")
        self.run_all(gate, [a])


class Limits(Base):
    def setUp(self):
        super().setUp()
        self.env["MACQ_GRACE"] = "0.5"
        self.env.pop("MACQ_LIMIT", None)

    def forever(self, prefix=""):
        """A job body that hangs (ending only if the test's folder goes)."""
        return ["sh", "-c", f"{prefix}while [ -d '{self.tmp}' ]; do sleep 0.02; done"]

    def limited(self, limit, *cmd):
        return self.start(["run", "--limit", limit, "--"] + list(cmd))


class TimeLimit(Limits):
    def test_hung_job_is_stopped_and_the_next_one_runs(self):
        hung = self.limited("1s", *self.forever())
        wait_for(self.running, what="running")
        after = self.run_job("echo", "after")
        rc, _, err = self.finish(hung)
        self.assertEqual(rc, 124, err)
        self.assertIn("time limit of 1s", err)
        self.assertTrue(err.splitlines()[-1].startswith("macq: finished, exit 124"), err)
        rc, out, err = self.finish(after)
        self.assertEqual((rc, out.strip()), (0, "after"), err)
        self.assertEqual(len(self.state()["history"]), 1)  # only the good run

    def test_a_job_that_ignores_term_is_killed_with_its_children(self):
        pids = os.path.join(self.tmp, "pids")
        inner = f"trap '' TERM; echo $$ >> {pids}; while [ -d {self.tmp} ]; do sleep 0.02; done"
        rc, _, err = self.finish(self.limited(
            "1s", "sh", "-c", f"trap '' TERM; sh -c \"{inner}\"; true"), timeout=20)
        self.assertEqual(rc, 124, err)
        with open(pids) as f:
            child = int(f.read())
        with self.assertRaises(ProcessLookupError):
            wait_for(lambda: os.kill(child, 0), timeout=5, what="grandchild gone")

    def test_a_command_that_exits_0_when_stopped_still_counts_as_timed_out(self):
        rc, _, err = self.finish(self.limited("1s", *self.forever("trap 'exit 0' TERM; ")))
        self.assertEqual(rc, 124, err)
        self.assertEqual(self.state()["history"], {})

    def test_the_limit_comes_from_the_environment_when_no_flag_is_given(self):
        self.env["MACQ_LIMIT"] = "1s"
        rc, _, err = self.finish(self.run_job(*self.forever()), timeout=20)
        self.assertEqual(rc, 124, err)

    def test_limit_none_overrides_the_environment(self):
        self.env["MACQ_LIMIT"] = "1s"
        rc, _, err = self.finish(self.limited("none", "sleep", "1.5"))
        self.assertEqual(rc, 0, err)

    def test_the_default_limit_is_two_hours(self):
        gate, holder = self.hold_slot()
        self.assertEqual(self.running()[0]["limit"], 7200)
        self.assertIn("limit 2h00m", self.status())
        self.open_gate(gate)

    def test_time_spent_waiting_does_not_count(self):
        gate, holder = self.hold_slot()
        p = self.limited("2s", "true")
        time.sleep(2.5)
        self.open_gate(gate)
        self.assertEqual(self.finish(p)[0], 0)

    def test_limit_and_next_go_in_either_order(self):
        for flags in (["--next", "--limit", "1h30m"], ["--limit", "90m", "--next"]):
            rc, out, err = self.finish(self.start(["run", *flags, "--", "echo", "hi"]))
            self.assertEqual((rc, out.strip()), (0, "hi"), err)

    def test_every_form_of_limit_is_understood(self):
        for text, seconds in (("45s", 45), ("30m", 1800), ("2h", 7200), ("1h30m", 5400),
                              ("none", 0)):
            rc, out, err = self.finish(self.limited(
                text, "cat", os.path.join(self.home, "state.json")))
            self.assertEqual(rc, 0, err)
            self.assertEqual(json.loads(out)["jobs"][0]["limit"], seconds, text)

    def test_bad_limits_run_nothing(self):
        for flags in (["--limit", "5"], ["--limit", "0m"], ["--limit", "soon"], ["--limit"],
                      ["--bogus"]):
            rc, out, _ = self.finish(self.start(["run", *flags, "--", "echo", "hi"]))
            self.assertEqual((rc, out), (2, ""), flags)
        self.env["MACQ_LIMIT"] = "soon"
        rc, out, err = self.finish(self.run_job("echo", "hi"))
        self.assertEqual((rc, out), (2, ""))
        self.assertIn("MACQ_LIMIT", err)

    def test_orphaned_hung_job_is_stopped_by_the_next_in_line(self):
        holder = self.start(["run", "--limit", "1s", "--"] + self.forever(),
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        wait_for(lambda: self.running() and self.running()[0].get("child_pid"), what="child")
        job = self.running()[0]
        holder.kill()  # macq only; its command hangs on with nobody to time it
        holder.wait()
        rc, _, err = self.finish(self.run_job("true"), timeout=20)
        self.assertEqual(rc, 0, err)
        self.assertIn("time limit", err)
        recent = {j["id"]: j["outcome"] for j in self.state()["recent"]}
        self.assertEqual(recent[job["id"]], "timed_out")


class TimeLimitEdges(Limits):
    def gone(self, pid_file):
        with open(pid_file) as f:
            pid = int(f.read().split()[-1])
        with self.assertRaises(ProcessLookupError):
            wait_for(lambda: os.kill(pid, 0), timeout=3, what="process %d gone" % pid)

    def orphan(self, limit, *cmd):
        """A running job whose own macq has been killed."""
        holder = self.start(["run", "--limit", limit, "--"] + list(cmd),
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        wait_for(lambda: self.running() and self.running()[0].get("child_pid"), what="child")
        job = self.running()[0]
        holder.kill()
        holder.wait()
        return job

    def stubborn_grandchild(self, on_term=":"):
        """A command whose wrapper leaves on TERM while the shell under it carries on."""
        script = os.path.join(self.tmp, "inner.sh")
        with open(script, "w") as f:
            f.write(f"trap '{on_term}' TERM\necho $$ > '{self.tmp}/inner'\n"
                    f"while [ -d '{self.tmp}' ]; do sleep 0.02; done\n")
        return ["sh", "-c", f"sh '{script}'; true"]

    def test_a_process_started_while_stopping_is_stopped_too(self):
        late = os.path.join(self.tmp, "late")
        start_one = (f'sh -c "trap \\"\\" TERM; while [ -d {self.tmp} ]; do sleep 0.02; done" & '
                     f'echo $! > {late}')
        rc, _, err = self.finish(self.limited("1s", *self.stubborn_grandchild(start_one)),
                                 timeout=20)
        self.assertEqual(rc, 124, err)
        self.gone(late)

    def test_an_orphan_holds_the_slot_until_its_whole_tree_has_gone(self):
        self.orphan("1s", *self.stubborn_grandchild())
        inner = os.path.join(self.tmp, "inner")
        rc, out, err = self.finish(self.run_job(
            "sh", "-c",
            f"ps -o stat= -p $(cat '{inner}') | grep -qv '^Z' && echo overlap; true"), timeout=20)
        self.assertEqual(rc, 0, err)
        self.gone(inner)
        self.assertNotIn("overlap", out)

    def test_a_waiter_stopping_an_orphan_can_still_be_cancelled(self):
        self.orphan("1s", *self.forever("trap '' TERM; "))
        self.env["MACQ_GRACE"] = "30"
        time.sleep(1.2)
        p = self.run_job("true")
        wait_for(lambda: self.running() and self.running()[0].get("timed_out"), what="stopping")
        job_id = next(j["id"] for j in self.state()["jobs"] if j["status"] == "waiting")
        self.assertEqual(self.finish(self.start(["cancel", job_id[:6]]))[0], 0)
        self.assertEqual(self.finish(p, timeout=8)[0], 125)

    def test_an_orphan_stopped_at_the_limit_is_not_shown_as_never_run(self):
        self.orphan("1s", *self.forever())
        self.assertEqual(self.finish(self.run_job("true"), timeout=20)[0], 0)
        line = [x for x in self.status().splitlines() if "timed out" in x][0]
        self.assertNotIn("did not run", line)

    def test_time_asleep_does_not_count_against_an_orphan(self):
        self.orphan("1h", *self.forever())
        with self.edit_state() as state:  # as after a long sleep: the wall clock ran on
            next(j for j in state["jobs"] if j["status"] == "running")["started_at"] -= 10000
        p = self.run_job("true")
        time.sleep(1.0)
        self.assertIsNone(p.poll(), "stopped a job that had hardly run")
        self.assertFalse(self.running()[0].get("timed_out"))

    def test_a_failed_process_listing_at_the_limit_is_tried_again(self):
        broken = os.path.join(self.tmp, "broken")
        env = self.fake_ps(f'[ -e "{broken}" ] && case "$1" in -axww) exit 2;; esac')
        p = self.start(["run", "--limit", "1s", "--"] + self.stubborn_grandchild(), env=env)
        inner = os.path.join(self.tmp, "inner")
        wait_for(lambda: os.path.exists(inner), what="grandchild")
        open(broken, "w").close()
        time.sleep(1.5)
        self.assertIsNone(p.poll(), "stopped without knowing what to stop")
        os.remove(broken)
        rc, _, err = self.finish(p, timeout=20)
        self.assertEqual(rc, 124, err)
        self.gone(inner)

    def test_a_second_signal_while_leaving_is_harmless(self):
        gate, holder = self.hold_slot()
        p = self.run_job("true")
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="join")
        with open(os.path.join(self.home, "lock"), "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)  # so it is caught part way out
            time.sleep(0.3)
            p.send_signal(signal.SIGTERM)
            time.sleep(0.3)
            p.send_signal(signal.SIGTERM)
            time.sleep(0.3)
        rc, _, err = self.finish(p)
        self.assertEqual(rc, 128 + signal.SIGTERM, err)
        self.assertNotIn("Traceback", err)
        self.assertEqual(self.state()["recent"][-1]["outcome"], "stopped")
        self.open_gate(gate)

    def test_says_when_a_limit_cannot_apply(self):
        rc, out, err = self.finish(self.run_job(
            *MACQ, "run", "--limit", "5m", "--", "echo", "inner"))
        self.assertEqual((rc, out.strip()), (0, "inner"), err)
        self.assertIn("--limit has no effect", err)

    def test_a_bad_limit_says_what_is_wrong(self):
        rc, _, err = self.finish(self.start(["run", "--limit", "90", "--", "true"]))
        self.assertEqual(rc, 2)
        self.assertIn("'90'", err)
        self.assertIn("1h30m", err.splitlines()[0])


class Parallel(Base):
    def slots(self, n):
        rc, _, err = self.finish(self.start(["slots", str(n)]))
        self.assertEqual(rc, 0, err)

    def folder(self, name):
        path = os.path.join(self.tmp, "in", name)
        os.makedirs(path, exist_ok=True)
        return path

    def job(self, name, *flags):
        """A job in its own folder that runs until its gate is opened."""
        gate, cmd = self.gate(name)
        before = len(self.state()["jobs"])
        p = self.start(["run", *flags, "--"] + cmd, cwd=self.folder(name))
        wait_for(lambda: len(self.state()["jobs"]) > before, what="join " + name)
        return gate, p

    def ran(self):
        """Names of the running jobs."""
        return sorted(os.path.basename(j["cwd"]) for j in self.running())

    def expect(self, *names):
        wait_for(lambda: self.ran() == sorted(names), what="running %s" % (names,))

    def stays(self, *names):
        time.sleep(0.6)
        self.assertEqual(self.ran(), sorted(names))

    def end(self, job):
        self.open_gate(job[0])
        rc, _, err = self.finish(job[1])
        self.assertEqual(rc, 0, err)

    def data(self):
        rc, out, err = self.finish(self.start(["status", "--json"]))
        self.assertEqual(rc, 0, err)
        return json.loads(out)

    def test_slots_default_is_one_and_is_saved(self):
        self.assertEqual(self.finish(self.start(["slots"]))[1], "1\n")
        self.slots(3)
        self.assertEqual(self.finish(self.start(["slots"]))[1], "3\n")
        self.assertEqual(self.data()["slots"], 3)

    def test_bad_slot_counts_change_nothing(self):
        self.slots(2)
        for bad in ("0", "-1", "two", ""):
            self.assertEqual(self.finish(self.start(["slots", bad]))[0], 2, bad)
        self.assertEqual(self.data()["slots"], 2)

    def test_shared_jobs_run_together_up_to_the_slots(self):
        self.slots(2)
        a, b, c = (self.job(n, "--shared") for n in "abc")
        self.expect("a", "b")
        self.stays("a", "b")
        self.end(b)
        self.expect("a", "c")
        self.end(a)
        self.end(c)

    def test_unmarked_job_runs_alone(self):
        self.slots(2)
        a = self.job("a", "--shared")
        self.expect("a")
        b = self.job("b")
        self.stays("a")
        self.end(a)
        self.expect("b")
        c = self.job("c", "--shared")
        self.stays("b")
        self.end(b)
        self.end(c)

    def test_same_folder_never_runs_together(self):
        self.slots(2)
        a = self.job("a", "--shared")
        self.expect("a")
        gate, cmd = self.gate("again")
        p = self.start(["run", "--shared", "--"] + cmd, cwd=self.folder("a"))
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="second join")
        self.stays("a")
        self.end(a)
        self.open_gate(gate)
        self.assertEqual(self.finish(p)[0], 0)

    def test_order_is_strict_behind_a_blocked_job(self):
        self.slots(2)
        a = self.job("a", "--shared")
        self.expect("a")
        b = self.job("b")
        c = self.job("c", "--shared")
        self.stays("a")
        self.end(a)
        self.expect("b")
        self.end(b)
        self.end(c)

    def test_job_without_new_fields_is_exclusive(self):
        self.check_exclusive(lambda job: [job.pop(k, None) for k in ("shared", "rules", "folder")])

    def test_higher_rules_number_is_exclusive(self):
        self.check_exclusive(lambda job: job.update(rules=2))

    def check_exclusive(self, change):
        self.slots(2)
        a = self.job("a", "--shared")
        self.expect("a")
        with self.edit_state() as state:
            change(state["jobs"][0])
        b = self.job("b", "--shared")
        self.stays("a")
        self.end(a)
        self.end(b)

    def test_lowering_slots_stops_nothing(self):
        self.slots(2)
        a, b = self.job("a", "--shared"), self.job("b", "--shared")
        self.expect("a", "b")
        self.slots(1)
        c = self.job("c", "--shared")
        self.stays("a", "b")
        self.end(a)
        self.stays("b")
        self.end(b)
        self.end(c)

    def test_outside_build_blocks_shared_jobs(self):
        self.slots(2)
        other = self.outside()
        a = self.job("a", "--shared")
        self.stays()
        other.kill()
        other.wait()
        self.expect("a")
        self.end(a)

    def test_status_json_lists_all_running(self):
        self.slots(2)
        a = self.job("a", "--shared")
        self.expect("a")
        b = self.job("b", "--shared")
        self.expect("a", "b")
        data = self.data()
        self.assertEqual([os.path.basename(j["cwd"]) for j in data["running_all"]], ["a", "b"])
        self.assertEqual(data["running"], dict(data["running_all"][0],
                                               running_seconds=data["running"]["running_seconds"]))
        self.assertTrue(data["running"]["shared"])
        self.assertEqual(data["outside"], [])
        text = self.status()
        self.assertEqual(text.count("Running: "), 2, text)
        self.assertIn("Slots: 2", text)
        self.end(a)
        self.end(b)

    def test_nested_run_in_the_second_job_does_not_queue(self):
        self.slots(2)
        a = self.job("a", "--shared")
        self.expect("a")
        p = self.start(["run", "--shared", "--", *MACQ, "run", "--", "echo", "inner"],
                       cwd=self.folder("b"))
        rc, out, err = self.finish(p, timeout=20)
        self.assertEqual((rc, out.strip()), (0, "inner"), err)
        self.end(a)

    def test_cancelled_front_job_stops_blocking(self):
        self.slots(2)
        a = self.job("a", "--shared")
        self.expect("a")
        b = self.job("b")
        c = self.job("c", "--shared")
        front = self.data()["waiting"][0]["id"]
        self.assertEqual(self.finish(self.start(["cancel", front]))[0], 0)
        self.expect("a", "c")
        self.assertEqual(self.finish(b[1])[0], 125)
        self.end(a)
        self.end(c)

    def test_estimates_with_two_slots(self):
        cmds = {n: self.gate(n)[1] for n in "abcd"}
        seconds = {"a": 500, "b": 100, "c": 50, "d": 10}
        self.seed_state(slots=2, history={json.dumps([n, cmds[n]]): [seconds[n]] for n in "abcd"})
        jobs = []
        for n in "abcd":
            jobs.append(self.job(n, "--shared"))
        self.expect("a", "b")
        c, d = self.data()["waiting"]
        self.assertTrue(90 < c["starts_in_seconds"] <= 100, c)
        self.assertTrue(140 < d["starts_in_seconds"] <= 150, d)
        for job in jobs:
            self.end(job)


class Needs(Parallel):
    """--use. Inherits the helpers; the tests of Parallel are not run again."""

    def say(self, *flags, cmd=("echo", "ok"), name="x", **kw):
        return self.finish(self.start(["run", *flags, "--", *cmd], cwd=self.folder(name), **kw),
                           timeout=30)

    def picks(self):
        return {os.path.basename(j["cwd"]): [u["choice"] for u in j["using"]]
                for j in self.running()}

    def test_the_command_is_given_its_picks(self):
        rc, out, err = self.say("--use", "sim=iPhone 16,other", "--use", "db_1=pg", cmd=(
            "sh", "-c", 'printf "%s|" "$@" "$MACQ_USE_SIM" "$MACQ_USE_DB_1"', "-",
            "name={sim}", "{db_1}{sim}", "{nope}", "${sim}", "{sim"))
        self.assertEqual(rc, 0, err)
        self.assertEqual(out, "name=iPhone 16|pgiPhone 16|{nope}|${sim}|{sim|iPhone 16|pg|")

    def test_bytes_that_are_not_text_are_kept(self):
        p = self.start(["run", "--use", "a=b", "--", "printf", "%s", os.fsdecode(b"\xff{a}")],
                       cwd=self.folder("x"))
        p.stdout.reconfigure(errors="surrogateescape")
        rc, out, err = self.finish(p)
        self.assertEqual(os.fsencode(out), b"\xffb", err)

    def test_jobs_get_different_choices_then_wait_for_one(self):
        self.slots(3)
        a = self.job("a", "--use", "sim=A,B")
        self.expect("a")
        b = self.job("b", "--use", "sim=A,B")
        self.expect("a", "b")
        self.assertEqual(self.picks(), {"a": ["A"], "b": ["B"]})
        c = self.job("c", "--use", "sim=A,B")
        self.stays("a", "b")
        text = self.status()
        self.assertIn("using sim=A", text)
        self.assertIn("needs sim=A,B", text)
        data = self.data()
        self.assertEqual(data["running_all"][0]["using"], [{"label": "sim", "choice": "A"}])
        self.assertEqual(data["waiting"][0]["needs"], [{"label": "sim", "choices": ["A", "B"]}])
        self.assertTrue(data["waiting"][0]["shared"])
        self.end(b)
        self.expect("a", "c")
        self.assertEqual(self.picks()["c"], ["B"])
        self.end(a)
        self.end(c)

    def test_a_choice_clashes_across_labels_and_needs_come_all_at_once(self):
        self.slots(3)
        a = self.job("a", "--use", "port=5432")
        self.expect("a")
        b = self.job("b", "--use", "sim=A", "--use", "db=5432")
        c = self.job("c", "--use", "sim=A")
        self.stays("a")
        self.end(a)
        self.expect("b")
        self.end(b)
        self.end(c)

    def test_a_valid_assignment_is_found(self):
        rc, out, err = self.say("--use", "a=X,Y", "--use", "b=X", cmd=("echo", "{a}{b}"))
        self.assertEqual((rc, out), (0, "YX\n"), err)

    def test_needs_that_can_never_be_met_or_are_malformed_are_refused(self):
        for flags in (["a=X", "b=X"], ["a"], ["=X"], ["1a=X"], ["a="], ["a=X,"],
                      ["a=X", "a=Y"], ["a=X", "A=Y"]):
            args = [word for flag in flags for word in ("--use", flag)]
            rc, out, err = self.say(*args)
            self.assertEqual((rc, out), (2, ""), flags)
            self.assertIn("--use", err)
        self.assertEqual(self.state()["jobs"], [])

    def test_a_job_that_vanishes_frees_its_choice(self):
        dead = subprocess.Popen(["true"])
        dead.wait()
        self.seed_state(slots=2, jobs=[{
            "id": "f" * 32, "seq": 1, "pid": dead.pid, "pid_start": "never", "status": "running",
            "project": "gone", "argv": ["x"], "cwd": "/gone", "key": "k", "shared": True,
            "using": [{"label": "sim", "choice": "A"}]}])
        rc, out, err = self.say("--use", "sim=A", cmd=("echo", "{sim}"))
        self.assertEqual((rc, out), (0, "A\n"), err)

    def test_a_nested_run_uses_what_its_parent_holds(self):
        self.slots(2)
        a = self.job("a", "--use", "sim=A")  # so the next one is given B
        self.expect("a")
        inner = [*MACQ, "run", "--use", "sim=A,B", "--", "sh", "-c", "echo {sim} $MACQ_USE_SIM"]
        rc, out, err = self.say("--use", "sim=A,B", cmd=inner)
        self.assertEqual((rc, out), (0, "B B\n"), err)
        rc, out, err = self.say("--use", "sim=B", cmd=[*MACQ, "run", "--use", "db=pg", "--", "true"])
        self.assertEqual(rc, 2, err)
        self.assertIn("outer run", err)
        rc, out, err = self.say("--shared", cmd=[*MACQ, "run", "--", "echo", "in"])
        self.assertEqual((rc, out), (0, "in\n"), err)
        self.assertIn("not running alone", err)
        self.end(a)

    def test_a_nested_run_inside_an_exclusive_job_takes_first_choices(self):
        rc, out, err = self.say(cmd=[*MACQ, "run", "--use", "sim=A,B", "--", "echo", "{sim}"])
        self.assertEqual((rc, out), (0, "A\n"), err)
        self.assertNotIn("not running alone", err)


for _name in [n for n in vars(Parallel) if n.startswith("test_")]:
    setattr(Needs, _name, None)


class StatusData(Base):
    def data(self):
        rc, out, err = self.finish(self.start(["status", "--json"]))
        self.assertEqual(rc, 0, err)
        return json.loads(out)

    def test_an_idle_queue(self):
        data = self.data()
        self.assertEqual((data["running"], data["waiting"], data["outside"], data["recent"]),
                         (None, [], [], []))
        self.assertEqual(data["version"], 1)
        self.assertLess(abs(data["generated_at"] - time.time()), 30)

    def test_running_and_waiting_jobs(self):
        gate, cmd = self.gate("hold")
        os.makedirs(self.home)
        with open(os.path.join(self.home, "state.json"), "w") as f:
            json.dump({"next_seq": 1, "jobs": [],
                       "history": {json.dumps(["proj", cmd]): [500]}}, f)
        self.run_job(*cmd)
        wait_for(self.running, what="running")
        self.run_job("echo", "x y")
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="join")
        data = self.data()
        now = data["running"]
        self.assertEqual((now["project"], now["argv"], now["usual_seconds"], now["limit_seconds"]),
                         ("proj", cmd, 500, 7200))
        self.assertEqual(now["cwd"], os.path.realpath(self.work))
        self.assertFalse(now["owner_gone"])
        (queued,) = data["waiting"]
        self.assertEqual((queued["place"], queued["argv"], queued["moved"]),
                         (1, ["echo", "x y"], False))
        self.assertTrue(400 < queued["starts_in_seconds"] <= 500, queued)
        self.assertEqual(len(queued["id"]), 32)
        self.open_gate(gate)

    def test_session_stamp_is_carried_through(self):
        env = dict(self.env, OPENCODE_SESSION_ID="ses_test123")
        gate, cmd = self.gate("hold")
        self.run_job(*cmd, env=env)
        wait_for(self.running, what="running")
        queued = self.run_job("echo", "hi", env=env)
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="join")
        data = self.data()
        self.assertEqual(data["running"]["session"], "ses_test123")
        self.assertEqual(data["waiting"][0]["session"], "ses_test123")
        self.open_gate(gate)
        self.finish(queued)
        (done,) = wait_for(lambda: [r for r in self.data()["recent"] if r["argv"] == ["echo", "hi"]],
                           what="the record")
        self.assertEqual(done["session"], "ses_test123")

    def test_outside_builds_are_listed(self):
        other = self.outside()
        (found,) = wait_for(lambda: self.data()["outside"], what="outside build")
        self.assertEqual((found["pid"], found["name"]), (other.pid, FAKE))

    def test_recent_results_newest_first(self):
        self.finish(self.run_job("true"))
        self.finish(self.run_job("sh", "-c", "exit 3"))
        self.finish(self.run_job("macqtest-no-such-command"))
        gate, cmd = self.gate()
        p = self.run_job(*cmd)
        wait_for(lambda: self.running() and self.running()[0].get("child_pid"), what="child")
        queued = self.run_job("echo", "never")
        wait_for(lambda: len(self.state()["jobs"]) == 2, what="join")
        queued.send_signal(signal.SIGTERM)
        self.finish(queued)
        p.send_signal(signal.SIGTERM)
        self.finish(p)
        recent = self.data()["recent"]
        self.assertEqual([(j["outcome"], j["exit"]) for j in recent],
                         [("stopped", 143), ("stopped", 143), ("failed", 127), ("failed", 3),
                          ("passed", 0)])
        self.assertIsNone(recent[1]["ran_seconds"])  # it never started
        passed = recent[-1]
        self.assertEqual((passed["project"], passed["argv"]), ("proj", ["true"]))
        self.assertGreaterEqual(passed["ran_seconds"], 0)
        self.assertGreaterEqual(passed["waited_seconds"], 0)
        self.assertIn("Recent:", self.status())
        self.assertIn("passed", self.status())

    def test_a_job_that_vanished_is_reported_lost(self):
        gate, cmd = self.gate()
        holder = self.run_job(*cmd, start_new_session=True)
        wait_for(lambda: self.running() and self.running()[0].get("child_pid"), what="child")
        os.killpg(holder.pid, signal.SIGKILL)  # our own job and its command
        holder.wait()
        (lost,) = wait_for(lambda: self.data()["recent"], what="the record")
        self.assertEqual((lost["outcome"], lost["exit"]), ("lost", None))

    def test_only_the_latest_results_are_kept(self):
        old = [{"id": str(i), "project": "p", "argv": [], "cwd": "/", "outcome": "passed",
                "ended_at": 0, "started_at": 0, "ran_seconds": 1} for i in range(50)]
        self.seed_state(recent=old)
        self.assertEqual(self.finish(self.run_job("true"))[0], 0)
        recent = self.state()["recent"]
        self.assertEqual((len(recent), recent[0]["id"]), (50, "1"))

    def test_unknown_status_flag_is_a_usage_error(self):
        self.assertEqual(self.finish(self.start(["status", "--jsn"]))[0], 2)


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
        script = f"{shlex.join(MACQ)} run -- echo inner; true"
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
        cases = yes + no
        table = os.path.join(self.tmp, "table")
        commands = os.path.join(self.tmp, "commands")
        with open(table, "w") as t, open(commands, "w") as c:
            for pid, (comm, command) in enumerate(cases, 900001):
                t.write(f"{pid} 1 S {comm}\n")
                c.write(f"{pid} {command}\n")
        env = self.fake_ps(f'case "$*" in *comm=*) cat "{table}"; exit;; '
                           f'*command=*) for asked; do :; done; '
                           f'awk -v asked=",$asked," \'index(asked, "," $1 ",")\' "{commands}"; exit;; esac')
        del env["MACQ_WATCH"]  # the real list
        rc, out, err = self.finish(self.start(["status", "--json"], env=env))
        self.assertEqual(rc, 0, err)
        found = [cases[b["pid"] - 900001] for b in json.loads(out)["outside"]]
        self.assertEqual(found, yes)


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

    def test_only_the_last_ten_durations_are_kept(self):
        key = json.dumps(["proj", ["true"]])
        self.seed_state(history={key: list(range(100, 110))})
        self.assertEqual(self.finish(self.run_job("true"))[0], 0)
        durations = self.state()["history"][key]
        self.assertEqual((len(durations), durations[0]), (10, 101))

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


class CommandLine(Base):
    def test_help_goes_to_stdout_and_a_wrong_command_to_stderr(self):
        for flag in ("-h", "--help", "help"):
            rc, out, err = self.finish(self.start([flag]))
            self.assertEqual((rc, err), (0, ""), flag)
            self.assertIn("macq run -- <command>", out)
        for args in ([], ["bogus"], ["run"], ["run", "--"]):
            rc, out, err = self.finish(self.start(args))
            self.assertEqual((rc, out), (2, ""), args)
            self.assertIn("macq run -- <command>", err)

    def test_a_file_that_cannot_be_executed_is_126(self):
        path = os.path.join(self.tmp, "plain")
        open(path, "w").close()
        rc, _, err = self.finish(self.run_job(path))
        self.assertEqual(rc, 126, err)
        self.assertEqual(self.state()["recent"][-1]["outcome"], "failed")

    def test_a_nested_command_that_cannot_start_says_why(self):
        path = os.path.join(self.tmp, "plain")
        open(path, "w").close()
        for command, code in (("macqtest-no-such-command", 127), (path, 126)):
            rc, _, err = self.finish(self.run_job(*MACQ, "run", "--", command))
            self.assertEqual(rc, code, err)
            self.assertIn("macq: %s: " % command, err)

    def test_arguments_and_input_reach_the_command_untouched(self):
        args = ["a b", "", "caf\u00e9 \u2603", "quote\"d", "--", "--next"]
        rc, out, err = self.finish(self.run_job("printf", "[%s]", *args))
        self.assertEqual((rc, out), (0, "".join("[%s]" % a for a in args)), err)
        p = self.run_job("cat", stdin=subprocess.PIPE)
        out, err = p.communicate("typed\n", timeout=60)
        self.assertEqual((p.returncode, out), (0, "typed\n"), err)


class Signals(Base):
    def looping(self, on_signal, signame):
        ready = os.path.join(self.tmp, "ready")
        body = (f"trap '{on_signal}' {signame}; echo > '{ready}'; "
                f"while [ -d '{self.tmp}' ] && [ ! -e '{self.tmp}/go' ]; do sleep 0.02; done")
        return ready, ["sh", "-c", body]

    def test_an_interrupt_sent_to_macq_alone_is_passed_on(self):
        ready, cmd = self.looping("exit 0", "INT")
        p = self.run_job(*cmd, start_new_session=True)
        wait_for(lambda: os.path.exists(ready), what="command")
        p.send_signal(signal.SIGINT)
        self.assertEqual(self.finish(p)[0], 128 + signal.SIGINT)  # though the command said 0
        self.assertEqual(self.state()["recent"][-1]["outcome"], "stopped")

    def test_ctrl_c_in_a_terminal_reaches_the_command_once(self):
        log = os.path.join(self.tmp, "log")
        ready, cmd = self.looping(f"echo x >> \"{log}\"", "INT")
        pid, terminal = pty.fork()
        if pid == 0:
            os.chdir(self.work)
            os.execve(MACQ[0], MACQ + ["run", "--"] + cmd, self.env)
        try:
            wait_for(lambda: os.path.exists(ready), what="command")
            os.write(terminal, b"\x03")
            wait_for(lambda: os.path.exists(log), what="interrupt")
            time.sleep(0.7)
            open(os.path.join(self.tmp, "go"), "w").close()
            with contextlib.suppress(OSError):
                while os.read(terminal, 1024):
                    pass
        finally:
            os.close(terminal)
        status = os.waitpid(pid, 0)[1]
        self.assertEqual(os.WEXITSTATUS(status), 128 + signal.SIGINT)
        with open(log) as f:
            self.assertEqual(f.read(), "x\n")

    def test_a_signal_the_caller_ignored_stays_ignored(self):
        previous = signal.signal(signal.SIGHUP, signal.SIG_IGN)  # as nohup does
        try:
            gate, cmd = self.gate()
            p = self.run_job(*cmd)
        finally:
            signal.signal(signal.SIGHUP, previous)
        wait_for(lambda: self.running() and self.running()[0].get("child_pid"), what="child")
        child = self.running()[0]["child_pid"]
        p.send_signal(signal.SIGHUP)
        os.kill(child, signal.SIGHUP)  # our own command: it inherited the ignore
        time.sleep(0.3)
        self.assertIsNone(p.poll())
        self.open_gate(gate)
        self.assertEqual(self.finish(p)[0], 0)


class NoProcessList(Base):
    def broken(self, match="*"):
        flag = os.path.join(self.tmp, "broken")
        return flag, self.fake_ps(
            f'[ -e "{flag}" ] && case "$*" in {match}) echo no >&2; exit 2;; esac')

    def test_cannot_join_without_it(self):
        flag, env = self.broken()
        open(flag, "w").close()
        rc, out, err = self.finish(self.run_job("echo", "hi", env=env))
        self.assertEqual((rc, out), (1, ""))
        self.assertIn("cannot read the process list", err)

    def test_nothing_starts_until_outside_builds_can_be_seen(self):
        flag, env = self.broken("*-axww*")
        open(flag, "w").close()
        p = self.run_job("echo", "hi", env=env)
        time.sleep(0.8)
        self.assertIsNone(p.poll())
        rc, out, _ = self.finish(self.start(["status"], env=env))
        self.assertIn("Running: unknown (could not list processes)", out)
        rc, out, _ = self.finish(self.start(["status", "--json"], env=env))
        self.assertIsNone(json.loads(out)["outside"])
        os.remove(flag)
        rc, out, err = self.finish(p)
        self.assertEqual((rc, out.strip()), (0, "hi"), err)
        self.assertIn("cannot list processes; not starting until I can", err)


class StateFile(Base):
    """The file is shared by every copy of macq on the Mac, old and new."""

    def git(self, *args):
        subprocess.run(["git", "-C", self.work, "-c", "user.name=t", "-c", "user.email=t@t",
                        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args],
                       check=True, capture_output=True)

    def test_history_keys_are_written_as_earlier_versions_wrote_them(self):
        args = ["echo", "caf\u00e9 \U0001F600", "a\tb\n\"c\"\\d\x7f\x01/e"]
        self.assertEqual(self.finish(self.run_job(*args))[0], 0)
        self.assertEqual(list(self.state()["history"]), [json.dumps(["proj", args])])

    def test_the_folder_of_the_checkout_is_left_out_of_history_keys(self):
        self.git("init", "-q")
        top = os.path.realpath(self.work)
        self.assertEqual(self.finish(self.run_job("echo", top + "/x"))[0], 0)
        self.assertEqual(list(self.state()["history"]), [json.dumps(["proj", ["echo", "./x"]])])

    def test_what_it_does_not_understand_is_kept(self):
        self.seed_state(future={"a": [1.5, None, True]}, history={"z": [1], "a": [2]})
        self.assertEqual(self.finish(self.run_job("true"))[0], 0)
        state = self.state()
        self.assertEqual(state["future"], {"a": [1.5, None, True]})
        self.assertEqual(list(state["history"])[:2], ["z", "a"])


if __name__ == "__main__":
    unittest.main()
