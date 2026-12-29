#!/usr/bin/env bash
# checks which start dirs amux_agent_allowed lets the task template start an agent in
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$here/../lib.sh"
fails=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/work/repo/sub" "$tmp/workshop" "$tmp/other" "$tmp/home/code"
ln -s "$tmp/work/repo" "$tmp/link"

ok() { echo "ok - $1"; }
fail() { echo "FAIL - $1"; fails=$((fails + 1)); }

allowed() {
    if AMUX_AGENT_DIRS=$2 amux_agent_allowed "$3"; then ok "$1"; else fail "$1: $3 refused with AMUX_AGENT_DIRS=$2"; fi
}
refused() {
    if AMUX_AGENT_DIRS=$2 amux_agent_allowed "$3"; then fail "$1: $3 allowed with AMUX_AGENT_DIRS=$2"; else ok "$1"; fi
}

unset AMUX_AGENT_DIRS
if amux_agent_allowed "$tmp/other"; then ok "unset allows anywhere"; else fail "unset allows anywhere"; fi

allowed "empty allows anywhere" "" "$tmp/other"
allowed "the root itself" "$tmp/work" "$tmp/work"
allowed "a dir under the root" "$tmp/work" "$tmp/work/repo/sub"
allowed "a trailing slash on the root" "$tmp/work/" "$tmp/work/repo"
allowed "any entry of the list" "$tmp/other:$tmp/work" "$tmp/work/repo"
allowed "a symlink into the root" "$tmp/work" "$tmp/link"
HOME="$tmp/home" allowed "a leading ~ on the root" "~/code" "$tmp/home/code"
refused "a dir outside the root" "$tmp/work" "$tmp/other"
refused "a sibling sharing the prefix" "$tmp/work" "$tmp/workshop"
refused "the root's parent" "$tmp/work" "$tmp"

if ((fails)); then echo "$fails failed"; exit 1; fi
echo "all passed"
