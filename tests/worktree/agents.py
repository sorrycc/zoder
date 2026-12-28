"""Agents in worktrees of their own: the whole program with a fake model, in
throwaway repositories. `run.sh` starts it once for each version of git.

    python3 tests/worktree/agents.py [test name...]

Numbers are those of the design, 05 §13.14. Needs ZIG_SDK_BIN and PROBE.
"""

import concurrent.futures
import glob
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "../sdk"))
from cases_background import TEAMS, answered, routes  # noqa: E402
from harness import FakeModel, Session, check, equal, kill_process_groups, text, tools, wait_loop, wait_until  # noqa: E402

WORKERS = 5
IGNORED = ".qoder/\nbuild/\n*.env\n"


def git(where, *words, **more):
    return subprocess.run(["git", "-C", where, *words], check=True, capture_output=True, text=True, **more).stdout


class Repo:
    """A repository with one commit, and data of the program of its own."""

    def __init__(self, ignore=IGNORED):
        self.base = os.path.realpath(tempfile.mkdtemp(prefix="qz-wt-"))
        self.path = os.path.join(self.base, "repo")
        self.data = os.path.join(self.base, "data")
        os.makedirs(os.path.join(self.path, "packages/core"))
        os.mkdir(self.data)
        git(self.path, "init", "-q", "-b", "main", ".")
        self.write("a", "one\n")
        self.write("packages/core/c", "c\n")
        if ignore:
            self.write(".gitignore", ignore)
        git(self.path, "add", ".")
        git(self.path, "commit", "-qm", "one")

    def __enter__(self):
        return self

    def __exit__(self, *rest):
        try:
            kill_process_groups(self.base)
        finally:
            shutil.rmtree(self.base, ignore_errors=True)

    def write(self, name, body):
        path = os.path.join(self.path, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(body)

    def session(self, model, script, args=("--yolo",), env=None, cwd=None, **more):
        env = {**{k: v for k, v in os.environ.items() if k.startswith("GIT_CONFIG")}, **(env or {})}
        return Session(model, script, args=["-w", cwd or self.path, *args], env=env, config=self.data, **more)

    def trees(self, name=".qoder"):
        return sorted(glob.glob(os.path.join(self.path, name, "worktrees/*")))

    def tree(self):
        found = self.trees()
        equal(len(found), 1, "number of worktrees")
        return found[0]

    def facts(self):
        """Everything of the user that must not change."""
        out = [git(self.path, "status", "--porcelain"), git(self.path, "rev-parse", "HEAD")]
        for name in (".git/config", ".git/info/exclude", ".gitignore", ".git/HEAD", "a", "packages/core/c"):
            path = os.path.join(self.path, name)
            out.append(read(path) if os.path.exists(path) else None)
        return out

    def records(self):
        return glob.glob(os.path.join(self.data, "worktree-index/*/*.json"))


def read(path):
    with open(path) as f:
        return f.read()


def agent(prompt, **more):
    return ("Agent", {"description": "About " + prompt, "prompt": prompt, "run_in_background": False, "isolation": "worktree", **more})


def later(prompt, **more):
    return agent(prompt, run_in_background=True, **more)


def bash(command, **more):
    return ("Bash", {"command": command, **more})


def write(path, content="new\n"):
    return ("Write", {"file_path": path, "content": content})


def go(s, words="go"):
    s.init()
    s.user(words)
    return s


def results(s, inner):
    """What the tools said, of agents or of the main conversation, in order."""
    out = []
    for f in s.frames:
        if f["type"] == "user" and bool(f.get("parent_tool_use_id")) == inner and isinstance(f["message"]["content"], list):
            out += [b["content"] for b in f["message"]["content"] if b["type"] == "tool_result"]
    return out


def eventually(condition, what, limit=15):
    deadline = time.monotonic() + limit
    while not condition():
        check(time.monotonic() < deadline, "no " + what)
        time.sleep(0.02)


# ---- 1, 2: two agents, and one that only reads ------------------------------


def test_01_two_agents_change_the_same_file(model):
    script = {"one": [tools(bash("echo 1 > a")), text("1")], "two": [tools(bash("echo 2 > a")), text("2")]}
    with Repo() as r:
        before = r.facts()
        with r.session(model, routes([tools(agent("one"), agent("two")), text("done")], **script)) as s:
            go(s).result()
            said = results(s, False)
        equal(r.facts(), before)
        equal(sorted(read(t + "/a") for t in r.trees()), ["1\n", "2\n"])
        for number, answer in zip("12", said):
            path, branch = [line.split(": ")[1] for line in answer.split("\n\n")[1].split("\n")]
            equal(answer.split("\n")[0], number)
            equal(read(path + "/a"), number + "\n")
            equal(git(path, "branch", "--show-current").strip(), branch)
        used = [f["tool_use_result"] for f in s.frames if f["type"] == "user" and (f.get("tool_use_result") or {}).get("kind") == "agent-result"]
        check(all(x["worktreePath"] in r.trees() and x["content"] in "12" for x in used) and len(used) == 2, used)


def test_02_an_agent_that_only_reads_leaves_nothing(model):
    with Repo() as r:
        before = r.facts()
        with r.session(model, routes([tools(agent("look")), text("done")], look=[tools(bash("cat a; mkdir build; echo x > build/o")), text("one")])) as s:
            go(s).result()
            equal(results(s, False), ["one"])
            s.end()
            s.exit(0)
        equal((r.trees(), git(r.path, "branch", "--list", "worktree-*")), ([], ""))
        equal(r.facts(), before)


def test_04_a_file_that_git_ignores_was_written_on_purpose(model):
    with Repo() as r:
        script = {"env": [tools(("Write", {"file_path": "my.env", "content": "x"})), text("ok")]}
        with r.session(model, routes([tools(agent("env")), text("done")], **script)) as s:
            go(s).result()
            check("worktreePath: " in results(s, False)[0], "not told")
        equal(read(r.tree() + "/my.env"), "x")


DEEPER = {"QODER_CLI_MAX_SUBAGENT_SPAWN_DEPTH": "2"}


def test_04_an_agent_without_a_worktree_of_its_own_wrote_it(model):
    inner = ("Agent", {"description": "Inner", "prompt": "inner", "run_in_background": False})
    with Repo() as r:
        script = {"outer": [tools(inner), text("ok")], "inner": [tools(write("my.env", "x")), text("ok")]}
        with r.session(model, routes([tools(agent("outer")), text("done")], **script), env=DEEPER) as s:
            go(s).result()
            check("worktreePath: " in results(s, False)[0], "not told")
        equal(read(r.tree() + "/my.env"), "x")


def test_04_the_worktree_waits_for_an_agent_that_goes_on_there(model):
    inner = ("Agent", {"description": "Inner", "prompt": "inner", "run_in_background": True})
    for command, left in (("sleep 2; echo work > new", 1), ("sleep 2; ls", 0)):
        with Repo() as r:
            script = {"outer": [tools(inner), text("ok")], "inner": [tools(bash(command, timeout=9000)), text("ok")]}
            with r.session(model, routes([tools(agent("outer")), text("done")], **script), env=DEEPER) as s:
                go(s).result()
                equal(len(r.trees()), 1, "while it works")
                s.end()
                s.exit(0)
            equal(len(r.trees()), left, "afterwards")
            if left:
                equal(read(r.tree() + "/new"), "work\n")


def test_04_an_agent_that_goes_on_there_writes_what_git_ignores(model):
    inner = ("Agent", {"description": "Inner", "prompt": "inner", "run_in_background": True})
    with Repo() as r:
        script = {"outer": [tools(inner), text("ok")], "inner": [tools(bash("sleep 1.5", timeout=9000)), tools(write("my.env", "x")), text("ok")]}
        with r.session(model, routes([tools(agent("outer")), text("done")], **script), env=DEEPER) as s:
            go(s).result()
            check(not os.path.exists(r.tree() + "/my.env"), "too early")
            s.end()
            s.exit(0)
        equal(read(r.tree() + "/my.env"), "x")


# ---- 5: nothing to make a worktree of ---------------------------------------


def test_05_without_a_repository_nothing_runs(model):
    base = os.path.realpath(tempfile.mkdtemp(prefix="qz-wt-"))
    try:
        for name, words in (("none", None), ("empty", ["init", "-q"]), ("bare", ["init", "-q", "--bare"])):
            where = os.path.join(base, name)
            os.mkdir(where)
            if words:
                git(where, *words)
            before = sorted(os.listdir(where))
            script = {"work": [tools(bash("touch wrong")), text("never")]}
            with Session(model, routes([tools(agent("work")), text("done")], **script), args=["-w", where, "--yolo"]) as s:
                go(s).result()
                check(results(s, False)[0].startswith("Agent 'general-purpose' failed. Error: Cannot create an isolated worktree: "), results(s, False))
                equal(len(s.requests()), 2)
            equal(sorted(os.listdir(where)), before)
    finally:
        shutil.rmtree(base)


# ---- 6, 7, 8: where the agent may write -------------------------------------


def attempts(model, r, paths, args, content="new\n", **more):
    """What happens to a Write for each path; `{wt}` is the worktree."""
    seen = {}

    def script(body, number):
        first = next(m for m in body["messages"] if m["role"] == "user")["content"]
        texts = [first] if isinstance(first, str) else [b.get("text", "") for b in first]
        if "try" not in texts:
            seen["main"] = seen.get("main", 0) + 1
            return tools(agent("try")) if seen["main"] == 1 else text("done")
        n = seen["try"] = seen.get("try", 0) + 1
        where = next(t.split("isolated git worktree at: ")[1].split("\n")[0] for t in texts if "<worktree_context>" in t)
        seen["context"] = next(t for t in texts if "<worktree_context>" in t)
        return tools(write(paths[n - 1].replace("{wt}", where), content)) if n <= len(paths) else text("over")

    with r.session(model, script, args=args, **more) as s:
        go(s).result()
        return [("refused" if a.startswith("Error") else "written", a) for a in results(s, True)], seen["context"], results(s, False)[0]


def test_06_the_checkout_of_the_parent_is_closed_too(model):
    with Repo() as r:
        mine = os.path.join(r.base, "mine")
        git(r.path, "worktree", "add", "-q", "-b", "mine", mine)
        with open(mine + "/a", "w") as f:
            f.write("changed\n")
        got, context, answer = attempts(model, r, [r.path + "/a", mine + "/a", mine + "/new", "{wt}/a"], ["--yolo"], cwd=mine)
        equal([x[0] for x in got], ["refused"] * 3 + ["written"])
        for _, why in got[:3]:
            check("is in the main working tree. Use the matching path under " + r.path + "/.qoder/worktrees/" in why, why)
        equal((read(r.path + "/a"), read(mine + "/a"), os.path.exists(mine + "/new")), ("one\n", "changed\n", False))
        check("The main working tree is at %s." % r.path in context, context)
        check("Note: the worktree starts from " in answer and "Uncommitted changes in your checkout are not included." in answer, answer)


def test_06_what_the_worktree_starts_from(model):
    with Repo() as r:
        git(r.base, "clone", "-q", "--bare", r.path, "origin.git")
        git(r.path, "remote", "add", "origin", r.base + "/origin.git")
        git(r.path, "fetch", "-q", "origin")
        r.write("two", "two\n")
        git(r.path, "add", "two")
        git(r.path, "commit", "-qm", "two")
        look = {"look": [tools(bash("ls")), text("ok")]}
        for settings, there in ((None, False), ({"worktree": {"baseRef": "head"}}, True)):
            with r.session(model, routes([tools(agent("look")), text("done")], **look), settings=settings) as s:
                go(s).result()
                equal("two" in results(s, True)[0].split("\n"), there)
                outer = results(s, False)[0]
                equal("Note: the worktree starts from " in outer and "(origin/main)" in outer, not there)


def test_07_a_subdirectory_with_blanks(model):
    with Repo() as r:
        with r.session(model, routes([tools(agent("where")), text("done")], where=[tools(bash("pwd; touch 'ein 目录'")), text("ok")]), cwd=r.path + "/packages/core") as s:
            go(s).result()
            equal(results(s, True)[0].strip(), r.tree() + "/packages/core")
            check(os.path.exists(r.tree() + "/packages/core/ein 目录"), "not there")


def test_08_what_is_protected(model):
    for args, expected in ((["--permission-mode", "accept_edits"], "refused"), (["--yolo"], None)):
        protected(model, args, expected)


def protected(model, args, expected):
    with Repo() as r:
        other = git(r.path, "worktree", "add", "-q", "-b", "other", ".qoder/worktrees/agent-other") or r.path + "/.qoder/worktrees/agent-other"
        os.symlink(r.path, r.path + "/packages/up")
        git(r.path, "add", "packages/up")
        git(r.path, "commit", "-qm", "link")
        fine = ["{wt}/src/a.ts", "{wt}/.qoder/skills/x/SKILL.md", "src/../src/b.ts"]
        guarded = ["{wt}/.qoder/settings.json", "{wt}/.husky/pre-commit", "{wt}/.QODER/settings.json", "{wt}/src/../.vscode/tasks.json", "{wt}/.git"]
        closed = [r.path + "/src/a.ts", r.path + "/a", other + "/a", "{wt}/../agent-other/a", "{wt}/../../../a", "{wt}/packages/up/a", r.path + "/.qoder/settings.json"]
        before = r.facts()
        got, _, _ = attempts(model, r, fine + guarded + closed, args, content="{}\n", settings={"worktree": {"baseRef": "head"}})
        what = [x[0] for x in got]
        equal(what[:3], ["written"] * 3, args)
        # With --yolo they need no approval, as anywhere else.
        equal(what[3:8], [expected or "written"] * 5, args)
        if expected == "refused":
            for _, why in got[3:8]:
                check("Invalid JSON" not in why, why)
        equal(what[8:], ["refused"] * 7, args)
        for _, why in got[8:]:
            check("is in the main working tree" in why, why)
        equal(r.facts(), before)
        equal(read(other + "/a"), "one\n")


# ---- 9: git from outside ----------------------------------------------------


def test_09_variables_of_git_do_not_reach_the_agent(model):
    with Repo() as r:
        main = r.path + "/.git"
        script = {"commit": [tools(bash("echo 2 > a && git commit -qam two && git log --oneline | wc -l")), text("ok")]}
        with r.session(model, routes([tools(agent("commit")), text("done")], **script), env={"GIT_DIR": main, "GIT_WORK_TREE": r.path, "GIT_INDEX_FILE": main + "/index"}) as s:
            go(s).result()
            equal(results(s, True)[0].strip(), "2")
        equal(git(r.path, "log", "--oneline").count("\n"), 1)
        equal(git(r.tree(), "log", "--oneline").count("\n"), 2)
        equal(git(r.path, "status", "--porcelain"), "")


# ---- 11, 12: many, and a crash ----------------------------------------------


def test_11_many_agents_of_two_programs(model):
    def one(r, letter):
        names = ["%s%d" % (letter, i) for i in range(10)]
        script = {n: [tools(bash("echo %s > mine" % n)), text(n)] for n in names}
        with r.session(model, routes([tools(*[agent(n) for n in names]), text("done")], **script)) as s:
            s.init()
            s.user("go")
            s.result(40)
            return [a.split("\n")[0] for a in results(s, False)], names

    with Repo() as r, concurrent.futures.ThreadPoolExecutor(2) as pool:
        for got, names in pool.map(lambda letter: one(r, letter), "xy"):
            equal(got, names)
        equal(sorted(read(t + "/mine").strip() for t in r.trees()), sorted("%s%d" % (c, i) for c in "xy" for i in range(10)))
        git(r.path, "fsck", "--no-dangling")


def test_12_after_a_crash(model):
    waits = wait_until("never", 0.1)
    script = {"dirty": [tools(bash("echo work > new; " + waits))], "clean": [tools(bash("echo x > x.env; " + waits))]}
    with Repo() as r:
        with r.session(model, routes([tools(agent("dirty"), agent("clean"))], **script)) as s:
            go(s)
            eventually(lambda: sum(os.path.exists(t + "/" + n) for t in r.trees() for n in ("new", "x.env")) == 2, "work")
            os.kill(s.process.pid, signal.SIGKILL)
            s.process.wait()
        equal(len(r.trees()), 2)

        def again():
            with r.session(model, routes([tools(agent("look")), text("done")], look=[text("ok")])) as s:
                go(s).result()

        again()
        equal(len(r.trees()), 2, "too young to be removed")
        for path in r.records():
            v = json.loads(read(path))
            v["created_ms"] -= 48 * 3600 * 1000
            with open(path, "w") as f:
                json.dump(v, f)
        again()
        equal(read(r.tree() + "/new"), "work\n")


def test_12_what_git_ignores_after_a_crash(model):
    script = {"env": [tools(write("my.env", "x")), tools(bash("touch there; rm there; echo > x.env; " + wait_until("never", 0.1)))]}
    with Repo() as r:
        with r.session(model, routes([tools(agent("env"))], **script)) as s:
            go(s)
            eventually(lambda: any(os.path.exists(t + "/x.env") for t in r.trees()), "work")
            os.kill(s.process.pid, signal.SIGKILL)
            s.process.wait()
        for path in r.records():
            v = json.loads(read(path))
            v["created_ms"] -= 48 * 3600 * 1000
            with open(path, "w") as f:
                json.dump(v, f)
        with r.session(model, routes([tools(agent("look")), text("done")], look=[text("ok")])) as s:
            go(s).result()
        equal(read(r.tree() + "/my.env"), "x")


# ---- 13, 14: stopping and going on ------------------------------------------


def test_13_a_stopped_agent_keeps_what_it_wrote(model):
    # It goes on writing for a moment after it was told to stop.
    script = {"write": [tools(bash("trap 'sleep 0.4; echo last > last; exit' TERM; echo first > first; " + wait_loop(0.05)))]}
    with Repo() as r:
        with r.session(model, routes([tools(later("write")), text("waiting")], **script)) as s:
            go(s)
            answered(s)
            eventually(lambda: r.trees() and os.path.exists(r.trees()[0] + "/first"), "first")
            s.ok("stop_task", task_id=next(f for f in s.frames if f.get("subtype") == "task_started")["task_id"])
            s.end()
            s.exit(0)
        equal((read(r.tree() + "/first"), read(r.tree() + "/last")), ("first\n", "last\n"))


def test_13_commands_that_outlive_the_agent(model):
    # The worktree stays closed to others and is only checked when they ended.
    for makes in (True, False):
        tail = "echo late > late" if makes else "true"
        with Repo() as r:
            flag = os.path.join(r.base, "go")
            command = wait_until(flag, 0.02) + "; " + tail
            script = {"park": [tools(bash(command, run_in_background=True)), text("interim"), text("final")]}
            with r.session(model, routes([tools(later("park")), text("waiting"), text("heard"), text("heard")], **script)) as s:
                go(s)
                s.until(lambda f: f.get("subtype") == "task_notification", "first end")
                tree = r.tree()
                check(held(tree), "the lock is gone")
                with open(flag, "w"):
                    pass
                s.until(lambda f: f.get("subtype") == "task_notification", "second end")
                s.end()
                s.exit(0)
            equal(r.trees(), [tree] if makes else [])
            if makes:
                equal(read(tree + "/late"), "late\n")


def held(tree):
    out = subprocess.run([os.environ["PROBE"], "reopen", tree, "nobody"], capture_output=True, text=True, env={**os.environ, "QODER_CONFIG_DIR": tree.split("/repo/")[0] + "/data"}).stdout
    return "error=Busy" in out


def send(to, message):
    return ("SendMessage", {"to": to, "summary": "s", "message": message})


def test_14_going_on(model):
    look = "pwd; cat a; ls"
    for first, between, told in (
        ("echo 2 > a", None, "2\n"),
        ("true", None, "one\n"),  # removed, and made again
        ("echo 2 > a", "delete", "its worktree {} no longer exists."),
        ("echo 2 > a", "hold", "its worktree is in use by another process."),
    ):
        script = {"work": [tools(bash(first)), text("first"), tools(bash(look)), text("second")]}
        main = [tools(later("work")), text("waiting"), text("heard"), tools(send("general-purpose", "go on")), text("sent"), text("heard")]
        with Repo() as r:
            with r.session(model, routes(main, **script), env=TEAMS) as s:
                go(s)
                s.until(lambda f: f.get("subtype") == "task_notification", "end")
                s.result()
                record = json.loads(read(r.records()[0]))
                tree = record["path"]
                equal(os.path.exists(tree), first != "true")
                holder = None
                try:
                    if between == "delete":
                        git(r.path, "worktree", "remove", "--force", tree)
                    elif between == "hold":
                        hold = "import fcntl,sys,time; f=open(sys.argv[1]); fcntl.flock(f, fcntl.LOCK_EX); print('held', flush=True); time.sleep(60)"
                        holder = subprocess.Popen([sys.executable, "-c", hold, r.records()[0][:-5] + ".lock"], stdout=subprocess.PIPE)
                        holder.stdout.readline()
                    s.user("more")
                    if between:
                        answer = s.until(lambda f: f["type"] == "user" and "could not be resumed" in json.dumps(f), "refusal")
                        check(told.format(tree) in json.dumps(answer), answer)
                    else:
                        s.until(lambda f: f.get("subtype") == "task_notification", "second end")
                        equal(results(s, True)[-1], tree + "\n" + told + "a\npackages")
                finally:
                    if holder:
                        holder.kill()
                        holder.wait()
            equal(read(r.path + "/a"), "one\n")


def test_14_going_on_in_another_process(model):
    with Repo() as r:
        script = {"work": [tools(bash("echo 2 > a")), text("first"), tools(bash("pwd; cat a")), text("second")]}
        with r.session(model, routes([tools(later("work")), text("waiting"), text("heard")], **script), env=TEAMS) as s:
            go(s)
            task = s.until(lambda f: f.get("subtype") == "task_notification", "end")["task_id"]
            session = next(f for f in s.frames if f.get("subtype") == "init")["session_id"]
            s.end()
            s.exit(0)
        tree = r.tree()
        script = {"work": [tools(bash("pwd; cat a")), text("second")]}
        with r.session(model, routes([tools(send(task, "go on")), text("sent"), text("heard")], **script), env=TEAMS, args=["--yolo", "--resume", session]) as s:
            go(s, "again")
            s.until(lambda f: f.get("subtype") == "task_notification", "second end")
            equal(results(s, True), [tree + "\n2"])


def test_14_an_agent_that_shared_a_worktree_never_goes_on_elsewhere(model):
    inner = ("Agent", {"description": "Inner", "prompt": "inner", "run_in_background": False})
    env = {**TEAMS, **DEEPER}
    script = {"outer": [tools(inner), text("ok")], "inner": [text("first"), tools(bash("pwd; echo wrong > a")), text("second")]}

    def refused(s, why):
        answer = s.until(lambda f: f["type"] == "user" and "SendMessage" not in json.dumps(f) and '\\"success\\"' in json.dumps(f), "answer")
        check("could not be resumed: " + why in json.dumps(answer), answer)

    with Repo() as r:
        seen = {}

        def main(body, number):
            n = seen["n"] = seen.get("n", 0) + 1
            return tools(agent("outer")) if n == 1 else tools(send(seen["task"], "go on")) if n in (3, 5) else text("done")

        def both(body, number, others=routes([text("unused")], **script)):
            texts = json.dumps(next(m for m in body["messages"] if m["role"] == "user"))
            return others(body, number) if '"text": "outer"' in texts or '"text": "inner"' in texts else main(body, number)

        with r.session(model, both, env=env) as s:
            go(s).result()
            seen["task"] = next(f for f in s.frames if f.get("subtype") == "task_started" and f["description"] == "Inner")["task_id"]
            session = next(f for f in s.frames if f.get("subtype") == "init")["session_id"]
            equal(r.trees(), [])
            s.user("more")  # the worktree is gone
            refused(s, "the directory it worked in no longer exists.")
            s.end()
            s.exit(0)
        with r.session(model, both, env=env, args=["--yolo", "--resume", session]) as s:
            go(s, "again")
            refused(s, "it has no worktree of its own to go on in.")
        equal(read(r.path + "/a"), "one\n")


# ---- 17, 19, 20, 22: neighbors ----------------------------------------------


def test_17_worktrees_of_others_stay_as_they_are(model):
    with Repo() as r:
        for n, name in enumerate(("agent-qc-11111111", "agent-qc-22222222")):
            git(r.path, "worktree", "add", "-q", "-b", "worktree-" + name, ".qoder/worktrees/" + name)
            if n:
                with open(r.path + "/.git/worktrees/%s/qoder-worktree.json" % name, "w") as f:
                    f.write('{"version":1,"ownerSessionId":"qc","ownerPid":0}')
        git(r.path, "worktree", "add", "-q", "-b", "own", r.base + "/own")

        def others():
            out = [git(r.path, "for-each-ref"), git(r.path, "worktree", "list")]
            for where in (r.trees()[0], r.trees()[1], r.base + "/own"):
                out += [sorted(os.listdir(where)), os.stat(where).st_mtime, git(where, "status", "--porcelain")]
            return out

        before = others()
        with r.session(model, routes([tools(agent("look")), text("done")], look=[tools(bash("ls")), text("ok")])) as s:
            go(s).result()
        equal(others(), before)


def test_20_the_parent_does_not_find_the_copies(model):
    for ignore, name in ((IGNORED, ".qoder"), ("", ".qoder"), ("", "abc")):
        with Repo(ignore) as r:
            grep = ("Grep", {"pattern": "one", "output_mode": "files_with_matches"})
            find = ("Glob", {"pattern": "**/a"})
            script = {"work": [tools(write("a", "one more\n")), tools(grep, find), text("ok")]}
            seen = {}

            def main(body, number):
                n = seen["n"] = seen.get("n", 0) + 1
                if n == 1:
                    return tools(agent("work"))
                if n == 2:
                    return tools(grep, find)
                return tools(("Grep", {**grep[1], "path": r.trees(name)[0]})) if n == 3 else text("done")

            def both(body, number, inner=routes([text("unused")], **script)):
                texts = json.dumps(next(m for m in body["messages"] if m["role"] == "user"))
                return inner(body, number) if '"text": "work"' in texts else main(body, number)

            with r.session(model, both, env={"QODER_CONFIG_DIR_NAME": name}) as s:
                go(s).result()
                own = results(s, True)
                check(all("Found 1 file" in x or x.strip().endswith("/a") or x.strip() == "a" for x in own[1:]), own)
                _, mine, files, there = results(s, False)
                check("worktrees" not in mine + files and "a" in mine.split("\n") + files.split("\n") or r.path + "/a" in files, (mine, files))
                check("a" in there, there)
                stderr = s.stderr()
            notice = "%s/worktrees/ is not ignored by Git" % name
            equal(stderr.count(notice), 0 if ignore else 1)
            equal("Do not add %s/worktrees/ to Git." % name in results(s, False)[0], not ignore)
            if name == "abc":
                check(not os.path.exists(r.path + "/.qoder"), "something in .qoder")
            equal(os.path.exists(r.path + "/.gitignore"), bool(ignore))


def test_hooks_for_worktrees_are_explained(model):
    hooks = {"WorktreeCreate": [{"hooks": [{"type": "command", "command": "touch ran"}]}]}
    with Repo() as r:
        with r.session(model, routes([tools(agent("one"), agent("two")), text("done")], one=[text("1")], two=[text("2")]), settings={"hooks": hooks}) as s:
            go(s).result()
            equal(s.stderr().count("using git worktree."), 1)
        check(not os.path.exists(r.path + "/ran"), "it ran")


def enter_wt(**kw):
    return ("EnterWorktree", kw)


def exit_wt(**kw):
    return ("ExitWorktree", kw)


def test_main_worktree_behind_origin_and_dirty_checks(model):
    with Repo() as r:
        origin = os.path.join(r.base, "origin.git")
        peer = os.path.join(r.base, "peer")
        git(r.path, "clone", "-q", "--bare", ".", origin)
        git(r.path, "remote", "add", "origin", origin)
        git(r.path, "fetch", "-q", "origin")
        git(r.path, "clone", "-q", origin, peer)
        with open(os.path.join(peer, "ahead.txt"), "w") as f:
            f.write("ahead\n")
        git(peer, "add", "ahead.txt")
        git(peer, "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-qm", "ahead")
        git(peer, "push", "-q", "origin", "HEAD")
        git(r.path, "fetch", "-q", "origin")

        script = [
            tools(enter_wt(name="feat-clean")),
            tools(exit_wt(action="remove")),
            tools(enter_wt(name="feat-clean")),
            tools(bash("echo c > c.txt && git add c.txt && git -c user.name=t -c user.email=t@e commit -qm wt && echo u > u.txt")),
            tools(exit_wt(action="remove")),
            tools(exit_wt(action="remove", discard_changes=True)),
            text("done"),
        ]
        with r.session(model, routes(script)) as s:
            go(s).result(30)
            res = results(s, False)
            check("Created worktree at" in res[0], res[0])
            check("Exited and removed worktree at" in res[1], res[1])
            check("Created worktree at" in res[2], res[2])
            check("1 uncommitted file(s) and 1 unpushed commit(s)" in res[4], res[4])
            check("Exited and removed worktree at" in res[5], res[5])
        equal(r.trees(), [])
        equal(git(r.path, "branch", "--list", "worktree-feat-clean").strip(), "")


def test_main_worktree_failed_remove_stays_and_retries(model):
    with Repo() as r:
        script = [
            tools(enter_wt(name="lock-wt")),
            tools(bash("git worktree lock .")),
            tools(exit_wt(action="remove")),
            tools(bash("pwd -P")),
            tools(bash("git worktree unlock .")),
            tools(exit_wt(action="remove")),
            text("done"),
        ]
        with r.session(model, routes(script)) as s:
            go(s).result(30)
            res = results(s, False)
            check("The session remains in the worktree so it can be inspected or retried." in res[2], res[2])
            check("lock-wt" in res[3], res[3])
            check("Exited and removed worktree at" in res[5], res[5])
        equal(r.trees(), [])
        equal(git(r.path, "branch", "--list", "worktree-lock-wt").strip(), "")


def test_main_worktree_resume_qc_pending_exit(model):
    with Repo() as r:
        with r.session(model, routes([tools(enter_wt(name="pend-wt")), text("in-wt")])) as s:
            go(s).result(30)
            sid = next(f for f in s.frames if f.get("subtype") == "init")["session_id"]
        wt_path = os.path.join(r.path, ".qoder/worktrees/pend-wt")
        check(os.path.isdir(wt_path), "worktree exists")
        # Append a QC-format worktree-state with pendingExit inside worktreeSession.
        transcripts = glob.glob(os.path.join(r.data, "projects", "*", sid + ".jsonl"))
        equal(len(transcripts), 1, "transcript file")
        with open(transcripts[0], "a") as f:
            f.write(json.dumps({
                "type": "worktree-state",
                "sessionId": sid,
                "worktreeSession": {
                    "originalCwd": r.path,
                    "worktreePath": wt_path,
                    "worktreeCwd": wt_path,
                    "worktreeName": "pend-wt",
                    "worktreeBranch": "worktree-pend-wt",
                    "sessionId": sid,
                    "lifecycle": "owner",
                    "pendingExit": True,
                },
                "timestamp": "2026-01-01T00:00:00.000Z",
            }) + "\n")
        # Resume from inside the worktree: must NOT stay in worktree; returns to original repo and releases owner.
        with r.session(model, routes([tools(bash("pwd -P")), text("resumed")]), args=["--yolo", "--resume", sid], cwd=wt_path) as s:
            go(s, "continue").result(30)
            res = results(s, False)
            equal(res[0].strip(), r.path)
        owner_file = os.path.join(r.path, ".git/worktrees/pend-wt/qoder-worktree.json")
        check(not os.path.exists(owner_file), "owner metadata released on pendingExit settle")


def test_main_worktree_takeover_and_switched_branch(model):
    with Repo() as r:
        git(r.path, "branch", "user-keep")
        # Session 1 enters and exits process without ExitWorktree -> ownerPid: 0.
        with r.session(model, routes([tools(enter_wt(name="take-sw")), text("s1-done")])) as s:
            go(s).result(30)
        # Session 2 takes over by name, switches to user-keep, and removes: user-keep must survive!
        script2 = [
            tools(enter_wt(name="take-sw")),
            tools(bash("git checkout -q user-keep")),
            tools(exit_wt(action="remove")),
            text("s2-done"),
        ]
        with r.session(model, routes(script2)) as s:
            go(s).result(30)
            res = results(s, False)
            check("resumed existing worktree" in res[0] and "attached" not in res[0], res[0])
            check("Exited and removed worktree at" in res[2], res[2])
        equal(r.trees(), [])
        equal(git(r.path, "branch", "--list", "worktree-take-sw").strip(), "")
        equal(git(r.path, "branch", "--list", "user-keep").strip(), "user-keep")


def test_main_worktree_protects_ignored_files(model):
    with Repo(ignore=".qoder/\n*.env\nbuild/\nnode_modules/\n*.ipynb\n") as r:
        r.write(".worktreeinclude", "seed.env\n")
        r.write("seed.env", "SEED=1\n")
        git(r.path, "add", ".worktreeinclude")
        git(r.path, "commit", "-qm", "include")

        # 1. Untouched .worktreeinclude copy + disposable build products allow clean remove.
        script_clean = [
            tools(enter_wt(name="ign-clean")),
            tools(bash("mkdir -p node_modules/pkg build && echo m > node_modules/pkg/index.js && echo o > build/app.o")),
            tools(exit_wt(action="remove")),
            text("clean-done"),
        ]
        with r.session(model, routes(script_clean)) as s:
            go(s).result(30)
            res = results(s, False)
            check("Exited and removed worktree at" in res[2], res[2])
        equal(r.trees(), [])

        # 2. Write, Edit, NotebookEdit, Bash .env, and nested git repo under build/ are protected,
        #    and Write tracking persists across --resume.
        nb_body = '{"cells":[{"cell_type":"code","metadata":{},"outputs":[],"source":["x = 1"]}],"metadata":{},"nbformat":4,"nbformat_minor":5}\n'
        script_dirty = [
            tools(enter_wt(name="ign-dirty")),
            tools(write("written.env", "W=1\n")),
            tools(write("build/intentional.txt", "keep\n")),
            tools(("Read", {"file_path": "seed.env"})),
            tools(("Edit", {"file_path": "seed.env", "old_string": "SEED=1", "new_string": "SEED=2"})),
            tools(write("notes.ipynb", nb_body)),
            tools(("NotebookEdit", {"notebook_path": "notes.ipynb", "cell_number": 0, "new_source": "x = 2", "edit_mode": "replace"})),
            tools(bash("echo B=1 > bash.env && mkdir -p build/subrepo && git -C build/subrepo init -q -b main && echo s > build/subrepo/s && git -C build/subrepo add s && git -C build/subrepo -c user.name=t -c user.email=t@e commit -qm sub")),
            tools(exit_wt(action="remove")),
            text("still-in-wt"),
        ]
        with r.session(model, routes(script_dirty)) as s:
            go(s).result(30)
            sid = next(f for f in s.frames if f.get("subtype") == "init")["session_id"]
            res = results(s, False)
            refusal = res[8]
            for want in ("bash.env", "build/intentional.txt", "build/subrepo (nested git repository)", "notes.ipynb", "seed.env", "written.env", "discard_changes: true"):
                check(want in refusal, (want, refusal))
        wt = r.tree()
        check(os.path.exists(wt + "/written.env") and os.path.exists(wt + "/build/intentional.txt"), "files preserved")

        # Resume in a new process: QODER_WRITES still protects build/intentional.txt even after deleting other files!
        for name in ("written.env", "bash.env", "notes.ipynb"):
            os.remove(wt + "/" + name)
        with open(wt + "/seed.env", "w") as f:
            f.write("SEED=1\n")
        shutil.rmtree(wt + "/build/subrepo")
        script_resume = [
            tools(exit_wt(action="remove")),
            tools(exit_wt(action="remove", discard_changes=True)),
            text("removed-after-resume"),
        ]
        with r.session(model, routes(script_resume), args=["--yolo", "--resume", sid]) as s:
            go(s, "resume").result(30)
            res = results(s, False)
            check("build/intentional.txt" in res[0] and "discard_changes: true" in res[0], res[0])
            check("Exited and removed worktree at" in res[1], res[1])
        equal(r.trees(), [])


def test_main_worktree_reused_branch_and_subdir_attach(model):
    with Repo() as r:
        git(r.path, "branch", "worktree-pre")
        git(r.path, "worktree", "add", "-q", "-b", "ext-wt-br", ".qoder/worktrees/root-wt")
        os.makedirs(os.path.join(r.path, ".qoder/worktrees/root-wt/sub"), exist_ok=True)
        script = [
            tools(enter_wt(name="pre")),
            tools(exit_wt(action="remove")),
            tools(enter_wt(path=".qoder/worktrees/root-wt/sub")),
            tools(enter_wt(path=".qoder/worktrees/root-wt")),
            tools(exit_wt(action="keep")),
            text("done"),
        ]
        with r.session(model, routes(script)) as s:
            go(s).result(30)
            res = results(s, False)
            check("Created worktree at" in res[0], res[0])
            check("Exited and removed worktree at" in res[1], res[1])
            check("not registered by git" in res[2], res[2])
            check("Entered worktree at" in res[3], res[3])
            check("Exited worktree. Your work is preserved" in res[4], res[4])
        equal(git(r.path, "branch", "--list", "worktree-pre").strip(), "worktree-pre")


def main():
    wanted = sys.argv[1:]
    cases = [(n[5:], f) for n, f in globals().items() if n.startswith("test_") and (not wanted or n in wanted or n[5:] in wanted)]
    model = FakeModel()

    def run(case):
        try:
            case[1](model)
        except Exception as e:  # noqa: BLE001 - every failure is reported
            return "FAIL [%s] agents: %s\n  %s: %s" % (subprocess.run(["git", "--version"], capture_output=True, text=True).stdout.strip(), case[0], type(e).__name__, e)

    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        failures = [x for x in pool.map(run, cases) if x]
    for x in failures:
        print(x)
    print("%d/%d agent tests passed" % (len(cases) - len(failures), len(cases)))
    sys.stdout.flush()
    os._exit(1 if failures or not cases else 0)


if __name__ == "__main__":
    main()
