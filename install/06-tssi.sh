#!/usr/bin/env bash

# tssi is optional, tmux.conf falls back to the nvim picker without it
TSSI_VERSION=""
TSSI_SHA256=""
TSSI_BASE_URL="${TSSI_BASE_URL:-https://github.com/Noino/tmux-session-swapper-improved/releases/download}"

src_dir="${src_dir:-$(cd "$(dirname "$0")/.." && pwd)}"

mkdir -p ~/.local/bin
ln -sfn "$src_dir/tmux/agent-state" ~/.local/bin/agent-state
mkdir -p ~/.config/opencode/plugin
ln -sfn "$src_dir/tmux/opencode/agent-state.js" ~/.config/opencode/plugin/agent-state.js

if [[ -z $TSSI_VERSION ]]; then
    echo "tssi: no release pinned yet; build it: zig build -Doptimize=ReleaseSafe --prefix ~/.local"
    exit 0
fi

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

url="$TSSI_BASE_URL/$TSSI_VERSION/tssi-x86_64-linux"
if ! curl -fsSL -o "$tmp" "$url"; then
    echo "tssi: download of $url failed, nothing installed" >&2
    exit 1
fi
if ! echo "$TSSI_SHA256  $tmp" | sha256sum -c --status; then
    echo "tssi: $url does not match TSSI_SHA256, nothing installed" >&2
    exit 1
fi
install -m755 "$tmp" ~/.local/bin/tssi
echo "tssi: installed $TSSI_VERSION to ~/.local/bin/tssi"
