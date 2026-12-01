#!/usr/bin/env bash
# Shows the binds from hyprland.lua in the DMS launcher. hyprctl binds only knows them as lua function ids.

config_dir=${XDG_CONFIG_HOME:-$HOME/.config}/hypr

list_binds() {
    perl -0777 -ne '
        my $call = qr/(\((?:[^()"\[]++|"(?:[^"\\]|\\.)*+"|\[\[.*?\]\]|\[|(?-1))*\))/s;
        while (/hl\.bind$call([^\n]*)/g) {
            my ($args, $tail) = (substr($1, 1, -1), $2);
            $args =~ /^\s*"([^"]*)"(\s*\.\.[^,]+)?\s*,\s*(.*)$/s or next;
            my ($key, $loop, $act) = ($1 . ($2 ? "N" : ""), $2, $3);
            my $what;
            if ($act =~ /^function/) {
                ($what) = $act =~ /exec_cmd\("([^"]*)"\)/;
                ($what) = $act =~ /hl\.dsp\.([\w.]+)/ unless defined $what;
            } elsif ($act =~ /^hl\.dsp\.exec_cmd$call/) {
                my $inner = $1;
                $what = "";
                $what .= $1 // $2 while $inner =~ /"((?:[^"\\]|\\.)*)"|\[\[(.*?)\]\]/gs;
                $what =~ s{^/}{};
            } elsif ($act =~ /^hl\.dsp\.([\w.]+)$call/) {
                my ($name, $params) = ($1, substr($2, 1, -1));
                $params =~ s/[{}"]//g;
                $params =~ s/\s*=\s*/=/g;
                $params =~ s/=i\b/$loop =~ m{i \+ 1} ? "=N-1" : "=N"/ge if $loop;
                $params =~ s/\s*,\s*/ /g;
                $params =~ s/^\s+|\s+$//g;
                $what = $params eq "" ? $name : "$name $params";
            } else {
                ($what) = $act =~ /^(\w+)/;
            }
            my ($note) = $tail =~ /--\s*(.*\S)/;
            printf "%s  →  %s%s\n", $key, $what // "?", $note ? "  ($note)" : "";
        }
    ' "$config_dir/hyprland.lua" "$config_dir"/conf.local.d/*.lua 2>/dev/null
}

[[ ${1:-} == --list ]] && { list_binds; exit; }
list_binds | dms dmenu -p "Keybinds" --no-custom --disable-history >/dev/null
