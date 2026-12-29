#!/usr/bin/env bash
# NOTE ON TMUX TARGETS: a bare session name is NOT a safe -t argument. tmux parses '.'
# in a target as window.pane, so a session named "v5.24" (release branches need dots)
# resolves to "can't find pane: 24" and the session becomes unreachable -- and, worse,
# silently half-built, because `new-window -t <name>` fails while `-t <name>:<window>`
# succeeds. A trailing colon pins the whole string to the session part, and is harmless
# for ordinary names.
# amux task <name> — task session; worktree-aware if in bare repo or linked worktree
source "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/../lib.sh"

load() {
  TASK="$1"
  if [[ -z "$TASK" ]]; then
    read -rp "session name: " TASK
    [[ -z "$TASK" ]] && return 0
  fi

  local DIR worktree=""; DIR="$(pwd)"

  if [[ "$(git -C "$DIR" rev-parse --is-bare-repository 2>/dev/null)" == "true" ]]; then
    worktree="$DIR/$TASK"
    if [[ ! -d "$worktree" ]]; then
      echo "→ creating worktree: $TASK"
      if ! git -C "$DIR" worktree add "$TASK" "$TASK" 2>/dev/null; then
        local base; base=$(pick_base "$DIR" "$TASK")
        git -C "$DIR" worktree add -b "$TASK" "$TASK" "$base" || \
          { echo "failed to create worktree $TASK"; return 1; }
      fi
    fi
    DIR="$worktree"
  fi

  tmux has-session -t "$TASK:" 2>/dev/null && tmux_goto "$TASK" && return

  tmux new-session -d -s "$TASK" -c "$DIR" -n main
  tmux set-environment -t "$TASK:" AMUX_TEMPLATE "task"
  tmux set-environment -t "$TASK:" AMUX_DIR "$DIR"
  # mirrored on disk -- tmux env dies with the session, and unload below needs both
  amux_state_set "$TASK" template "task"
  amux_state_set "$TASK" dir "$DIR"
  if [[ -n "$worktree" ]]; then
    amux_claim "$TASK" "${AMUX_ROLE:-misc}" "$worktree"
  else
    amux_claim "$TASK" "${AMUX_ROLE:-misc}"
  fi

  tmux split-window -h -t "$TASK:main" -c "$DIR"
  amux_agent_allowed "$DIR" && tmux send-keys -t "$TASK:main" "launch-agent $TASK" Enter

  tmux new-window -t "$TASK:" -n bash -c "$DIR"

  tmux select-window -t "$TASK:main"
  tmux select-pane -t "$TASK:main.1"
  tmux_goto "$TASK"
}

unload() {
  TASK="$1"
  local dir
  dir=$(tmux showenv -t "$TASK:" AMUX_DIR 2>/dev/null | cut -d= -f2-)
  # tmux lookup fails once the session is dead; fall back to the on-disk record
  [[ -z "$dir" ]] && dir=$(amux_state_get "$TASK" dir 2>/dev/null)

  if [[ -z "$dir" ]]; then
    echo "  ! AMUX_DIR not recorded for '$TASK' — guard skipped, worktrees not cleaned" >&2
  # a worktree the task was only opened in belongs to whoever claimed it
  elif is_linked_worktree "$dir" && [[ "$(amux_owner_get "$dir" owner 2>/dev/null)" == "$TASK" ]]; then
    guard_clean "$TASK" "$dir" || return 1
    local main_repo
    main_repo=$(git -C "$dir" rev-parse --git-common-dir 2>/dev/null)
    git -C "$main_repo" worktree remove "$dir" --force 2>/dev/null
    git -C "$main_repo" worktree prune 2>/dev/null
  fi

  kill_session_safely "$TASK"
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] && load "$@"
