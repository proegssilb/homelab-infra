#!/usr/bin/env python3
"""issue-queue: work a GitHub repo's open issues one at a time with Pi, until none are left.

Run it from a checkout of the repo (its `origin` is the GitHub repo):

  issue-queue [--label L] [--dry-run]        all open issues (or those labelled L), oldest first

For each issue: a git worktree on branch issue-<N> from the default branch, then
`pi --mode json` with the issue's text and comments, in a Pi session named after the issue. If Pi
stops without committing (an error, a crash, a timeout), the same session is told to continue, up
to --attempts times. With commits, the queue (not the model) pushes the branch to the fork and
opens a PR "Fixes #N". Pi runs with --no-approve: a repo's own .pi extensions and settings never
load unattended (its AGENTS.md still does: Pi reads context files regardless).

GitHub writes go out as whoever `gh` is logged in as, so it refuses to run as the repo's owner:
log `gh` in as a bot account with a fork of the repo (--fork, default <login>/<repo>).
One queue at a time per workspace (a lock): the lab has one model on one GPU pair, so serial is
the point.
State (what's done, failed, or blocked, and why): ~/.local/state/issue-queue/. Logs beside it
(Pi's JSON events without the token-by-token updates; the whole session is in Pi's own file).
Stdlib only.
"""
import argparse
import datetime
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

STATE_DIR = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state")) / "issue-queue"
WORKTREES = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share")) / "issue-queue" / "worktrees"
BLOCKED_FILE = "ISSUE_QUEUE_BLOCKED.md"
FINISHED = ("done", "blocked", "failed")

PROMPT = """You are working on GitHub issue #{number} in {repo}: {title}
{url}

{body}
{comments}
You are in a git checkout on branch {branch}, based on {base}. Do the work the issue asks for:
- Read the repository's own guidance first if it has any (AGENTS.md, CONTRIBUTING, README).
- Keep the change to what the issue asks; follow the code's existing conventions.
- Build it and run the relevant tests. Fix what you broke.
- Commit with git when it's done (one or more commits; mention #{number} in the message).
- Don't push and don't open a pull request: the queue does that once you've committed.

If the issue can't be done here (it's unclear or invalid, or it needs hardware, access or a
decision you don't have), don't commit. Write {blocked} in the repository root saying exactly
what blocks it, and stop.
"""

CONTINUE = """You stopped before committing. Continue the work on issue #{number} from where you \
left off, then commit. If it can't be done, write {blocked} as described before."""


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")


def run(cmd, cwd=None, check=True, capture=True):
    r = subprocess.run(cmd, cwd=cwd, text=True, capture_output=capture)
    if check and r.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd)} failed ({r.returncode}): {(r.stderr or '').strip()[-2000:]}")
    return r


def gh_json(args, cwd=None):
    return json.loads(run(["gh", *args], cwd=cwd).stdout or "null")


# ── Pure decisions (tested in issue_queue_test.py) ────────────────────────────

def references(text, number):
    """True if a PR body closes issue #number (GitHub's closing keywords)."""
    pattern = rf"\b(close[sd]?|fix(e[sd])?|resolve[sd]?)\s*:?\s+#{number}\b"
    return re.search(pattern, text or "", re.IGNORECASE) is not None


def pending(issues, prs, state):
    """The issues still to do, oldest first: not finished in `state`, no PR closing them or on
    their branch (any PR state: a closed one means someone already said no)."""
    out = []
    for issue in sorted(issues, key=lambda i: i["number"]):
        n = issue["number"]
        if state.get(str(n), {}).get("status") in FINISHED:
            continue
        if any(pr.get("headRefName") == f"issue-{n}" or references(pr.get("body"), n) for pr in prs):
            continue
        out.append(issue)
    return out


def session_name(n, started):
    """Pi session id for issue n: Pi creates it in the worktree on first use, then resumes it."""
    return f"issue-{n}-{int(started)}"


def run_outcome(lines):
    """Why a Pi run ended, from `pi --mode json` output: the last assistant message's stop reason
    ("stop", "toolUse", "length", "error", "aborted") with its error, or a failed retry."""
    outcome = None
    for line in lines:
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if not isinstance(event, dict):
            continue
        message = event.get("message") if isinstance(event.get("message"), dict) else {}
        if event.get("type") == "message_end" and message.get("role") == "assistant":
            outcome = message.get("stopReason") or "?"
            if message.get("errorMessage"):
                outcome += f": {message['errorMessage']}"
        elif event.get("type") == "auto_retry_end" and event.get("success") is False:
            outcome = f"error: {event.get('finalError') or 'retries exhausted'}"
    return outcome


def loggable(line):
    """Whether a JSON event line goes in the queue's log: token deltas don't (message_end
    carries the whole message)."""
    return not line.startswith('{"type":"message_update"')


def prompt_for(issue, comments, repo, base):
    shown = "".join(
        f"\nComment by {c.get('author', {}).get('login', '?')}:\n{c.get('body', '').strip()}\n" for c in comments
    )
    return PROMPT.format(
        number=issue["number"], repo=repo, title=issue["title"], url=issue["url"],
        body=(issue.get("body") or "(no description)").strip(),
        comments=f"\nComments:{shown}" if shown else "",
        branch=f"issue-{issue['number']}", base=base, blocked=BLOCKED_FILE,
    )


def refuse_login(login, repo):
    """Why the queue must not run as this gh login, or None."""
    owner = repo.split("/")[0]
    if login.lower() == owner.lower():
        return (f"gh is logged in as {login}, the owner of {repo}: PRs would be posted under the owner's name. "
                "Log gh in as a bot account (gh auth login) with a fork of the repo.")
    return None


# ── The queue ─────────────────────────────────────────────────────────────────

class Queue:
    def __init__(self, args):
        self.args = args
        self.cwd = Path.cwd()
        info = gh_json(["repo", "view", "--json", "nameWithOwner,defaultBranchRef"], cwd=self.cwd)
        self.repo = args.repo or info["nameWithOwner"]
        self.base = info["defaultBranchRef"]["name"]
        self.login = run(["gh", "api", "user", "--jq", ".login"]).stdout.strip()
        self.fork = args.fork or f"{self.login}/{self.repo.split('/')[1]}"
        self.slug = self.repo.replace("/", "__")
        self.state_path = STATE_DIR / f"{self.slug}.json"
        self.state = json.loads(self.state_path.read_text()) if self.state_path.exists() else {}

    def save(self):
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        tmp = self.state_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.state, indent=2, sort_keys=True))
        tmp.replace(self.state_path)

    def record(self, n, **fields):
        self.state.setdefault(str(n), {}).update(fields)
        self.save()

    def todo(self):
        issue_args = ["issue", "list", "--repo", self.repo, "--state", "open", "--limit", "500",
                      "--json", "number,title,body,url"]
        if self.args.label:
            issue_args += ["--label", self.args.label]
        issues = gh_json(issue_args)
        prs = gh_json(["pr", "list", "--repo", self.repo, "--state", "all", "--limit", "500",
                       "--json", "number,body,headRefName"])
        return pending(issues, prs, self.state)

    def pi(self, wt, message, log, session, title):
        # Pi works in its current directory (the issue's worktree) and keeps the session there.
        cmd = ["pi", "--mode", "json", "--no-approve", "--session-id", session, "--name", title]
        if self.args.model:
            cmd += ["--model", self.args.model]
        if self.args.thinking:
            cmd += ["--thinking", self.args.thinking]
        cmd += ["--", message]
        with open(log, "a") as out:
            out.write(f"\n### {now()} {' '.join(cmd[:-1])}\n")
            out.flush()
            proc = subprocess.Popen(cmd, cwd=wt, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=out, text=True, start_new_session=True)
            timed_out = threading.Event()

            def kill():
                timed_out.set()
                os.killpg(proc.pid, signal.SIGTERM)

            # A timer, not wait(timeout): reading stdout blocks until Pi exits.
            timer = threading.Timer(self.args.timeout_min * 60, kill)
            timer.start()
            lines = []
            try:
                for line in proc.stdout:
                    lines.append(line)
                    if loggable(line):
                        out.write(line)
                proc.wait()
            except KeyboardInterrupt:
                os.killpg(proc.pid, signal.SIGTERM)
                raise
            finally:
                timer.cancel()
            outcome = run_outcome(lines)
            if timed_out.is_set():
                outcome = f"timed out after {self.args.timeout_min} min"
            out.write(f"### {now()} exit {proc.returncode}: {outcome}\n")
        return outcome, proc.returncode

    def worktree(self, n):
        wt = WORKTREES / self.slug / f"issue-{n}"
        if not wt.exists():
            run(["git", "fetch", "-q", "origin", self.base], cwd=self.cwd)
            wt.parent.mkdir(parents=True, exist_ok=True)
            run(["git", "worktree", "add", "-q", "-B", f"issue-{n}", str(wt), f"origin/{self.base}"], cwd=self.cwd)
        return wt

    def commits(self, wt):
        return int(run(["git", "rev-list", "--count", f"origin/{self.base}..HEAD"], cwd=wt).stdout.strip())

    def open_pr(self, issue, wt):
        n = issue["number"]
        helper = ["-c", "credential.helper=", "-c", "credential.helper=!gh auth git-credential"]
        run(["git", *helper, "push", "-q", "--force-with-lease", f"https://github.com/{self.fork}.git",
             f"HEAD:refs/heads/issue-{n}"], cwd=wt)
        log = run(["git", "log", "--format=- %s", f"origin/{self.base}..HEAD"], cwd=wt).stdout.strip()
        head = f"issue-{n}" if self.fork == self.repo else f"{self.fork.split('/')[0]}:issue-{n}"
        body = (f"Fixes #{n}\n\n{log}\n\n---\nOpened by issue-queue: Pi with the lab's local model,"
                "working unattended. Review it like any outside contribution.")
        return run(["gh", "pr", "create", "--repo", self.repo, "--base", self.base, "--head", head,
                    "--title", f"{issue['title']} (#{n})", "--body", body]).stdout.strip()

    def work(self, issue):
        n = issue["number"]
        log = STATE_DIR / "logs" / self.slug / f"issue-{n}.log"
        log.parent.mkdir(parents=True, exist_ok=True)
        wt = self.worktree(n)
        (wt / BLOCKED_FILE).unlink(missing_ok=True)  # left by an earlier try (--retry)
        entry = self.state.get(str(n), {})
        resuming = bool(entry.get("session"))
        session = entry.get("session") or session_name(n, time.time())
        title = f"#{n}: {issue['title']}"[:80]
        self.record(n, status="running", started=entry.get("started") or now(), log=str(log), worktree=str(wt),
                    session=session)
        for attempt in range(1, self.args.attempts + 1):
            if attempt == 1 and not resuming:
                comments = gh_json(["issue", "view", str(n), "--repo", self.repo, "--json", "comments"])["comments"]
                message = prompt_for(issue, comments, self.repo, self.base)
            else:
                message = CONTINUE.format(number=n, blocked=BLOCKED_FILE)
            print(f"#{n}: attempt {attempt}/{self.args.attempts} (log {log})", flush=True)
            outcome, code = self.pi(wt, message, log, session, title)
            self.record(n, attempts=entry.get("attempts", 0) + attempt, last_exit=code, last_outcome=outcome)
            if (wt / BLOCKED_FILE).exists():
                reason = (wt / BLOCKED_FILE).read_text()[:4000]
                self.record(n, status="blocked", finished=now(), note=reason)
                return f"blocked: {reason.splitlines()[0] if reason else ''}"
            if self.commits(wt) > 0:
                url = self.open_pr(issue, wt)
                self.record(n, status="done", finished=now(), pr_url=url)
                return url
        self.record(n, status="failed", finished=now(), note=f"no commits after {self.args.attempts} attempts")
        return "failed: no commits"

    def loop(self):
        why = refuse_login(self.login, self.repo)
        if why:
            sys.exit(why)
        if not self.args.dry_run:
            run(["gh", "repo", "view", self.fork, "--json", "name"])  # the fork must exist
        results = []
        while True:
            todo = self.todo()
            if self.args.dry_run:
                for i in todo:
                    print(f"#{i['number']}  {i['title']}")
                print(f"{len(todo)} to do in {self.repo} (as {self.login}, PRs from {self.fork})")
                return
            if not todo:
                break
            issue = todo[0]
            try:
                outcome = self.work(issue)
            except RuntimeError as e:
                self.record(issue["number"], status="failed", finished=now(), note=str(e)[:4000])
                outcome = f"failed: {e}"
            print(f"#{issue['number']}: {outcome}", flush=True)
            results.append((issue["number"], outcome))
        print(f"\nQueue empty for {self.repo}." if results else f"Nothing to do in {self.repo}.")
        for n, outcome in results:
            print(f"  #{n}  {outcome.splitlines()[0]}")


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--repo", help="owner/repo (default: this checkout's GitHub repo)")
    p.add_argument("--label", help="only issues with this label")
    p.add_argument("--fork", help="owner/repo to push branches to (default: <gh login>/<repo name>)")
    p.add_argument("--model", help="Pi model, provider/id (default: Pi's default, lab/qwen4)")
    p.add_argument("--thinking", help="Pi thinking level: off, low, medium, high, xhigh, max")
    p.add_argument("--attempts", type=int, default=3, help="Pi runs per issue before giving up (default 3)")
    p.add_argument("--timeout-min", type=int, default=180, help="per Pi run (default 180)")
    p.add_argument("--dry-run", action="store_true", help="list what would be worked on, change nothing")
    p.add_argument("--retry", type=int, action="append", default=[], metavar="N",
                   help="forget issue N's finished state (failed, blocked) so it's worked again")
    args = p.parse_args(argv)
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    with open(STATE_DIR / "lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit("another issue-queue is running in this workspace (one at a time)")
        q = Queue(args)
        for n in args.retry:
            q.state.get(str(n), {}).pop("status", None)
        if args.retry:
            q.save()
        q.loop()


if __name__ == "__main__":
    main()
