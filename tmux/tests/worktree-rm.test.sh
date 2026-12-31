#!/usr/bin/env bash
# amux rm must only remove a worktree named after the session, and never a repo's default
# branch: other sessions sit in those, and git happily removes them when asked
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
name="worktree-rm-test-$$"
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
gone() { if [[ ! -e $2 ]]; then ok "$1"; else fail "$1: $2 still there"; fi; }
kept() { if [[ -d $2 ]]; then ok "$1"; else fail "$1: $2 was removed"; fi; }

mkdir -p "$tmp/home" "$tmp/state"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
t -f /dev/null new-session -d -s keepalive 'sleep 1000'
sock=$(t display-message -p '#{socket_path}')
export TMUX="$sock,0,0" XDG_STATE_HOME="$tmp/state" HOME="$tmp/home"
# these branches were never pushed, so the dirty-work guard would refuse every removal
export AMUX_FORCE=--force
# shellcheck source=../sessions/task.sh
source "$here/../sessions/task.sh"

git init -q -b master "$tmp/seed"
git -C "$tmp/seed" commit -q --allow-empty -m init

# bare repo with worktrees inside it, the layout amux builds
bare() {  # <dir> [worktree...] -> each worktree on a new branch of its name, master on master
  local wt
  git clone -q --bare "$tmp/seed" "$1"
  for wt in "${@:2}"; do
    if [[ $wt == master ]]; then git -C "$1" worktree add -q master master
    else git -C "$1" worktree add -q -b "$wt" "$wt" master; fi
  done
}

bare "$tmp/a" master foo bar feature/x feature/y
mkdir -p "$tmp/a/plain" "$tmp/a/foo/src"

amux_worktree_remove foo "$tmp/a/foo/src"
kept "a folder inside a worktree is not the worktree" "$tmp/a/foo"
amux_worktree_remove foo "$tmp/a/foo"
gone "removes the worktree named after the session" "$tmp/a/foo"
amux_worktree_remove foo "$tmp/a/bar"
kept "keeps a worktree named otherwise" "$tmp/a/bar"
amux_worktree_remove master "$tmp/a/master"
kept "keeps the default branch worktree, even named after the session" "$tmp/a/master"
amux_worktree_remove x "$tmp/a/x"
kept "a missing worktree leaves one with the same tail alone" "$tmp/a/feature/x"
amux_worktree_remove plain "$tmp/a/plain"
kept "keeps a plain folder named after the session" "$tmp/a/plain"
amux_worktree_remove feature/y "$tmp/a/feature/y"
gone "removes a worktree whose session name has a slash" "$tmp/a/feature/y"
if git -C "$tmp/a" worktree list --porcelain | grep -q "^worktree $tmp/a/foo$"; then
  fail "prunes the removed worktree from git"
else
  ok "prunes the removed worktree from git"
fi

bare "$tmp/b"
git -C "$tmp/b" worktree add -q foo master
amux_worktree_remove foo "$tmp/b/foo"
kept "keeps a worktree on the default branch under another name" "$tmp/b/foo"

bare "$tmp/c" develop
git -C "$tmp/c" update-ref refs/remotes/origin/develop "$(git -C "$tmp/c" rev-parse master)"
git -C "$tmp/c" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/develop
amux_worktree_remove develop "$tmp/c/develop"
kept "origin/HEAD names the default branch" "$tmp/c/develop"

if amux_worktree_removable foo "$tmp/a/bar"; then fail "removable says no for another name"; else ok "removable says no for another name"; fi
if amux_worktree_removable bar "$tmp/a/bar"; then ok "removable says yes for its own"; else fail "removable says yes for its own"; fi

# task unload goes through the same rule
bare "$tmp/d" master tsk
amux_state_set master dir "$tmp/d/master"
amux_owner_write "$tmp/d/master" master misc
unload master
kept "task unload keeps a default branch worktree it owns" "$tmp/d/master"
amux_state_set other dir "$tmp/d/tsk"
amux_owner_write "$tmp/d/tsk" other misc
unload other
kept "task unload keeps an owned worktree named otherwise" "$tmp/d/tsk"
amux_state_set tsk dir "$tmp/d/tsk"
amux_owner_write "$tmp/d/tsk" tsk misc
unload tsk
gone "task unload removes its own worktree" "$tmp/d/tsk"

if ((fails)); then echo "$fails failed"; exit 1; fi
echo "all passed"
