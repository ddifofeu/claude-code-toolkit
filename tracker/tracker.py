#!/usr/bin/env python3
"""A bug and change tracker in the repository: one Markdown file per entry in tracker/.

    tracker.py list [STATUS...]   entries by status (default: all but verified/wontfix)
    tracker.py new bug|change "Title" [reported-by]
    tracker.py check              fails on a bad entry (run it before every commit)
    tracker.py merge BASE OURS THEIRS   git merge driver for tracker/*.md (see below)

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

then "## History", one dated line per change of status. A fixed entry that breaks again is
reopened (status back to open, a "reopened" history line), never filed anew.

Merging: git's union driver keeps both sides of a conflicting hunk, so two branches that change
neighbouring header lines (one sets status, the other drops blocker) leave fields twice. Register this
driver instead (.gitattributes: `tracker/*.md merge=tracker`; git config merge.tracker.driver
"python3 tools/tracker.py merge %O %A %B"): each header field merges three-way on its own, the
history keeps both sides' new lines, and only a field both sides changed differently stops the merge
(both lines kept, exit 1).
"""
import datetime
import re
import sys
from pathlib import Path

import os
import subprocess

ROOT = Path(subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True).stdout.strip() or ".")
DIR = ROOT / "tracker"
STATUSES = ["open", "in-progress", "blocked", "fixed", "verified", "wontfix"]
CLOSED = {"verified", "wontfix"}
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
    print(f"tracker: {len(ids)} entries, {bad} problem(s)")
    return 1 if bad else 0


def show(statuses: list[str]) -> None:
    rows = [e for e in entries() if (e.get("status") in statuses if statuses else e.get("status") not in CLOSED)]
    # Regressions first, then by status in workflow order.
    rows.sort(key=lambda e: (-e["reopened"], STATUSES.index(e["status"]) if e.get("status") in STATUSES else 9, e["id"]))
    for e in rows:
        flag = f" REOPENED x{e['reopened']}" if e["reopened"] else ""
        extra = f"  [blocked: {e.get('blocker')}]" if e.get("status") == "blocked" else ""
        print(f"{e['id']}  {e.get('status', '?'):<11} {e.get('kind', '?'):<6} {e['title']}{flag}{extra}")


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


if __name__ == "__main__":
    args = sys.argv[1:]
    if args[:1] == ["check"]:
        sys.exit(check())
    elif args[:1] == ["new"] and len(args) >= 3:
        new(args[1], args[2], args[3] if len(args) > 3 else "owner")
    elif args[:1] == ["merge"] and len(args) == 4:
        sys.exit(merge(args[1], args[2], args[3]))
    elif args[:1] == ["list"]:
        show(args[1:])
    else:
        print(__doc__)
        sys.exit(2)
