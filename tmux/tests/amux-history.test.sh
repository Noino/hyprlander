#!/usr/bin/env bash
# guards the closed-session history helpers in lib.sh against a throwaway tmux server and state dir
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
name="amux-history-test-$$"
real_tmux=$(command -v tmux)
fails=0
tmp=$(mktemp -d)

t() { "$real_tmux" -L "$name" "$@"; }

cleanup() {
  t kill-server 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT

ok() { echo "ok - $1"; }
fail() { echo "FAIL - $1"; fails=$((fails + 1)); }
eq() {
  if [[ $2 == "$3" ]]; then ok "$1"; else fail "$1: expected '$3', got '$2'"; fi
}

mkdir -p "$tmp/home" "$tmp/state"
t -f /dev/null new-session -d -s keepalive 'sleep 1000'
sock=$(t display-message -p '#{socket_path}')
export TMUX="$sock,0,0" XDG_STATE_HOME="$tmp/state" HOME="$tmp/home"
# shellcheck source=../lib.sh
source "$here/../lib.sh"

now=$(date +%s)
last() { tail -n 1 "$AMUX_HISTORY"; }
count() { [[ -f $AMUX_HISTORY ]] && wc -l < "$AMUX_HISTORY" || echo 0; }

amux_state_set alpha template task
AMUX_ORIGIN=/src/repo amux_claim alpha task
amux_history_record alpha
IFS=$'\t' read -r ts rest <<< "$(last)"
eq "record writes template, origin and role" "$(last | cut -f2-5)" $'alpha\ttask\t/src/repo\ttask'
if (( ts >= now - 5 && ts <= now + 5 )); then ok "record stamps the time"; else fail "record stamps the time: $ts"; fi

git init -q --bare "$tmp/bare"
amux_state_set beta dir "$tmp/bare/beta"
eq "origin falls back to the bare repo above dir" "$(amux_origin_of beta)" "$tmp/bare"

amux_state_set gamma dir "$tmp/plain"
eq "origin falls back to dir" "$(amux_origin_of gamma)" "$tmp/plain"

before=$(count)
amux_state_set bsc template basic
amux_history_record bsc; rc1=$?
amux_history_record nostate; rc2=$?
eq "basic and template-less sessions are skipped" "$(count) $rc1 $rc2" "$before 0 0"

amux_state_set norole template dev
amux_history_record norole
eq "missing role records empty, not the template" "$(last | cut -f2,3,5)" $'norole\tdev\t'

for n in v5.24 'with space' feat/x; do
  amux_state_set "$n" template task
  amux_history_record "$n"
  eq "odd name $n keeps its real name" "$(last | cut -f2)" "$n"
done

printf '%s\told\ttask\t/o\ttask\n%s\tfresh\ttask\t/o\ttask\n' "$((now - 366 * 86400))" "$((now - 364 * 86400))" >> "$AMUX_HISTORY"
amux_history_record alpha
eq "old line dropped" "$(grep -c $'\told\t' "$AMUX_HISTORY")" 0
eq "line under a year kept" "$(grep -c $'\tfresh\t' "$AMUX_HISTORY")" 1

amux_state_set p1 template task
amux_state_set p2 template task
amux_history_record p1 & amux_history_record p2 & wait
eq "parallel records both land" "$(grep -cE $'\t(p1|p2)\t' "$AMUX_HISTORY")" 2

printf '%s\talpha\ttask\t/o\ttask\n%s\tgamma\ttask\t/o\ttask\n%s\talpha\ttask\t/o\ttask\n' \
  "$((now - 300))" "$((now - 200))" "$((now - 100))" > "$AMUX_HISTORY"
t new-session -d -s gamma 'sleep 1000'
eq "list is newest first, one per name, without running sessions" "$(amux_history_list)" "$((now - 100))"$'\talpha\ttask\t/o\ttask'

printf '%s\told\ttask\t/o\ttask\n%s\tfresh\ttask\t/o\ttask\n' "$((now - 366 * 86400))" "$((now - 10))" > "$AMUX_HISTORY"
eq "list omits lines older than 365 days" "$(amux_history_list | cut -f2)" fresh

rm -f "$AMUX_HISTORY"
out=$(amux_history_list); rc=$?
eq "no history file lists nothing" "$rc:$out" "0:"

eq "age 59" "$(amux_age 59)" now
eq "age 60" "$(amux_age 60)" 1m
eq "age 7200" "$(amux_age 7200)" 2h
eq "age 200000" "$(amux_age 200000)" 2d

# amux subcommands, run from a copy against the throwaway server
mkdir -p "$tmp/amux/sessions" "$tmp/work"
cp "$here/../amux" "$here/../lib.sh" "$tmp/amux/"
cat > "$tmp/amux/sessions/probe.sh" <<EOF
load() {
  tmux new-session -d -s "\$1" 'sleep 1000'
  echo "\$PWD|\$1|\$AMUX_ROLE" > "$tmp/probe.out"
  amux_state_set "\$1" template probe
  amux_claim "\$1" "\${AMUX_ROLE:-misc}"
}
unload() { tmux kill-session -t "\$1:" 2>/dev/null; return 0; }
EOF
a() { "$tmp/amux/amux" "$@"; }

rm -f "$AMUX_HISTORY"
t kill-session -t gamma: 2>/dev/null
( cd "$tmp/work" && AMUX_ROLE=task a new probe alpha ) >/dev/null 2>&1
eq "new records origin" "$(amux_state_get alpha origin)" "$tmp/work"

a rm alpha >/dev/null 2>&1
eq "rm records the close" "$(a history | cut -f2-)" $'alpha\tprobe\t'"$tmp/work"$'\ttask'

rm -f "$tmp/probe.out"
( cd / && a history reopen alpha ) >/dev/null 2>&1
eq "reopen rebuilds from the record" "$(cat "$tmp/probe.out" 2>/dev/null)" "$tmp/work|alpha|task"
t has-session -t alpha: 2>/dev/null && ok "reopen leaves the session running" || fail "reopen leaves the session running"
eq "reopened session leaves the list" "$(a history)" ""
t kill-session -t alpha: 2>/dev/null

printf '%s\tvanished-dir\tprobe\t%s\ttask\n' "$(date +%s)" "$tmp/gone" > "$AMUX_HISTORY"
err=$(a history reopen vanished-dir 2>&1 >/dev/null); rc=$?
eq "reopen refuses a missing folder" "$rc:$err" "1:amux: folder gone: $tmp/gone"
t has-session -t vanished-dir: 2>/dev/null && fail "no session for a missing folder" || ok "no session for a missing folder"

printf '%s\tghost\tvanished\t%s\ttask\n' "$(date +%s)" "$tmp/work" > "$AMUX_HISTORY"
out=$(a history reopen ghost 2>&1); rc=$?
case $out in *"no template: vanished"*) m=yes ;; *) m=no ;; esac
eq "reopen with a removed template" "$rc:$m" "1:yes"

err=$(a history reopen nobody 2>&1); rc=$?
eq "reopen of an unknown name" "$rc:$err" "1:amux: no closed session: nobody"

printf '%s\tbare\tprobe\t\ttask\n%s\tnorole\tprobe\t%s\t\n' "$(date +%s)" "$(date +%s)" "$tmp/work" > "$AMUX_HISTORY"
rm -f "$tmp/probe.out"
( cd / && a history reopen bare ) >/dev/null 2>&1
eq "reopen with an empty origin keeps the role" "$(cat "$tmp/probe.out" 2>/dev/null)" "/|bare|task"
t kill-session -t bare: 2>/dev/null
eq "picker row with an empty role" "$(a history rows | grep norole | cut -d' ' -f1-8)" $'↺ norole\tprobe ·  · now ago'
printf '%s\tbare\tprobe\t\ttask\n' "$(date +%s)" > "$AMUX_HISTORY"
eq "picker row with an empty origin" "$(a history rows | cut -d' ' -f1-6)" $'↺ bare\tprobe · task · now'

exit $((fails > 0))
