#!/bin/sh
# /etc/profile.d/sync-homedir-login.sh – starter synkroniseringen ved login
#
# Bliver sourcet af login-shellen (sh, ikke bash). Derfor en subshell, så intet
# lækker ud, og --no-block overalt: "systemctl start" på en oneshot venter
# ellers, til hele kopieringen er færdig, og brugeren venter med.
if [ -n "${USER:-}" ] && [ "$USER" != "root" ] && command -v systemctl >/dev/null 2>&1; then
  (
    src=/etc/skel/.config/systemd/user
    dst="$HOME/.config/systemd/user"
    changed=0
    # Skel kopieres kun, når kontoen oprettes, så en rettet timer nåede aldrig
    # de brugere, der var der i forvejen. Kun konti, der har filerne, får dem.
    for f in sync-homedir.service sync-homedir.timer; do
      if [ -f "$dst/$f" ] && [ -r "$src/$f" ] && ! cmp -s "$src/$f" "$dst/$f"; then
        cp "$src/$f" "$dst/$f" && changed=1
      fi
    done
    systemctl --user daemon-reload
    systemctl --user enable --now --no-block sync-homedir.timer
    if [ "$changed" -eq 1 ]; then
      systemctl --user restart --no-block sync-homedir.timer
    fi
    systemctl --user start --no-block sync-homedir.service
  ) >/dev/null 2>&1 || true
fi
