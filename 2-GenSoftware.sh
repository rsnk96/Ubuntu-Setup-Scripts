#!/bin/bash

set -e

# Detect if running in CI environment (GitHub Actions, etc.)
is_ci() {
  [[ -n "$CI" ]] || [[ -n "$GITHUB_ACTIONS" ]] || [[ -n "$RUNNER_OS" ]] || [[ -n "$CIINSTALL" ]]
}

execute() {
  echo "$ $*"
  OUTPUT=$($@ 2>&1)
  if [ $? -ne 0 ]; then
    echo "$OUTPUT"
    echo ""
    echo "Failed to Execute $*" >&2
    exit 1
  fi
}

# Get the OS LTS version (24.04 or 26.04)
get_os_lts_version() {
  if [[ $(
    . /etc/os-release
    echo $ID
  ) == "ubuntu" ]]; then
    version_id=$(
      . /etc/os-release
      echo $VERSION_ID
    )
    # Only support LTS releases: 24.04 and 26.04
    if [[ ${version_id} == "24.04" || ${version_id} == "26.04" ]]; then
      echo ${version_id}
    else
      echo "Unsupported Ubuntu version: ${version_id}. This script supports Ubuntu 24.04 and 26.04 LTS only." >&2
      exit 1
    fi
  else
    # For unofficial ubuntu flavours, check codename
    ubuntu_codename=$(
      . /etc/os-release
      echo $UBUNTU_CODENAME
    )
    version_id=$(
      . /etc/os-release
      echo $VERSION_ID
    )
    if [[ ${ubuntu_codename} == "noble" ]] || [[ ${version_id} == "24.04" ]]; then
      echo "24.04"
    elif [[ ${version_id} == "26.04" ]]; then
      echo "26.04"
    else
      echo "Unsupported Ubuntu version: ${version_id} (codename: ${ubuntu_codename}). This script supports Ubuntu 24.04 and 26.04 LTS only." >&2
      exit 1
    fi
  fi
}

OS_VERSION=$(get_os_lts_version)

# Skip desktop environment tweaks in CI (no GUI)
if ! is_ci; then
  if [[ $XDG_CURRENT_DESKTOP = *"GNOME"* ]]; then
    execute sudo apt install gnome-tweaks gnome-shell-extensions gnome-remote-desktop -y
  elif [[ $XDG_CURRENT_DESKTOP = *"MATE"* ]]; then
    execute sudo apt install mate-tweak -y
  fi
fi

# Install VS Code and Cursor IDEs
# Check and install VS Code
if [ -x "$(command -v code)" ]; then
  echo "VS Code already installed, skipping it"
else
  echo "Installing VS Code..."
  curl -fsSL https://packages.microsoft.com/keys/microsoft.asc | sudo gpg --dearmor -o /usr/share/keyrings/microsoft.gpg
  echo "deb [arch=amd64 signed-by=/usr/share/keyrings/microsoft.gpg] https://packages.microsoft.com/repos/vscode stable main" | sudo tee /etc/apt/sources.list.d/vscode.list >/dev/null
  execute sudo apt update
  execute sudo apt install code -y
fi

# Check and install Cursor
if [ -x "$(command -v cursor)" ]; then
  echo "Cursor already installed, skipping it"
else
  echo "Installing Cursor..."
  # Add Cursor's GPG key
  curl -fsSL https://downloads.cursor.com/keys/anysphere.asc | gpg --dearmor | sudo tee /etc/apt/keyrings/cursor.gpg >/dev/null

  # Add the Cursor repository
  echo "deb [arch=amd64,arm64 signed-by=/etc/apt/keyrings/cursor.gpg] https://downloads.cursor.com/aptrepo stable main" | sudo tee /etc/apt/sources.list.d/cursor.list >/dev/null

  # Update and install
  sudo apt update
  sudo apt install cursor
fi

### General Software from now on ###

### CI-Compatible Tools (work in both CI and desktop environments) ###

# Google Chrome browser (can run headless in CI)
if [ -x "$(command -v google-chrome-stable)" ]; then
  echo "Google Chrome already installed, skipping it"
else
  echo "Installing Google Chrome..."
  curl -fsSL https://dl.google.com/linux/linux_signing_key.pub | sudo gpg --dearmor -o /usr/share/keyrings/google-chrome.gpg
  echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] http://dl.google.com/linux/chrome/deb/ stable main" | sudo tee /etc/apt/sources.list.d/google-chrome.list >/dev/null
  execute sudo apt update
  execute sudo apt install google-chrome-stable -y
fi

### GUI-Only Tools (skip in CI environments) ###
if ! is_ci; then
  # Install Brave browser
  sudo curl -fsSLo /usr/share/keyrings/brave-browser-archive-keyring.gpg https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg
  sudo curl -fsSLo /etc/apt/sources.list.d/brave-browser-release.sources https://brave-browser-apt-release.s3.brave.com/brave-browser.sources
  execute sudo apt update
  execute sudo apt install brave-browser -y

  # System monitoring tools
  execute sudo apt install lm-sensors psensor -y

  # Flameshot - screenshot tool with annotation
  execute sudo apt install flameshot -y

  # GNOME/Wayland support: native Wayland mode, portal permission, Print and Super+Shift+S,
  # and no shutter flash or sound on capture
  if [[ "${XDG_CURRENT_DESKTOP:-}" == *GNOME* ]] && [[ "${XDG_SESSION_TYPE:-}" == "wayland" ]]; then
    mkdir -p "$HOME/.local/share/applications"
    if [[ -f /usr/share/applications/org.flameshot.Flameshot.desktop ]]; then
      sed 's|^Exec=|Exec=env QT_QPA_PLATFORM=wayland |' /usr/share/applications/org.flameshot.Flameshot.desktop > "$HOME/.local/share/applications/org.flameshot.Flameshot.desktop"
    elif [[ -f ./config_files/org.flameshot.Flameshot.desktop ]]; then
      cp ./config_files/org.flameshot.Flameshot.desktop "$HOME/.local/share/applications/org.flameshot.Flameshot.desktop"
    fi

    # Pre-grant the GNOME screenshot portal permission (works around the denied/unasked state)
    if command -v dbus-send >/dev/null 2>&1; then
      dbus-send --session --print-reply=literal --dest=org.freedesktop.impl.portal.PermissionStore /org/freedesktop/impl/portal/PermissionStore org.freedesktop.impl.portal.PermissionStore.SetPermission string:'screenshot' boolean:true string:'screenshot' string:'org.flameshot.Flameshot' array:string:'yes' >/dev/null 2>&1 || true
    fi

    # Add GNOME custom shortcuts: Super+Shift+S and Print -> Flameshot, Super+E -> file manager. Print's built-in
    # binding (the GNOME screenshot UI, which flashes and plays a sound) is cleared so the
    # two don't collide. Everything goes through dconf: once Anaconda is first on PATH,
    # its gsettings has no dconf module and writes to a keyfile that GNOME never reads.
    if command -v dconf >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
      python3 - <<'PYINNER'
import re
import subprocess


def run(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True)
        return r.stdout.strip(), r.returncode
    except FileNotFoundError:
        return "", 127


list_path = "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings"
base = "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings"
command = "'sh -c -- \"QT_QPA_PLATFORM=wayland flameshot gui\"'"


def ensure_shortcut(name, binding):
    out, _ = run(["dconf", "read", list_path])
    paths = re.findall(r"'([^']+)'", out or "[]")

    target = None
    for p in paths:
        existing, _ = run(["dconf", "read", p + "binding"])
        if existing == f"'{binding}'":
            target = p
            break

    if target is None:
        used = set()
        for p in paths:
            match = re.search(r"/custom(\d+)/$", p)
            if match:
                used.add(int(match.group(1)))
        index = 0
        while index in used:
            index += 1
        target = f"{base}/custom{index}/"
        paths.append(target)
        run(["dconf", "write", list_path, "[" + ", ".join(f"'{p}'" for p in paths) + "]"])

    run(["dconf", "write", target + "name", f"'{name}'"])
    run(["dconf", "write", target + "command", command])
    run(["dconf", "write", target + "binding", f"'{binding}'"])


ensure_shortcut("Flameshot", "<Super><Shift>s")
ensure_shortcut("Flameshot (Print)", "Print")
run(["dconf", "write", "/org/gnome/shell/keybindings/show-screenshot-ui", "@as []"])
run(["dconf", "write", "/org/gnome/settings-daemon/plugins/media-keys/home", "['<Super>e']"])
PYINNER

      # Silence the shutter sound. GNOME plays screen-capture.oga from the sound theme on every
      # portal screenshot. A theme with a screen-capture.disabled marker mutes only that event
      # and inherits Yaru for the rest.
      sound_theme="$HOME/.local/share/sounds/__custom"
      mkdir -p "$sound_theme/stereo"
      touch "$sound_theme/screen-capture.disabled" "$sound_theme/stereo/screen-capture.disabled"
      printf '[Sound Theme]\nName=__custom\nInherits=Yaru,freedesktop\nDirectories=stereo\n\n[stereo]\nOutputProfile=stereo\n' > "$sound_theme/index.theme"
      touch "$HOME/.local/share/sounds"
      dconf write /org/gnome/desktop/sound/theme-name "'__custom'"

      # Drop the shutter flash. The portal calls org.gnome.Shell.Screenshot with flash=true and
      # the Shell has no setting for it, so a tiny extension forces it to false. Shell only
      # discovers new extensions at login, so enable it in dconf rather than gnome-extensions.
      # Ubuntu's own extensions come from the session mode, not this key, so appending is safe.
      ext_dir="$HOME/.local/share/gnome-shell/extensions/screenshot-noflash@local"
      mkdir -p "$ext_dir"
      cp ./config_files/screenshot-noflash@local/metadata.json ./config_files/screenshot-noflash@local/extension.js "$ext_dir/"
      python3 - <<'PYINNER'
import re
import subprocess

uuid = "screenshot-noflash@local"
key = "/org/gnome/shell/enabled-extensions"
out = subprocess.run(["dconf", "read", key], capture_output=True, text=True).stdout.strip()
uuids = re.findall(r"'([^']+)'", out)
if uuid not in uuids:
    uuids.append(uuid)
    subprocess.run(["dconf", "write", key, "[" + ", ".join(f"'{u}'" for u in uuids) + "]"])
PYINNER
    fi

    # Remote desktop: GNOME Remote Desktop shares this Wayland session over RDP (port 3389,
    # or the next free one). It refuses every client until credentials are set, and the
    # password is yours to choose: grdctl rdp set-credentials <username> <password>
    grd_dir="$HOME/.local/share/gnome-remote-desktop"
    mkdir -p "$grd_dir"
    if [[ ! -f "$grd_dir/tls.key" ]]; then
      openssl req -new -newkey rsa:4096 -days 3650 -nodes -x509 -subj "/CN=$(hostname)" -keyout "$grd_dir/tls.key" -out "$grd_dir/tls.crt"
      chmod 600 "$grd_dir/tls.key"
    fi
    grdctl rdp set-tls-cert "$grd_dir/tls.crt"
    grdctl rdp set-tls-key "$grd_dir/tls.key"
    grdctl rdp disable-view-only
    grdctl rdp enable
    systemctl --user enable --now gnome-remote-desktop.service
  fi

  # Disk management
  execute sudo apt install gparted -y

  # Grub customization and image editor
  # Add PPA for grub-customizer (not available in default repos)
  execute sudo add-apt-repository ppa:danielrichter2007/grub-customizer -y
  execute sudo apt update
  execute sudo apt install grub-customizer gimp -y

  # Media player and VPN, as snaps
  sudo snap install vlc
  sudo snap install surfshark

  # Stremio from Flathub
  execute sudo apt install flatpak -y
  sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
  sudo flatpak install -y flathub com.stremio.Stremio

  # Remote desktop client
  sudo snap install remmina
fi

### GitHub and GitLab CLIs
if [ -x "$(command -v gh)" ]; then
  echo "GitHub CLI already installed, skipping it"
else
  execute sudo apt-get install gh -y
fi

if [ -x "$(command -v glab)" ]; then
  echo "GitLab CLI already installed, skipping it"
else
  # Ubuntu's glab package lags the release used day to day. Take the latest .deb.
  glab_deb_url="$(
    curl -fsSL "https://gitlab.com/api/v4/projects/gitlab-org%2Fcli/releases/permalink/latest" |
      python3 -c 'import json,sys; rel=json.load(sys.stdin); print(next(a["direct_asset_url"] for a in rel["assets"]["links"] if a["name"].endswith("_linux_amd64.deb")))'
  )"
  curl -fsSL "$glab_deb_url" -o /tmp/glab.deb
  sudo dpkg -i /tmp/glab.deb
  rm -f /tmp/glab.deb
fi

### AWS CLI and Session Manager plugin
if [ -x "$(command -v aws)" ]; then
  echo "AWS CLI already installed, skipping it"
else
  curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "awscliv2.zip"
  unzip -q awscliv2.zip
  sudo ./aws/install
  rm -rf ./aws awscliv2.zip
fi

if [ -x "$(command -v session-manager-plugin)" ]; then
  echo "AWS Session Manager plugin already installed, skipping it"
else
  curl -fsSL "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_64bit/session-manager-plugin.deb" -o /tmp/session-manager-plugin.deb
  sudo dpkg -i /tmp/session-manager-plugin.deb
  rm -f /tmp/session-manager-plugin.deb
fi

### dltop, herdr, and the xhisper fork
if [ -x "$(command -v dltop)" ]; then
  echo "dltop already installed, skipping it"
else
  execute sudo apt-get install pipx -y
  pipx install dltop
  pipx ensurepath
fi

if [ -x "$(command -v herdr)" ]; then
  echo "herdr already installed, skipping it"
else
  curl -fsSL https://herdr.dev/install.sh | sh
fi

if [ -x "$(command -v xhisper)" ]; then
  echo "xhisper already installed, skipping it"
else
  # The pipewire tools package is named pipewire-bin or pipewire-utils depending on the release.
  pipewire_tools=pipewire-bin
  if apt-cache show pipewire-utils >/dev/null 2>&1; then pipewire_tools=pipewire-utils; fi
  execute sudo apt-get install -y build-essential pipewire "$pipewire_tools" jq ffmpeg wl-clipboard python3-gi gir1.2-gtk-3.0 bc
  xhisper_src="$(mktemp -d)"
  # This branch is the fork actually in use. abszar/main does not carry the conda and X11 fixes.
  git clone --depth 1 --branch fix/conda-env-and-clipboard-detection https://github.com/rsnk96/xhisper-ubuntu-linux.git "$xhisper_src"
  make -C "$xhisper_src"
  sudo make -C "$xhisper_src" install
  rm -rf "$xhisper_src"
  sudo usermod -aG input "$USER"
  echo 'KERNEL=="uinput", GROUP="input", MODE="0660"' | sudo tee /etc/udev/rules.d/99-uinput.rules >/dev/null
  sudo udevadm control --reload-rules || true
  if [[ -e /dev/uinput ]]; then
    sudo udevadm trigger /dev/uinput || true
  fi
fi

if [[ ! -n $CIINSTALL ]]; then
  echo ""
  echo "Note: If you were added to the docker or input group, please log out and log back in for changes to take effect."
fi

echo "Script finished"
