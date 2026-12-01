#!/usr/bin/env bash

pkgs=(
    adobe-source-code-pro-fonts
    archlinux-xdg-menu
    bc
    bibata-cursor-theme-bin
    blueman
    bluez
    bluez-utils
    breeze-icons
    brightnessctl
    btop
    cliphist
    curl
    dolphin
    dux-shell
    fastfetch
    fzf
    ghostty
    go
    grim
    gvfs
    gvfs-mtp
    hyprcursor
    hypridle
    hyprland
    hyprpicker
    hyprpolkitagent
    hyprqt6engine
    imagemagick
    jq
    keepassxc
    kvantum
    libnotify
    mousepad
    mpv
    mpv-mpris
    neovim
    network-manager-applet
    noto-fonts
    noto-fonts-emoji
    npm
    nvtop
    nwg-displays
    nwg-look
    otf-font-awesome
    pacman-contrib
    pamixer
    pavucontrol
    pipewire
    pipewire-alsa
    pipewire-audio
    pipewire-pulse
    playerctl
    power-profiles-daemon
    qalculate-gtk
    qt5ct
    qt6-declarative
    qt6-multimedia
    qt6-svg
    ripgrep
    sddm
    slurp
    sof-firmware
    tmux
    tree-sitter-cli
    ttf-droid
    ttf-fantasque-nerd
    ttf-fira-code
    ttf-jetbrains-mono
    ttf-jetbrains-mono-nerd
    ttf-victor-mono
    unzip
    upower
    uwsm
    wget
    wl-clipboard
    wlsunset
    xdg-desktop-portal
    xdg-desktop-portal-gtk
    xdg-desktop-portal-hyprland
    xdg-desktop-portal-kde
    xdg-user-dirs
    xdg-utils
    zen-browser-bin
)

# pacman -T prints only the packages that are not installed yet
mapfile -t missing < <(pacman -T "${pkgs[@]}")
if ((${#missing[@]} == 0)); then
    echo "packages: all installed"
    exit 0
fi

if ! command -v yay &>/dev/null; then
    sudo pacman -S --needed git base-devel || exit 1
    build=$(mktemp -d)
    trap 'rm -rf "$build"' EXIT
    git clone https://aur.archlinux.org/yay-bin.git "$build/yay-bin" || exit 1
    (cd "$build/yay-bin" && makepkg -si) || exit 1
fi

yay -Sq --needed "${missing[@]}"
