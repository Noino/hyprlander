#!/usr/bin/env bash
# Asks through a notification to kill the biggest memory user when RAM runs low, kills it without asking once swap is
# nearly full as well, and reports every kernel OOM kill. Runs as mem-guard.service.
set -u

warn_pct=${MEM_GUARD_WARN_PCT:-8}
rearm_pct=${MEM_GUARD_REARM_PCT:-15}
kill_pct=${MEM_GUARD_KILL_PCT:-2}
swap_kill_pct=${MEM_GUARD_SWAP_KILL_PCT:-90}
interval=${MEM_GUARD_INTERVAL:-1}
grace=${MEM_GUARD_GRACE:-5}
cooldown=${MEM_GUARD_COOLDOWN:-10}
oom_delay=${MEM_GUARD_OOM_DELAY:-1}
proc=${MEM_GUARD_PROC:-/proc}
user_cg=${MEM_GUARD_CGROUP:-/sys/fs/cgroup/user.slice/user-$UID.slice/user@$UID.service}
state=${MEM_GUARD_STATE:-${XDG_RUNTIME_DIR:-/tmp}/mem-guard}
app_name="Memory guard"

# an agent keeps running when the command it started is killed
agents_re='^(claude|opencode|codex|gemini|aider|launch-agent)$'
compositor_re='^(start-hyprland|Hyprland|Xwayland|uwsm)$'

declare -a procs=() ppid_of=() comm_of=() start_of=() mem_of=() kids_of=() tree=() kill_list=()
declare -a cand_cg=() cand_root=() cand_bytes=()
mem_total=0 mem_avail=0 swap_total=0 swap_free=0 oom_kills=0 level=ok best=-1 name= servers=
plan_cg= plan_root= plan_start= plan_name= plan_where= plan_bytes=0 tree_bytes=0

log() { printf '%s\n' "$*"; }

read_meminfo() {
    local k v _
    while read -r k v _; do
        case $k in
            MemTotal:) mem_total=$v ;;
            MemAvailable:) mem_avail=$v ;;
            SwapTotal:) swap_total=$v ;;
            SwapFree:) swap_free=$v ;;
        esac
    done <"$proc/meminfo"
}

# ok, low (still under the re-arm line), warn or kill, from the last read_meminfo
assess() {
    local avail=$((mem_avail * 100)) swap_used=$(((swap_total - swap_free) * 100))
    if ((avail < mem_total * kill_pct)) ||
        ((avail < mem_total * warn_pct && swap_total > 0 && swap_used >= swap_total * swap_kill_pct)); then
        level=kill
    elif ((avail < mem_total * warn_pct)); then
        level=warn
    elif ((avail < mem_total * rearm_pct)); then
        level=low
    else
        level=ok
    fi
}

read_oom_kills() {
    local k v
    while read -r k v; do
        [[ $k == oom_kill ]] && { oom_kills=$v; return; }
    done <"$proc/vmstat"
}

fmt_size() {
    local t
    if (($1 >= 1073741824)); then
        t=$((($1 * 10 + 536870912) / 1073741824))
        printf '%d.%d GB' $((t / 10)) $((t % 10))
    else
        printf '%d MB' $((($1 + 524288) / 1048576))
    fi
}

# the processes of one cgroup, with parent, start time and anon + swap bytes
load_procs() {
    procs=() ppid_of=() comm_of=() start_of=() mem_of=() kids_of=()
    local pid line rest k v _ anon swap
    while read -r pid; do
        read -r line <"$proc/$pid/stat" 2>/dev/null || continue
        comm_of[pid]=${line#*"("}
        comm_of[pid]=${comm_of[pid]%")"*}
        read -ra rest <<<"${line##*") "}"
        ppid_of[pid]=${rest[1]}
        start_of[pid]=${rest[19]}
        anon=0 swap=0
        while read -r k v _; do
            case $k in
                RssAnon:) anon=$v ;;
                VmSwap:) swap=$v ;;
            esac
        done <"$proc/$pid/status" 2>/dev/null
        mem_of[pid]=$(((anon + swap) * 1024))
        procs+=("$pid")
    done <"$1/cgroup.procs"
    for pid in "${procs[@]}"; do
        [[ -n ${comm_of[ppid_of[pid]]+x} ]] && kids_of[ppid_of[pid]]+=" $pid"
    done
}

# breadth first, so the root comes first and a parent before its children
subtree() {
    tree=("$1")
    local i=0
    while ((i < ${#tree[@]})); do
        tree+=(${kids_of[tree[i]]:-})
        i=$((i + 1))
    done
}

sum_tree() {
    local pid
    tree_bytes=0
    for pid in "${tree[@]}"; do tree_bytes=$((tree_bytes + mem_of[pid])); done
}

# the package a node process runs, so vitest workers read as vitest rather than node
name_of() {
    local -a args=()
    mapfile -d '' -t args <"$proc/$1/cmdline" 2>/dev/null
    if [[ ${args[*]:-} =~ node_modules/(\.bin/)?((@[^/\ ]+/)?[^/\ ]+) ]]; then
        name=${BASH_REMATCH[2]}
    else
        name=${comm_of[$1]}
    fi
}

top_name() {
    local -A by=()
    local pid n v max=-1 top=
    for pid in "${tree[@]}"; do
        name_of "$pid"
        by[$name]=$((${by[$name]:-0} + mem_of[pid]))
    done
    for n in "${!by[@]}"; do
        v=${by[$n]}
        ((v > max)) && { max=$v; top=$n; }
    done
    name=$top
}

unit_label() {
    local u=${1##*/}
    u=${u#app-}
    u=${u%.scope}
    u=${u%@*}
    [[ $u =~ ^(.*)-[0-9]+$ ]] && u=${BASH_REMATCH[1]}
    printf -v name '%b' "$u"
}

tmux_servers() {
    local f c
    servers=" "
    for f in "$proc"/[0-9]*/comm; do
        read -r c <"$f" 2>/dev/null || continue
        [[ $c == "tmux: server" ]] && { f=${f%/comm}; servers+="${f##*/} "; }
    done
}

# every app scope, plus each process tree in the compositor's unit since apps Hyprland starts itself land there
collect_candidates() {
    cand_cg=() cand_root=() cand_bytes=()
    local scope unit pid root p k v bytes swap
    tmux_servers
    for scope in "$user_cg"/app.slice/*.scope "$user_cg"/app.slice/*.slice/*.scope; do
        [[ -f $scope/cgroup.procs ]] || continue
        while read -r pid; do
            [[ $servers == *" $pid "* ]] && continue 2
        done <"$scope/cgroup.procs"
        bytes=0
        while read -r k v; do
            [[ $k == anon ]] && { bytes=$v; break; }
        done <"$scope/memory.stat"
        read -r swap <"$scope/memory.swap.current" 2>/dev/null && bytes=$((bytes + swap))
        cand_cg+=("$scope") cand_root+=("") cand_bytes+=("$bytes")
    done
    for unit in "$user_cg"/session.slice/wayland-wm@*.service; do
        [[ -f $unit/cgroup.procs ]] || continue
        load_procs "$unit"
        for root in "${procs[@]}"; do
            [[ ${comm_of[root]} =~ $compositor_re ]] && continue
            p=${ppid_of[root]}
            [[ -n ${comm_of[p]+x} && ! ${comm_of[p]} =~ $compositor_re ]] && continue
            subtree "$root"
            for pid in "${tree[@]}"; do
                [[ $servers == *" $pid "* ]] && continue 2
            done
            sum_tree
            cand_cg+=("$unit") cand_root+=("$root") cand_bytes+=("$tree_bytes")
        done
    done
}

pick_candidate() {
    local i v max=0
    best=-1
    for i in "${!cand_bytes[@]}"; do
        v=${cand_bytes[i]}
        ((v > max)) && { max=$v; best=$i; }
    done
    ((best >= 0))
}

# in a pane, walks up from the heaviest process to just below the agent or the pane's own process
command_root() {
    local pid p x heavy= pane_root= max=-1
    for pid in "${procs[@]}"; do
        ((mem_of[pid] > max)) && { max=${mem_of[pid]}; heavy=$pid; }
        [[ -z $pane_root && -z ${comm_of[ppid_of[pid]]+x} ]] && pane_root=$pid
    done
    plan_root=
    [[ -z $heavy || $heavy == "$pane_root" ]] && return
    x=$heavy
    while p=${ppid_of[x]}; [[ $p != "$pane_root" && -n ${comm_of[p]+x} && ! ${comm_of[p]} =~ $agents_re ]]; do
        x=$p
    done
    plan_root=$x
}

find_pane() {
    local pid where
    while IFS=$'\t' read -r pid where; do
        [[ $pid =~ ^[0-9]+$ && -n ${comm_of[pid]+x} ]] && { plan_where=$where; return; }
    done < <(tmux list-panes -a -F $'#{pane_pid}\t#{session_name} › #{window_name}' 2>/dev/null)
}

fill_kill_list() {
    local pid
    kill_list=()
    for pid in "${tree[@]}"; do kill_list+=("$pid:${start_of[pid]}"); done
}

kill_pids() {
    local IFS=' '
    printf '%s\n' "${kill_list[*]%%:*}"
}

plan_target() {
    plan_cg=${cand_cg[$1]} plan_root=${cand_root[$1]} plan_bytes=${cand_bytes[$1]} plan_where= plan_name= plan_start=
    load_procs "$plan_cg"
    if [[ -n $plan_root ]]; then
        name_of "$plan_root"
        plan_name=$name
        subtree "$plan_root"
    else
        find_pane
        if [[ -n $plan_where ]]; then
            command_root
            if [[ -n $plan_root ]]; then
                subtree "$plan_root"
                sum_tree
                plan_bytes=$tree_bytes
            else
                tree=("${procs[@]}")
            fi
            top_name
            plan_name=$name
        else
            unit_label "$plan_cg"
            plan_name=$name
            tree=("${procs[@]}")
        fi
    fi
    [[ -n $plan_root ]] && plan_start=${start_of[plan_root]}
    fill_kill_list
}

# the same target again at answer time, false once it is gone
refresh_plan() {
    [[ -f $plan_cg/cgroup.procs ]] || return 1
    load_procs "$plan_cg"
    if [[ -n $plan_root ]]; then
        [[ ${start_of[plan_root]:-} == "$plan_start" ]] || return 1
        subtree "$plan_root"
    else
        tree=("${procs[@]}")
    fi
    ((${#tree[@]})) || return 1
    fill_kill_list
}

# signals the planned pids that still carry their start time, so a reused pid is left alone
send_signal() {
    local e pid line rest
    for e in "${kill_list[@]}"; do
        pid=${e%%:*}
        read -r line <"$proc/$pid/stat" 2>/dev/null || continue
        read -ra rest <<<"${line##*") "}"
        [[ ${rest[19]} == "${e#*:}" ]] && kill -s "$1" "$pid" 2>/dev/null
    done
}

where_prefix() { [[ -n $plan_where ]] && printf '%s: ' "$plan_where"; }
where_comma() { [[ -n $plan_where ]] && printf '%s, ' "$plan_where"; }

kill_answered() {
    if ! refresh_plan; then
        log "answered kill: $plan_name had already exited"
        notify-send -a "$app_name" "$plan_name already exited" "nothing was killed" 2>/dev/null
        return
    fi
    log "answered kill: $(where_prefix)$plan_name, pids $(kill_pids)"
    send_signal TERM
    sleep "$grace"
    send_signal KILL
    notify-send -a "$app_name" "Killed $plan_name" "$(where_comma)it was using $(fmt_size "$plan_bytes")" 2>/dev/null
}

ask() {
    collect_candidates
    pick_candidate || { log "memory low, nothing to ask about"; return; }
    plan_target "$best"
    local title body
    title="Memory almost full: $(fmt_size $((mem_avail * 1024))) left"
    body="$(where_prefix)$plan_name uses $(fmt_size "$plan_bytes")"
    log "asking: $body"
    (
        notify-send -a "$app_name" -u critical -i dialog-warning -p \
            -A kill="Kill $plan_name" -A ignore=Ignore "$title" "$body" 2>/dev/null | {
            read -r id || exit 0
            printf '%s\n' "$id" >"$state/ask"
            read -r answer
            rm -f "$state/ask"
            [[ ${answer:-} == kill ]] && kill_answered
        }
    ) &
}

auto_kill() {
    collect_candidates
    pick_candidate || { log "memory full and nothing left to kill"; return; }
    plan_target "$best"
    send_signal KILL
    local id= replace=()
    [[ -f $state/ask ]] && read -r id <"$state/ask"
    [[ -n $id ]] && replace=(-r "$id")
    log "memory full, killed $(where_prefix)$plan_name ($(fmt_size "$plan_bytes")), pids $(kill_pids)"
    notify-send -a "$app_name" -u critical -i dialog-warning "${replace[@]}" \
        "Memory full: killed $plan_name" "$(where_comma)it was using $(fmt_size "$plan_bytes")" 2>/dev/null
}

close_ask() {
    local id=
    [[ -f $state/ask ]] && read -r id <"$state/ask"
    rm -f "$state/ask"
    [[ -n $id ]] || return 0
    gdbus call --session --dest org.freedesktop.Notifications --object-path /org/freedesktop/Notifications \
        --method org.freedesktop.Notifications.CloseNotification "$id" >/dev/null 2>&1
    log "memory recovered, closed the question"
}

# $1 is how many kills the kernel made since the last look; the journal names the latest
report_oom() {
    local line pid comm kb more= limit=
    line=$(journalctl -k -o cat --since -5min -g 'Killed process' -n 1 --no-pager 2>/dev/null)
    (($1 > 1)) && more=" and $(($1 - 1)) more"
    if [[ $line =~ Killed\ process\ ([0-9]+)\ \(([^\)]*)\).*anon-rss:([0-9]+)kB ]]; then
        pid=${BASH_REMATCH[1]} comm=${BASH_REMATCH[2]} kb=${BASH_REMATCH[3]}
        [[ $line == "Memory cgroup"* ]] && limit=" (memory limit)"
        log "kernel OOM kill: $comm$limit, pid $pid$more"
        notify-send -a "$app_name" -u critical -i dialog-warning \
            "Out of memory: the kernel killed $comm$limit$more" "pid $pid was using $(fmt_size $((kb * 1024)))" 2>/dev/null
    else
        log "kernel OOM kill$more, not found in the journal"
        notify-send -a "$app_name" -u critical -i dialog-warning \
            "Out of memory: the kernel killed a process$more" "journalctl -k shows which" 2>/dev/null
    fi
}

main() {
    mkdir -p "$state"
    rm -f "$state/ask"
    enable -f /usr/lib/bash/sleep sleep 2>/dev/null
    trap 'kill $(jobs -p) 2>/dev/null' EXIT
    read_oom_kills
    local seen=$oom_kills armed=1 quiet_until=0
    log "asks under ${warn_pct}% free RAM, kills under ${warn_pct}% with swap ${swap_kill_pct}% full or under ${kill_pct}%"
    while :; do
        read_oom_kills
        if ((oom_kills > seen)); then
            (
                sleep "$oom_delay"
                report_oom $((oom_kills - seen))
            ) &
            seen=$oom_kills
        fi
        read_meminfo
        assess
        case $level in
            kill)
                if ((EPOCHSECONDS >= quiet_until)); then
                    auto_kill
                    quiet_until=$((EPOCHSECONDS + cooldown))
                    armed=0
                fi
                ;;
            warn) ((armed)) && { ask; armed=0; } ;;
            ok) ((armed)) || { close_ask; armed=1; } ;;
        esac
        sleep "$interval"
    done
}

[[ ${BASH_SOURCE[0]} == "$0" ]] && main "$@"
