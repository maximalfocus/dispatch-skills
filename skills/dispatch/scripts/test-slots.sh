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

echo "slots: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
