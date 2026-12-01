#!/usr/bin/env bash
# drives tmux/agent-state against a throwaway tmux server, never the user's
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script="$here/../agent-state"
name="agent-state-test-$$"
real_tmux=$(command -v tmux)
fails=0
client_pid=""
control_pid=""
control_fd=""
tmp=$(mktemp -d)

t() { "$real_tmux" -L "$name" "$@"; }

cleanup() {
    [[ -n $client_pid ]] && kill "$client_pid" 2>/dev/null
    [[ -n $control_pid ]] && kill "$control_pid" 2>/dev/null
    [[ -n $control_fd ]] && exec {control_fd}>&-
    t kill-server 2>/dev/null
    [[ -n ${sock:-} ]] && rm -f "$sock"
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

# a tmux shim on PATH logs every call so the test can count list-panes -a
mkdir -p "$tmp/bin"
cat > "$tmp/bin/tmux" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tmp/calls"
exec "$real_tmux" "\$@"
EOF
chmod +x "$tmp/bin/tmux"

run() {
    local pane=$1; shift
    : > "$tmp/calls"
    out=$(PATH="$tmp/bin:$PATH" TMUX="$sock,0,0" TMUX_PANE="$pane" "$script" "$@" 2>&1)
    status=$?
    [[ $status == 0 ]] || fail "agent-state $* on $pane exited $status"
    [[ -z $out ]] || fail "agent-state $* on $pane printed '$out'"
}

opt() { t show-options -pqv -t "$1" "$2"; }
summary() { t show-options -gqv @agent_summary; }

t -f /dev/null new-session -d -s alpha -x 120 -y 40 'sleep 1000'
sock=$(t display-message -p '#{socket_path}')
a=$(t display-message -p -t alpha: '#{pane_id}')
a_win=$(t display-message -p -t alpha: '#{window_id}')
b=$(t new-window -d -P -F '#{pane_id}' -t alpha: 'sleep 1000')
b_win=$(t display-message -p -t "$b" '#{window_id}')
c=$(t new-session -d -P -F '#{pane_id}' -s beta -x 120 -y 40 'sleep 1000')
d=$(t split-window -d -P -F '#{pane_id}' -t "$c" 'bash --norc --noprofile')
# an empty socket would send every call below to the user's default server
[[ -n $sock && -n $a && -n $a_win && -n $b && -n $b_win && -n $c && -n $d ]] || { echo 'FAIL - setup'; exit 1; }
sleep 0.3

# set working
run "$a" set working --kind claude
eq "set working: state" "$(opt "$a" @agent_state)" working
eq "set working: kind" "$(opt "$a" @agent_kind)" claude
near_now "set working: since" "$(opt "$a" @agent_since)"

# same state keeps since, a new state moves it
t set-option -p -t "$a" @agent_since 1000
run "$a" set working
eq "same state keeps since" "$(opt "$a" @agent_since)" 1000
eq "kind survives a set without --kind" "$(opt "$a" @agent_kind)" claude
run "$a" set needs --msg $'a\tb\nc'
near_now "new state moves since" "$(opt "$a" @agent_since)"
eq "needs: state" "$(opt "$a" @agent_state)" needs
eq "needs: tabs and newlines become spaces" "$(opt "$a" @agent_msg)" "a b c"

long=$(printf 'x%.0s' {1..300})
run "$a" set needs --msg "$long"
got=$(opt "$a" @agent_msg)
eq "needs: msg cut to 200" "${#got}" 200

run "$a" set needs --msg 'ends with;'
eq "needs: trailing semicolon kept" "$(opt "$a" @agent_msg)" 'ends with;'

run "$a" set working
eq "working clears msg" "$(opt "$a" @agent_msg)" ""

# no client: done stays done
run "$a" set done
eq "done without a client stays done" "$(opt "$a" @agent_state)" done

# a control-mode client does not count as seeing the window
mkfifo "$tmp/control"
"$real_tmux" -L "$name" -C attach-session -t alpha < "$tmp/control" >/dev/null 2>&1 &
control_pid=$!
exec {control_fd}> "$tmp/control"
for _ in {1..50}; do
    [[ $(t list-clients -t alpha -F '#{client_control_mode}' 2>/dev/null) == *1* ]] && break
    sleep 0.1
done
eq "control client attached" "$(t list-clients -t alpha -F '#{client_control_mode}' | grep -c 1)" 1
run "$a" set working
run "$a" set done
eq "done with only a control client stays done" "$(opt "$a" @agent_state)" done

# a real client on the active window sees it at once
TERM=xterm-256color script -qfc "$real_tmux -L $name attach-session -t alpha" /dev/null >/dev/null 2>&1 &
client_pid=$!
for _ in {1..50}; do
    [[ $(t list-clients -t alpha -F '#{client_control_mode}' 2>/dev/null) == *0* ]] && break
    sleep 0.1
done
eq "real client attached" "$(t list-clients -t alpha -F '#{client_control_mode}' | grep -c 0)" 1

run "$a" set working
run "$a" set done
eq "done on a watched window becomes idle" "$(opt "$a" @agent_state)" idle
eq "set done runs at most one list-panes -a" "$(grep -c '^list-panes.*-a' "$tmp/calls")" 1

# done on an inactive window stays done until seen
run "$b" set done --kind opencode
eq "done on an inactive window stays done" "$(opt "$b" @agent_state)" done
eq "kind opencode" "$(opt "$b" @agent_kind)" opencode
run "" seen "$b_win"
eq "seen on a window the client does not show leaves done" "$(opt "$b" @agent_state)" done
t select-window -t "$b_win"
run "" seen "$b_win"
eq "seen with an unset pane still works" "$(opt "$b" @agent_state)" idle
eq "seen runs at most one list-panes -a" "$(grep -c '^list-panes.*-a' "$tmp/calls")" 1
eq "seen runs one list-clients" "$(grep -c '^list-clients' "$tmp/calls")" 1

t select-window -t "$a_win"
run "$b" set done
eq "done again" "$(opt "$b" @agent_state)" done
t select-window -t "$b_win"
run "$a" seen "$b"
eq "seen by pane id marks its window" "$(opt "$b" @agent_state)" idle
t select-window -t "$a_win"

run "$a" seen "$a_win"
eq "seen without done panes asks no client" "$(grep -c '^list-clients' "$tmp/calls")" 0

# a window change in a session nobody is attached to is not seeing it
e=$(t new-window -P -F '#{pane_id}' -t beta: 'sleep 1000')
e_win=$(t display-message -p -t "$e" '#{window_id}')
sleep 0.2
run "$e" set done
eq "done in an unattached session stays done" "$(opt "$e" @agent_state)" done
run "" seen "$e_win"
eq "seen in an unattached session leaves done" "$(opt "$e" @agent_state)" done
t kill-window -t "$e_win"

# summary: two needs, one done, one stale needs on a shell pane; the grouped session lists alpha's panes twice
t new-session -d -t alpha -s gamma
t set-option -p -t "$a" @agent_since 1000
run "$a" set needs --msg first
run "$c" set needs --msg second
run "$b" set done
run "$d" set needs --msg stale
eq "summary counts valid agents only" "$(summary)" '#[fg=#eb6f92,bold]! 2#[default] #[fg=#a6da95]✓ 1#[default] '
eq "set runs at most one list-panes -a" "$(grep -c '^list-panes.*-a' "$tmp/calls")" 1

run "$a" set working
run "$c" set working
eq "summary with only done" "$(summary)" '#[fg=#a6da95]✓ 1#[default] '

run "$a" set needs
run "$b" set idle
eq "summary with only needs" "$(summary)" '#[fg=#eb6f92,bold]! 1#[default] '

run "$a" summary
eq "summary command keeps the value" "$(summary)" '#[fg=#eb6f92,bold]! 1#[default] '
eq "unchanged summary is not rewritten" "$(grep -c 'set-option -g @agent_summary' "$tmp/calls")" 0

t set-option -g @agent_summary stale
run "" seen "$b_win"
eq "seen refreshes a stale summary" "$(summary)" '#[fg=#eb6f92,bold]! 1#[default] '

# clear
run "$a" set needs --msg x
for o in @agent_state @agent_since @agent_msg @agent_kind; do
    eq "before clear: $o set" "$(t show-options -p -t "$a" | grep -c "^$o ")" 1
done
for p in "$a" "$b" "$c" "$d"; do run "$p" clear; done
eq "summary empty after clearing all" "$(summary)" ""
for o in @agent_state @agent_since @agent_msg @agent_kind; do
    eq "clear unsets $o" "$(t show-options -p -t "$a" | grep -c "^$o ")" 0
done

# tmux.conf's summary hooks recount when an agent's pane, window or session goes away
wait_summary() {
    local _
    for _ in {1..30}; do
        [[ $(summary) == "$2" ]] && break
        sleep 0.1
    done
    eq "$1" "$(summary)" "$2"
}
grep 'agent-state summary' "$here/../../dotconfig/tmux/tmux.conf" | sed "s#~/.local/bin/agent-state#$script#" > "$tmp/hooks.conf"
eq "tmux.conf has the summary hooks" "$(grep -c . "$tmp/hooks.conf")" 4
t source-file "$tmp/hooks.conf"
f=$(t new-session -d -P -F '#{pane_id}' -s delta 'sleep 1000')
g=$(t split-window -d -P -F '#{pane_id}' -t "$f" 'sleep 1000')
h=$(t new-window -d -P -F '#{pane_id}' -t delta: 'sleep 1000')
k=$(t new-window -d -P -F '#{pane_id}' -t delta: 'sleep 2')
sleep 0.2
run "$f" set needs
run "$g" set done
run "$h" set needs
run "$k" set needs
eq "summary before the agents go" "$(summary)" '#[fg=#eb6f92,bold]! 3#[default] #[fg=#a6da95]✓ 1#[default] '
t kill-pane -t "$g"
wait_summary "a killed pane drops out" '#[fg=#eb6f92,bold]! 3#[default] '
t kill-window -t "$h"
wait_summary "a killed window drops out" '#[fg=#eb6f92,bold]! 2#[default] '
sleep 2
wait_summary "a pane whose agent exited drops out" '#[fg=#eb6f92,bold]! 1#[default] '
t kill-session -t delta:
wait_summary "a killed session drops out" ""

# unreachable tmux or no pane: silent no-op
out=$(env -u TMUX_PANE TMUX="$sock,0,0" "$script" set working 2>&1); status=$?
eq "no TMUX_PANE: exit 0" "$status" 0
eq "no TMUX_PANE: no output" "$out" ""
eq "no TMUX_PANE: nothing set" "$(opt "$a" @agent_state)" ""

out=$(TMUX="$tmp/missing,0,0" TMUX_PANE="$a" "$script" set working 2>&1); status=$?
eq "missing socket: exit 0" "$status" 0
eq "missing socket: no output" "$out" ""

out=$(TMUX="$sock,0,0" TMUX_PANE="$a" "$script" bogus 2>&1); status=$?
eq "unknown command: exit 0" "$status" 0

out=$(TMUX="$sock,0,0" TMUX_PANE="$a" "$script" set sleeping 2>&1); status=$?
eq "unknown state: exit 0" "$status" 0
eq "unknown state: nothing set" "$(opt "$a" @agent_state)" ""

if (( fails )); then
    echo "$fails failed"
    exit 1
fi
echo "all passed"
