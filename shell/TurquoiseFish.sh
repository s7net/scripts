#!/usr/bin/env bash
set -e
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "     Fish + Starship Installer"
echo "     Theme: Rainbow (White / Turquoise / Gray)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
# Root check
if [ "$EUID" -eq 0 ]; then
    USER_HOME="/root"
    USER_NAME="root"
else
    USER_HOME="$HOME"
    USER_NAME="$(whoami)"
fi
echo
echo "📦 Installing Fish..."
if command -v apt >/dev/null 2>&1; then
    apt update
    apt install -y fish curl
elif command -v dnf >/dev/null 2>&1; then
    dnf install -y fish curl
elif command -v yum >/dev/null 2>&1; then
    yum install -y fish curl
elif command -v pacman >/dev/null 2>&1; then
    pacman -Sy --noconfirm fish curl
else
    echo "Unsupported package manager."
    exit 1
fi
echo
echo "⭐ Installing Starship..."
curl -sS https://starship.rs/install.sh | sh -s -- -y
mkdir -p "$USER_HOME/.config/fish"
cat > "$USER_HOME/.config/fish/config.fish" <<'EOF'
starship init fish | source
EOF
mkdir -p "$USER_HOME/.config"
cat > "$USER_HOME/.config/starship.toml" <<'EOF'
"$schema" = 'https://starship.rs/config-schema.json'

format = """
[](color_orange)\
$os\
$username\
[](bg:color_yellow fg:color_orange)\
$directory\
[](fg:color_yellow bg:color_aqua)\
$git_branch\
$git_status\
[](fg:color_aqua bg:color_blue)\
$c\
$cpp\
$rust\
$golang\
$nodejs\
$bun\
$php\
$java\
$kotlin\
$haskell\
$python\
[](fg:color_blue bg:color_bg3)\
$docker_context\
$conda\
$pixi\
[](fg:color_bg3 bg:color_bg1)\
$time\
[ ](fg:color_bg1)\
$line_break$character"""

palette = 'wtg_theme'

# White / Turquoise / Gray palette
[palettes.wtg_theme]
color_fg0    = '#ffffff'  # white text
color_bg1    = '#2e2e2e'  # dark gray (time segment)
color_bg3    = '#4a4a4a'  # medium gray (docker/conda segment)
color_blue   = '#3d3d3d'  # gray (language segment)
color_aqua   = '#00d7c3'  # turquoise (git segment)
color_green  = '#00d7c3'  # turquoise
color_orange = '#1fb8ab'  # deep turquoise (os/user segment)
color_purple = '#6e6e6e'  # gray
color_red    = '#b5b5b5'  # light gray (git status - kept subtle)
color_yellow = '#b5b5b5'  # light gray (directory segment)

[os]
disabled = false
style = "bg:color_orange fg:color_fg0"

[os.symbols]
Windows = "󰍲"
Ubuntu = "󰕈"
SUSE = ""
Raspbian = "󰐿"
Mint = "󰣭"
Macos = "󰀵"
Manjaro = ""
Linux = "󰌽"
Gentoo = "󰣨"
Fedora = "󰣛"
Alpine = ""
Amazon = ""
Android = ""
Arch = "󰣇"
Artix = "󰣇"
EndeavourOS = ""
CentOS = ""
Debian = "󰣚"
Redhat = "󱄛"
RedHatEnterprise = "󱄛"

[username]
show_always = true
style_user = "bg:color_orange fg:color_fg0"
style_root = "bg:color_orange fg:color_fg0"
format = '[ $user ]($style)'

[directory]
style = "fg:color_fg0 bg:color_yellow"
format = "[ $path ]($style)"
truncation_length = 3
truncation_symbol = "…/"

[directory.substitutions]
"Documents" = "󰈙 "
"Downloads" = " "
"Music" = " "
"Pictures" = " "

[git_branch]
symbol = ""
style = "bg:color_aqua"
format = '[[ $symbol $branch ](fg:color_fg0 bg:color_aqua)]($style)'

[git_status]
style = "bg:color_aqua"
format = '[[($all_status$ahead_behind )](fg:color_fg0 bg:color_aqua)]($style)'

[nodejs]
symbol = ""
style = "bg:color_blue"
format = '[[ $symbol ($version) ](fg:color_fg0 bg:color_blue)]($style)'

[rust]
symbol = ""
style = "bg:color_blue"
format = '[[ $symbol ($version) ](fg:color_fg0 bg:color_blue)]($style)'

[golang]
symbol = ""
style = "bg:color_blue"
format = '[[ $symbol ($version) ](fg:color_fg0 bg:color_blue)]($style)'

[php]
symbol = ""
style = "bg:color_blue"
format = '[[ $symbol ($version) ](fg:color_fg0 bg:color_blue)]($style)'

[python]
symbol = ""
style = "bg:color_blue"
format = '[[ $symbol ($version) ](fg:color_fg0 bg:color_blue)]($style)'

[docker_context]
symbol = ""
style = "bg:color_bg3"
format = '[[ $symbol $context ](fg:#ffffff bg:color_bg3)]($style)'

[time]
disabled = false
time_format = "%R"
style = "bg:color_bg1"
format = '[[  $time ](fg:color_fg0 bg:color_bg1)]($style)'

[character]
success_symbol = "[❯](bold color_aqua)"
error_symbol = "[❯](bold color_red)"
vimcmd_symbol = "[❮](bold color_aqua)"

[package]
disabled = true
[kubernetes]
disabled = true
[aws]
disabled = true
[gcloud]
disabled = true
EOF
echo
read -rp "Change default shell to Fish? (Y/n): " ans
if [[ ! "$ans" =~ ^[Nn]$ ]]; then
    FISH_PATH=$(command -v fish)
    if ! grep -q "$FISH_PATH" /etc/shells; then
        echo "$FISH_PATH" >> /etc/shells
    fi
    chsh -s "$FISH_PATH" "$USER_NAME" || true
fi
echo
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo " Installation Complete!"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo
echo "Restart your SSH session or run:"
echo
echo "    exec fish"
echo
echo "(Requires a Nerd Font in your terminal for the icons/powerline glyphs to render correctly)"
echo
