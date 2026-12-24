#!/bin/sh
# A disposable Wayland desktop without a monitor: sway, PipeWire and the screen
# sharing portal, set to pick the only screen instead of asking someone.
# usage: wayland.sh COMMAND...
export XDG_RUNTIME_DIR=$(mktemp -d) HOME=$(mktemp -d) XDG_CURRENT_DESKTOP=sway XDG_SESSION_TYPE=wayland
export WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman
chmod 700 "$XDG_RUNTIME_DIR"
mkdir -p "$HOME/.config/xdg-desktop-portal-wlr" "$HOME/.config/xdg-desktop-portal"
printf '[screencast]\nchooser_type=none\noutput_name=HEADLESS-1\nmax_fps=60\n' > "$HOME/.config/xdg-desktop-portal-wlr/config"
printf '[preferred]\ndefault=wlr\n' > "$HOME/.config/xdg-desktop-portal/portals.conf"
printf 'output HEADLESS-1 resolution 1280x800 position 0,0\nxwayland disable\ndefault_border none\n' > "$HOME/sway"
export RUN="$*"
exec dbus-run-session -- sh -c '
  sway -c "$HOME/sway" > /tmp/sway.log 2>&1 &
  for i in $(seq 50); do s=$(ls "$XDG_RUNTIME_DIR" | grep -m1 "^wayland-[0-9]*$") && break; sleep 0.1; done
  [ -n "$s" ] || { cat /tmp/sway.log; exit 1; }
  export WAYLAND_DISPLAY=$s SWAYSOCK=$(ls "$XDG_RUNTIME_DIR"/sway-ipc.* | head -1); unset DISPLAY
  dbus-update-activation-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_RUNTIME_DIR HOME SWAYSOCK
  pipewire > /tmp/pipewire.log 2>&1 & sleep 0.5
  wireplumber > /tmp/wireplumber.log 2>&1 & sleep 1
  sh -c "$RUN"; r=$?
  swaymsg exit > /dev/null 2>&1; exit $r'
