# amux

Tmux session manager. Loads named session layouts, falls back to bare `tmux new-session`.

## Usage

```sh
amux                        # attach (choose-tree picker if multiple); launch basic if none
amux at <name>              # attach specific session, error if missing
amux new                    # interactive: fzf template → template handles rest
amux new <tmpl> [args...]   # use specific template, pass args directly to load()
amux rm <name> [--force]    # smart teardown via template unload(); --force skips guard
amux history                # list closed sessions, newest first
amux history record <name>  # record a session as closed (the tmux.conf hook calls this)
amux history reopen <name>  # rebuild a closed session where it was started
```

`amux rm` only removes a worktree named after the session, and never one on its repo's default branch, even with `--force`. Anything else it would have touched stays and gets a `kept <path>` line.

`prefix+c` opens `amux new` popup. `prefix+s` opens the session picker, `prefix+a` jumps to the next agent that needs you.

The `session-closed` hook in `tmux.conf` runs `amux history record`, so every close is logged, however it happened. Only non-`basic` sessions with on-disk state are kept, for about a year, and sessions that are running again are hidden. `~/.local/bin/amux` is linked by `install/06-tssi.sh` so the hook can find it.

## Session resolution

`amux new <tmpl>` looks for `<tmpl>.sh` in order:

1. `sessions.local/<tmpl>.sh` — local, gitignored
2. `sessions/<tmpl>.sh` — global, tracked

## Interactive new (`amux new`)

1. fzf: pick template (`basic`, `task`, `dev`, any `*.sh` in sessions/ + sessions.local/)
   Below the templates, closed sessions show as `↺ <name>` rows (`<template> · <role> · <age> ago`). Picking one runs `amux history reopen`.
2. Template's `load()` handles the rest — name prompt, branch fzf, worktree setup

## Layout: task

Opens where it's started (`prefix+c` uses the current pane's dir). Worktree-aware:

- **Bare repo dir** → creates worktree `$TASK` (tries existing branch, else new from base), opens there
- **Linked worktree dir** → opens in place
- **Regular dir** → vanilla open

| Window | Layout                          |
|--------|---------------------------------|
| nvim   | nvim . \| launch-agent (vsplit) |
| bash   | blank                           |

The split only starts `launch-agent` when `amux task` runs at or under a dir in `AMUX_AGENT_DIRS` (colon-separated,
e.g. `export AMUX_AGENT_DIRS="$HOME/work"` in `~/.bash_profile`). Elsewhere it stays a plain shell. Unset, the agent
always starts.

On `amux rm`: a worktree the task created is guarded for uncommitted/unpushed changes, then torn down. A worktree or repo it was only opened in stays, whoever owns it. Native `tmux kill-session` bypasses all guards.

## Layout: dev

Multi-repo worktree layout: every repo gets a worktree for the same task/branch name, checked out (or created) across all of them together, and one agent works across them from the project root. Repo list and paths are project-specific — see `sessions.local/dev.sh` for the concrete example (gitignored; add your own project's repos there).

| Window   | Layout                                               |
|----------|------------------------------------------------------|
| `agent`  | launch-agent — project root                          |
| `repos`  | one split per repo — its worktree, or master if none |
| `code`   | shell — project root                                 |

A `dev` template can optionally kick off project-specific dev infra (e.g. a docker stack) as part of `load()`/`unload()` — again, project-specific; not part of the generic amux core.

On `amux rm`: guards uncommitted/unpushed in the worktrees it removes. Use `--force` to skip guard.

## Services

The generic `dev` template hook above can call out to whatever local dev-infra CLI your project uses (start on `load()`, stop on `unload()` if it was running). This repo doesn't ship one — it's project-specific glue that lives in that project's own repo/docs.

## AI agent (`launch-agent`)

`launch-agent [session]` starts the configured AI agent with session resume support.
Set `AMUX_AI_AGENT` to switch agents. Without it, `launch-agent` uses `claude`, or `opencode` when claude is not
installed, and prints an error when neither is.

| Agent      | First run                              | Subsequent / resurrect              |
|------------|----------------------------------------|-------------------------------------|
| `claude`   | `claude --name <session>`              | see the resume rules below          |
| `opencode` | `opencode` + send-keys `/rename` dance | `opencode --session <session>`      |
| other      | `exec $AMUX_AI_AGENT`                  | same                                |

With `claude`, the session name defaults to the tmux session and the template comes from its `AMUX_TEMPLATE`, or from the recorded state when tmux-resurrect dropped the env.
It looks for a conversation whose latest title is the session name in any folder under `${CLAUDE_CONFIG_DIR:-~/.claude}/projects` (newest per folder; folders that no
longer exist are skipped with a note on stderr). One match resumes in its folder, several open an fzf (Esc starts
nothing, `+ start new` starts a fresh one). With no match, `claude --name <session>` starts in the pane's folder, or
for `task` in the `AMUX_AGENT_DIRS` root holding it.

## Session picker (`prefix+s`, tssi)

`prefix+s` opens [tssi](https://github.com/Noino/tmux-session-swapper-improved) in a popup: the session list with the agents that need you on top, and a live preview of the selected window drawn with its real splits. It opens on the first agent that needs you, else on the current session.

| Key                                          | Action                                                                     |
|----------------------------------------------|----------------------------------------------------------------------------|
| typing, Backspace, `C-u`, `C-w`              | edit the filter (`C-u` clears it, `C-w` deletes a word)                    |
| Up/Down, `C-p`/`C-n`, `C-k`/`C-j`            | move the selection                                                         |
| Enter                                        | switch there: an agent row lands on its window and pane, a session row on the session, a split focused in the preview on that split |
| `M-d`                                        | `amux rm` (smart teardown) in the background                               |
| `M-D`                                        | `amux rm --force`, asks `y` first: uncommitted/unpushed work is lost       |
| `M-x`                                        | raw `kill-session`, asks `y` first: worktrees are not cleaned up           |
| `M-s`                                        | toggle the session order: by name, or most recently worked in first with each session's age |
| PgUp/PgDn, wheel over the preview, End       | scroll the preview; scrolling up freezes it with history, End goes live    |
| `M-←→↑↓`, click a split                      | focus a split of the preview; the wheel scrolls the split under the mouse  |
| Esc, `C-c`, `C-g`                            | quit                                                                       |

On an agent row `M-d`, `M-D` and `M-x` act on that agent's session. Removing the session the popup was opened from switches the client to another session first, so you never drop out of tmux. Each removal appends a `picker:<key> <action> session=<name>` line to `~/.local/state/amux/session-events.log` before it acts.

`amux rm` runs in its own session, so quitting the picker or closing the popup does not stop it. While it runs the footer shows `removing <name>…` and another `M-d`/`M-D` on that session is refused. A failure shows in the footer, or, once the picker has quit, on the status line until the next key. If a refresh moves the selection to another session on its own, the next `M-d` only says so and the one after removes. The popup opens with `-EE`, so if tssi itself fails its message stays until Esc or `C-c`.

`prefix+a` runs `tssi next`: it jumps to the next agent in the queue (needs you first, then finished, oldest first, wrapping round) and says "no agents need you" when the queue is empty.

`install/06-tssi.sh` downloads the pinned release (`TSSI_VERSION`, checked against `TSSI_SHA256`) to `~/.local/bin/tssi`. Until one is pinned, build it in the tssi repo with `zig build -Doptimize=ReleaseSafe --prefix ~/.local`.

Without `tssi` on the tmux server's `PATH`, `prefix+s` falls back to the nvim telescope picker (Enter switches, `alt+d` runs `amux rm`, which ends the session through `kill_session_safely` in `lib.sh`, and `alt+x` switches away and runs a raw `kill-session` after a confirm) and `prefix+a` only says "tssi not installed".

## Agent state

Claude and opencode record each agent's state on its own tmux pane through `agent-state` (`tmux/agent-state`, linked to `~/.local/bin/agent-state` by `install/06-tssi.sh`). tssi, `prefix+a` and the status bar read it.

| Pane option     | Value                                                                       |
|-----------------|-----------------------------------------------------------------------------|
| `@agent_state`  | `working`, `needs`, `done` or `idle`; unset when no agent is known          |
| `@agent_since`  | epoch seconds of the last state change; setting the same state keeps it     |
| `@agent_msg`    | for `needs`: what the agent asks, on one line, at most 200 chars            |
| `@agent_kind`   | `claude` or `opencode`                                                      |

```sh
agent-state set <working|needs|done|idle> [--kind K] [--msg TEXT]   # on $TMUX_PANE
agent-state clear                                                    # unsets all four on $TMUX_PANE
agent-state seen <pane-or-window-id>                                 # every done agent in that window becomes idle
agent-state summary                                                  # recomputes @agent_summary
```

- It always exits 0 and prints nothing, so it can never fail a hook. `set` and `clear` do nothing without `$TMUX_PANE`.
- A state only counts while the pane runs something other than a shell (`bash`, `zsh`, `fish`, `sh`, `dash`). Options left behind by an agent that exited are ignored.
- A `done` agent becomes `idle` once its window is the active window of a session a real (non-control) client is attached to: straight away if it already is, else when one of the `after-select-window`, `after-select-pane`, `client-session-changed` and `session-window-changed` hooks in `tmux.conf` finds it so. A window change in a session nobody is attached to leaves it `done`.
- `status-right` starts with `#{@agent_summary}`: `! 2 ✓ 1` means two agents need you and one finished without being seen. Each part only shows when its count is above zero, and the whole thing is empty when nothing needs attention.
- The `session-closed`, `pane-exited`, `after-kill-pane` and `window-unlinked` hooks in `tmux.conf` rerun `agent-state summary`, so an agent whose pane, window or session goes away drops out of the counts at once.

Who sets what:

- claude: hooks in `~/.claude/settings.json` (outside this repo). SessionStart → `idle`, prompts and tool use → `working`, permission and question prompts → `needs`, Stop → `working` while background tasks or crons are still running, else `done`, SessionEnd → `clear`.
- opencode: the plugin `tmux/opencode/agent-state.js`, linked into `~/.config/opencode/plugin/`. Plugin load → `idle`, a turn starts → `working`, a permission or question prompt → `needs`, answered → `working`, the turn ends (finished, failed or interrupted) → `done`. The background service (`opencode serve --service`) runs the plugin for every opencode TUI, so it looks up the pane of the TUI running in the session's directory, and leaves a directory with two opencode TUIs alone. It keeps the pane it found until that TUI exits or its pane closes, so a second TUI started later in the same directory is not noticed.

## Template protocol

Templates in `sessions/` or `sessions.local/` must define:

```sh
load()    # create session — called by amux new
unload()  # teardown — called by amux rm
```

Helpers via `lib.sh`: `tmux_goto`, `repo_default`, `pick_base`, `is_linked_worktree`, `check_git_clean`, `guard_clean`, `amux_worktree_removable`, `amux_worktree_remove`.

## Adding a session

```sh
#!/usr/bin/env bash
source "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/../lib.sh"

load() {
  tmux has-session -t myproj 2>/dev/null && tmux_goto myproj && return
  tmux new-session -d -s myproj -c ~/path/to/project -n nvim
  tmux set-environment -t myproj AMUX_TEMPLATE "myproj"
  tmux send-keys -t myproj:nvim "nvim ." Enter
  tmux_goto myproj
}

unload() {
  tmux kill-session -t myproj 2>/dev/null
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] && load "$@"
```

## Session persistence

- **tmux-continuum** auto-saves every 5 min, auto-restores on tmux server start
- **systemd unit** `tmux-save.service` saves on graceful shutdown/reboot
- **`last-worked`** (`tmux/last-worked`, linked to `~/.local/bin/last-worked` by `install/06-tssi.sh`) keeps tssi's recent order (`M-s`) across restarts. tmux resets every session's `session_activity` when the server starts, so the resurrect `post-save-all` hook writes each session's last-worked time to `~/.local/state/tmux/last-worked.tsv` (its activity, or a newer `working`/`needs`/`done` agent state change). The `post-restore-all` hook sets it back as the session option `@last_worked`, plus the global `@restored_at`; tssi uses `@last_worked` until the session sees activity again. A session that was already running when a restore starts keeps its own time. `M-s` remembers the order in the global `@tssi_sort` until the server stops.
- Manual save: `prefix + C-s C-s` — manual restore: `prefix + C-s r`
