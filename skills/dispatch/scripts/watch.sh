#!/usr/bin/env bash
# watch.sh — wake the dispatcher on facts, never on screens (DESIGN.md §12). Run it inside the
# project checkout; one watcher per project.
#
#   watch.sh [--once] [--seconds N]
#
# Wakes (each queued once, by key):
#   handback  a new comment line starting "HANDBACK "        key comment:<id>
#   verdict   a new comment line starting "ACCEPT "          key comment:<id>
#   plan      a new comment line starting "ACCEPTANCE-PLAN "  key comment:<id>
#   ask, note a new comment line starting "ASK " or "NOTE ": what the aide or a worker addresses
#             to the dispatcher outside a hand-back or a verdict   key comment:<id>
#   head      a handed-back PR whose live head moved         key head:<pr>:<sha>
#   idle      a worker idle ≥ DISPATCH_IDLE_SECS (300) with no hand-back in the 5 min before it
#             went idle; worker files are workers/<id>.state = "<busy|idle> <epoch> <issue>";
#             an empty file or an idle line with no epoch is noted, then skipped
#   overdue   a busy worker past its TIMEBOX with no new push since it started or last pushed,
#             once per worker and TIMEBOX; <id>.meta holds timebox= (seconds), started=, branch=
#   inbox     a worker left a message unread after its rings, or its terminal is gone (inbox.sh)
#   error     GitHub unreachable for 20 polls in a row       key error:github:<hour>
#   silent    the file beats/<name> in the state dir went untouched for the minutes its rule line
#             "Heartbeat: <name> <minutes>" (the project's rules at HEAD) names. Whatever keeps
#             that thing alive touches the file on each success, so a keeper that fails and one
#             that died both wake, once an outage. Give it more minutes than the thing takes to
#             heal by itself.                                key silent:<name>:<last beat>
#   back      that file touched again after a silent wake    key back:<name>:<last beat>
#             A Heartbeat line that cannot be read is one error wake  key error:heartbeat:<name>
#   rotate    this dispatcher session was compacted DISPATCH_ROTATE_AFTER (3) times; 0 turns it off
#             (runtime.sh rt_compactions)                    key rotate:<session>
# A comment counts when its author login is in DISPATCH_TRUSTED_LOGINS (default: the login gh
# posts as, read once from `gh api user`) or its author_association is in DISPATCH_TRUSTED_AUTHORS
# (default "OWNER COLLABORATOR"). Anyone else's such line is data, not an event: it is
# noted once on stderr and never wakes the dispatcher (Article 8). Start-up lookups are tried 3
# times, a poll apart, so one dropped connection does not stop the watcher; a watcher that still
# cannot tell which login it posts as, given no DISPATCH_TRUSTED_LOGINS, exits 1, never blind.
# Exit: 0 wakes queued (printed with the ack command) · 124 quiet until --once or --seconds ran
#       out · 3 another watcher holds this project · 1 error.
# Env: DISPATCH_POLL (15 s), DISPATCH_IDLE_SECS, DISPATCH_REPO (owner/name), DISPATCH_GH (gh),
#      DISPATCH_TRUSTED_LOGINS (logins), DISPATCH_TRUSTED_AUTHORS (author_association values),
#      DISPATCH_ROTATE_AFTER.
set -u
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=runtime.sh
. "$here/runtime.sh"

once=0; seconds=0
while [ $# -gt 0 ]; do
  case $1 in
    --once) once=1 ;;
    --seconds) seconds=${2:?--seconds needs a value}; shift ;;
    *) echo "usage: watch.sh [--once] [--seconds N]" >&2; exit 1 ;;
  esac
  shift
done
poll=${DISPATCH_POLL:-15}; idle_after=${DISPATCH_IDLE_SECS:-300}; gh=${DISPATCH_GH:-gh}
rotate_after=${DISPATCH_ROTATE_AFTER:-3}
trusted=${DISPATCH_TRUSTED_AUTHORS:-OWNER COLLABORATOR}
trusted=$(printf '%s' "$trusted" | tr '[:lower:]' '[:upper:]')
case $seconds$poll$idle_after$rotate_after in
  *[!0-9]*) echo "watch: --seconds, DISPATCH_POLL, DISPATCH_IDLE_SECS need whole numbers" >&2
    exit 1 ;;
esac
command -v jq >/dev/null || { echo "watch: jq is required" >&2; exit 1; }
st=$(ds_state) || exit 1
try3() {  # print a start-up lookup's non-empty answer; retry a transient failure twice
  local n out
  for n in 1 2 3; do
    out=$("$@" 2>/dev/null) && [ -n "$out" ] && [ "$out" != null ] && {
      printf '%s' "$out"; return 0; }
    [ "$n" -eq 3 ] || sleep "$poll"
  done
  return 1
}
repo=${DISPATCH_REPO:-$(try3 $gh repo view --json nameWithOwner --jq .nameWithOwner)} || {
  echo "watch: cannot read the repository from gh after 3 tries" >&2; exit 1; }
# Identity first: the team posts with this account, so its login is trusted before any association.
trusted_logins=${DISPATCH_TRUSTED_LOGINS:-}
if [ -z "$trusted_logins" ]; then
  trusted_logins=$(try3 $gh api user --jq .login) || trusted_logins=
  case $trusted_logins in
    ''|null) echo "watch: cannot tell which login gh posts as; set DISPATCH_TRUSTED_LOGINS" >&2
      exit 1 ;;
  esac
fi
trusted_logins=$(printf '%s' "$trusted_logins" | tr '[:lower:]' '[:upper:]')

# One watcher per project. The steal mutex serialises the check-remove-create below: without it two
# starters that both see a dead holder can remove the lock each other just re-created.
lock="$st/watch.lock"
ds_lock "$st/watch.mutex" || exit 1
if [ -d "$lock" ]; then
  holder=$(cat "$lock/pid" 2>/dev/null)
  if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
    ds_unlock "$st/watch.mutex"
    echo "watch: already running for this project (pid $holder)" >&2; exit 3
  fi
  rm -rf "$lock"  # the holder is provably gone
fi
mkdir "$lock" 2>/dev/null || {
  ds_unlock "$st/watch.mutex"; echo "watch: lost the race for the watcher lock" >&2; exit 3; }
echo $$ > "$lock/pid"
ds_unlock "$st/watch.mutex"
trap 'rm -rf "$lock"' EXIT
trap 'exit 130' INT TERM

poll_comments() {  # queue event lines; record hand-backs tab-separated, then the epoch
  local since json latest rows id line url ok issue pr sha
  since=$(cat "$st/gh-since" 2>/dev/null)
  if [ -z "$since" ]; then  # first run: start from now, never replay history
    date -u +%Y-%m-%dT%H:%M:%SZ > "$st/gh-since"; return 0
  fi
  json=$($gh api \
    "repos/$repo/issues/comments?since=$since&sort=updated&direction=asc&per_page=100") || return 1
  printf '%s' "$json" | jq -e 'type == "array"' >/dev/null 2>&1 || return 1
  # odd JSON must fail here, before the cursor moves, or that comment's hand-back is lost.
  rows=$(printf '%s' "$json" |
    jq -r --arg trusted "$trusted" --arg logins "$trusted_logins" '.[] | . as $c
      | (.body | if type == "string" then . else "" end) as $body
      | [$body | split("\n")[] | sub("\r$"; "")
         | select(test("^(HANDBACK|ACCEPT|ACCEPTANCE-PLAN|ASK|NOTE) "))][0] // empty
      | (($c.author_association // "") | if type == "string" then ascii_upcase else "" end) as $who
      | (($c.user | if type == "object" then .login else "" end) // "") as $login
      | ($login | if type == "string" then ascii_upcase else "" end) as $by
      | (($c.html_url // "") | if type == "string" and . != "" then . else "-" end) as $url
      | [($c.id | tostring), ., $url,
         (if ($who != "" and ($trusted | split(" ") | index($who)) != null)
              or ($by != "" and ($logins | split(" ") | index($by)) != null)
          then "yes" else "no" end)]
      | @tsv') || return 1
  [ -z "$rows" ] ||
  printf '%s\n' "$rows" |
  while IFS=$'\t' read -r id line url ok; do  # every field is non-empty, or read would collapse it
    if [ "$ok" != yes ]; then  # an outsider's line is data, not an event (Article 8)
      if ! grep -qxF "skipped:$id" "$st/seen" 2>/dev/null; then
        echo "watch: ignoring comment $id from $(ds_clean "$url"): not trusted" \
          "(see DISPATCH_TRUSTED_AUTHORS)" >&2
        echo "skipped:$id" >> "$st/seen"
      fi
      continue
    fi
    case $line in
      HANDBACK*)
        if ! grep -qxF "comment:$id" "$st/seen" 2>/dev/null; then
          issue=$(printf '%s' "$line" | sed -n 's/.*issue=#\([0-9]*\).*/\1/p')
          pr=$(printf '%s' "$line" | sed -n 's/.*pr=#\([0-9]*\).*/\1/p')
          sha=$(printf '%s' "$line" | sed -n 's/.*head=\([0-9a-fA-F]*\).*/\1/p')
          printf '%s\t%s\t%s\t%s\n' "$issue" "$pr" "$sha" "$(date +%s)" >> "$st/handbacks"
        fi
        ds_enqueue "$st" handback "comment:$id" "$line $url" ;;
      ACCEPTANCE-PLAN*) ds_enqueue "$st" plan "comment:$id" "$line $url" ;;
      ACCEPT*) ds_enqueue "$st" verdict "comment:$id" "$line $url" ;;
      ASK*) ds_enqueue "$st" ask "comment:$id" "$line $url" ;;
      *) ds_enqueue "$st" note "comment:$id" "$line $url" ;;
    esac
  done
  ds_trim "$st/seen"  # an outsider's marker must not grow this file without bound
  latest=$(printf '%s' "$json" | jq -r 'map(.updated_at | if type == "string" then . else "" end)
    | max // empty')
  [ -z "$latest" ] || echo "$latest" > "$st/gh-since"
}

poll_heads() {  # a handed-back PR whose live head is not the handed-back head must not land
  local json pr sha handed
  [ -s "$st/handbacks" ] || return 0
  json=$($gh api "repos/$repo/pulls?state=open&per_page=100") || return 1
  printf '%s' "$json" | jq -e 'type == "array"' >/dev/null 2>&1 || return 1
  printf '%s' "$json" | jq -r '.[] | select(.head.sha) | "\(.number) \(.head.sha)"' |
  while read -r pr sha; do
    handed=$(awk -F'\t' -v p="$pr" '$2 == p { h = $3 } END { print h }' "$st/handbacks")
    [ -n "$handed" ] || continue
    case $sha in "$handed"*) continue ;; esac
    ds_enqueue "$st" head "head:$pr:$sha" "PR #$pr head moved to $sha after hand-back at $handed"
  done
}

overdue() {  # id issue — a new push restarts the TIMEBOX; none by its end is one wake
  local m="$st/workers/$1.meta" box from sha now
  box=$(sed -n 's/^timebox=//p' "$m" 2>/dev/null | head -n 1)
  from=$(sed -n 's/^progress=//p; s/^started=//p' "$m" 2>/dev/null | tail -n 1)
  case $box:$from in :*|*:|*[!0-9:]*) return 0 ;; esac
  now=$(date +%s)
  [ "$box" -gt 0 ] && [ $((now - from)) -ge "$box" ] || return 0
  ! grep -qxF "overdue:$1:$from" "$st/seen" 2>/dev/null || return 0
  sha=$(git ls-remote "${DISPATCH_REMOTE:-origin}" \
    "refs/heads/$(sed -n 's/^branch=//p' "$m" | head -n 1)" 2>/dev/null) || return 0
  sha=${sha%%[[:space:]]*}
  if [ -n "$sha" ] && [ "$sha" != "$(sed -n 's/^pushed=//p' "$m" | tail -n 1)" ]; then
    printf 'pushed=%s\nprogress=%s\n' "$sha" "$now" >> "$m"; return 0
  fi
  ds_enqueue "$st" overdue "overdue:$1:$from" \
    "worker $1 (issue #${2:-?}) is past its TIMEBOX with no new push"
}

poll_workers() {
  local f id state since issue now recent
  now=$(date +%s)
  for f in "$st"/workers/*.state; do
    [ -f "$f" ] || continue
    id=$(basename "$f" .state); read -r state since issue < "$f"
    [ "$state" != busy ] || overdue "$id" "$issue"
    case $state in  # a half-written or unreadable file is noted, never fatal
      idle) ;;
      '') echo "watch: skipping $f: empty worker state" >&2; continue ;;
      *) continue ;;
    esac
    case $since in
      '') echo "watch: skipping $f: no idle epoch yet" >&2; continue ;;
      *[!0-9]*) echo "watch: skipping $f: no idle epoch in '$since'" >&2; continue ;;
    esac
    [ $((now - 10#$since)) -ge "$idle_after" ] || continue  # 10#: a padded epoch is not octal
    recent=$(awk -F'\t' -v i="$issue" -v s="$since" '$1 == i && $4 + 0 >= s - 300 { n++ }
      END { print n+0 }' "$st/handbacks" 2>/dev/null || echo 0)
    [ "${recent:-0}" -eq 0 ] || continue
    ds_enqueue "$st" idle "idle:$id:$since" "worker $id (issue #${issue:-?}) idle with no hand-back"
  done
}

poll_rotate() {  # a long-compacted session rotates from records (SKILL.md, Continuity)
  local n
  [ "$rotate_after" -gt 0 ] || return 0
  n=$(rt_compactions 2>/dev/null)
  case $n in ''|*[!0-9]*) return 0 ;; esac
  [ "$n" -ge "$rotate_after" ] || return 0
  ds_enqueue "$st" rotate "rotate:$CLAUDE_CODE_SESSION_ID" "this session was compacted $n times"
}

poll_beats() {  # silence is the signal: a keeper that fails and one that died both stop touching
  local name mins f mark at now
  now=$(date +%s)
  ds_rule HEAD Heartbeat | while read -r name mins _; do
    case $name in ''|.*|*[!A-Za-z0-9._-]*) mins= ;; esac
    case $mins in ''|0*|*[!0-9]*)
      ds_enqueue "$st" error "error:heartbeat:$name" "unreadable rule line: Heartbeat: $name $mins"
      continue ;;
    esac
    mkdir -p "$st/beats"; f="$st/beats/$name"; mark="$st/beats/.$name"
    at=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null)  # GNU first, then BSD
    case $at in ''|*[!0-9]*) at=0 ;; esac  # no file yet: silent since ever
    if [ $((now - at)) -ge $((mins * 60)) ]; then
      [ "$(cat "$mark" 2>/dev/null)" = "$at" ] || {  # the mark holds the outage already woken for
        ds_enqueue "$st" silent "silent:$name:$at" "heartbeat $name: no beat for $mins min" &&
          echo "$at" > "$mark"; }
    elif [ -f "$mark" ]; then
      ds_enqueue "$st" back "back:$name:$(cat "$mark")" "heartbeat $name is back"; rm -f "$mark"
    fi
  done
}

# Wakes left from a run that ended before they were acknowledged come first.
ds_print_queue "$st" && exit 0

start=$(date +%s)
fails=$(cat "$st/gh-fails" 2>/dev/null)  # durable: a --once checkpoint must still see an outage
case $fails in ''|*[!0-9]*) fails=0 ;; esac
while :; do
  touch "$st/watch.beat"
  if poll_comments && poll_heads; then
    fails=0
  else
    fails=$((fails + 1))
    echo "watch: GitHub poll failed ($fails in a row)" >&2
    [ "$fails" -lt 20 ] ||
      ds_enqueue "$st" error "error:github:$(date +%Y%m%d%H)" "GitHub unreachable for $fails polls"
  fi
  echo "$fails" > "$st/gh-fails"
  poll_workers
  poll_rotate
  poll_beats
  "$here/inbox.sh" tick
  ds_print_queue "$st" && exit 0
  [ "$once" -eq 0 ] || exit 124
  if [ "$seconds" -gt 0 ] && [ $(( $(date +%s) - start )) -ge "$seconds" ]; then exit 124; fi
  sleep "$poll"
done
