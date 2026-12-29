#!/usr/bin/env bash
# drives tmux/last-worked against a throwaway tmux server, never the user's
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script="$here/../last-worked"
name="last-worked-test-$$"
real_tmux=$(command -v tmux)
fails=0
tmp=$(mktemp -d)
file="$tmp/state/tmux/last-worked.tsv"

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

near_now() {
    local now; now=$(date +%s)
    if [[ $2 =~ ^[0-9]+$ ]] && (( $2 >= now - 5 && $2 <= now + 1 )); then ok "$1"; else fail "$1: '$2' is not about now ($now)"; fi
}

run() {
    out=$(XDG_STATE_HOME="$tmp/state" TMUX="$sock,0,0" "$script" "$@" 2>&1)
    status=$?
    [[ $status == 0 ]] || fail "last-worked $* exited $status"
    [[ -z $out ]] || fail "last-worked $* printed '$out'"
}

saved() { awk -F'\t' -v n="$1" '$1 == n { print $2 }' "$file"; }
act() { t display-message -p -t "=$1:" '#{session_activity}'; }
lw() { t show-options -qv -t "=$1:" @last_worked; }

t -f /dev/null new-session -d -s alpha -x 120 -y 40 'sleep 1000'
sock=$(t display-message -p '#{socket_path}')
beta=$(t new-session -d -P -F '#{pane_id}' -s beta 'sleep 1000')
shell=$(t split-window -d -P -F '#{pane_id}' -t "$beta" 'bash --norc --noprofile')
idle=$(t split-window -d -P -F '#{pane_id}' -t "$beta" 'sleep 1000')
t new-session -d -s gamma 'sleep 1000'
t new-session -d -s 'with space' 'sleep 1000'
for _ in {1..30}; do
    [[ $(t display-message -p -t "$shell" '#{pane_current_command}') == bash ]] && break
    sleep 0.1
done

base=$(act beta)
t set-option -p -t "$beta" @agent_state working
t set-option -p -t "$beta" @agent_since $((base + 500))
t set-option -p -t "$shell" @agent_state working
t set-option -p -t "$shell" @agent_since $((base + 900))
t set-option -p -t "$idle" @agent_state idle
t set-option -p -t "$idle" @agent_since $((base + 800))
t set-option -g @restored_at $(($(act gamma) + 100))
t set-option -t '=gamma:' @last_worked 12345
t set-option -t '=alpha:' @last_worked 999999999999

run save
eq "save writes one line per session" "$(wc -l < "$file")" 4
eq "a session untouched since the restore saves its restored time" "$(saved gamma)" 12345
eq "an agent state change newer than the activity wins, shells and idle agents do not count" "$(saved beta)" $((base + 500))
eq "a session name with a space survives" "$(saved 'with space')" "$(act 'with space')"
t set-option -gu @restored_at
run save
eq "without a restore the activity counts even when a saved time is set" "$(saved alpha)" "$(act alpha)"

before=$(cat "$file")
t set-option -g @resurrect-restoring 1
t kill-session -t gamma
run save
eq "no save while a restore runs" "$(cat "$file")" "$before"

t set-option -u -t '=alpha:' @last_worked
printf 'alpha\t111\nwith space\t222\nbeta\tjunk\ngone\t333\n' > "$file"
run restore
eq "restore puts a saved time back" "$(lw alpha)" 111
eq "restore finds a session name with a space" "$(lw 'with space')" 222
eq "restore skips a bad time" "$(lw beta)" ""
near_now "restore records when it finished" "$(t show-options -gqv @restored_at)"

t set-option -g @resurrect-restoring $(($(date +%s) + 100))
run restore
eq "a session running before the restore keeps its own activity" "$(lw alpha)" "$(act alpha)"

t set-option -gu @resurrect-restoring
t set-option -gu @restored_at
rm -f "$file"
run restore
near_now "restore without a saved file still records the restore" "$(t show-options -gqv @restored_at)"

run bogus
eq "unknown command: exit 0" "$status" 0
out=$(XDG_STATE_HOME="$tmp/state" TMUX="$tmp/missing,0,0" "$script" save 2>&1)
eq "missing socket: exit 0" "$?" 0

conf="$here/../../dotconfig/tmux/tmux.conf"
eq "tmux.conf saves on every resurrect save" "$(grep -c "^set -g @resurrect-hook-post-save-all '\$HOME/.local/bin/last-worked save'" "$conf")" 1
eq "tmux.conf restores before the restore flag is cleared" "$(grep -c "^set -g @resurrect-hook-post-restore-all '\$HOME/.local/bin/last-worked restore; tmux set -gu @resurrect-restoring;" "$conf")" 1

if (( fails )); then
    echo "$fails failed"
    exit 1
fi
echo "all passed"
