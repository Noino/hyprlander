#!/usr/bin/env bash
# drives mem-guard.sh against fixture /proc and cgroup trees, so only processes this test spawns are ever signalled
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script="$here/../mem-guard.sh"
tmp=$(mktemp -d)
fails=0
spawned=()
guard_pid=

cleanup() {
    [[ -n $guard_pid ]] && kill "$guard_pid" 2>/dev/null
    for p in "${spawned[@]}"; do kill -9 "$p" 2>/dev/null; done
    pkill -f "$tmp/bin/" 2>/dev/null
    rm -rf "$tmp"
}
trap cleanup EXIT

ok() { echo "ok - $1"; }
fail() { echo "FAIL - $1"; fails=$((fails + 1)); }
eq() {
    if [[ $2 == "$3" ]]; then ok "$1"; else fail "$1: expected '$3', got '$2'"; fi
}
has() {
    if grep -qF -- "$3" <<<"$2"; then ok "$1"; else fail "$1: '$3' not in: $2"; fi
}

export MEM_GUARD_PROC=$tmp/proc MEM_GUARD_CGROUP=$tmp/cg MEM_GUARD_STATE=$tmp/state
export MEM_GUARD_INTERVAL=0.1 MEM_GUARD_GRACE=0.3 MEM_GUARD_COOLDOWN=1 MEM_GUARD_OOM_DELAY=0
export PATH=$tmp/bin:$PATH
apps=$tmp/cg/app.slice
comp=$tmp/cg/session.slice/wayland-wm@hyprland.desktop.service

# shims: tmux lists panes from a file, notify-send logs and answers like the real one, gdbus closes it
mkdir -p "$tmp/bin" "$tmp/proc" "$apps" "$comp"
cat >"$tmp/bin/tmux" <<EOF
#!/usr/bin/env bash
[[ \$1 == list-panes ]] && cat "$tmp/panes" 2>/dev/null
exit 0
EOF
cat >"$tmp/bin/notify-send" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/notify.log"
[[ " \$* " == *" -p "* ]] || exit 0
echo 7
[[ " \$* " == *" -A "* ]] || exit 0
# a question waits for a click or for gdbus to close it
for _ in \$(seq 100); do
    [[ -f $tmp/reply ]] && { cat "$tmp/reply"; exit 0; }
    [[ -f $tmp/closed ]] && { rm -f "$tmp/closed"; exit 0; }
    sleep 0.05
done
EOF
cat >"$tmp/bin/gdbus" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/gdbus.log"
touch "$tmp/closed"
EOF
cat >"$tmp/bin/journalctl" <<EOF
#!/usr/bin/env bash
cat "$tmp/journal" 2>/dev/null
EOF
chmod +x "$tmp/bin"/*

# mkproc PID PPID COMM ANON_MB [ARGV...]
mkproc() {
    local pid=$1 ppid=$2 comm=$3 mb=$4
    shift 4
    mkdir -p "$tmp/proc/$pid"
    printf '%s (%s) S %s 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 %s 0 0 0\n' "$pid" "$comm" "$ppid" "$((pid + 7))" >"$tmp/proc/$pid/stat"
    printf '%s\n' "$comm" >"$tmp/proc/$pid/comm"
    printf 'Name:\t%s\nRssAnon:\t%s kB\nVmSwap:\t0 kB\n' "$comm" "$((mb * 1024))" >"$tmp/proc/$pid/status"
    (($#)) || set -- "$comm"
    printf '%s\0' "$@" >"$tmp/proc/$pid/cmdline"
}

# mkscope DIR ANON_MB SWAP_MB PID...
mkscope() {
    local dir=$1 mb=$2 swap=$3
    shift 3
    mkdir -p "$dir"
    printf '%s\n' "$@" >"$dir/cgroup.procs"
    printf 'anon %s\nfile 999999999\n' "$((mb * 1048576))" >"$dir/memory.stat"
    echo $((swap * 1048576)) >"$dir/memory.swap.current"
}

# meminfo TOTAL_MB AVAILABLE_MB SWAP_TOTAL_MB SWAP_FREE_MB
meminfo() {
    printf 'MemTotal: %s kB\nMemFree: 1 kB\nMemAvailable: %s kB\nSwapTotal: %s kB\nSwapFree: %s kB\n' \
        "$(($1 * 1024))" "$(($2 * 1024))" "$(($3 * 1024))" "$(($4 * 1024))" >"$tmp/proc/meminfo.new"
    mv "$tmp/proc/meminfo.new" "$tmp/proc/meminfo"
}

vmstat() { printf 'pgfault 5\noom_kill %s\nthp_fault_alloc 0\n' "$1" >"$tmp/proc/vmstat"; }

reset_fixtures() {
    rm -rf "$tmp/proc" "$tmp/cg" "$tmp/state" "$tmp/notify.log" "$tmp/gdbus.log" "$tmp/reply" "$tmp/closed" "$tmp/panes" "$tmp/journal"
    mkdir -p "$tmp/proc" "$apps" "$comp"
    vmstat 0
}

alive() { [[ -r /proc/$1/stat ]] && [[ $(cut -d' ' -f3 "/proc/$1/stat") != Z ]]; }
# not a child of this shell, so a kill leaves no zombie or job notice behind
spawn() {
    REPLY=$(sleep 300 >/dev/null 2>&1 & echo $!)
    spawned+=("$REPLY")
}
wait_for() {
    for _ in $(seq 100); do
        eval "$1" && return 0
        sleep 0.05
    done
    return 1
}

# shellcheck source=../mem-guard.sh
source "$script"

# --- pressure levels
reset_fixtures
check_level() {
    meminfo "$2" "$3" "$4" "$5"
    read_meminfo
    assess
    eq "$1" "$level" "$6"
}
check_level "plenty of RAM is ok" 64000 30000 4000 4000 ok
check_level "under the re-arm line is low" 64000 8000 4000 4000 low
check_level "under 8% asks" 64000 4000 4000 1000 warn
check_level "under 8% with swap 95% full kills" 64000 4000 4000 200 kill
check_level "under 2% kills even with swap to spare" 64000 1000 4000 4000 kill
check_level "full swap alone is ok" 64000 30000 4000 0 ok
check_level "no swap at all only asks at 6%" 64000 4000 0 0 warn

# --- oom counter
vmstat 3
read_oom_kills
eq "oom_kill count is read from vmstat" "$oom_kills" 3

# --- sizes
eq "half a gigabyte in MB" "$(fmt_size 536870912)" "512 MB"
eq "gigabytes keep one decimal" "$(fmt_size 20937965568)" "19.5 GB"
eq "exactly one gigabyte" "$(fmt_size 1073741824)" "1.0 GB"

# --- candidates and plans
reset_fixtures
# an agent pane: launch-agent > claude > bash -c > npm > vitest > workers
mkproc 200 9999 launch-agent 10
mkproc 201 200 claude 400
mkproc 202 201 bash 5 /bin/bash -c "npx vitest run"
mkproc 203 202 node 80 node /usr/lib/node_modules/npm/bin/npm-cli.js exec vitest run
mkproc 204 203 MainThread 900 node /w/node_modules/vitest/vitest.mjs run
mkproc 205 204 MainThread 1000 node /w/node_modules/vitest/dist/workers/forks.js
mkproc 206 204 MainThread 1000 node /w/node_modules/vitest/dist/workers/forks.js
mkproc 207 204 MainThread 1000 node /w/node_modules/vitest/dist/workers/forks.js
mkscope "$apps/tmux-spawn-aaa.scope" 4400 0 200 201 202 203 204 205 206 207
# a shell pane running vite through npm
mkproc 300 9999 bash 5
mkproc 301 300 node 50 node /usr/lib/node_modules/npm/bin/npm-cli.js run dev
mkproc 302 301 node 2000 node /w/node_modules/.bin/vite --port 5173
mkscope "$apps/tmux-spawn-bbb.scope" 2055 0 300 301 302
# the tmux server's own scope is never a target, however big
mkproc 400 9999 "tmux: server" 30000
mkscope "$apps/app-ghostty-surface-transient-9.scope" 30000 0 400
# an app scope, nested in a slice
mkproc 450 9999 slack 700
mkscope "$apps/app-graphical.slice/app-slack\\x2ddesktop-42.scope" 600 200 450
# apps the compositor started share its unit
mkproc 500 9999 start-hyprland 5
mkproc 501 500 Hyprland 300
mkproc 502 501 Xwayland 100
mkproc 510 9999 zen-bin 1000
mkproc 511 510 "Isolated Web Co" 6000
mkproc 512 510 "Isolated Web Co" 6000
mkproc 520 501 ghostty 100
mkscope "$comp" 13505 0 500 501 502 510 511 512 520
printf '200\talpha › DEV-1234\n300\tbeta › dev\n' >"$tmp/panes"

collect_candidates
listing=
for i in "${!cand_cg[@]}"; do listing+="${cand_cg[i]##*/}:${cand_root[i]}:$((cand_bytes[i] / 1048576)) "; done
has "agent pane scope is a candidate by its anon" "$listing" "tmux-spawn-aaa.scope::4400 "
has "nested app scope counts its swap" "$listing" "app-slack\\x2ddesktop-42.scope::800 "
has "zen's tree in the compositor unit is a candidate" "$listing" "wayland-wm@hyprland.desktop.service:510:13000 "
has "a ghostty Hyprland started is a candidate" "$listing" "wayland-wm@hyprland.desktop.service:520:100 "
if [[ $listing == *ghostty-surface* || $listing == *:500:* || $listing == *:501:* || $listing == *:502:* ]]; then
    fail "tmux server scope and compositor processes are never candidates: $listing"
else
    ok "tmux server scope and compositor processes are never candidates"
fi

pick_candidate
eq "the biggest candidate wins" "${cand_cg[best]##*/}:${cand_root[best]}" "wayland-wm@hyprland.desktop.service:510"
plan_target "$best"
eq "a compositor app is named by its root process" "$plan_name" "zen-bin"
eq "a compositor app kills its whole tree" "$(kill_pids)" "510 511 512"

index_of() { local i; for i in "${!cand_cg[@]}"; do [[ ${cand_cg[i]##*/} == "$1" && ${cand_root[i]} == "${2:-}" ]] && { echo "$i"; return; }; done; }

plan_target "$(index_of tmux-spawn-aaa.scope)"
eq "agent pane: the agent's command is the target" "$plan_root" 202
eq "agent pane: named after the heaviest program" "$plan_name" "vitest"
eq "agent pane: located by its tmux pane" "$plan_where" "alpha › DEV-1234"
eq "agent pane: agent and pane root survive" "$(kill_pids)" "202 203 204 205 206 207"
eq "agent pane: size is what the kill frees" "$((plan_bytes / 1048576))" 3985

plan_target "$(index_of tmux-spawn-bbb.scope)"
eq "shell pane: the command under the shell is the target" "$plan_root" 301
eq "shell pane: npm's child names it" "$plan_name" "vite"

plan_target "$(index_of 'app-slack\x2ddesktop-42.scope')"
eq "app scope: killed whole" "$plan_root" ""
eq "app scope: named from its unit" "$plan_name" "slack-desktop"
eq "app scope: every process goes" "$(kill_pids)" "450"

# --- kernel OOM report
reset_fixtures
echo 'Out of memory: Killed process 5466 (slack) total-vm:1522713680kB, anon-rss:524988kB, file-rss:1112kB, shmem-rss:2928kB, UID:1000' >"$tmp/journal"
report_oom 1
has "kernel kill names the process" "$(cat "$tmp/notify.log")" "Out of memory: the kernel killed slack"
has "kernel kill gives pid and size" "$(cat "$tmp/notify.log")" "pid 5466 was using 513 MB"
rm -f "$tmp/notify.log"
echo 'Memory cgroup out of memory: Killed process 77 (php) total-vm:1kB, anon-rss:2048kB, file-rss:0kB' >"$tmp/journal"
report_oom 3
has "a cgroup limit kill says so, and counts the rest" "$(cat "$tmp/notify.log")" "Out of memory: the kernel killed php (memory limit) and 2 more"

# --- the loop, against real processes standing in for an agent pane
start_guard() {
    bash "$script" >"$tmp/guard.log" 2>&1 &
    guard_pid=$!
}
stop_guard() {
    kill "$guard_pid" 2>/dev/null
    wait "$guard_pid" 2>/dev/null
    guard_pid=
}
agent_pane() {
    spawn; root=$REPLY
    spawn; agent=$REPLY
    spawn; cmd=$REPLY
    spawn; w1=$REPLY
    spawn; w2=$REPLY
    mkproc "$root" 9999 launch-agent 10
    mkproc "$agent" "$root" claude 300
    mkproc "$cmd" "$agent" bash 5 /bin/bash -c "npx vitest run"
    mkproc "$w1" "$cmd" MainThread 1000 node /w/node_modules/vitest/dist/workers/forks.js
    mkproc "$w2" "$cmd" MainThread 1000 node /w/node_modules/vitest/dist/workers/forks.js
    mkscope "$apps/tmux-spawn-real.scope" 2315 0 "$root" "$agent" "$cmd" "$w1" "$w2"
    printf '%s\talpha › DEV-1234\n' "$root" >"$tmp/panes"
}

reset_fixtures
agent_pane
# this worker notes a TERM, which an answered Kill sends before the KILL
REPLY=$(bash -c "trap 'touch $tmp/termed; exit 0' TERM; while :; do sleep 0.05; done" >/dev/null 2>&1 & echo $!)
spawned+=("$REPLY")
w2=$REPLY
mkproc "$w2" "$cmd" MainThread 1000 node /w/node_modules/vitest/dist/workers/forks.js
mkscope "$apps/tmux-spawn-real.scope" 2315 0 "$root" "$agent" "$cmd" "$w1" "$w2"
meminfo 64000 4096 4000 2000
echo kill >"$tmp/reply"
start_guard
wait_for '[[ $(grep -c "Killed vitest" "$tmp/notify.log" 2>/dev/null) -ge 1 ]]' || fail "an answered question did not kill"
log=$(cat "$tmp/notify.log" 2>/dev/null)
has "low RAM asks with the free amount" "$log" "Memory almost full: 4.0 GB left"
has "the question names the pane and the program" "$log" "alpha › DEV-1234: vitest uses 2.0 GB"
has "the question offers to kill it" "$log" "kill=Kill vitest"
wait_for '! alive $cmd && ! alive $w1 && ! alive $w2' && ok "Kill takes down the command and its workers" || fail "command or workers survived Kill"
[[ -f $tmp/termed ]] && ok "Kill asks politely with TERM first" || fail "no TERM before the KILL"
alive "$agent" && alive "$root" && ok "the agent and pane root survive Kill" || fail "the agent or pane root died"
eq "one question per low episode" "$(grep -c 'Memory almost full' <<<"$log")" 1
stop_guard

reset_fixtures
agent_pane
meminfo 64000 4096 4000 100
start_guard
wait_for '! alive $w1 && ! alive $w2 && ! alive $cmd' && ok "a nearly full swap kills without asking" || fail "the full-swap kill did not happen"
wait_for '[[ -s $tmp/notify.log ]]'
log=$(cat "$tmp/notify.log" 2>/dev/null)
has "the automatic kill is reported" "$log" "Memory full: killed vitest"
has "the report says where" "$log" "alpha › DEV-1234, it was using 2.0 GB"
[[ $log != *" -A "* ]] && ok "the automatic kill asks nothing" || fail "the automatic kill asked: $log"
alive "$agent" && ok "the agent survives the automatic kill" || fail "the agent died"
stop_guard

reset_fixtures
agent_pane
meminfo 64000 30000 4000 0
start_guard
sleep 0.6
[[ ! -s $tmp/notify.log ]] && ok "full swap with RAM to spare stays quiet" || fail "full swap alone notified: $(cat "$tmp/notify.log")"
alive "$w1" && ok "full swap with RAM to spare kills nothing" || fail "a worker died with RAM to spare"
stop_guard

reset_fixtures
agent_pane
meminfo 64000 4096 4000 2000
start_guard
wait_for '[[ -s $tmp/notify.log ]]' || fail "low RAM did not ask"
meminfo 64000 30000 4000 2000
wait_for '[[ -s $tmp/gdbus.log ]]' && ok "recovered memory closes the open question" || fail "the question stayed open"
has "it closes the question it opened" "$(cat "$tmp/gdbus.log" 2>/dev/null)" "CloseNotification 7"
meminfo 64000 4096 4000 2000
wait_for '[[ $(grep -c "Memory almost full" "$tmp/notify.log") -ge 2 ]]' && ok "it asks again after recovering" || fail "it did not re-arm"
alive "$w1" && ok "an unanswered question kills nothing" || fail "a worker died without an answer"
vmstat 1
echo 'Out of memory: Killed process 5466 (slack) total-vm:1kB, anon-rss:524988kB, file-rss:0kB' >"$tmp/journal"
wait_for 'grep -q "kernel killed slack" "$tmp/notify.log"' && ok "the loop reports a kernel OOM kill" || fail "a kernel OOM kill went unreported"
stop_guard

echo
if ((fails)); then
    echo "$fails failed"
    exit 1
fi
echo "all passed"
