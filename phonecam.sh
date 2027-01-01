#!/usr/bin/env bash
# Usage: ./phonecam.sh <code> <iphone-ip>   (Wi-Fi)
#        ./phonecam.sh <code> usb           (cable)
# Optional: DEVICE=/dev/video10 SIZE=1920:1080
set -euo pipefail

if [[ $# -ne 2 ]]; then sed -n '2,4p' "$0"; exit 1; fi
code=$1 host=$2
device=${DEVICE:-/dev/video10}
size=${SIZE:-1280:720}

[[ -e $device ]] || {
  echo "$device is missing. Run:" >&2
  echo '  sudo modprobe v4l2loopback video_nr=10 exclusive_caps=1 card_label="Phone"' >&2
  exit 1
}

if [[ $host == usb ]]; then
  command -v iproxy >/dev/null || { echo "Install it: sudo pacman -S libusbmuxd usbmuxd" >&2; exit 1; }
  iproxy 8080:8080 >/dev/null &
  proxy=$!
  trap 'kill $proxy 2>/dev/null || true' EXIT
  sleep 1
  host=127.0.0.1
fi

echo "Streaming to $device, press Ctrl+C to stop"
ffmpeg -hide_banner -loglevel error \
  -fflags nobuffer -probesize 500000 -use_wallclock_as_timestamps 1 \
  -f mpjpeg -i "http://$host:8080/$code" \
  -vf "scale=$size:force_original_aspect_ratio=decrease,pad=$size:(ow-iw)/2:(oh-ih)/2,setsar=1,format=yuv420p" \
  -fps_mode passthrough -threads 1 -enc_time_base 1:1000 ${FFMPEG_OUT:--f v4l2} "$device"
