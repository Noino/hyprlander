# Stumbling through my ~first~ second real try at linux desktop

## install

be sure to grab submodules too

```
git clone --recurse-submodules ...
```

Dependencies: yes!
Guess it's relevant to mention that i came from a KDE desktop base
... moved to install.sh, though It's probably not a complete list 🤷‍♂
(i use Arch btw)

Refer to JaKooLit's dotfiles on how to install sddm theme and gtk icons - or just use his stuff, since this is a no options or gui configs and strictly the way i want it

--

Since git cant keep files and then ignore future updates, a base for local confs can be added with

```
git checkout hypr_local_example -- dotconfig/hypr/conf.local.d/
git restore --staged .
```

## memory guard

`mem-guard.service` watches memory so a runaway process can't take the whole session down:

- free RAM under 8%: a notification names the biggest user (`alpha › DEV-1234: vitest uses 19.5 GB`) with Kill / Ignore
- under 8% with swap 90% full, or under 2%: it kills that without asking and says what it killed
- in a tmux pane only the command the agent started is killed, the agent keeps running
- every kernel OOM kill gets a notification too, and Hyprland survives one (`OOMPolicy=continue`)

`journalctl --user -u mem-guard` has the details, tests are in `dotconfig/hypr/scripts/tests/mem-guard.test.sh`.

## Acknowledgments

Sources of inspiration

- https://github.com/Gl00ria/dotfiles
- https://github.com/JaKooLit/Arch-Hyprland
- https://github.com/Axarva/dotfiles-2.0
- https://github.com/fufexan/dotfiles
- https://github.com/end-4/dots-hyprland
- https://github.com/druskus20/eugh
- https://github.com/lauroro/hyprland-dotfiles
- https://github.com/ChrisTitusTech/hyprland-titus
- https://codeberg.org/JustineSmithies/hyprland-dotfiles
- https://github.com/niraj998/dotfiles
- https://github.com/RMackner/RMackner
- https://github.com/rxyhn/tokyo
