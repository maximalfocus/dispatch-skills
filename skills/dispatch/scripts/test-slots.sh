#!/usr/bin/env bash
# test-slots.sh — hermetic tests for envlock.sh machine slots and the board: a temporary state
# dir and config, real short-lived processes as holders, a fake ssh. No network. Exit 0 = pass.
set -u
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(cd "$(mktemp -d)" && pwd -P)
pass=0; fail=0
ok() { pass=$((pass + 1)); }
no() { fail=$((fail + 1)); echo "FAIL: $*"; }
check() { if eval "$2"; then ok; else no "$1 (rc=$rc out=$out)"; fi; }
unset DISPATCH_PROJECT DS_LOCK_TRIES DISPATCH_STATE
export DISPATCH_MACHINE_STATE="$tmp/state" DISPATCH_MACHINES="$tmp/machines" DISPATCH_HOST=Boxa
# readings that change nothing: 10 cores, load 7 (0.78 per usable core), 30% memory free
export DISPATCH_CORES=10 DISPATCH_LOAD1=7 DISPATCH_MEMFREE=30
pids=
spawn() { sleep 300 & p=$!; pids="$pids $p"; }
trap 'kill $pids 2>/dev/null; wait 2>/dev/null; rm -rf "$tmp"' EXIT
slot() { out=$(bash "$here/envlock.sh" "$@" 2>&1); rc=$?; }
says() { printf '%s' "$out" | grep -q -- "$1"; }
spawn; a=$p; spawn; b=$p; spawn; c=$p; spawn; d=$p

# 1. No config line: 2 slots; the third asker waits, and release frees one.
slot slot acquire --project alpha --pid "$a" --role aide --issue "#7"
check "first acquire takes a slot" '[ "$rc" -eq 0 ] && says "acquired slot host=boxa used=1/2"'
check "the holder file is project, role, issue, since" \
  'grep -qE "^alpha aide 7 [0-9]+\$" "$tmp/state/holders/$a"'
slot slot acquire --project alpha --pid "$a"
check "the holder acquiring again keeps its slot" '[ "$rc" -eq 0 ] && says "already held"'
slot slot acquire --project beta --pid "$b"
check "a second project takes the other slot" '[ "$rc" -eq 0 ] && says "used=2/2"'
slot slot acquire --project beta --pid "$c"
check "a full machine says 75 and names the holders" \
  '[ "$rc" -eq 75 ] && says "full host=boxa" && says "holder pid=$a project=alpha"'
check "the waiting asker is recorded" 'says "want pid=$c project=beta"'
slot slot status; check "status is 75 when full" '[ "$rc" -eq 75 ] && says "full host=boxa"'
slot slot release --pid "$a"
check "release frees the slot" '[ "$rc" -eq 0 ] && says "released host=boxa"'
slot slot acquire --project beta --pid "$c"
check "the waiting asker now gets it" '[ "$rc" -eq 0 ]'
check "and its want is cleared" '[ ! -e "$tmp/state/wants/$c" ]'
slot slot release --pid "$b"; slot slot release --pid "$c"

# 2. A holder whose process is gone is reclaimed; a live one never is.
slot slot acquire --project alpha --pid "$a"; slot slot acquire --project alpha --pid "$b"
kill "$a"; wait "$a" 2>/dev/null
slot slot status
check "a dead holder is swept" \
  '[ "$rc" -eq 0 ] && says "free host=boxa used=1/2" && ! says "pid=$a"'
slot slot release --pid "$b"

# 3. Shares: weights come from the config; over its share a project waits only while another waits.
printf '# per host\nboxa slots=4 share.alpha=3 share.beta=1\nother slots=9\n' > "$tmp/machines"
spawn; e=$p; spawn; f=$p; spawn; g=$p; spawn; h=$p; spawn; i=$p
slot slot acquire --project beta --pid "$d"
check "slots come from this host's config line" '[ "$rc" -eq 0 ] && says "used=1/4"'
for x in "$e" "$f" "$g"; do slot slot acquire --project alpha --pid "$x"; done
check "alpha holds 3 of 4 (its share) beside beta" '[ "$rc" -eq 0 ] && says "used=4/4"'
slot slot acquire --project alpha --pid "$i"
check "a full machine makes alpha wait" '[ "$rc" -eq 75 ] && says "full host=boxa"'
slot slot release --pid "$g"
slot slot acquire --project beta --pid "$h"
check "beta over its share while alpha waits gets 75" \
  '[ "$rc" -eq 75 ] && says "over share host=boxa project=beta holds=1 allowed=1"'
slot slot acquire --project alpha --pid "$i"
check "alpha, under its share, takes the free slot" '[ "$rc" -eq 0 ]'
for x in "$d" "$e" "$f" "$g" "$h" "$i"; do slot slot release --pid "$x"; done

# 4. Alone, a project may take every slot; equal shares by default; the "*" line is the fallback.
printf '* slots=3\n' > "$tmp/machines"
for x in "$d" "$e" "$f"; do slot slot acquire --project solo --pid "$x"; done
check "a lone project takes all three slots of the * line" '[ "$rc" -eq 0 ] && says "used=3/3"'
for x in "$d" "$e" "$f"; do slot slot release --pid "$x"; done
slot slot acquire --project alpha --pid "$d"; slot slot acquire --project beta --pid "$e"
slot slot acquire --project alpha --pid "$f"
check "no one waits: alpha takes the idle third slot" '[ "$rc" -eq 0 ] && says "used=3/3"'
for x in "$d" "$e" "$f"; do slot slot release --pid "$x"; done

# 5. Board: one file of load and holders; usage errors are 1.
slot slot acquire --project alpha --pid "$d" --role worker --issue 5
check "board.txt is written with load, slots, and holders" \
  'grep -q "^board host=boxa time=[0-9]* load1=.* slots=1/3" "$tmp/state/board.txt" &&
   grep -q "holder pid=$d project=alpha role=worker issue=5" "$tmp/state/board.txt"'
slot board; check "board prints the same file" '[ "$rc" -eq 0 ] && says "slots=1/3"'
slot slot acquire --project "bad name" --pid "$d"
check "a bad project name is a usage error" '[ "$rc" -eq 1 ]'
slot slot acquire --pid 999999 --project alpha
check "a holder pid that is not running is refused" '[ "$rc" -eq 1 ]'
slot slot frob; check "an unknown slot command is a usage error" '[ "$rc" -eq 1 ]'
slot slot release --pid "$d"

# 6. --host runs the same command over ssh (a fake ssh runs it locally) and --all reads every host.
mkdir "$tmp/bin"
cat > "$tmp/bin/ssh" <<'SSH'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case $1 in -o) shift 2 ;; *) break ;; esac; done
echo "$1" >> "$FAKE_SSH_LOG"; shift; DISPATCH_HOST=remoteb "$@"
SSH
chmod +x "$tmp/bin/ssh"; export FAKE_SSH_LOG="$tmp/ssh.log"
out=$(PATH="$tmp/bin:$PATH" bash "$here/envlock.sh" slot acquire --host user@remoteb \
  --project alpha --pid "$e" 2>&1); rc=$?
check "slot acquire --host goes over ssh and takes a slot there" \
  '[ "$rc" -eq 0 ] && says "host=remoteb" && grep -q "user@remoteb" "$FAKE_SSH_LOG"'
printf '* slots=3\nremoteb ssh=user@remoteb\n' > "$tmp/machines"
out=$(PATH="$tmp/bin:$PATH" bash "$here/envlock.sh" board --all 2>&1); rc=$?
check "board --all prints this host and each ssh= host" \
  '[ "$rc" -eq 0 ] && says "board host=boxa" && says "board host=remoteb"'

# 7. Join: a project is active once seen, with no list to edit; it drops out by itself.
rm -rf "$tmp/state"; printf '* slots=4\n' > "$tmp/machines"
slot slot join --project gamma
check "slot join records the project and takes no slot" \
  '[ "$rc" -eq 0 ] && says "joined host=boxa project=gamma" && [ -z "$(ls "$tmp/state/holders")" ]'
check "the board lists the active project" \
  'grep -q "^active project=gamma seen=" "$tmp/state/board.txt"'
echo $(( $(date +%s) - 23 * 3600 )) > "$tmp/state/seen/gamma"; slot slot status
check "seen 23 hours ago is still active (24 hours by default)" 'says "active project=gamma"'
echo $(( $(date +%s) - 25 * 3600 )) > "$tmp/state/seen/gamma"; slot slot status
check "seen 25 hours ago drops out of the board by itself" \
  '! says "project=gamma" && [ ! -e "$tmp/state/seen/gamma" ]'
echo $(( $(date +%s) - 2 * 3600 )) > "$tmp/state/seen/gamma"
out=$(DISPATCH_ACTIVE_HOURS=1 bash "$here/envlock.sh" slot status 2>&1)
check "DISPATCH_ACTIVE_HOURS shortens the window" '! says "project=gamma"'
slot slot join --project "bad name"; check "a bad project name is a usage error" '[ "$rc" -eq 1 ]'

# 8. Idle but recently seen projects count in the shares; a dead holder leaves its project active.
spawn; j=$p; spawn; k=$p
slot slot join --project gamma
slot slot acquire --project alpha --pid "$d"
echo "beta $(date +%s)" > "$tmp/state/wants/$j"
slot slot acquire --project alpha --pid "$e"
check "with gamma active the share is 1 of 4: alpha over its share while beta waits" \
  '[ "$rc" -eq 75 ] && says "over share host=boxa project=alpha holds=1 allowed=1"'
{ kill "$d"; wait "$d"; } 2>/dev/null; slot slot status
check "a dead holder is swept but its project stays active (seen)" \
  '! says "pid=$d" && says "active project=alpha"'
rm -f "$tmp/state/wants/$j" "$tmp/state/wants/$e"; rm -rf "$tmp/state"

# 9. The environment lock takes a slot for its holder when the host config has slots=.
spawn; m=$p; spawn; n=$p
export DISPATCH_STATE="$tmp/proj" DISPATCH_PROJECT=alpha
printf 'boxa slots=1\n' > "$tmp/machines"
slot acquire env1 --pid "$m" --role worker --issue 4
check "an env lock takes the machine slot too" \
  '[ "$rc" -eq 0 ] && grep -q "^alpha worker 4 " "$tmp/state/holders/$m"'
slot acquire env2 --pid "$n"
check "no slot left: the env lock is refused and not left held" \
  '[ "$rc" -eq 75 ] && says "no machine slot" && [ ! -e "$tmp/proj/envlocks/env2" ]'
slot release env1 --pid "$m"
check "release gives the slot back" '[ "$rc" -eq 0 ] && [ ! -e "$tmp/state/holders/$m" ]'
slot acquire env2 --pid "$n"; check "and the next env lock gets it" '[ "$rc" -eq 0 ]'
slot release env2 --pid "$n"
rm -f "$tmp/machines"; rm -rf "$tmp/state"
slot acquire env3 --pid "$m"
check "no slots= line: the env lock only records the project (no limit)" \
  '[ "$rc" -eq 0 ] && [ -z "$(ls "$tmp/state/holders")" ] && [ -f "$tmp/state/seen/alpha" ]'
slot release env3 --pid "$m"
unset DISPATCH_STATE DISPATCH_PROJECT

# 10. Slots follow load and memory by themselves, inside min and max; a protection floor on top.
rm -rf "$tmp/state"; printf 'boxa slots=3 min=1 max=4\n' > "$tmp/machines"
spawn; q1=$p; spawn; q2=$p; spawn; q3=$p; spawn; q4=$p; spawn; q5=$p
ask() { slot slot status; }   # status shows the allowed count: "free ... used=0/N" or "full ..."
DISPATCH_LOAD1=7 slot slot acquire --project a --pid "$q1"
check "neutral load: the nominal 3 slots" 'says "used=1/3"'
DISPATCH_LOAD1=1 slot slot acquire --project a --pid "$q2"
check "idle (0.11 per usable core, 30% mem is too low to grow): still 3" 'says "used=2/3"'
DISPATCH_LOAD1=1 DISPATCH_MEMFREE=50 slot slot acquire --project a --pid "$q3"
check "idle with free memory: up to max (4)" 'says "used=3/4"'
DISPATCH_LOAD1=10 slot slot acquire --project a --pid "$q4"
check "warm (1.1 per usable core): nominal - 1 = 2, so a new ask waits" \
  '[ "$rc" -eq 75 ] && says "full host=boxa used=3/2 nominal=3"'
DISPATCH_LOAD1=7 slot slot release --pid "$q1"; DISPATCH_LOAD1=7 slot slot release --pid "$q2"
DISPATCH_LOAD1=20 slot slot acquire --project a --pid "$q4"
check "hot (2.2): min = 1; one slot is held, so it waits" '[ "$rc" -eq 75 ] && says "used=1/1"'
DISPATCH_LOAD1=7 slot slot release --pid "$q3"
DISPATCH_LOAD1=20 slot slot acquire --project a --pid "$q4"
check "hot with none held: the min slot is given" '[ "$rc" -eq 0 ] && says "used=1/1"'
DISPATCH_LOAD1=7 slot slot release --pid "$q4"
DISPATCH_LOAD1=30 slot slot acquire --project a --pid "$q5"
check "protection floor (3.3 per core): no new heavy job at all" \
  '[ "$rc" -eq 75 ] && says "used=0/0"'
DISPATCH_MEMFREE=7 slot slot acquire --project a --pid "$q5"
check "protection floor on memory (under 8% free)" '[ "$rc" -eq 75 ] && says "used=0/0"'
DISPATCH_MEMFREE=12 slot slot acquire --project a --pid "$q5"
check "under 15% memory: min" '[ "$rc" -eq 0 ] && says "used=1/1"'
slot slot release --pid "$q5"
printf 'boxa slots=3 min=2 memfloor=15\n' > "$tmp/machines"
DISPATCH_MEMFREE=14 slot slot acquire --project a --pid "$q5"
check "memfloor=15: under 15% memory no slot at all" '[ "$rc" -eq 75 ] && says "used=0/0"'
DISPATCH_MEMFREE=16 slot slot acquire --project a --pid "$q5"
check "memfloor=15: 16% memory still gives min=2" '[ "$rc" -eq 0 ] && says "used=1/2"'
slot slot release --pid "$q5"
printf 'boxa slots=3 reserve=5\n' > "$tmp/machines"
slot slot acquire --project a --pid "$q5"
check "reserve=5 of 10 cores: load 7 is 1.4 per usable core, so 2 slots" \
  '[ "$rc" -eq 0 ] && says "used=1/2"'
slot slot release --pid "$q5"
printf 'boxa slots=3\n' > "$tmp/machines"
DISPATCH_CORES=8 DISPATCH_LOAD1=7 slot slot acquire --project a --pid "$q5"
check "default reserve is 1 core on 4+ cores: 7 on 8 cores is 1.0 per usable core, 2 slots" \
  '[ "$rc" -eq 0 ] && says "used=1/2"'
DISPATCH_CORES=2 DISPATCH_LOAD1=1 slot slot release --pid "$q5"
DISPATCH_CORES=2 DISPATCH_LOAD1=1 slot slot acquire --project a --pid "$q5"
check "no reserve on 2 cores: load 1 is 0.5 per core, nominal 3" \
  '[ "$rc" -eq 0 ] && says "used=1/3"'
check "the board shows nominal and memory" \
  'grep -q "slots=1/3 nominal=3 mem_free=30%" "$tmp/state/board.txt"'
slot slot release --pid "$q5"

# 12. A job started inside a holder's job is covered by its slot (no wait on its own parent).
rm -f "$tmp/machines"; rm -rf "$tmp/state"; printf 'boxa slots=1 min=1 max=1\n' > "$tmp/machines"
cat > "$tmp/child.sh" <<'CHILD'
#!/bin/bash
"$HERE/envlock.sh" slot acquire --project a --pid $$; echo "child-acquire rc=$?"
"$HERE/envlock.sh" slot release --pid $$ >/dev/null; echo "child-release rc=$?"
CHILD
cat > "$tmp/parent.sh" <<'PARENT'
#!/bin/bash
"$HERE/envlock.sh" slot acquire --project a --pid $$ >/dev/null; echo "parent-acquire rc=$?"
bash "$CHILD"
echo "holders-after-child=$(ls "$DISPATCH_MACHINE_STATE/holders" | wc -l | tr -d ' ')"; true
PARENT
out=$(HERE="$here" CHILD="$tmp/child.sh" bash "$tmp/parent.sh" 2>&1)
check "the parent takes the only slot" 'printf "%s" "$out" | grep -q "parent-acquire rc=0"'
check "the child under it passes and says why" \
  'says "already held by ancestor host=boxa" && says "child-acquire rc=0"'
check "the child's release does not take the parent's slot away" \
  'says "child-release rc=0" && says "holders-after-child=1"'
spawn; o0=$p; spawn; o1=$p
rm -rf "$tmp/state"; slot slot acquire --project a --pid "$o0"
slot slot acquire --project a --pid "$o1"
check "an unrelated process still waits when the only slot is taken" '[ "$rc" -eq 75 ]'
slot slot release --pid "$o0"

echo "slots: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
