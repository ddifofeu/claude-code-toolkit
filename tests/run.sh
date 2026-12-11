#!/bin/bash
# tests/run.sh: the toolkit's own regression tests. Run before every commit.
set -u
# Run from a git hook, git's variables point at the committing repository: the tests' own git calls
# (git -C "$repo" init/add/commit) would act on it. Each git call here names its folder instead.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
unset TRACKER_INTEGRATION TRACKER_SLIPS TRACKER_ASKED AWAY_GUARD_STATE AWAY_GUARD_MIN   # the tracker's own state files stay in the test folders
cd "$(dirname "$0")/.."
fail=0
ok() { echo "ok    $1"; }
bad() { echo "FAIL  $1"; fail=1; }

# The guard: every saved case.
python3 hooks/bash-guards.py --test >/dev/null && ok "guard cases" || bad "guard cases: $(python3 hooks/bash-guards.py --test)"

# procs.sh finds a target whose marker is also in this script's own command line, kills only it.
marker="procs-test-$$"
python3 -c "import time; time.sleep(60)" "$marker" & target=$!
sleep 0.3
[ "$(bin/procs.sh count "$marker")" = 1 ] && ok "procs count" || bad "procs count"
bin/procs.sh kill "$marker" >/dev/null && ok "procs kill" || bad "procs kill"
wait $target 2>/dev/null
bin/procs.sh alive $target && bad "procs: target still alive" || ok "procs: target gone, caller alive"
# A process that exits mid-scan: the shell itself reports a failed `< /proc/PID/...` unless the
# redirect sits inside { } 2>/dev/null (it printed "No such file or directory" lines).
grep -n '< "\$dir/' bin/procs.sh | grep -qv '{ ' && bad "procs: unguarded /proc redirect" || ok "procs: quiet when a process exits mid-scan"

# The tracker: a good entry passes, and each kind of bad entry fails.
repo=$(mktemp -d); trap 'rm -rf "$repo"' EXIT
git -C "$repo" init -q
mkdir -p "$repo/tracker" "$repo/tests"; echo 'def test_x(): assert True' > "$repo/tests/test_x.py"
entry() { printf '# T-%s %s\nkind: bug\nstatus: %s\nreported: 2026-01-01, test\nblocker: %s\ntest: %s\nfixed-in: %s\n' "$@" > "$repo/tracker/T-$1-x.md"; }
check() { (cd "$repo" && python3 "$OLDPWD/tracker/tracker.py" check >/dev/null); }
entry 001 Good fixed - "tests/test_x.py::test_x" abc123
check && ok "tracker: good entry" || bad "tracker: good entry rejected"
for broken in "002 NoTest fixed - - abc" "003 MissingTest fixed - tests/nope.py abc" \
              "004 NoBlocker blocked - - -" "005 WrongText fixed - tests/test_x.py::test_y abc"; do
    entry $broken; check && bad "tracker accepts: $broken" || ok "tracker rejects: ${broken#* }"
    rm "$repo/tracker/T-${broken%% *}-x.md"
done

# A new entry's number skips those used on other branches and in other worktrees (two branches
# worked side by side handed out the same number).
r2=$(mktemp -d); git -C "$r2" init -q; git -C "$r2" config user.email t@t; git -C "$r2" config user.name t
mkdir -p "$r2/tracker"; entry2() { printf '# T-%s x\nkind: bug\nstatus: open\nreported: 2026-01-01, t\nblocker: -\ntest: -\nfixed-in: -\n' "$1" > "$2/tracker/T-$1-x.md"; }
entry2 001 "$r2"; git -C "$r2" add -A; git -C "$r2" commit -qm a
git -C "$r2" checkout -qb side; entry2 004 "$r2"; git -C "$r2" add -A; git -C "$r2" commit -qm b; git -C "$r2" checkout -q -
git -C "$r2" worktree add -q "$r2-wt" -b other 2>/dev/null; entry2 006 "$r2-wt"
out=$(cd "$r2" && python3 "$OLDPWD/tracker/tracker.py" new bug "Next" t)
[ "${out#tracker/T-007}" != "$out" ] && ok "tracker: new number past other branches and worktrees" || bad "tracker numbering: $out"
rm -rf "$r2" "$r2-wt"

# The guard logs each block (for pruning guards that never fire), and never fails without a log.
home=$(mktemp -d); mkdir -p "$home/.claude"
echo '{"tool_input":{"command":"pkill -f x"}}' | HOME=$home python3 hooks/bash-guards.py 2>/dev/null
[ $? = 2 ] && grep -q "bash-guards	pkill" "$home/.claude/toolkit-hits.log" && ok "guard logs its blocks" || bad "guard hit log"
rm -rf "$home"

# A header field given twice (two branches' lines kept by a merge) is refused.
r3=$(mktemp -d); git -C "$r3" init -q; mkdir -p "$r3/tracker" "$r3/tests"; echo 'def test_x(): assert True' > "$r3/tests/test_x.py"
printf '# T-001 x\nkind: bug\nstatus: in-progress\nstatus: fixed\nreported: 2026-01-01, t\nblocker: -\ntest: tests/test_x.py\nfixed-in: abc\n' > "$r3/tracker/T-001-x.md"
out=$(cd "$r3" && python3 "$OLDPWD/tracker/tracker.py" check 2>&1)
[ $? -ne 0 ] && echo "$out" | grep -q "status: given twice" && ok "tracker rejects a header field given twice" || bad "tracker accepts a header field given twice: $out"
rm -rf "$r3"

# tracker.py merge, the git merge driver: two branches changing neighbouring header fields merge with
# each field once and both histories (git's union driver doubled them); a field both changed stops.
r4=$(mktemp -d); tk="$PWD/tracker/tracker.py"
g4() { git -C "$r4" -c user.email=t@t -c user.name=t "$@"; }
g4 init -q; g4 config merge.tracker.driver "python3 $tk merge %O %A %B"
mkdir -p "$r4/tracker"; echo 'tracker/*.md merge=tracker' > "$r4/.gitattributes"
printf '# T-001 x\nkind: bug\nstatus: blocked\nreported: 2026-01-01, t\nblocker: owner: which?\nrecommend: a\ntest: -\nfixed-in: -\n\n## History\n- open\n' > "$r4/tracker/T-001-x.md"
g4 add -A; g4 commit -qm base; g4 branch -q work
sed -i 's/^status: blocked/status: in-progress/; /^blocker:/d' "$r4/tracker/T-001-x.md"; echo '- owner answered' >> "$r4/tracker/T-001-x.md"; g4 commit -qam main
g4 checkout -q work; sed -i 's/^recommend: a/recommend: b/; s/^test: -/test: t::x/' "$r4/tracker/T-001-x.md"; echo '- tested' >> "$r4/tracker/T-001-x.md"; g4 commit -qam work
g4 checkout -q -; g4 merge -q --no-edit work >/dev/null 2>&1
m="$r4/tracker/T-001-x.md"
[ "$(grep -c '^recommend:\|^status:\|^test:' "$m")" = 3 ] && grep -qx 'recommend: b' "$m" && grep -qx 'status: in-progress' "$m" && ! grep -q '^blocker:' "$m" \
  && [ "$(tail -2 "$m" | tr '\n' '|')" = "- owner answered|- tested|" ] \
  && ok "tracker merge: neighbouring header changes, each field once, both histories" || bad "tracker merge: $(cat "$m")"
g4 checkout -qb a; sed -i 's/^status: in-progress/status: fixed/' "$m"; g4 commit -qam a
g4 checkout -qb b HEAD~1; sed -i 's/^status: in-progress/status: wontfix/' "$m"; g4 commit -qam b
if g4 merge -q --no-edit a >/dev/null 2>&1; then bad "tracker merge: a field changed on both sides merged silently"
else [ "$(grep -c '^status:' "$m")" = 2 ] && ok "tracker merge: a field changed on both sides stops, both lines kept" || bad "tracker merge clash: $(cat "$m")"; fi
rm -rf "$r4"

# tracker.py stop, the owner-question Stop hook, replaying two slips where an answered question went up
# again (tests/fixtures/questions), in a repository with a worktree beside main, as the hook finds them.
# Each "not raised" check also needs a control question raised in the same run and the slip logged.
q=$(mktemp -d); qh=$(mktemp -d); mkdir -p "$qh/.claude"; fx="$PWD/tests/fixtures/questions"
gq() { git -C "$q/main" -c user.email=t@t -c user.name=t "$@"; }
mkdir -p "$q/main"; gq init -q -b main; gq commit -q --allow-empty -m base; gq worktree add -q "$q/wt" -b work
mkdir -p "$q/main/tracker" "$q/wt/tracker"
qstop() { (cd "$q/main" && HOME=$qh python3 "$OLDPWD/tracker/tracker.py" stop < /dev/null); }
qslips() { cat "$q/main/.git/tracker-slips.jsonl" 2>/dev/null; }
qnew() {  # qnew TREE ID QUESTION [HISTORY-LINES]: a blocked entry asking the owner QUESTION
    printf '# %s A thing\nkind: change\nstatus: blocked\nreported: 2026-12-01, t\nblocker: owner: %s\n\n## History\n- 2026-12-01 open: reported by t\n%b' \
        "$2" "$3" "${4:-}" > "$q/$1/tracker/$2-x.md"; }
# Slip 1: answered, the answer recorded as the last history line, the blocker left as "owner: <next step>".
cp "$fx/T-041-answered.md" "$q/main/tracker/T-041-x.md"; cp "$fx/T-043-answered.md" "$q/main/tracker/T-043-x.md"
qnew main T-050 "Which colour?"
out=$(qstop); c=$?; out2=$(qstop)
[ $c = 0 ] && echo "$out" | grep -q '"decision": "block"' && echo "$out" | grep -q "T-050 A thing: Which colour?" \
  && ! echo "$out" | grep -q "T-04[13]" && [ -z "$out2" ] \
  && [ "$(qslips | grep -c '"kind": "asked twice"')" = 2 ] && qslips | grep -q '"at": "T-041".*suppressed: answered.*create an account' \
  && qslips | grep -q '"at": "T-043"' \
  && ok "owner questions: answered entries not raised again, the slip logged once each; a new one raised once" \
  || bad "owner questions, answered entries: [$out] [$out2] $(qslips)"
# Slip 2: a worktree's copy, newer, still blocked on a question main's copy records the answer to.
cp "$fx/T-032-integration.md" "$q/main/tracker/T-032-x.md"; touch -t 202601010000 "$q/main/tracker/T-032-x.md"
cp "$fx/T-032-worktree-stale.md" "$q/wt/tracker/T-032-x.md"
qnew wt T-051 "Ship on Friday?"   # filed only in the worktree
# Main records an answer; the worktree records the same answer in its own words, then asks anew.
qnew main T-052 "A or B?" '- 2026-12-01 blocked: A or B?\n- 2026-12-02 owner: "A": take A\n'
sed -i 's/^status: blocked/status: in-progress/' "$q/main/tracker/T-052-x.md"; touch -t 202601010000 "$q/main/tracker/T-052-x.md"
qnew wt T-052 "E or F?" '- 2026-12-01 blocked: A or B?\n- 2026-12-02 owner: "A" (in the agent'"'"'s words)\n- 2026-12-02 stage B: E and F left\n- 2026-12-02 blocked: E or F?\n'
out=$(qstop); out2=$(qstop); list=$(cd "$q/main" && python3 "$OLDPWD/tracker/tracker.py" questions)
echo "$out" | grep -q "T-051 A thing: Ship on Friday?" && echo "$out" | grep -q "T-052 A thing: E or F?" \
  && ! echo "$out" | grep -q "T-032" && [ -z "$out2" ] && ! echo "$list" | grep -q "^T-032" \
  && qslips | grep -q "\"at\": \"T-032\".*suppressed: behind main's copy, which records 2026-12-02 owner: \\\\\"Both fixes, restate 5\\\\\".*wt/tracker/T-032-x.md" \
  && ok "owner questions: a stale worktree copy not raised (main's answer stands); new ones in a worktree raised once" \
  || bad "owner questions, stale worktree copy: [$out] [$out2] [$list] $(qslips)"
# The gap closed: a second question on an entry raised before goes up too, once.
qnew main T-060 "Red or blue?"; out1=$(qstop)
qnew main T-060 "Matte or gloss?" '- 2026-12-01 blocked: Red or blue?\n- 2026-12-02 owner: "Red"\n- 2026-12-02 painted red\n- 2026-12-02 blocked: Matte or gloss?\n'
out2=$(qstop); out3=$(qstop)
echo "$out1" | grep -q "T-060 A thing: Red or blue?" && echo "$out2" | grep -q "T-060 A thing: Matte or gloss?" && [ -z "$out3" ] \
  && ok "owner questions: a second question on an entry asked before is raised once" \
  || bad "owner questions, second question: [$out1] [$out2] [$out3]"
grep -q "owner-questions	.*T-050" "$qh/.claude/toolkit-hits.log" && ok "owner questions: each block logged" || bad "owner questions hit log"
# The user away (the away guard's record an hour old): the dialog would be refused, so the question
# waits, not marked raised, and goes up once they write again.
qnew main T-070 "Now or later?"; echo "{\"t\": $(( $(date +%s) - 3600 ))}" > "$qh/.claude/away-guard.json"
out1=$(qstop); echo "{\"t\": $(date +%s)}" > "$qh/.claude/away-guard.json"; out2=$(qstop)
[ -z "$out1" ] && echo "$out2" | grep -q "T-070 A thing: Now or later?" \
  && ok "owner questions: wait while the user is away, raised when they write" || bad "owner questions, user away: [$out1] [$out2]"
gq worktree remove --force "$q/wt"; rm -rf "$q" "$qh"
# Outside a repository with a tracker, the hook says nothing and never fails a session.
out=$(cd "$(mktemp -d)" && HOME=$(mktemp -d) python3 "$OLDPWD/tracker/tracker.py" stop < /dev/null); c=$?
[ $c = 0 ] && [ -z "$out" ] && ok "owner questions: silent without a tracker" || bad "owner questions without a tracker: $c $out"

# tracker.py slip: one valid JSON line (UTC time, kind, entry, the detail on one line); no detail: usage.
sd=$(mktemp -d)
TRACKER_SLIPS="$sd/s.jsonl" python3 tracker/tracker.py slip "owner correction" "a claim passed on
   unchecked" --at T-032 >/dev/null; c=$?
TRACKER_SLIPS="$sd/s.jsonl" python3 tracker/tracker.py slip "agent report wrong" >/dev/null 2>&1; c2=$?
[ $c = 0 ] && [ $c2 = 2 ] && python3 - "$sd/s.jsonl" <<'EOF' && ok "tracker slip appends one valid line" || bad "tracker slip: $c $c2 $(cat "$sd/s.jsonl")"
import json, re, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
assert len(rows) == 1 and list(rows[0]) == ["t", "kind", "at", "detail"], rows
r = rows[0]
assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", r["t"]) and r["kind"] == "owner correction" and r["at"] == "T-032"
assert r["detail"] == "a claim passed on unchecked", r
EOF
rm -rf "$sd"

# The pre-commit framework hook points at an executable tracker.
grep -q "entry: tracker/tracker.py check" .pre-commit-hooks.yaml && [ -x tracker/tracker.py ] \
    && ok "pre-commit framework hook" || bad "pre-commit framework hook"

# The repo hook for web sessions: guards there (CLAUDE_CODE_REMOTE=true), does nothing locally,
# where the user-level hook already runs, and nothing when the guard isn't installed.
home=$(mktemp -d); mkdir -p "$home/.claude/hooks"; cp hooks/bash-guards.py "$home/.claude/hooks/"
cmd=$(python3 -c 'import json; print(json.load(open("cloud/repo-settings.json"))["hooks"]["PreToolUse"][0]["hooks"][0]["command"])')
web() { echo '{"tool_input":{"command":"pkill -f x"}}' | HOME=$1 CLAUDE_CODE_REMOTE=$2 bash -c "$cmd" 2>/dev/null; echo $?; }
[ "$(web "$home" true)" = 2 ] && [ "$(web "$home" "")" = 0 ] && [ "$(web "$(mktemp -d)" true)" = 0 ] \
    && ok "repo hook for web sessions" || bad "repo hook for web sessions"
rm -rf "$home"

# The promise guard: its cases; it sends a promise back once (logged), lets the second stop through.
python3 hooks/promise-guard.py --test >/dev/null && ok "promise guard cases" || bad "promise guard cases: $(python3 hooks/promise-guard.py --test)"
home=$(mktemp -d); mkdir -p "$home/.claude"
stop() { echo "{\"stop_hook_active\":$1,\"last_assistant_message\":\"Done. I'll start the next run now.\"}" | HOME=$home python3 hooks/promise-guard.py; }
stop false | grep -q '"decision": "block"' && grep -q "promise-guard" "$home/.claude/toolkit-hits.log" && [ -z "$(stop true)" ] \
    && ok "promise guard blocks once and logs" || bad "promise guard blocks once and logs"
rm -rf "$home"

# The away guard: its cases; a dialog allowed once the user has just written, refused (and logged) when
# they last wrote an hour ago; a background notice is not the user writing.
python3 hooks/away-guard.py --test >/dev/null && ok "away guard cases" || bad "away guard cases: $(python3 hooks/away-guard.py --test)"
home=$(mktemp -d); mkdir -p "$home/.claude"
aw() { echo "$2" | HOME=$home AWAY_GUARD_STATE=$home/.claude/away-guard.json python3 hooks/away-guard.py "$1"; }
aw prompt '{"prompt":"go on"}'; fresh=$(aw ask '{}')
echo "{\"t\": $(( $(date +%s) - 3600 ))}" > "$home/.claude/away-guard.json"
aw prompt '{"prompt":"<task-notification>done</task-notification>"}'
AWAY_GUARD_SCHEDULED=$home/.claude/sched.json; export AWAY_GUARD_SCHEDULED
aw scheduled '{"tool_input":{"prompt":"check the build"}}'; aw prompt '{"prompt":"check the build"}'; stale=$(aw ask '{}'); unset AWAY_GUARD_SCHEDULED
[ -z "$fresh" ] && echo "$stale" | grep -q '"permissionDecision": "deny"' && grep -q "away-guard" "$home/.claude/toolkit-hits.log" \
    && ok "away guard refuses a dialog to an absent user (a wakeup is not the user), allows one to a present user" || bad "away guard refuses a dialog to an absent user (a wakeup is not the user), allows one to a present user"
rm -rf "$home"

# budget-scan: a test's time budget on the wall clock is flagged (JS and Python), CPU time and a
# marked real wall-clock check are not.
d=$(mktemp -d)
printf 'const t0 = performance.now();\nwork();\nassert.ok(performance.now() - t0 < 2000);\n' > "$d/wall.test.mjs"
printf 'start = time.perf_counter()\nwork()\nelapsed = time.perf_counter() - start\nassert elapsed < 2\n' > "$d/test_wall.py"
printf 'const c0 = process.cpuUsage();\nwork();\nconst u = process.cpuUsage(c0);\nassert.ok((u.user + u.system) / 1000 < 2000);\n' > "$d/cpu.test.mjs"
printf 'const t0 = Date.now();\nawait reply();\nassert.ok(Date.now() - t0 < 5000); // wall-clock-ok: a timeout\n' > "$d/marked.test.mjs"
out=$(python3 bin/budget-scan.py "$d"); code=$?
[ $code = 1 ] && echo "$out" | grep -q "wall.test.mjs:3" && echo "$out" | grep -q "test_wall.py:4" \
    && ! echo "$out" | grep -q "cpu.test.mjs" && ! echo "$out" | grep -q "marked.test.mjs" \
    && ok "budget-scan flags wall-clock budgets only" || bad "budget-scan: $out"
rm -f "$d/wall.test.mjs" "$d/test_wall.py"
python3 bin/budget-scan.py "$d" >/dev/null && ok "budget-scan passes clean tests" || bad "budget-scan on clean tests"
rm -rf "$d"

# live-copy-check: the check sees a private 0700 copy (and the files named), the live database is never
# written, the copy is gone afterwards; the command's status comes back; a timeout (124) or a TERM signal
# stops the command's processes and still removes the copy.
lc=$(mktemp -d); par="$lc/parent"; mkdir "$par"
python3 -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute('create table t(x)'); c.execute('insert into t values (1)'); c.commit()" "$lc/live.db"
echo cfg > "$lc/app.toml"
python3 bin/live-copy-check.py --db "$lc/live.db" --file "$lc/app.toml" --parent "$par" -- sh -c '
    [ "$(stat -c %a "$COPY_DIR")" = 700 ] && [ -f "$COPY_DIR/app.toml" ] && [ "$COPY_DB" = "$COPY_DIR/live.db" ] &&
    python3 -c "import sqlite3,os; c=sqlite3.connect(os.environ[\"COPY_DB\"]); assert c.execute(\"select x from t\").fetchone()==(1,); c.execute(\"insert into t values (2)\"); c.commit()" && exit 3'
code=$?
n=$(python3 -c "import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute('select count(*) from t').fetchone()[0])" "$lc/live.db")
[ $code = 3 ] && [ "$n" = 1 ] && [ -z "$(ls -A "$par")" ] \
    && ok "live-copy-check: a private copy, the live database untouched, the copy removed, the status returned" \
    || bad "live-copy-check run: code $code, live rows $n, left: $(ls -A "$par")"
mark="live-copy-test-$$"
python3 bin/live-copy-check.py --db "$lc/live.db" --timeout 0.5 --parent "$par" -- python3 -c "import time; time.sleep(30)" "$mark" 2>/dev/null
code=$?; sleep 0.2
[ $code = 124 ] && [ -z "$(ls -A "$par")" ] && ! bin/procs.sh count "$mark" >/dev/null \
    && ok "live-copy-check: a timeout stops the check (124) and removes the copy" \
    || bad "live-copy-check timeout: code $code, left: $(ls -A "$par")"
python3 bin/live-copy-check.py --db "$lc/live.db" --parent "$par" -- python3 -c "import time; time.sleep(30)" "$mark" & lp=$!
for _ in $(seq 50); do [ -n "$(ls -A "$par")" ] && bin/procs.sh count "$mark" >/dev/null && break; sleep 0.1; done
kill -TERM $lp; wait $lp; code=$?; sleep 0.2
[ $code = 143 ] && [ -z "$(ls -A "$par")" ] && ! bin/procs.sh count "$mark" >/dev/null \
    && ok "live-copy-check: a TERM signal stops the check and removes the copy" \
    || bad "live-copy-check TERM: code $code, left: $(ls -A "$par")"
python3 bin/live-copy-check.py --db "$lc/nope.db" -- true 2>/dev/null; [ $? = 2 ] \
    && ok "live-copy-check: a missing database is a usage error" || bad "live-copy-check: missing database"
rm -rf "$lc"

# supervise.sh: the job's code passes through; past the deadline 124; nothing of it outlives it, a
# detached (setsid) grandchild included; a TERM to the supervisor takes the job down too.
m="supervise-test-$$"
bin/supervise.sh -- bash -c 'exit 3'; [ $? = 3 ] && ok "supervise: exit code" || bad "supervise: exit code"
d=$(mktemp -d)
bin/supervise.sh --deadline 1 --exit "$d/x" -- bash -c "setsid python3 -c \"import time; time.sleep(60)\" $m-a & python3 -c \"import time; time.sleep(60)\" $m-b"; c=$?
[ $c = 124 ] && read -r e _ < "$d/x" && [ "$e" = 124 ] && ok "supervise: deadline 124, exit file" || bad "supervise: deadline ($c)"
bin/procs.sh count "$m-[ab]" >/dev/null && bad "supervise: left $(bin/procs.sh list "$m-[ab]")" || ok "supervise: nothing left, detached child included"
bin/supervise.sh -- bash -c "setsid python3 -c \"import time; time.sleep(60)\" $m-c & python3 -c \"import time; time.sleep(60)\" $m-d" & s=$!
sleep 0.5; kill -TERM $s; wait $s; c=$?
[ $c = 143 ] && ! bin/procs.sh count "$m-[cd]" >/dev/null && ok "supervise: TERM takes the job down" || bad "supervise: TERM ($c)"
bin/procs.sh kill "$m-" >/dev/null 2>&1; rm -rf "$d"

# The heavy-step guard: its cases; then against fakes, no other machine: this machine's load from a
# file, the peer from an `ssh` on PATH answering from a file ("hang" sleeps, "down" fails).
python3 hooks/heavy-guard.py --test >/dev/null && ok "heavy guard cases" || bad "heavy guard cases: $(python3 hooks/heavy-guard.py --test)"
hg=$(mktemp -d); mkdir -p "$hg/bin" "$hg/home/.claude" "$hg/wt/sub"
printf '#!/bin/bash\necho x >> %s/ssh-calls\na=$(cat %s/peer)\n[ "$a" = hang ] && exec sleep 31.7\n[ "$a" = down ] && exit 255\nprintf "%%s\\n" $a\n' "$hg" "$hg" > "$hg/bin/ssh"
chmod 755 "$hg/bin/ssh"
hgrig() {  # hgrig LOAD PEER-ANSWER: a fresh state, the example config installed
    echo "$1 1.00 1.00 1/100 1" > "$hg/loadavg"; echo "$2" > "$hg/peer"
    rm -f "$hg/ssh-calls" "$hg/home/.claude/heavy-guard-load.json" "$hg/home/.claude/toolkit-hits.log"
    python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); c.pop("cases"); json.dump(c, open(sys.argv[2], "w"))' \
        hooks/heavy-guard.cases.json "$hg/home/.claude/heavy-guard.json"
}
hgrun() {  # hgrun COMMAND [ENV=VALUE...]: the hook's exit code; its message in $hg/err
    local c=$1; shift
    python3 -c 'import json,sys; print(json.dumps({"tool_input": {"command": sys.argv[1]}, "cwd": sys.argv[2]}))' "$c" "$hg/wt" |
        env -u HEAVY_LOCAL PATH="$hg/bin:$PATH" HOME="$hg/home" HEAVY_GUARD_LOADAVG="$hg/loadavg" HEAVY_GUARD_CORES=32 "$@" \
        python3 hooks/heavy-guard.py 2>"$hg/err"; echo $?
}
hgcalls() { [ -f "$hg/ssh-calls" ] && wc -l < "$hg/ssh-calls" | tr -d ' ' || echo 0; }
# Busy here (20 + 16 threads on 32 cores) and the peer idle: blocked, the line that runs it there
# named, the block logged.
hgrig 20 "0.10 16"
[ "$(hgrun "cargo test --release")" = 2 ] && grep -qF "build-box sits at 0.01" "$hg/err" \
    && grep -qF "ssh build-box 'cd $hg/wt && cargo test --release'" "$hg/err" \
    && grep -qF "HEAVY_LOCAL=1 cargo test --release" "$hg/err" \
    && grep -q "	heavy-guard	cargo-release$" "$hg/home/.claude/toolkit-hits.log" \
    && ok "heavy guard: busy here, peer idle: blocked with the line, logged" || bad "heavy guard block: $(cat "$hg/err")"
# A leading cd decides the directory.
[ "$(hgrun "cd sub && npm test")" = 2 ] && grep -qF "ssh build-box 'cd $hg/wt/sub && npm test'" "$hg/err" \
    && ok "heavy guard: a leading cd is where it runs" || bad "heavy guard leading cd: $(cat "$hg/err")"
# This machine with room: allowed, and the peer isn't asked.
hgrig 1 "0.10 16"
[ "$(hgrun "cargo test --release")" = 0 ] && [ "$(hgcalls)" = 0 ] \
    && ok "heavy guard: room here: allowed, no probe" || bad "heavy guard idle local ($(hgcalls) probes)"
# The override, in the command or the environment.
hgrig 20 "0.10 16"
[ "$(hgrun "HEAVY_LOCAL=1 npm test")" = 0 ] && [ "$(hgrun "export HEAVY_LOCAL=1; cargo test --release")" = 0 ] \
    && [ "$(hgrun "npm test" HEAVY_LOCAL=1)" = 0 ] && ok "heavy guard: HEAVY_LOCAL=1 allows" || bad "heavy guard override"
# Already elsewhere: through the configured runner, or inside ssh HOST '...'.
[ "$(hgrun "my-runner -- npm test")" = 0 ] && [ "$(hgrun "ssh build-box 'cargo test --release'")" = 0 ] \
    && ok "heavy guard: via the runner or ssh: allowed" || bad "heavy guard runner/ssh"
# Light commands and text that only names a heavy step.
r=0; for c in "ls -la" "cargo test" "npm run build" "git commit -m 'npm test passes'" "echo npm test"; do
    [ "$(hgrun "$c")" = 0 ] || r=1; done
[ $r = 0 ] && ok "heavy guard: light commands allowed" || bad "heavy guard light commands"
# No config at all: everything allowed, nothing probed.
rm "$hg/home/.claude/heavy-guard.json"
[ "$(hgrun "cargo test --release")" = 0 ] && [ "$(hgcalls)" = 0 ] \
    && ok "heavy guard: no config: allowed, no probe" || bad "heavy guard without config"
# The peer unreachable: allowed.
hgrig 20 down
[ "$(hgrun "npm test")" = 0 ] && ok "heavy guard: peer unreachable: allowed" || bad "heavy guard peer down"
# A peer that hangs: the probe is bounded (a timeout check, not a time budget: supervise.sh's
# deadline of 3 s against the guard's 1.5 s), nothing of it outlives the hook, and its silence is
# cached (one probe for two commands).
hgrig 20 hang
echo '{"tool_input":{"command":"npm test"},"cwd":"/"}' > "$hg/payload"   # (supervise.sh gives the job no stdin)
hang() { env -u HEAVY_LOCAL PATH="$hg/bin:$PATH" HOME="$hg/home" HEAVY_GUARD_LOADAVG="$hg/loadavg" HEAVY_GUARD_CORES=32 \
    bin/supervise.sh --deadline 3 -- bash -c 'python3 hooks/heavy-guard.py < "$1"' _ "$hg/payload" 2>/dev/null; echo $?; }
[ "$(hang)" = 0 ] && [ "$(hang)" = 0 ] && [ "$(hgcalls)" = 1 ] && ! bin/procs.sh count "sleep 31.7" >/dev/null \
    && ok "heavy guard: a hanging peer is cut off, once" || bad "heavy guard hanging peer ($(hgcalls) probes)"
rm -rf "$hg"

# statusline.sh keeps Claude Code's feed and shows the plan's usage; usage-advisor.py reads it, and
# for a risky task already failed once picks a higher effort than for a mechanical one.
sl=$(mktemp -d)
feed='{"workspace":{"current_dir":"/tmp"},"rate_limits":{"five_hour":{"used_percentage":9,"resets_at":4102444800},"seven_day":{"used_percentage":85,"resets_at":4102444800}},"model":{"display_name":"Opus"},"effort":{"level":"medium"}}'
line=$(printf '%s' "$feed" | HOME="$sl" bin/statusline.sh)
echo "$line" | grep -q "5h 9% · 7d 85% · Opus · medium" && [ -s "$sl/.cache/claude-statusline.json" ] \
    && ok "statusline shows the usage and keeps the feed" || bad "statusline: $line"
out=$(HOME="$sl" python3 bin/usage-advisor.py)
echo "$out" | grep -q "85% used,  15% left" && ok "usage-advisor reads the feed" || bad "usage-advisor: $out"
lo=$(HOME="$sl" python3 bin/usage-advisor.py --risk low | sed -n 's|.*/effort \([a-z]*\).*|\1|p')
hi=$(HOME="$sl" python3 bin/usage-advisor.py --risk high --tries 1 | sed -n 's|.*/effort \([a-z]*\).*|\1|p')
rank() { case $1 in low) echo 0;; medium) echo 1;; high) echo 2;; xhigh) echo 3;; max) echo 4;; *) echo -1;; esac; }
[ "$(rank "$hi")" -gt "$(rank "$lo")" ] && [ "$(rank "$lo")" -ge 0 ] \
    && ok "usage-advisor prices in retries ($lo for a low risk, $hi for a high one tried before)" || bad "usage-advisor picks: $lo / $hi"
printf '{"model":"sonnet","other":1}' > "$sl/.claude-settings.tmp"; mkdir -p "$sl/.claude" && mv "$sl/.claude-settings.tmp" "$sl/.claude/settings.json"
fd=$(printf '%s' "$feed" | jq -c '. + {session_id: "abc-123", model: {id: "claude-opus-x", display_name: "Opus"}}'); printf '%s' "$fd" > "$sl/.cache/claude-statusline.json"
out=$(HOME="$sl" python3 bin/usage-advisor.py --risk high --tries 1 --apply)
[ "$(jq -r .model "$sl/.claude/settings.json")" = opus ] && [ "$(jq -r .other "$sl/.claude/settings.json")" = 1 ] \
    && [ "$(jq -r '.modelSettings["claude-opus-x"].effortLevel' "$sl/.claude/settings.json")" = "$hi" ] \
    && echo "$out" | grep -q "claude --resume abc-123 --model opus --effort $hi" \
    && ok "usage-advisor --apply sets the defaults and prints the resume command" || bad "usage-advisor --apply: $out $(cat "$sl/.claude/settings.json")"
rm -rf "$sl"

# tracker/pre-commit: the secret guard refuses a staged private key, a listed live value and a
# NEVER_COMMIT path; the shell lint refuses `| grep -q` under pipefail (SIGPIPE 141 at random);
# clean commits pass. (The key header is split here so the sanitize scan doesn't flag this file.)
pc=$(mktemp -d); git -C "$pc" init -q; git -C "$pc" config user.email t@t; git -C "$pc" config user.name t
mkdir -p "$pc/.githooks" "$pc/tools"; cp tracker/pre-commit "$pc/.githooks/"; cp tracker/tracker.py "$pc/tools/"
git -C "$pc" config core.hooksPath .githooks; printf 'LIVE-CANARY-0123456789\n' > "$pc/.secret-values"
pcc() {  # pcc FILE CONTENT: the commit's exit code (a refused file is unstaged again)
    mkdir -p "$pc/$(dirname "$1")"; printf '%b\n' "$2" > "$pc/$1"; git -C "$pc" add -f "$1"
    (cd "$pc" && SECRET_VALUES_FILE=.secret-values NEVER_COMMIT='^data/' git commit -qm t >/dev/null 2>"$pc/err"); local r=$?
    [ $r = 0 ] || git -C "$pc" rm -q --cached -f "$1" >/dev/null; return $r; }
key="-----BEGIN PRIV""ATE KEY-----\nMIGH\n-----END PRIV""ATE KEY-----"
pcc ok.txt "hello" && ok "pre-commit: clean commit passes" || bad "pre-commit: clean commit refused: $(cat "$pc/err")"
pcc k.txt "$key" && bad "pre-commit: private key committed" || { grep -q "private key in k.txt" "$pc/err" && ok "pre-commit: private key refused" || bad "pre-commit key: $(cat "$pc/err")"; }
pcc notes.md "it is LIVE-CANARY-0123456789 here" && bad "pre-commit: live value committed" || { grep -q "is in notes.md" "$pc/err" && ok "pre-commit: listed live value refused" || bad "pre-commit value: $(cat "$pc/err")"; }
pcc data/x.txt "x" && bad "pre-commit: NEVER_COMMIT path committed" || { grep -q "matches NEVER_COMMIT" "$pc/err" && ok "pre-commit: NEVER_COMMIT path refused" || bad "pre-commit path: $(cat "$pc/err")"; }
pcc t.sh 'set -euo pipefail\nls | grep -q x' && bad "pre-commit: grep -q under pipefail committed" || { grep -q "shell lint" "$pc/err" && ok "pre-commit: grep -q under pipefail refused" || bad "pre-commit lint: $(cat "$pc/err")"; }
pcc u.sh 'set -euo pipefail\n[ "$(ls | grep -c x)" -gt 0 ]\nls | grep -q y  # pipefail-ok' && pcc v.sh 'set -u\nls | grep -q x' \
    && ok "pre-commit: grep -c, a marked line, and grep -q without pipefail pass" || bad "pre-commit lint false positive: $(cat "$pc/err")"
[ "$(grep -c '"kind": "commit refused"' "$pc/.git/tracker-slips.jsonl" 2>/dev/null)" = 4 ] \
    && ok "pre-commit: each refusal a line in the slip log (in the git folder by default)" || bad "pre-commit slips: $(cat "$pc/.git/tracker-slips.jsonl" 2>&1)"
rm -rf "$pc"

# The secret guard from a worktree: SECRET_VALUES_FILE is relative and gitignored, so it exists only
# in the main checkout (the guard skipped silently). And a merge without conflicts, which never runs
# pre-commit: pre-merge-commit runs it. Hooks and tracker are committed so the worktree has them.
pw=$(mktemp -d); gw() { git -C "$pw/main" -c user.email=t@t -c user.name=t "$@"; }
mkdir -p "$pw/main/.githooks" "$pw/main/tools"; gw init -q -b main
cp tracker/pre-commit tracker/pre-merge-commit "$pw/main/.githooks/" 2>/dev/null; cp tracker/tracker.py "$pw/main/tools/"
printf '.secret-values\n' > "$pw/main/.gitignore"; printf 'LIVE-CANARY-0123456789\n' > "$pw/main/.secret-values"
gw config core.hooksPath .githooks; gw add -A; gw commit -qm base >/dev/null 2>&1
gw worktree add -q "$pw/wt" -b side
printf 'it is LIVE-CANARY-0123456789 here\n' > "$pw/wt/notes.md"; git -C "$pw/wt" add notes.md
(cd "$pw/wt" && SECRET_VALUES_FILE=.secret-values git -c user.email=t@t -c user.name=t commit -qm leak >/dev/null 2>"$pw/err")
[ $? != 0 ] && grep -q "is in notes.md" "$pw/err" && ok "pre-commit: a listed live value refused from a worktree (values file in the main checkout)" \
    || bad "pre-commit from a worktree: $(cat "$pw/err")"
# The side branch gets the value in with the guard off; merging it into main with the guard on is refused.
(cd "$pw/wt" && git -c user.email=t@t -c user.name=t commit -qm leak >/dev/null 2>&1)
head=$(gw rev-parse HEAD)
(cd "$pw/main" && SECRET_VALUES_FILE=.secret-values git -c user.email=t@t -c user.name=t merge -q --no-ff --no-edit side >/dev/null 2>"$pw/err"); c=$?
[ $c != 0 ] && grep -q "is in notes.md" "$pw/err" && [ "$(gw rev-parse HEAD)" = "$head" ] \
    && ok "pre-merge-commit: a merge bringing a listed live value refused" || bad "pre-merge-commit: $c $(cat "$pw/err")"
gw merge --abort 2>/dev/null; gw worktree remove --force "$pw/wt"; rm -rf "$pw"

# tracker.py list: `all` lists every entry, closed ones included; an unknown status is an error.
tl=$(mktemp -d); git -C "$tl" init -q; mkdir -p "$tl/tracker"
printf '# T-001 Open one\nkind: bug\nstatus: open\n' > "$tl/tracker/T-001-x.md"
printf '# T-002 Done one\nkind: bug\nstatus: verified\n' > "$tl/tracker/T-002-x.md"
tlist() { (cd "$tl" && python3 "$OLDPWD/tracker/tracker.py" list "$@"); }
out=$(tlist); all=$(tlist all)
echo "$out" | grep -q "^T-001" && ! echo "$out" | grep -q "^T-002" && echo "$all" | grep -q "^T-001" && echo "$all" | grep -q "^T-002" \
    && ok "tracker list all: every entry, closed ones included" || bad "tracker list all: [$out] [$all]"
err=$(tlist bogus 2>&1 >/dev/null); c=$?
[ $c != 0 ] && echo "$err" | grep -q "unknown status: bogus" && ok "tracker list: an unknown status fails with a message" || bad "tracker list bogus: $c [$err]"
rm -rf "$tl"

# tracker/pre-commit.local: a project's own settings and checks live beside the hook, so the hook stays
# the toolkit's file, byte for byte, and updates by copying. Its checks run after the toolkit's.
# And the open-files limit: a suite run over ssh gets a soft limit of 1024 and fails "Too many open
# files"; the hook raises the soft limit to the hard one before anything runs.
pl=$(mktemp -d); git -C "$pl" init -q; git -C "$pl" config user.email t@t; git -C "$pl" config user.name t
mkdir -p "$pl/.githooks" "$pl/tools"; cp tracker/pre-commit "$pl/.githooks/"; cp tracker/tracker.py "$pl/tools/"
git -C "$pl" config core.hooksPath .githooks
cat > "$pl/.githooks/pre-commit.local" <<'LOCAL'
NEVER_COMMIT=${NEVER_COMMIT:-'^private/'}
project_checks() {
    ulimit -Sn > "$(git rev-parse --git-dir)/nofile-seen"
    if touches '^src/'; then run "unit tests" grep -q pass src/result; fi
}
LOCAL
plc() { mkdir -p "$pl/$(dirname "$1")"; printf '%s\n' "$2" > "$pl/$1"; git -C "$pl" add -f "$1"
    (cd "$pl" && ulimit -Sn 256 && git commit -qm t >/dev/null 2>"$pl/err"); local r=$?
    [ $r = 0 ] || git -C "$pl" rm -q --cached -f "$1" >/dev/null; return $r; }
plc private/x "x" && bad "pre-commit.local: its NEVER_COMMIT ignored" || { grep -q "matches NEVER_COMMIT" "$pl/err" && ok "pre-commit.local: its settings apply" || bad "pre-commit.local settings: $(cat "$pl/err")"; }
plc src/result "fail" && bad "pre-commit.local: its failing check let the commit through" || { grep -q "FAILED: grep" "$pl/err" && ok "pre-commit.local: its checks run and can refuse" || bad "pre-commit.local check: $(cat "$pl/err")"; }
plc src/result "pass" && ok "pre-commit.local: a passing check commits" || bad "pre-commit.local pass refused: $(cat "$pl/err")"
hard=$(ulimit -Hn); seen=$(cat "$pl/.git/nofile-seen" 2>/dev/null); want=65536
[ "$hard" != unlimited ] && [ "$hard" -lt $want ] && want=$hard
if [ "$want" -gt 256 ]; then
    [ "$seen" = "$want" ] && ok "pre-commit: open-files soft limit raised to min(hard, 65536) ($seen)" || bad "pre-commit nofile: soft $seen, want $want"
fi
rm -rf "$pl"

# Rule 3 at each fix: an entry reported since TOOLKIT_SINCE needs `toolkit:` (proposed, added <commit>,
# or no: <why>) once fixed. Fixes that would help other projects were kept in one project, unproposed.
tk=$(mktemp -d); git -C "$tk" init -q; mkdir -p "$tk/tracker" "$tk/tests"; echo 'def test_x(): assert True' > "$tk/tests/test_x.py"
tke() { printf '# T-001 x\nkind: bug\nstatus: fixed\nreported: %s, t\nblocker: -\ntest: tests/test_x.py::test_x\nfixed-in: abc\n%s' "$1" "$2" > "$tk/tracker/T-001-x.md"; }
tkc() { (cd "$tk" && TRACKER_TOOLKIT_SINCE=2026-06-01 python3 "$OLDPWD/tracker/tracker.py" check 2>&1); }
tke 2026-07-01 ""; out=$(tkc) && bad "tracker: a fix without toolkit: passed" || { echo "$out" | grep -q "toolkit:" && ok "tracker: a new fix without toolkit: is refused" || bad "tracker toolkit msg: $out"; }
tke 2026-07-01 "toolkit: maybe later\n"; tkc >/dev/null && bad "tracker: toolkit: with no decision passed" || ok "tracker: toolkit: must be proposed, added or no: <why>"
for v in "proposed" "added 1a2b3c" "no: only this project's deploy"; do
    tke 2026-07-01 "toolkit: $v\n"; tkc >/dev/null && ok "tracker: toolkit: $v accepted" || bad "tracker: toolkit: $v refused: $(tkc)"
done
tke 2026-05-01 ""; tkc >/dev/null && ok "tracker: an older fix needs no toolkit:" || bad "tracker: older fix refused: $(tkc)"
rm -rf "$tk"

# Rule 1 by the slip log: a workaround is logged with a key; the second with the same key fails the
# check until an entry names it (`slip: KEY`), so a repeat can't be worked around again unseen.
wk=$(mktemp -d); git -C "$wk" init -q; mkdir -p "$wk/tracker"
wslip() { (cd "$wk" && python3 "$OLDPWD/tracker/tracker.py" slip workaround "$1" --at "$2" 2>&1); }
wchk() { (cd "$wk" && python3 "$OLDPWD/tracker/tracker.py" check 2>&1); }
wslip "used DOCKER_BUILDKIT=0" no-buildx >/dev/null; wchk >/dev/null && ok "tracker: one workaround passes" || bad "tracker: one workaround refused: $(wchk)"
out=$(wslip "again DOCKER_BUILDKIT=0" no-buildx); echo "$out" | grep -q "seen 2 times" && ok "tracker slip: the second workaround says so" || bad "tracker slip second: $out"
out=$(wchk) && bad "tracker: a repeated workaround passed the check" || { echo "$out" | grep -q "no-buildx" && ok "tracker: a repeated workaround fails the check" || bad "tracker workaround msg: $out"; }
printf '# T-001 buildx missing\nkind: bug\nstatus: open\nreported: 2026-07-01, t\nblocker: -\ntest: -\nfixed-in: -\n\nslip: no-buildx\n' > "$wk/tracker/T-001-x.md"
wchk >/dev/null && ok "tracker: an entry naming slip: KEY clears it" || bad "tracker: entry did not clear: $(wchk)"
out=$(cd "$wk" && python3 "$OLDPWD/tracker/tracker.py" slip workaround "no key" 2>&1); [ $? = 2 ] && ok "tracker slip: a workaround needs --at KEY" || bad "tracker slip no key: $out"
rm -rf "$wk"

# toolkit-drift.sh (run at session start): names a project whose tracker or hook copies differ from the
# installed toolkit's; silent when they match or a project has no tracker. Copies had fallen behind.
dh=$(mktemp -d); mkdir -p "$dh/.claude/tracker" "$dh/p1/tools" "$dh/p1/.githooks" "$dh/p2/tools" "$dh/p2/.githooks" "$dh/p3"
cp tracker/tracker.py tracker/pre-commit tracker/pre-merge-commit "$dh/.claude/tracker/"
for p in p1 p2; do cp tracker/tracker.py "$dh/$p/tools/"; cp tracker/pre-commit tracker/pre-merge-commit "$dh/$p/.githooks/"; done
echo "# local edit" >> "$dh/p2/.githooks/pre-commit"; rm "$dh/p2/.githooks/pre-merge-commit"
printf '%s\n%s\n# a comment\n%s\n' "$dh/p1" "$dh/p2" "$dh/p3" > "$dh/.claude/toolkit-projects"
out=$(cd "$dh/p3" && HOME=$dh bash "$OLDPWD/bin/toolkit-drift.sh" 2>&1)
echo "$out" | grep -q "p2: .githooks/pre-commit differs" && echo "$out" | grep -q "p2: .githooks/pre-merge-commit missing" \
    && ! echo "$out" | grep -q "p1" && ! echo "$out" | grep -q "p3" && ok "toolkit-drift: names changed and missing copies only" || bad "toolkit-drift: [$out]"
out=$(cd "$dh/p1" && HOME=$dh bash "$OLDPWD/bin/toolkit-drift.sh" 2>&1; echo "exit $?"); [ "$(echo "$out" | grep -c p2)" = 2 ] && echo "$out" | grep -q "exit 0" \
    && ok "toolkit-drift: the current project counted once, exit 0" || bad "toolkit-drift cwd: [$out]"
# HOST:PATH goes over ssh with the script on stdin: a stand-in ssh (honouring -n, as the real one does)
# runs it here. With -n the script never arrived and drift on another machine went unreported.
mkdir -p "$dh/fakebin"; printf '#!/bin/bash\nn=0; while [ "${1#-}" != "$1" ]; do [ "$1" = -n ] && n=1; [ "$1" = -o ] && shift; shift; done\nshift\n[ $n = 1 ] && exec "$@" < /dev/null\nexec "$@"\n' > "$dh/fakebin/ssh"; chmod 755 "$dh/fakebin/ssh"
echo "otherhost:$dh/p2" > "$dh/.claude/toolkit-projects"
out=$(cd "$dh/p3" && HOME=$dh PATH="$dh/fakebin:$PATH" bash "$OLDPWD/bin/toolkit-drift.sh" 2>&1)
echo "$out" | grep -q "otherhost:$dh/p2: .githooks/pre-commit differs" && ok "toolkit-drift: a HOST:PATH project is checked over ssh" || bad "toolkit-drift ssh: [$out]"
# The other machine's own install: commits there are checked against it, so an older one is brought up
# to date (its sync run over ssh), and a current one is left alone.
mkdir -p "$dh/remote/.claude/tracker" "$dh/.claude/hooks"; cp tracker/tracker.py "$dh/remote/.claude/tracker/"
sed -i "s/^# toolkit-version: .*/# toolkit-version: 0000000001/" "$dh/remote/.claude/tracker/tracker.py"
printf '#!/bin/bash\necho synced > "$HOME/.claude/synced"\n' > "$dh/.claude/hooks/sync-toolkit.sh"
sed -i 's|^exec "\$@"$|HOME=${FAKE_REMOTE_HOME:-$HOME} exec "$@"|' "$dh/fakebin/ssh"
out=$(cd "$dh/p3" && HOME=$dh FAKE_REMOTE_HOME=$dh/remote PATH="$dh/fakebin:$PATH" bash "$OLDPWD/bin/toolkit-drift.sh" 2>&1)
[ -f "$dh/remote/.claude/synced" ] && echo "$out" | grep -q "otherhost: toolkit install updated" && ok "toolkit-drift: an older install on the other machine is synced" || bad "toolkit-drift remote install: [$out]"
rm -f "$dh/remote/.claude/synced"; cp tracker/tracker.py "$dh/remote/.claude/tracker/"
out=$(cd "$dh/p3" && HOME=$dh FAKE_REMOTE_HOME=$dh/remote PATH="$dh/fakebin:$PATH" bash "$OLDPWD/bin/toolkit-drift.sh" 2>&1)
[ ! -f "$dh/remote/.claude/synced" ] && ! echo "$out" | grep -q "install updated" && ok "toolkit-drift: a current install elsewhere is left alone" || bad "toolkit-drift current remote: [$out]"
rm -rf "$dh"
grep -q "bin/toolkit-drift.sh" sync.sh && grep -q 'bash ~/.claude/bin/toolkit-drift.sh' sync.sh && grep -q "bin/toolkit-drift.sh" install.sh \
    && ok "toolkit-drift: synced, installed, and run at session start" || bad "toolkit-drift not wired into sync.sh/install.sh"

# Behind the toolkit: the tracker and both hooks carry one stamp, `# toolkit-version: YYYYMMDDNN`. The
# tracker check (so every commit) fails while the installed toolkit (~/.claude/tracker) has a newer one
# than the project's copies: a project can't commit while behind. Copies had fallen weeks behind.
stamp() { sed -n 's/^# toolkit-version: \([0-9]\{10\}\)$/\1/p' "$1" | head -1; }
v=$(stamp tracker/tracker.py)
[ -n "$v" ] && [ "$(stamp tracker/pre-commit)" = "$v" ] && [ "$(stamp tracker/pre-merge-commit)" = "$v" ] \
    && ok "toolkit-version: one stamp on the tracker and both hooks ($v)" || bad "toolkit-version stamps differ or missing"
# A change to any of the three needs a new stamp (else installed copies would not count as newer).
if git rev-parse -q --verify HEAD >/dev/null && [ -n "$(git diff HEAD -- tracker/tracker.py tracker/pre-commit tracker/pre-merge-commit)" ]; then
    old=$(git show HEAD:tracker/tracker.py | sed -n 's/^# toolkit-version: \([0-9]\{10\}\)$/\1/p' | head -1)
    [ -n "$v" ] && [ "$v" != "$old" ] && ok "toolkit-version: changed files carry a new stamp" || bad "toolkit-version: tracker files changed, stamp still ${old:-none}: bump it"
fi
bh=$(mktemp -d); mkdir -p "$bh/home/.claude/tracker" "$bh/p/tools" "$bh/p/.githooks" "$bh/p/tracker"; git -C "$bh/p" init -q
cp tracker/tracker.py "$bh/p/tools/"; cp tracker/pre-commit tracker/pre-merge-commit "$bh/p/.githooks/"; git -C "$bh/p" config core.hooksPath .githooks
bchk() { (cd "$bh/p" && HOME=$bh/home python3 tools/tracker.py check 2>&1); }
bchk >/dev/null && ok "toolkit-version: no installed toolkit, no complaint" || bad "toolkit-version without install: $(bchk)"
cp tracker/tracker.py tracker/pre-commit tracker/pre-merge-commit "$bh/home/.claude/tracker/"
bchk >/dev/null && ok "toolkit-version: copies equal to the install pass" || bad "toolkit-version equal: $(bchk)"
for f in tracker.py pre-commit pre-merge-commit; do sed -i "s/^# toolkit-version: .*/# toolkit-version: 9999123199/" "$bh/home/.claude/tracker/$f"; done
out=$(bchk) && bad "toolkit-version: a project behind the install passed" || { echo "$out" | grep -q "behind the toolkit" && echo "$out" | grep -q "pre-commit" \
    && ok "toolkit-version: a project behind the install fails the check, naming the files" || bad "toolkit-version behind msg: $out"; }
printf '#!/bin/bash\necho old\n' > "$bh/home/.claude/tracker/pre-merge-commit"; sed -i "s/^# toolkit-version: .*/# toolkit-version: 0000000001/" "$bh/home/.claude/tracker/tracker.py" "$bh/home/.claude/tracker/pre-commit"
bchk >/dev/null && ok "toolkit-version: an older or unstamped install never fails a newer project" || bad "toolkit-version older install: $(bchk)"
rm -rf "$bh"

tests/sanitize.sh || fail=1

[ $fail = 0 ] && echo "all passed" || { echo "failures"; exit 1; }
