#!/usr/bin/env bash
# Installs PhoneCam on Arch-based Linux (CachyOS, EndeavourOS, Arch).
#   ./install.sh               install or update
#   ./install.sh --autostart   also start in the tray when you log in
#   ./install.sh --uninstall   remove the app (system packages stay)
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
app=${XDG_DATA_HOME:-$HOME/.local/share}/phonecam
bin=$HOME/.local/bin
entry=${XDG_DATA_HOME:-$HOME/.local/share}/applications/phonecam.desktop
autostart=${XDG_CONFIG_HOME:-$HOME/.config}/autostart/phonecam.desktop

if [[ ${1:-} == --uninstall ]]; then
  rm -rf "$app"
  rm -f "$bin/phonecam" "$entry" "$autostart"
  echo "PhoneCam is removed."
  exit 0
fi
if [[ $EUID -eq 0 ]]; then
  echo "Run this as yourself, without sudo. It asks for your password when needed." >&2
  exit 1
fi

if command -v pacman >/dev/null; then
  packages=(ffmpeg python python-pyqt6 usbmuxd libusbmuxd libpulse v4l-utils)
  if ! modinfo v4l2loopback >/dev/null 2>&1; then
    kernel=$(cat "/usr/lib/modules/$(uname -r)/pkgbase" 2>/dev/null || echo linux)
    packages+=(v4l2loopback-dkms "$kernel-headers")
  fi
  missing=()
  for package in "${packages[@]}"; do pacman -Qq "$package" >/dev/null 2>&1 || missing+=("$package"); done
  if ((${#missing[@]})); then
    echo "Installing: ${missing[*]}"
    sudo pacman -S --needed "${missing[@]}"
  fi
else
  echo "No pacman here. Make sure ffmpeg, PyQt6, iproxy, pactl, pacat and v4l2loopback are installed."
fi

# Create the virtual camera now and at every start, unless you already set that up.
if ! grep -qsrE '^\s*options\s+v4l2loopback' /etc/modprobe.d; then
  echo 'options v4l2loopback video_nr=10 exclusive_caps=1 card_label="Phone"' | sudo tee /etc/modprobe.d/v4l2loopback.conf >/dev/null
fi
if ! grep -qsrE '^\s*v4l2loopback' /etc/modules-load.d; then
  echo v4l2loopback | sudo tee /etc/modules-load.d/v4l2loopback.conf >/dev/null
fi
if [[ ! -d /sys/module/v4l2loopback ]]; then
  sudo modprobe v4l2loopback || echo "The virtual camera didn't load. Restart your PC and try again." >&2
fi

mkdir -p "$app" "$bin" "$(dirname "$entry")"
install -m 755 "$here/phonecam" "$app/phonecam"
install -m 644 "$here/engine.py" "$here/gui.py" "$here/phonecam.png" "$here/waiting.png" "$app/"
ln -sf "$app/phonecam" "$bin/phonecam"

write_entry() {
  cat >"$1" <<END
[Desktop Entry]
Type=Application
Name=PhoneCam
Comment=Use your iPhone as webcam and microphone
Exec="$app/phonecam"$2
Icon=$app/phonecam.png
Terminal=false
Categories=AudioVideo;Video;
StartupWMClass=phonecam
END
}
write_entry "$entry" ""
if [[ ${1:-} == --autostart ]]; then
  mkdir -p "$(dirname "$autostart")"
  write_entry "$autostart" " --hidden"
fi

echo
echo "PhoneCam is installed. Open it from your app launcher, or run:"
if [[ :$PATH: == *":$bin:"* ]]; then echo "  phonecam"; else echo "  $bin/phonecam"; fi
