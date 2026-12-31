#!/usr/bin/env bash
# drives tmux/launch-agent against a throwaway tmux server, fake claude/fzf and a temp HOME
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script="$here/../launch-agent"
name="launch-agent-test-$$"
real_tmux=$(command -v tmux)
fails=0
tmp=$(mktemp -d)
mkdir -p "$tmp/bin" "$tmp/home" "$tmp/w/a" "$tmp/w/b" "$tmp/x" "$tmp/root/repo/wt"
projects="$tmp/home/.claude/projects"
log="$tmp/claude.log"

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

cat > "$tmp/bin/claude" <<'FAKE'
#!/usr/bin/env bash
echo "$PWD|$*" >> "$CLAUDE_LOG"
[[ -n ${FAKE_CLAUDE_FAIL_RESUME:-} && $1 == --resume ]] && exit 1
exit 0
FAKE
cat > "$tmp/bin/fzf" <<'FAKE'
#!/usr/bin/env bash
cat > "$FZF_INPUT_LOG"
[[ -n ${FAKE_FZF_PICK:-} ]] && grep -F -m1 -- "$FAKE_FZF_PICK" "$FZF_INPUT_LOG"
exit 0
FAKE
chmod +x "$tmp/bin/claude" "$tmp/bin/fzf"

t -f /dev/null new-session -d -s alpha 'sleep 1000'
sock=$(t display-message -p '#{socket_path}')
for s in beta gamma delta eps zeta eta; do t new-session -d -s "$s" 'sleep 1000'; done
t set-environment -t alpha: AMUX_TEMPLATE basic
t set-environment -t gamma: AMUX_TEMPLATE task
t set-environment -t delta: AMUX_TEMPLATE basic
t set-environment -t eps: AMUX_TEMPLATE dev

# transcript <slug> <uuid> <folder> <title>...
transcript() {
    local slug=$1 id=$2 folder=$3 f line
    shift 3
    mkdir -p "$projects/$slug"
    f="$projects/$slug/$id.jsonl"
    printf '{"type":"user","cwd":"%s","message":"hi"}\n' "$folder" > "$f"
    for title in "$@"; do
        printf '{"type":"custom-title","customTitle":"%s","sessionId":"%s"}\n' "$title" "$id" >> "$f"
    done
}

reset() { rm -rf "$projects" "$log" "$tmp/err" "$tmp/fzf.in"; mkdir -p "$projects"; : > "$log"; }

# run <dir> <session> [env...]  (extra env as VAR=value words)
run() {
    local dir=$1 session=$2
    shift 2
    (cd "$dir" && env -u CLAUDE_CONFIG_DIR -u AMUX_AGENT_DIRS -u AMUX_AI_AGENT -u AMUX_LAUNCH_AGENT -u XDG_STATE_HOME \
        HOME="$tmp/home" PATH="$tmp/bin:$PATH" TMUX="$sock,0,0" CLAUDE_LOG="$log" \
        FZF_INPUT_LOG="$tmp/fzf.in" "$@" "$script" "$session" 2> "$tmp/err")
    status=$?
}
logged() { cat "$log"; }

reset
transcript p1 id-one "$tmp/w/a" alpha
run / alpha
eq "one match resumes in its folder" "$(logged)" "$tmp/w/a|--resume id-one"

reset
transcript p1 id-old "$tmp/w/a" alpha
transcript p1 id-new "$tmp/w/a" alpha
touch -d '2 days ago' "$projects/p1/id-old.jsonl"
run / alpha
eq "newest match per folder wins" "$(logged)" "$tmp/w/a|--resume id-new"

reset
transcript p1 id-a "$tmp/w/a" alpha
transcript p2 id-b "$tmp/w/b" alpha
touch -d '2 days ago' "$projects/p1/id-a.jsonl"
run / alpha FAKE_FZF_PICK="$tmp/w/b"
eq "several folders: pick a row" "$(logged)" "$tmp/w/b|--resume id-b"
run "$tmp/x" alpha FAKE_FZF_PICK="start new"
eq "several folders: start new" "$(tail -1 "$log")" "$tmp/x|--name alpha"
reset
transcript p1 id-a "$tmp/w/a" alpha
transcript p2 id-b "$tmp/w/b" alpha
run / alpha
eq "several folders: esc starts nothing" "$(logged)|$status" "|0"

reset
transcript p1 id-r "$tmp/w/a" alpha beta
run "$tmp/x" alpha
eq "renamed conversation does not count" "$(logged)" "$tmp/x|--name alpha"

reset
transcript p1 id-s "$tmp/w/a" alpha
mkdir -p "$projects/p1/id-s/subagents"
mv "$projects/p1/id-s.jsonl" "$projects/p1/id-s/subagents/x.jsonl"
run "$tmp/x" alpha
eq "subagent transcripts are ignored" "$(logged)" "$tmp/x|--name alpha"

reset
transcript p1 id-g "$tmp/w/gone" alpha
run "$tmp/x" alpha
eq "gone folder starts new" "$(logged)" "$tmp/x|--name alpha"
eq "gone folder note" "$(cat "$tmp/err")" "launch-agent: alpha last ran in $tmp/w/gone, which is gone"

reset
run "$tmp/root/repo/wt" gamma AMUX_AGENT_DIRS="$tmp/root"
eq "task starts new in its agent root" "$(logged)" "$tmp/root|--name gamma"
reset
run "$tmp/x" gamma AMUX_AGENT_DIRS="$tmp/root"
eq "task outside every root starts in the pane folder" "$(logged)" "$tmp/x|--name gamma"

reset
run "$tmp/x" delta
eq "basic starts new in the pane folder" "$(logged)" "$tmp/x|--name delta"

reset
run "$tmp/x" eps
eq "dev starts new in the pane folder" "$(logged)" "$tmp/x|--name eps"

reset
mkdir -p "$tmp/home/w/a" "$tmp/home/w/b"
transcript p1 id-ha "$tmp/home/w/a" alpha
transcript p2 id-hb "$tmp/home/w/b" alpha
run / alpha
rows=$(cut -f3 "$tmp/fzf.in")
eq "fzf rows show ~ for HOME" "$(grep -c '~/w/' <<< "$rows")|$(grep -cF "$tmp/home" <<< "$rows")" "2|0"
eq "fzf keeps the real folder for the pick" "$(cut -f2 "$tmp/fzf.in" | grep -cF "$tmp/home/w/")" "2"

# resurrect drops the session env, so the template comes from the recorded state
(unset XDG_STATE_HOME; HOME="$tmp/home"; source "$here/../lib.sh"; amux_state_set zeta template dev; amux_state_set eta template task)
reset
transcript p1 id-z "$tmp/w/a" zeta
run "$tmp/x" zeta
eq "dev from state resumes from anywhere" "$(logged)" "$tmp/w/a|--resume id-z"
reset
run "$tmp/root/repo/wt" eta AMUX_AGENT_DIRS="$tmp/root"
eq "task template from state starts in the agent root" "$(logged)" "$tmp/root|--name eta"

reset
run "$tmp/x" "" TMUX=
eq "no name outside tmux fails" "$(logged)|$status|$(cat "$tmp/err")" "|1|launch-agent: not inside tmux, name a session: launch-agent <session>"

root_of() { (AMUX_AGENT_DIRS=$1; source "$here/../lib.sh"; amux_agent_root "$2"); }
eq "amux_agent_root under a root" "$(root_of "$tmp/root" "$tmp/root/a/b")" "$tmp/root"
eq "amux_agent_root outside" "$(root_of "$tmp/root" /elsewhere)" ""
eq "amux_agent_root unset" "$(unset AMUX_AGENT_DIRS; source "$here/../lib.sh"; amux_agent_root "$tmp/root/a")" ""

exit $((fails > 0))
