#!/bin/bash
# toolkit-drift.sh: names each project whose copies of the tracker and its hooks differ from the
# installed toolkit's (~/.claude/tracker), so an update reaches it. Run at session start by sync.sh;
# prints nothing when every copy matches. Never fails.
# Projects: the current directory's repository, and each line of ~/.claude/toolkit-projects: a path,
# or HOST:PATH for a repository on a machine reached by ssh (key login; 5 s to connect).
# A project counts once it has tools/tracker.py. Its own hook settings go in .githooks/pre-commit.local.
T=$HOME/.claude/tracker
[ -f "$T/tracker.py" ] || exit 0
sums='p=$1; case $p in "~/"*) p=$HOME/${p#"~/"} ;; esac; cd "$p" 2>/dev/null || exit 0
[ -f tools/tracker.py ] || exit 0
for f in tools/tracker.py .githooks/pre-commit .githooks/pre-merge-commit; do
    if [ -f "$f" ]; then echo "$(sha256sum < "$f" | cut -c1-64) $f"; else echo "missing $f"; fi
done'
report() {  # report NAME < "sum path" lines
    local sum f base want
    while read -r sum f; do
        base=${f##*/}
        if [ "$sum" = missing ]; then echo "toolkit drift: $1: $f missing (copy ~/.claude/tracker/$base)"; continue; fi
        want=$(sha256sum < "$T/$base" | cut -c1-64)
        [ "$sum" = "$want" ] || echo "toolkit drift: $1: $f differs from ~/.claude/tracker/$base (copy it over; project settings and checks go in .githooks/pre-commit.local)"
    done
}
seen=" "
here=$(git rev-parse --show-toplevel 2>/dev/null)
{ [ -n "$here" ] && echo "$here"; grep -v '^[[:space:]]*\(#\|$\)' "$HOME/.claude/toolkit-projects" 2>/dev/null; } | while read -r proj; do
    case "$seen" in *" $proj "*) continue ;; esac
    seen="$seen$proj "
    case "$proj" in
        /*|"~/"*) bash -c "$sums" _ "$proj" | report "$proj" ;;
        *:*) timeout 15 ssh -o BatchMode=yes -o ConnectTimeout=5 "${proj%%:*}" bash -s -- "${proj#*:}" <<< "$sums" 2>/dev/null | report "$proj" ;;
    esac
done
exit 0
