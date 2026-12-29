#!/usr/bin/env bash
# envlock.sh — one holder per test environment, and heavy-job slots per machine (DESIGN.md §12).
# Environment locks live in the project's one state dir, so every worktree sees the same holder:
#
#   envlock.sh acquire <env> [--role <role>] [--issue <n>] [--pid <pid>]
#   envlock.sh release <env> [--pid <pid>]
#   envlock.sh status [<env>]
#
# The holder is a process: by default the session that called us (the nearest ancestor that is not
# a shell, and never a terminal multiplexer or login: then the calling job's own pid), or --pid.
# The lock file envlocks/<env> is one line: "<pid> <role> <issue> <since>".
#   acquire  0 taken, or already ours · 75 held by another live process (its line is printed)
#   release  0 released, or not held · 75 held by another live process
#   status   0 free or stale · 75 held; with no <env>, one line per lock and exit 0
# A lock is reclaimed only when its holder's pid is provably gone; a live holder is never
# overridden, whoever asks, and a lock file that cannot be read counts as held.
# Exit 1 is a usage or state error.
#
# Machine slots: every project's dispatcher on one machine shares its heavy-job capacity.
#
#   envlock.sh slot acquire [--project <p>] [--role <role>] [--issue <n>] [--pid <pid>] [--host <h>]
#   envlock.sh slot release [--pid <pid>] [--host <h>]
#   envlock.sh slot status [--host <h>]
#   envlock.sh slot join [--project <p>] [--host <h>]
#   envlock.sh board [--host <h> | --all]
#
# State is per machine, outside any repo: $DISPATCH_MACHINE_STATE (default
# ~/.local/state/dispatch). Config, also outside any repo: $DISPATCH_MACHINES (default
# ~/.config/dispatch/machines), one line per host (hostname -s, lower case; "*" = any other host):
#   <host> slots=<n> [min=<n>] [max=<n>] [reserve=<cores>] [share.<project>=<weight> ...]
#          [share.*=<weight>] [memfloor=<percent>] [ssh=<target>]
# No line for a host: 2 slots, equal shares. A project's share is its weight among the active
# projects: it may hold floor(slots * weight / total) slots (at least 1) while another project is
# waiting; free slots nobody waits for are used. A project is active while it holds a slot, asked
# within 10 minutes, or was seen (slot join, slot acquire, a worker start) within
# $DISPATCH_ACTIVE_HOURS (default 24) hours; after that it drops out of shares and the board by
# itself. There is no project list: any project joins by using the scripts.
# Slots follow the load by themselves: slots= is the nominal count; each call looks at the 1-minute
# load per usable core (cores minus reserve=, default 1 on hosts of 4+ cores, so the dispatcher,
# keepalives and ssh always have headroom) and at free memory, and allows: 0 new slots at 3.0 per
# core or under memfloor= (default 8) % memory (the protection floor: the host must stay
# reachable), min= (default 1)
# at 2.0 or under 15%, one fewer than nominal at 1.0 or under 25%, max= (default nominal + 1) when
# under 0.5 and over 35%, else nominal. Holders are never taken back, only new asks wait.
# DISPATCH_CORES, DISPATCH_LOAD1, DISPATCH_MEMFREE (percent) override the readings.
# The environment lock above takes a slot too, for its holder, when the host's config has a
# slots= line (none: only the project is recorded as seen); release gives it back.
# Nothing a holder already has is taken back. A slot whose holder pid is gone is reclaimed.
# A job started inside a holder's job (an ancestor holds a slot) is covered by it: no second slot.
#   slot acquire  0 taken, or already ours · 75 no slot, or over its share (holders printed)
#   slot release  0 released, or not held
#   slot status   0 a slot is free · 75 all taken; one line per holder and per waiting project
#   slot join     0 records the project as active, takes no slot (start.sh does it)
#   board         one file of load and holders (board.txt in the state dir), printed fresh;
#                 --host reads another machine over ssh, --all every host with ssh= in the config
# --host <h> runs the same command on h over ssh (bash -s, this script piped in): the holder
# is then a process on h, by default the ssh session itself, so a dropped link frees its slot;
# a long job passes --pid of its own process on h.
set -u
usage() {
  echo "usage: envlock.sh acquire <env> [--role <role>] [--issue <n>] [--pid <pid>]" >&2
  echo "       envlock.sh release <env> [--pid <pid>] | envlock.sh status [<env>]" >&2
  echo "       envlock.sh slot acquire|release|status|join [--project <p>] [--pid <n>]" >&2
  echo "       envlock.sh board [--host <h> | --all]" >&2; exit 1
}

alive() { kill -0 "$1" 2>/dev/null || ps -p "$1" >/dev/null 2>&1; }  # gone only if both say so
caller() {  # the session that called us: the nearest ancestor that is not a shell; never a
  # terminal multiplexer, login, or the like (every pane's parent): the job's own pid instead
  local first=$PPID p=$PPID comm next i=0
  while [ "$i" -lt 10 ]; do
    comm=$(ps -o comm= -p "$p" 2>/dev/null | sed 's/ *$//' | tr 'A-Z' 'a-z'); comm=${comm##*/}
    case ${comm#-} in
      sh|bash|zsh|dash|ksh|fish) ;;
      herdr*|tmux*|screen*|zellij*|sshd*|login|launchd|terminal|iterm*|ghostty|kitty|alacritty|wez*)
        p=$first; break ;;
      *) break ;;
    esac
    next=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
    case $next in ''|0|1|*[!0-9]*) break ;; esac
    p=$next; i=$((i + 1))
  done
  echo "$p"
}

m_dir() { printf '%s\n' "${DISPATCH_MACHINE_STATE:-$HOME/.local/state/dispatch}"; }
m_host() { printf '%s' "${DISPATCH_HOST:-$(hostname -s 2>/dev/null)}" | tr 'A-Z' 'a-z'; }
m_conf() {  # key — this host's value for it, else the "*" line's, else nothing
  local f=${DISPATCH_MACHINES:-$HOME/.config/dispatch/machines}
  [ -f "$f" ] || return 0
  awk -v h="$(m_host)" -v k="$1" '
    /^[ \t]*#/ || NF == 0 { next }
    { for (i = 2; i <= NF && $i !~ /^#/; i++) {
        split($i, kv, "="); if (kv[1] == k) v[$1] = kv[2] } }
    END { if (h in v) print v[h]; else if ("*" in v) print v["*"] }' "$f"
}
m_lock() {  # dir — a short critical section; reclaimed only when its owner is gone
  local l=$1 i=0 o
  while ! mkdir "$l" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 50 ]; then
      o=$(cat "$l/pid" 2>/dev/null)
      if [ -n "$o" ] && ! alive "$o"; then rm -rf "$l"; i=0; continue; fi
      echo "envlock: $l is held by pid ${o:-unknown}" >&2; return 1
    fi
    sleep 0.1
  done
  echo $$ > "$l/pid"
}
m_sweep() {  # forget dead holders and asks, asks over 10 minutes old, and projects not seen lately
  local f now hrs v; now=$(date +%s)
  for f in "$d"/holders/* "$d"/wants/*; do
    [ -f "$f" ] || continue
    alive "$(basename "$f")" || rm -f "$f"
  done
  for f in "$d"/wants/*; do
    [ -f "$f" ] || continue
    [ $((now - $(awk '{print $2}' "$f"))) -le 600 ] || rm -f "$f"
  done
  hrs=${DISPATCH_ACTIVE_HOURS:-24}; case $hrs in ''|*[!0-9]*) hrs=24 ;; esac
  for f in "$d"/seen/*; do
    [ -f "$f" ] || continue
    v=$(cat "$f" 2>/dev/null); case $v in ''|*[!0-9]*) rm -f "$f"; continue ;; esac
    [ $((now - v)) -le $((hrs * 3600)) ] || rm -f "$f"
  done
}
m_ancestor() {  # pid: its nearest ancestor that holds a slot (a job inside a job needs no 2nd)
  local p=$1 i=0
  while [ "$i" -lt 12 ]; do
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
    case $p in ''|0|1|*[!0-9]*) return 0 ;; esac
    [ -f "$d/holders/$p" ] && { echo "$p"; return 0; }
    i=$((i + 1))
  done
}
m_list() {  # print holder and want lines
  local f hp hr hi hs
  for f in "$d"/holders/*; do
    [ -f "$f" ] || continue
    read -r hp hr hi hs < "$f"
    echo "holder pid=$(basename "$f") project=$hp role=$hr issue=$hi since=$hs"
  done
  for f in "$d"/wants/*; do
    [ -f "$f" ] || continue
    read -r hp hs < "$f"; echo "want pid=$(basename "$f") project=$hp since=$hs"
  done
  for f in "$d"/seen/*; do
    [ -f "$f" ] || continue
    echo "active project=$(basename "$f") seen=$(cat "$f")"
  done
}
m_cores() { printf '%s' "${DISPATCH_CORES:-$(getconf _NPROCESSORS_ONLN 2>/dev/null)}"; }
m_load1() {
  printf '%s' "${DISPATCH_LOAD1:-$(uptime | sed 's/.*load averages*: *//; s/[, ].*//')}"
}
m_mem() {  # percent of memory that is free or reclaimable; nothing when it cannot be read
  if [ -n "${DISPATCH_MEMFREE+x}" ]; then printf '%s' "$DISPATCH_MEMFREE"
  elif [ -r /proc/meminfo ]; then
    awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} END{if (t > 0) printf "%d", a*100/t}' \
      /proc/meminfo
  elif command -v vm_stat >/dev/null 2>&1; then
    vm_stat | awk -v t="$(sysctl -n hw.memsize 2>/dev/null)" '/page size of/{ps=$8}
      /^Pages (free|inactive|speculative)/{n+=$NF}
      END{if (t > 0 && ps > 0) printf "%d", n * ps * 100 / t}'
  fi
}
m_eff() {  # sets slots (allowed now), nom (configured) and lim (the readings), from load and memory
  local mn mx res c ec l mem p mf
  nom=$(m_conf slots); case $nom in ''|*[!0-9]*|0) nom=2 ;; esac
  mn=$(m_conf min); case $mn in ''|*[!0-9]*) mn=1 ;; esac; [ "$mn" -le "$nom" ] || mn=$nom
  mx=$(m_conf max); case $mx in ''|*[!0-9]*|0) mx=$((nom + 1)) ;; esac
  [ "$mx" -ge "$nom" ] || mx=$nom
  c=$(m_cores); case $c in ''|*[!0-9]*|0) c=1 ;; esac
  res=$(m_conf reserve)
  case $res in ''|*[!0-9]*) if [ "$c" -ge 4 ]; then res=1; else res=0; fi ;; esac
  ec=$((c - res)); [ "$ec" -ge 1 ] || ec=1
  l=$(m_load1); mem=$(m_mem); case $mem in ''|*[!0-9]*) mem=50 ;; esac
  mf=$(m_conf memfloor); case $mf in ''|*[!0-9]*) mf=8 ;; esac
  p=$(awk -v x="${l:-0}" -v e="$ec" 'BEGIN{printf "%d", x * 100 / e}')  # load per usable core, x100
  lim="load1=${l:-?} usable_cores=$ec mem_free=$mem%"
  if [ "$p" -ge 300 ] || [ "$mem" -lt "$mf" ]; then slots=0
  elif [ "$p" -ge 200 ] || [ "$mem" -lt 15 ]; then slots=$mn
  elif [ "$p" -ge 100 ] || [ "$mem" -lt 25 ]; then
    slots=$((nom - 1)); [ "$slots" -ge "$mn" ] || slots=$mn
  elif [ "$p" -lt 50 ] && [ "$mem" -ge 35 ]; then slots=$mx
  else slots=$nom; fi
}
m_board() {  # rewrite board.txt: load, slots, holders (call with the lock held)
  { echo "board host=$(m_host) time=$(date +%s) load1=$(m_load1) cores=$(m_cores)" \
      "slots=$used/$slots nominal=$nom mem_free=$(m_mem)%"
    m_list; } > "$d/.board.tmp" && mv "$d/.board.tmp" "$d/board.txt"
}
m_main() {  # slot acquire|release|status, or board — never needs a git checkout
  local sub= proj=${DISPATCH_PROJECT:-} role=aide issue=- pid= host= all= me used slots n w sum mine
  local allowed act f x why other nom lim
  if [ "$1" = slot ]; then sub=${2:-}; shift 2; else sub=board; shift; fi
  while [ $# -gt 0 ]; do
    case $1 in
      --project) proj=${2:-}; shift ;; --role) role=${2:-}; shift ;; --issue) issue=${2:-}; shift ;;
      --pid) pid=${2:-}; shift ;; --host) host=${2:-}; shift ;; --all) all=1 ;; *) usage ;;
    esac
    shift
  done
  issue=${issue#\#}
  case $sub in acquire|release|status|join|board) ;; *) usage ;; esac
  case $proj in *[!A-Za-z0-9._-]*) usage ;; esac
  case $role in ''|*[!A-Za-z0-9._-]*) usage ;; esac
  case $issue in -) ;; ''|*[!0-9]*) usage ;; esac
  case $pid in *[!0-9]*) usage ;; esac
  case $host in *[!A-Za-z0-9._@-]*) usage ;; esac
  if [ -n "$host" ]; then  # the same command on the other machine; its own state and config
    case $sub in acquire|join) [ -n "$proj" ] || proj=$(m_project) || exit 1 ;; esac
    set -- "$sub" ${proj:+--project "$proj"} --role "$role" --issue "$issue" ${pid:+--pid "$pid"}
    [ "$sub" = board ] || set -- slot "$@"
    ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" bash -s -- "$@" < "$0"; return $?
  fi
  if [ -n "$all" ]; then
    ( m_main board )  # a subshell, so its lock is released before the next host
    awk '$0 !~ /^[ \t]*#/ { for (i = 2; i <= NF; i++) if ($i ~ /^ssh=/) print substr($i, 5) }' \
      "${DISPATCH_MACHINES:-$HOME/.config/dispatch/machines}" 2>/dev/null |
    while read -r n; do
      m_main board --host "$n" </dev/null || echo "board host=$n unreachable"
    done
    return 0
  fi
  d=$(m_dir); mkdir -p "$d/holders" "$d/wants" "$d/seen" || exit 1
  m_eff
  m_lock "$d/.mutex" || exit 1
  trap 'rm -rf "$d/.mutex"' EXIT
  m_sweep; used=$(ls "$d/holders" | wc -l | tr -d ' ')
  case $sub in
    board) m_board; cat "$d/board.txt"; return 0 ;;
    status) m_board; m_list
      if [ "$used" -lt "$slots" ]; then echo "free host=$(m_host) used=$used/$slots"; return 0; fi
      echo "full host=$(m_host) used=$used/$slots nominal=$nom $lim"; return 75 ;;
  esac
  if [ "$sub" = join ]; then
    [ -n "$proj" ] || proj=$(m_project) || exit 1
    date +%s > "$d/seen/$proj"; m_board
    echo "joined host=$(m_host) project=$proj"; return 0
  fi
  me=${pid:-$(caller)}
  alive "$me" || { echo "envlock: holder pid $me is not running" >&2; exit 1; }
  if [ "$sub" = release ]; then
    rm -f "$d/holders/$me" "$d/wants/$me"; used=$(ls "$d/holders" | wc -l | tr -d ' '); m_board
    echo "released host=$(m_host) pid=$me"; return 0
  fi
  [ -n "$proj" ] || proj=$(m_project) || exit 1
  date +%s > "$d/seen/$proj"
  if [ -f "$d/holders/$me" ]; then m_board; echo "already held host=$(m_host) pid=$me"; return 0; fi
  anc=$(m_ancestor "$me")  # a job started inside a holder's job is covered by that slot
  if [ -n "$anc" ]; then
    m_board; echo "already held by ancestor host=$(m_host) pid=$anc"; return 0
  fi
  # fair share: a project's weight among the projects that hold a slot or asked lately
  act=$( { echo "$proj"; for f in "$d"/holders/* "$d"/wants/*; do
    [ -f "$f" ] && awk '{print $1}' "$f"; done; ls "$d/seen"; } | sort -u)
  sum=0; w=1
  for n in $act; do
    x=$(m_conf "share.$n"); [ -n "$x" ] || x=$(m_conf 'share.*')
    case $x in ''|*[!0-9]*|0) x=1 ;; esac
    sum=$((sum + x)); [ "$n" = "$proj" ] && w=$x
  done
  allowed=$((slots * w / sum)); [ "$allowed" -ge 1 ] || allowed=1
  mine=$(cat "$d"/holders/* 2>/dev/null | awk -v p="$proj" '$1 == p' | wc -l | tr -d ' ')
  why=
  [ "$used" -lt "$slots" ] || why="full host=$(m_host) used=$used/$slots nominal=$nom $lim"
  other=$(cat "$d"/wants/* 2>/dev/null | awk -v p="$proj" '$1 != p' | wc -l | tr -d ' ')
  [ -n "$why" ] || [ "$other" -eq 0 ] || [ "$mine" -lt "$allowed" ] ||
    why="over share host=$(m_host) project=$proj holds=$mine allowed=$allowed"
  if [ -n "$why" ]; then
    echo "$proj $(date +%s)" > "$d/wants/$me"; m_board; echo "$why"; m_list; return 75
  fi
  echo "$proj $role $issue $(date +%s)" > "$d/holders/$me"; rm -f "$d/wants/$me"
  used=$((used + 1)); m_board
  echo "acquired slot host=$(m_host) used=$used/$slots pid=$me project=$proj"
}
m_project() {  # the project's name: $DISPATCH_PROJECT, else its main checkout's folder name
  local main
  main=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
  [ -n "$main" ] || { echo "envlock: no project: use --project or DISPATCH_PROJECT" >&2; return 1; }
  basename "$main"
}
case ${1:-} in slot|board) m_main "$@"; exit $? ;; esac
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

cmd=${1:-}; [ $# -eq 0 ] || shift
env=; role=aide; issue=-; pid=
while [ $# -gt 0 ]; do
  case $1 in
    --role) role=${2:-}; shift ;;
    --issue) issue=${2:-}; shift ;;
    --pid) pid=${2:-}; [ -n "$pid" ] || usage; shift ;;
    -*) usage ;;
    *) [ -z "$env" ] || usage; env=$1 ;;
  esac
  shift
done
issue=${issue#\#}
case $cmd in acquire|release) [ -n "$env" ] || usage ;; status) ;; *) usage ;; esac
case $env in .*|*[!A-Za-z0-9._-]*) usage ;; esac
case $role in ''|*[!A-Za-z0-9._-]*) usage ;; esac
case $issue in -) ;; ''|*[!0-9]*) usage ;; esac
case $pid in *[!0-9]*) usage ;; esac
st=$(ds_state) || exit 1
dir="$st/envlocks"; mkdir -p "$dir" || exit 1

look() {  # env — set hp hr hi hs; return 0 held by a live pid, 1 free, 2 its holder is gone
  hp=; hr=; hi=; hs=
  [ -f "$dir/$1" ] || return 1
  read -r hp hr hi hs < "$dir/$1"
  case $hp in ''|*[!0-9]*) hp=unreadable; return 0 ;; esac
  alive "$hp" && return 0
  return 2
}
line() { echo "$1 env=$2 pid=$hp role=${hr:-?} issue=${hi:-?} since=${hs:-?}"; }

case $cmd in
  status)
    if [ -n "$env" ]; then
      look "$env"; case $? in
        0) line held "$env"; exit 75 ;;
        1) echo "free env=$env" ;;
        *) line "stale (holder gone)" "$env" ;;
      esac
    else
      for f in "$dir"/*; do
        [ -f "$f" ] || continue
        e=$(basename "$f"); look "$e"
        case $? in 0) line held "$e" ;; *) line "stale (holder gone)" "$e" ;; esac
      done
    fi ;;
  acquire|release)
    me=${pid:-$(caller)}
    alive "$me" || { echo "envlock: holder pid $me is not running" >&2; exit 1; }
    ds_lock "$dir/.mutex" || exit 1
    look "$env"; held=$?
    if [ "$held" -eq 0 ] && [ "$hp" != "$me" ]; then
      ds_unlock "$dir/.mutex"; line held "$env"; exit 75
    fi
    if [ "$cmd" = release ]; then
      rm -f "$dir/$env"; ds_unlock "$dir/.mutex"
      [ "$held" -eq 1 ] && echo "not held env=$env" || echo "released env=$env"
      grep -l "^$me " "$dir"/* >/dev/null 2>&1 ||  # still holds another env: keeps its slot
        ( m_main slot release --pid "$me" ) >/dev/null 2>&1
    elif [ "$held" -eq 0 ]; then
      ds_unlock "$dir/.mutex"; line "already held" "$env"
    else
      [ "$held" -eq 1 ] || echo "envlock: reclaiming $env from pid $hp, which is gone" >&2
      echo "$me $role $issue $(date +%s)" > "$dir/.$env.tmp" && mv "$dir/.$env.tmp" "$dir/$env"
      rc=$?; ds_unlock "$dir/.mutex"; [ "$rc" -eq 0 ] || exit 1
      if [ -n "$( m_conf slots )" ]; then  # the host has a slots= line: a heavy job needs a slot
        sout=$( ( m_main slot acquire --pid "$me" --role "$role" --issue "$issue" ) 2>&1 ); src=$?
        if [ "$src" -ne 0 ]; then
          rm -f "$dir/$env"; printf '%s\n' "$sout"
          echo "no machine slot: $env was not taken"; exit "$src"
        fi
      else
        ( m_main slot join ) >/dev/null 2>&1
      fi
      look "$env"; line acquired "$env"
    fi ;;
esac
