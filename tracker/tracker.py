#!/usr/bin/env python3
# toolkit-version: 2026121101
"""A bug and change tracker in the repository: one Markdown file per entry in tracker/.

    tracker.py list [STATUS...|all]   entries by status (default: all but verified/wontfix)
    tracker.py new bug|change "Title" [reported-by]
    tracker.py check              fails on a bad entry (run it before every commit)
    tracker.py merge BASE OURS THEIRS   git merge driver for tracker/*.md (see below)
    tracker.py questions          the owner's open questions, read across every worktree
    tracker.py stop               Stop hook: a new owner question blocks the turn once (see below)
    tracker.py slip KIND DETAIL [--at ID|FILE]   one line in the slip log (see below)

It works on the git repository of the current directory. IDs are PREFIX-NNN; the prefix comes
from TRACKER_PREFIX, else from the existing entries, else "T". A new number is past every one used
on any local branch and in any worktree, so branches worked on side by side never share one.

An entry starts with a header block:

    # T-012 Title
    kind: bug | change
    status: open | in-progress | blocked | fixed | verified | wontfix
    reported: 2026-11-03, owner
    blocker: what is blocking it, and who must act (required when blocked)
    test: path/to/test_file::text the test contains (required when fixed or verified; several: ; )
    fixed-in: commit (required when fixed or verified)
    toolkit: proposed | added <commit> | no: <why>   (required when fixed or verified, for entries
             reported since TRACKER_TOOLKIT_SINCE: would the fix help other projects? rule 3)

then "## History", one dated line per change of status. A fixed entry that breaks again is
reopened (status back to open, a "reopened" history line), never filed anew.

Merging: git's union driver keeps both sides of a conflicting hunk, so two branches that change
neighbouring header lines (one sets status, the other drops blocker) leave fields twice. Register this
driver instead (.gitattributes: `tracker/*.md merge=tracker`; git config merge.tracker.driver
"python3 tools/tracker.py merge %O %A %B"): each header field merges three-way on its own, the
history keeps both sides' new lines, and only a field both sides changed differently stops the merge
(both lines kept, exit 1).

The owner's questions: entries with `status: blocked` and `blocker: owner: <the question>`. They are
read across every worktree, each entry from the copy changed last, so a question filed in an agent's
worktree goes up before it is merged. `stop`, as a project's Stop hook, ends the turn once with the
questions not raised before, remembered by entry and question text (TRACKER_ASKED names the file), so
a second question on the same entry is raised too. While the away guard says the user is away, they wait for the first stop
after the user writes. A question already answered is set aside:
  (a) the entry's last history line is the owner's ("- DATE owner..." or "- DATE the owner..."),
      after a "- DATE blocked..." line: the answer was recorded and the blocker left holding the next
      step. A new question files a line of its own after the answer, so it is still asked;
  (b) the newest copy lacks an owner's answer that the integration branch's copy records
      (TRACKER_INTEGRATION, default the repository's default branch; its worktree's file, else its
      committed one): that copy is behind, and the integration branch's stands. Answers match by
      date and quoted answer ("Take A"), so the same answer in other words is not behind.
Each question set aside that would have gone up is logged once as an "asked twice" slip.

The slip log: one JSON line per slip, {"t": UTC, "kind", "at": entry or file, "detail": one line},
for a periodic look at what keeps going wrong. TRACKER_SLIPS names the file; the default is
tracker-slips.jsonl in the repository's git folder (shared by its worktrees, never committed), or
~/.claude/tracker-slips.jsonl outside a repository. The Stop hook and the pre-commit hook write to it;
a session logs what only it sees: `tracker.py slip "owner correction" "..." --at T-012`.
Workarounds: `tracker.py slip workaround "what I did instead" --at KEY`, KEY a short name used each time
it happens. Once a KEY is logged twice, `check` (so every commit) fails until an entry names it with a
line `slip: KEY`: the second time gets a persistent fix (rule 1), not another workaround.
"""
import datetime
import hashlib
import json
import re
import sys
from pathlib import Path

import os
import subprocess
import time

ROOT = Path(subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True).stdout.strip() or ".")
DIR = ROOT / "tracker"
STATUSES = ["open", "in-progress", "blocked", "fixed", "verified", "wontfix"]
CLOSED = {"verified", "wontfix"}
# Rule 3 at each fix: from this date (an entry's reported:), a fixed or verified entry says whether the fix
# goes to the toolkit. Older entries are left as they are.
TOOLKIT_SINCE = os.environ.get("TRACKER_TOOLKIT_SINCE", "2026-12-11")
TOOLKIT_VALUE = re.compile(r"^(proposed\b|added\b|no: \S)")
HEADER = re.compile(r"^# ([A-Z][A-Z0-9]*-\d{3,}) (.+)$")
FIELD = re.compile(r"^([a-z-]+): ?(.*)$")


def load(path: Path) -> dict:
    lines = path.read_text().splitlines()
    head = HEADER.match(lines[0]) if lines else None
    entry = {"path": path, "id": head.group(1) if head else None, "title": head.group(2) if head else ""}
    for line in lines[1:]:
        if not line.strip() or line.startswith("#"):
            break
        m = FIELD.match(line)
        if m:
            if m.group(1) in entry:
                entry.setdefault("repeated", []).append(m.group(1))
            entry[m.group(1)] = m.group(2).strip()
    entry["reopened"] = sum("reopened" in line.lower() for line in lines if line.startswith("- "))
    return entry


def entries() -> list[dict]:
    return [load(p) for p in sorted(DIR.glob("*-[0-9][0-9][0-9]*.md"))]


def problems(e: dict) -> list[str]:
    out = []
    if not e["id"] or not e["path"].name.startswith(e["id"]):
        out.append("first line must be '# PREFIX-NNN Title', matching the file name")
    if e.get("kind") not in ("bug", "change"):
        out.append("kind: bug or change")
    # A header field twice (a merge kept both sides' lines): the reader takes one, a hook may take the other.
    for f in sorted(set(e.get("repeated", []))):
        out.append(f"{f}: given twice in the header (a merge kept both lines?): keep one")
    status = e.get("status")
    if status not in STATUSES:
        out.append(f"status: one of {', '.join(STATUSES)}")
    if not e.get("reported"):
        out.append("reported: date and who")
    if status == "blocked" and e.get("blocker", "-") in ("", "-"):
        out.append("blocked: say what blocks it and who must act (blocker:)")
    if status in ("fixed", "verified"):
        if not e.get("fixed-in") or e["fixed-in"] == "-":
            out.append("fixed/verified: name the commit (fixed-in:)")
        tests = [t.strip() for t in e.get("test", "").split(";") if t.strip() and t.strip() != "-"]
        if not tests:
            out.append("fixed/verified: name the regression test (test:)")
        for t in tests:
            file, _, text = t.partition("::")
            path = ROOT / file.strip()
            if not path.is_file():
                out.append(f"test file missing: {file.strip()}")
            elif text and text.strip() not in path.read_text():
                out.append(f"test not found in {file.strip()}: {text.strip()}")
        if e.get("reported", "")[:10] >= TOOLKIT_SINCE and not TOOLKIT_VALUE.match(e.get("toolkit", "")):
            out.append("fixed/verified: would this fix help other projects? toolkit: proposed | added <commit>"
                       " | no: <why> (rule 3: propose it to the owner in one line)")
    return out


def check() -> int:
    bad = 0
    ids = {}
    for e in entries():
        if e["id"] in ids:
            print(f"{e['path'].name}: duplicate id {e['id']}")
            bad += 1
        ids[e["id"]] = e
        for p in problems(e):
            print(f"{e['path'].name}: {p}")
            bad += 1
    for p in behind_toolkit():
        print(p)
        bad += 1
    for key, dates in repeated_workarounds():
        print(f"workaround '{key}' seen {len(dates)} times ({', '.join(dates)}): rule 1, fix it for good. File an "
              f"entry (or reopen one) with the line 'slip: {key}', and a test or guard that makes it the last time")
        bad += 1
    print(f"tracker: {len(ids)} entries, {bad} problem(s)")
    return 1 if bad else 0


STAMP = re.compile(r"(?m)^# toolkit-version: (\d{10})$")


def _stamp(path: Path) -> int:
    try:
        m = STAMP.search(path.read_text(errors="replace"))
    except OSError:
        return -1
    return int(m.group(1)) if m else 0


def behind_toolkit() -> list[str]:
    """This copy of the tracker or the hooks older than the installed toolkit's (~/.claude/tracker): a
    project can't commit while behind. An older or unstamped install never fails a newer project."""
    installed = Path.home() / ".claude" / "tracker"
    hooks = ROOT / (_git("config", "core.hooksPath") or ".githooks")
    out = []
    for mine, name in ((Path(__file__).resolve(), "tracker.py"), (hooks / "pre-commit", "pre-commit"),
                       (hooks / "pre-merge-commit", "pre-merge-commit")):
        new = _stamp(installed / name)
        if new > 0 and mine.exists() and new > _stamp(mine):
            out.append(f"{mine.relative_to(ROOT) if mine.is_relative_to(ROOT) else mine}: behind the toolkit "
                       f"(installed {new}, this {_stamp(mine) or 'unstamped'}): copy ~/.claude/tracker/{name} over it "
                       "(a project's own hook part goes in .githooks/pre-commit.local)")
    return out


def workarounds() -> dict[str, list[str]]:
    """The slip log's workarounds by key: {key: [dates]}."""
    found: dict[str, list[str]] = {}
    path = _state("TRACKER_SLIPS", "tracker-slips.jsonl")
    if not path.exists():
        return found
    for line in path.read_text(encoding="utf-8").splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if row.get("kind") == "workaround" and row.get("at"):
            found.setdefault(row["at"], []).append(str(row.get("t", ""))[:10])
    return found


def repeated_workarounds() -> list[tuple[str, list[str]]]:
    """Keys seen twice or more that no entry names with a line 'slip: KEY'."""
    named = set()
    for e in entries():
        named.update(re.findall(r"(?m)\bslip: (\S+)", e["path"].read_text()))
    return [(k, d) for k, d in sorted(workarounds().items()) if len(d) >= 2 and k not in named]


def show(statuses: list[str]) -> int:
    unknown = [s for s in statuses if s not in STATUSES and s != "all"]
    if unknown:
        print(f"tracker.py list: unknown status: {', '.join(unknown)} (one of {', '.join(STATUSES)}, or all)", file=sys.stderr)
        return 2
    every = "all" in statuses
    rows = [e for e in entries() if every or (e.get("status") in statuses if statuses else e.get("status") not in CLOSED)]
    # Regressions first, then by status in workflow order.
    rows.sort(key=lambda e: (-e["reopened"], STATUSES.index(e["status"]) if e.get("status") in STATUSES else 9, e["id"]))
    for e in rows:
        flag = f" REOPENED x{e['reopened']}" if e["reopened"] else ""
        extra = f"  [blocked: {e.get('blocker')}]" if e.get("status") == "blocked" else ""
        print(f"{e['id']}  {e.get('status', '?'):<11} {e.get('kind', '?'):<6} {e['title']}{flag}{extra}")
    return 0


def taken_elsewhere() -> list[int]:
    """Numbers used on any local branch or in any worktree's tracker/ (committed or not), so two
    branches worked on side by side never hand out the same one."""
    git = lambda *a: subprocess.run(["git", "-C", str(ROOT), *a], capture_output=True, text=True).stdout
    names = git("for-each-ref", "--format=%(refname)", "refs/heads").split()
    found = [n for ref in names for n in git("ls-tree", "--name-only", ref, "tracker/").split()]
    for line in git("worktree", "list", "--porcelain").splitlines():
        if line.startswith("worktree "):
            found += [str(f) for f in (Path(line[9:]) / "tracker").glob("*.md")]
    return [int(m.group(1)) for f in found if (m := re.search(r"-(\d{3,})-[^/]*\.md$", f))]


def new(kind: str, title: str, who: str) -> None:
    known = [e["id"] for e in entries() if e["id"]]
    prefix = os.environ.get("TRACKER_PREFIX") or (known[0].rsplit("-", 1)[0] if known else "T")
    n = max([int(i.rsplit("-", 1)[1]) for i in known] + taken_elsewhere() + [0]) + 1
    slug = re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")[:50]
    DIR.mkdir(exist_ok=True)
    path = DIR / f"{prefix}-{n:03d}-{slug}.md"
    today = datetime.date.today().isoformat()
    path.write_text(f"# {prefix}-{n:03d} {title}\nkind: {kind}\nstatus: open\nreported: {today}, {who}\n"
                    f"blocker: -\ntest: -\nfixed-in: -\n\n## History\n- {today} open: reported by {who}\n")
    print(path.relative_to(ROOT))


def _parts(text: str) -> tuple[str, list[tuple[str, str]], list[str]]:
    lines = text.rstrip("\n").split("\n") if text else [""]
    fields, i = [], 1
    while i < len(lines):
        m = FIELD.match(lines[i]) if lines[i].strip() and not lines[i].startswith("#") else None
        if not m:
            break
        fields.append((m.group(1), m.group(2)))
        i += 1
    return lines[0], fields, lines[i:]


def merge_text(base: str, ours: str, theirs: str) -> tuple[str, list[str]]:
    """Three-way merge of one entry: (text, fields changed differently on both sides)."""
    b, o, t = _parts(base), _parts(ours), _parts(theirs)

    def pick(bv, ov, tv):
        if ov == tv:
            return ov, False
        if ov == bv:
            return tv, False
        if tv == bv:
            return ov, False
        return ov, True

    clashes = []
    title, clash = pick(b[0] if base else None, o[0], t[0])
    if clash:
        clashes.append("title")
    get = lambda e, k: next((v for key, v in e[1] if key == k), None)
    keys = [k for k, _ in o[1]] + [k for k, _ in t[1] if k not in {k2 for k2, _ in o[1]}]
    header = []
    for k in keys:
        ov, tv = get(o, k), get(t, k)
        v, clash = pick(get(b, k), ov, tv)
        if clash:
            clashes.append(k)
            header += [f"{k}: {x}" for x in (ov, tv) if x is not None]
        elif v is not None:
            header.append(f"{k}: {v}")
    rest, seen = list(o[2]), set(b[2]) | set(o[2])
    for line in t[2]:
        if line not in seen:
            rest.append(line)
            seen.add(line)
    return "\n".join([title] + header + rest) + "\n", clashes


def merge(base_path: str, ours_path: str, theirs_path: str) -> int:
    try:
        base = Path(base_path).read_text()
    except OSError:
        base = ""
    text, clashes = merge_text(base, Path(ours_path).read_text(), Path(theirs_path).read_text())
    Path(ours_path).write_text(text)
    if clashes:
        print(f"tracker merge: {', '.join(clashes)} changed on both sides: both lines kept, keep one", file=sys.stderr)
        return 1
    return 0


def _git(*a: str) -> str:
    try:
        return subprocess.run(["git", "-C", str(ROOT), *a], capture_output=True, text=True, timeout=10).stdout.strip()
    except Exception:
        return ""


def _state(env: str, name: str) -> Path:
    """A local state file: $env, else NAME in the git folder all worktrees share, else in ~/.claude."""
    if os.environ.get(env):
        return Path(os.environ[env])
    common = _git("rev-parse", "--git-common-dir")
    return (ROOT / common).resolve() / name if common else Path.home() / ".claude" / name


def slip(kind: str, detail: str, at: str = "", once: bool = False):
    """One line in the slip log. `once`: not again when the same kind, entry and detail are logged."""
    path = _state("TRACKER_SLIPS", "tracker-slips.jsonl")
    row = {"t": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
           "kind": " ".join(kind.split()), "at": at, "detail": " ".join(str(detail).split())[:400]}
    try:
        if once and path.exists():
            for line in path.read_text(encoding="utf-8").splitlines():
                try:
                    old = json.loads(line)
                except ValueError:
                    continue
                if (old.get("kind"), old.get("at"), old.get("detail")) == (row["kind"], at, row["detail"]):
                    return None
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, "a", encoding="utf-8") as f:
            f.write(json.dumps(row) + "\n")
    except OSError:
        return None
    return row


HISTORY = re.compile(r"- \d{4}-\d\d-\d\d\b")
OWNER_LINE = re.compile(r"- \d{4}-\d\d-\d\d (the )?owner\b", re.I)
BLOCKED_LINE = re.compile(r"- \d{4}-\d\d-\d\d blocked\b", re.I)
ENTRY_FILE = re.compile(r"([A-Z][A-Z0-9]*-\d{3,})(?:-.*)?\.md$")


def history(text: str) -> list[str]:
    return [l.rstrip() for l in text.splitlines() if HISTORY.match(l)]


def answer_key(line: str) -> tuple[str, str]:
    """An owner's line as an answer: its date and its quoted answer, else its words (one answer
    recorded in two worktrees in different words is the same answer)."""
    m = re.search(r'["“]([^"”]+)["”]', line)
    return line[2:12], " ".join((m.group(1) if m else line[13:]).split()).lower()


def header(text: str, name: str) -> str:
    _, fields, _ = _parts(text)
    return next((v.strip() for k, v in fields if k == name), "")


def is_question(text: str) -> bool:
    return header(text, "status") == "blocked" and header(text, "blocker").lower().startswith("owner:")


def answered(text: str) -> str:
    """Why the entry's question is already answered, or "" (rule a in the docstring)."""
    h = history(text)
    if h and OWNER_LINE.match(h[-1]) and any(BLOCKED_LINE.match(l) for l in h[:-1]):
        return "answered: the owner's answer is its last history line, after the question"
    return ""


def integration_branch() -> str:
    if os.environ.get("TRACKER_INTEGRATION"):
        return os.environ["TRACKER_INTEGRATION"]
    head = _git("symbolic-ref", "--quiet", "refs/remotes/origin/HEAD")
    if head:
        return head.removeprefix("refs/remotes/origin/")
    for b in (_git("config", "init.defaultBranch"), "main", "master"):
        if b and _git("rev-parse", "--verify", "--quiet", f"refs/heads/{b}"):
            return b
    return "main"


def live_entries() -> tuple[dict, dict]:
    """Every worktree's tracker: ({id: (path, text)} from the copy changed last, unless it is behind the
    integration branch's on the owner's answers (rule b); {id: (path, text, why)} for copies set aside)."""
    trees, cur = [], None
    for line in _git("worktree", "list", "--porcelain").splitlines():
        if line.startswith("worktree "):
            cur = [Path(line[9:]), None]
            trees.append(cur)
        elif line.startswith("branch ") and cur is not None:
            cur[1] = line[7:].removeprefix("refs/heads/")
    if not any(t == ROOT for t, _ in trees):
        trees.append([ROOT, None])
    integ = integration_branch()
    best, home = {}, {}
    for tree, branch in trees:
        for p in (tree / "tracker").glob("*.md"):
            m = ENTRY_FILE.match(p.name)
            if not m:
                continue
            try:
                t = p.stat().st_mtime
            except OSError:
                continue
            if branch == integ:
                home[m.group(1)] = (p, None)
            if m.group(1) not in best or t > best[m.group(1)][0]:
                best[m.group(1)] = (t, p)
    if not any(b == integ for _, b in trees):  # no worktree on it: its committed copies
        for name in _git("ls-tree", "--name-only", f"refs/heads/{integ}", "tracker/").splitlines():
            m = ENTRY_FILE.match(Path(name).name)
            if m:
                home[m.group(1)] = (Path(f"{integ}:{name}"), f"refs/heads/{integ}:{name}")
    out, stale = {}, {}
    for i, (_, p) in best.items():
        try:
            text = p.read_text(encoding="utf-8")
        except OSError:
            continue
        hp, blob = home.get(i, (None, None))
        if hp is not None and hp != p:
            try:
                htext = _git("show", blob) if blob else hp.read_text(encoding="utf-8")
            except OSError:
                htext = ""
            mine = {answer_key(l) for l in history(text) if OWNER_LINE.match(l)}
            missed = [l for l in history(htext) if OWNER_LINE.match(l) and answer_key(l) not in mine]
            if missed:
                stale[i] = (p, text, f"behind {integ}'s copy, which records {missed[-1][2:120]}")
                p, text = hp, htext
        out[i] = (p, text)
    return out, stale


def questions(settled=None) -> list[dict]:
    """The owner's open questions; those set aside as answered go to `settled`."""
    es, stale = live_entries()
    out = []
    for i, (p, t) in sorted(es.items()):
        if is_question(t):
            ask = header(t, "blocker")[6:].strip()
            why = answered(t)
            if not why:
                head = HEADER.match(t.split("\n", 1)[0])
                out.append({"id": i, "title": head.group(2) if head else "", "ask": ask, "path": str(p)})
                continue
        elif i in stale and is_question(stale[i][1]):
            p, t, why = stale[i]
            ask = header(t, "blocker")[6:].strip()
        else:
            continue
        if settled is not None:
            settled.append({"id": i, "ask": ask, "path": str(p), "why": why})
    return out


def asked_key(q: dict) -> str:
    return f"{q['id']} {hashlib.sha256(' '.join(q['ask'].split()).lower().encode()).hexdigest()[:12]}"


def user_away() -> bool:
    """The away guard (hooks/away-guard.py) says the user last wrote AWAY_GUARD_MIN minutes ago or more: the
    dialog would be refused, so the questions wait, not marked raised, for the first stop after they write."""
    state = Path(os.environ.get("AWAY_GUARD_STATE", Path.home() / ".claude" / "away-guard.json"))
    try:
        t = float(json.loads(state.read_text())["t"])
    except (OSError, ValueError, KeyError, TypeError):
        return False
    return time.time() - t >= 60 * float(os.environ.get("AWAY_GUARD_MIN", "30"))


def stop() -> int:
    """Stop hook: ends the turn once with the owner's questions not raised before (silent on any error)."""
    try:
        if not DIR.is_dir():
            return 0
        settled = []
        qs = questions(settled)
        memory = _state("TRACKER_ASKED", "tracker-asked")
        seen = set(memory.read_text().splitlines()) if memory.exists() else set()
        for x in settled:  # would have gone up again: logged once per entry and question
            slip("asked twice", f"suppressed: {x['why']}; the question: {x['ask'][:120]} ({x['path']})", at=x["id"], once=True)
        new = [q for q in qs if asked_key(q) not in seen]
        if not new or user_away():
            return 0
        memory.parent.mkdir(parents=True, exist_ok=True)
        memory.write_text("".join(f"{k}\n" for k in sorted(seen | {asked_key(q) for q in new})))
        try:  # one line per block, for pruning (README, "Pruning")
            with open(Path.home() / ".claude" / "toolkit-hits.log", "a") as log:
                log.write(f"{datetime.date.today().isoformat()}\towner-questions\t{' '.join(q['id'] for q in new)}\n")
        except OSError:
            pass
        print(json.dumps({"decision": "block", "reason": "The owner's queue has new questions: ask them now (the "
                          "recommended answer first), then carry on. " + "; ".join(f"{q['id']} {q['title']}: {q['ask']}" for q in new)}))
    except Exception:
        pass
    return 0


def slip_cli(args: list[str]) -> int:
    at = ""
    if "--at" in args:
        k = args.index("--at")
        at = args[k + 1] if k + 1 < len(args) else ""
        args = args[:k] + args[k + 2:]
    if len(args) < 2 or not args[0].strip() or not " ".join(args[1:]).strip():
        print('usage: tracker.py slip KIND DETAIL [--at ID|FILE]   (KIND e.g. "owner correction", "agent report wrong")')
        return 2
    if " ".join(args[0].split()) == "workaround" and not at.strip():
        print('usage: tracker.py slip workaround DETAIL --at KEY   (KEY: a short name, the same each time it happens)',
              file=sys.stderr)
        return 2
    row = slip(args[0], " ".join(args[1:]), at=at)
    print(f"{_state('TRACKER_SLIPS', 'tracker-slips.jsonl')}: {json.dumps(row) if row else 'not written'}")
    if row and row["kind"] == "workaround":
        dates = workarounds().get(at, [])
        if len(dates) >= 2:
            print(f"workaround '{at}' seen {len(dates)} times: rule 1, fix it for good (the tracker check now"
                  f" refuses commits until an entry names 'slip: {at}')", file=sys.stderr)
    return 0 if row else 1


if __name__ == "__main__":
    args = sys.argv[1:]
    if args[:1] == ["check"]:
        sys.exit(check())
    elif args[:1] == ["new"] and len(args) >= 3:
        new(args[1], args[2], args[3] if len(args) > 3 else "owner")
    elif args[:1] == ["merge"] and len(args) == 4:
        sys.exit(merge(args[1], args[2], args[3]))
    elif args[:1] == ["list"]:
        sys.exit(show(args[1:]))
    elif args[:1] == ["questions"]:
        aside = []
        for q in questions(aside):
            print(f"{q['id']}  {q['title']}: {q['ask']}")
        for x in aside:
            print(f"({x['id']} set aside: {x['why']})")
    elif args[:1] == ["stop"]:
        sys.exit(stop())
    elif args[:1] == ["slip"]:
        sys.exit(slip_cli(args[1:]))
    else:
        print(__doc__)
        sys.exit(2)
