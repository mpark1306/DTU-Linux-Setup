#!/usr/bin/env bash
###############################################################################
# sync-homedir.sh – kopierer Desktop, Documents og Pictures til netværksdrevet
#
# Udrulles til /usr/local/bin af setup-sync-homedir.sh og køres som brugeren af
# sync-homedir.timer. Det her er den eneste udgave: der har været tre, og den
# med fejlhåndtering var ikke den, der blev udrullet.
#
# Kun én vej, fra maskinen til drevet. En fil, der er nyere på drevet, bliver
# ikke overskrevet (rsync --update), og intet slettes på drevet.
#
# Exitkode: 0 når alt er kopieret, eller der ikke er noget drev. 1 når noget
# fejlede. Den er det eneste, systemd og RepairBooth kan se.
# Log: ~/.local/share/sync-homedir.log
###############################################################################
# Bevidst uden -e: fejler én mappe, skal de andre stadig kopieres. En genvej på
# skrivebordet stoppede Documents og Pictures fra 19/8 til 10/12 2026.
set -uo pipefail

DRIVES_CONF="${DTU_DRIVES_CONF:-/etc/dtu-setup/drives.conf}"
conf_value() { sed -n "s/^$1=//p" "$DRIVES_CONF" 2>/dev/null | head -1; }

if [[ -f "$DRIVES_CONF" ]]; then
  MOUNT_POINT="$(conf_value MOUNT_POINT)"
  REMOTE_BASE="$(conf_value REMOTE_BASE | sed "s|\${USER}|${USER}|g; s|\$USER|${USER}|g")"
  OWNER="$(conf_value USERNAME)"
elif [[ "${DTU_DEPARTMENT:-sustain}" == "ait" ]]; then
  MOUNT_POINT="/mnt/Mdrev"; REMOTE_BASE="/mnt/Mdrev"; OWNER=""
else
  MOUNT_POINT="/mnt/Qdrev"; REMOTE_BASE="/mnt/Qdrev/Personal/${USER}"; OWNER=""
fi

LOG="${HOME}/.local/share/sync-homedir.log"
LOG_MAX=$((5 * 1024 * 1024))
mkdir -p "$(dirname "$LOG")"
if [[ -f "$LOG" ]] && (( $(stat -c %s "$LOG") > LOG_MAX )); then
  tail -c 500000 "$LOG" > "${LOG}.tmp" && mv -f "${LOG}.tmp" "$LOG"
fi
log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

if [[ -z "$MOUNT_POINT" || -z "$REMOTE_BASE" ]]; then
  log "MOUNT_POINT or REMOTE_BASE is missing in ${DRIVES_CONF}. Nothing copied."
  exit 1
fi

# Drevet er monteret som den bruger, der står i drives.conf, og REMOTE_BASE er
# den brugers mappe. Andre på maskinen må ikke få deres filer lagt derind.
if [[ -n "$OWNER" && "${OWNER,,}" != "${USER,,}" ]]; then
  log "The network drives on this machine belong to ${OWNER}, not ${USER}. Skipping."
  exit 0
fi

if ! mountpoint -q "$MOUNT_POINT" 2>/dev/null; then
  log "Drive not available (${MOUNT_POINT}), skipping."
  exit 0
fi

# En armet automount er også et mountpoint. Her udløses den, præcis én gang:
# er adgangskoden forkert, er hver adgang et login-forsøg, og for mange spærrer
# brugerens AD-konto.
if ! stat "${MOUNT_POINT}/." >/dev/null 2>&1; then
  log "FAIL ${MOUNT_POINT} could not be opened. Wrong or expired password? Nothing copied."
  exit 1
fi

ERRORS=0
for DIR in Desktop Documents Pictures; do
  [[ -d "${HOME}/${DIR}" ]] || continue
  # -rt og ikke -a: drevet tager ikke imod symlinks, ejere eller rettigheder.
  # nonreg0 holder de oversprungne symlinks ude af loggen.
  mkdir -p "${REMOTE_BASE}/${DIR}" 2>> "$LOG" \
    && rsync -rt --update --info=nonreg0 "${HOME}/${DIR}/" "${REMOTE_BASE}/${DIR}/" >> "$LOG" 2>&1
  RC=$?
  # 24: en fil forsvandt undervejs. Det sker, når nogen arbejder i mappen.
  if (( RC != 0 && RC != 24 )); then
    log "FAIL ${DIR} (exit ${RC})"
    ERRORS=$((ERRORS + 1))
  fi
done

if (( ERRORS > 0 )); then
  log "Sync finished for ${USER} with errors in ${ERRORS} folder(s)."
  exit 1
fi
log "Sync finished for ${USER}."
exit 0
