#!/usr/bin/env bash
###############################################################################
# DTU Linux Setup – Re-pick Q-Drive/P-Drive target after a network change
#
# DTUSecure WiFi and some VPN profiles cannot route to the Qumulo backend
# used for the direct CIFS mount, while the DFS root is reachable from
# (almost) anywhere. This re-tests reachability and, if the reachable
# target changed since the last run, rewrites the fstab entries and
# remounts — so Q-Drive/P-Drive keep working when moving between wired,
# DTUSecure WiFi and VPN, instead of failing silently.
#
# Invoked by the NetworkManager dispatcher hook installed by
# deploy-drives-autoswitch.sh; safe to run manually as root too.
###############################################################################
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# common.sh læser kun afdelingens profil, når DTU_DEPARTMENT er sat, og det er
# den ikke, når NetworkManager eller menupunktet kalder.
DRIVES_CONF="${DTU_DRIVES_CONF:-/etc/dtu-setup/drives.conf}"
if [[ -z "${DTU_DEPARTMENT:-}" ]]; then
  DTU_DEPARTMENT="$(sed -n 's/^DEPARTMENT=//p' "$DRIVES_CONF" 2>/dev/null | head -1)" || true
fi
export DTU_DEPARTMENT

# I repoet ligger common.sh ved siden af. Installeret ligger scriptet i
# /usr/local/bin og hjælperne i /usr/local/lib/dtu-setup.
if [[ -r "${SCRIPT_DIR}/common.sh" ]]; then
  source "${SCRIPT_DIR}/common.sh"
else
  # shellcheck source=common.sh
  source "${SCRIPT_DIR}/../lib/dtu-setup/common.sh"
fi

LOG="/var/log/dtu-drives-reselect.log"
log() { echo "$(date '+%F %T'): $*" >> "$LOG" 2>/dev/null || true; }

# "Jeg prøvede, og der er stadig intet mål der svarer."
#
# Adskilt fra 0, fordi to kaldere har brug for at kende forskellen:
# dispatcher-hook'en notificerer kun i dette tilfælde frem for ved hvert
# netværksskift, og knappen i notifikationen sagde før "Drevene er forbundet
# igen" hver eneste gang — også når intet var blevet forbundet, fordi
# scriptet afsluttede med 0 uanset hvad.
#
# 75 er EX_TEMPFAIL fra sysexits(3): prøv igen senere. Det er præcis hvad
# det her er — næste netværksskift kører scriptet igen.
EX_NO_TARGET=75

if [[ $EUID -ne 0 ]]; then
  fail "Must run as root."
  exit 1
fi

[[ -f "$DRIVES_CONF" ]] || exit 0

# conf_value NØGLE — værdien, eller tom hvis nøglen ikke står der.
#
# Erstatter `grep -E '^NØGLE=' | cut -d= -f2-`. Med `set -euo pipefail` giver
# en grep uden træffere 1, pipefail løfter det til hele pipen, og en tildeling
# fra en fejlende kommandosubstitution tager scriptet ned. Guarden nedenfor —
# `[[ -n "$USERNAME" ]] || exit 0` — blev derfor aldrig nået: på en maskine
# opsat før USERNAME kom i drives.conf døde scriptet på selve linjen der
# skulle læse den, og hook'en så en exitkode der ikke betød noget.
#
# sed uden træffere afslutter med 0 og skriver ingenting, hvilket er præcis
# den semantik en manglende nøgle skal have.
conf_value() {
  sed -n "s/^$1=//p" "$DRIVES_CONF" 2>/dev/null | head -1
}

DEPARTMENT="$(conf_value DEPARTMENT)"

# ── AIT ─────────────────────────────────────────────────────────────────────
#
# Målskift er Sustain-only: AIT har ét filserver-mål, så der er ikke noget at
# vælge imellem. Men frysningen er ikke Sustain-only, og det var netop på en
# AIT-maskine den blev meldt ind. Scriptet afsluttede her for alt andet end
# sustain, så AIT havde hook'en installeret og fik intet ud af den: kunne
# serveren ikke nås, blev automount'en ved med at være armet, og hver adgang
# til /mnt blokerede.
#
# For AIT er opgaven derfor kun den ene: arm automount'en når serveren svarer,
# og afvæbn den når den ikke gør.
if [[ "$DEPARTMENT" == "ait" ]]; then
  AIT_SERVER="$(conf_value SERVER)"
  AIT_SERVER="${AIT_SERVER:-${SITE_MDRIVE_SERVER:-${SITE_FILE_SERVER:-}}}"
  [[ -n "$AIT_SERVER" ]] || exit 0

  ait_mounts=()
  while IFS= read -r mp; do
    [[ -n "$mp" ]] && ait_mounts+=("$mp")
  done < <(grep -E '^(MOUNT_POINT|O_MOUNT_POINT)=' "$DRIVES_CONF" | cut -d= -f2-)
  [[ ${#ait_mounts[@]} -gt 0 ]] || ait_mounts=(/mnt/Mdrev)

  if cifs_host_up "$AIT_SERVER" 445 3; then
    for mp in "${ait_mounts[@]}"; do
      cifs_automount_active "$mp" || {
        log "${AIT_SERVER} can be reached again; arming automount for ${mp}."
        cifs_start_automount "$mp"
      }
    done
  else
    for mp in "${ait_mounts[@]}"; do
      if cifs_automount_active "$mp"; then
        log "${AIT_SERVER} cannot be reached; disarming automount for ${mp} so the path does not block."
        cifs_stop_automount "$mp"
      fi
    done
    exit "$EX_NO_TARGET"
  fi
  exit 0
fi

[[ "$DEPARTMENT" == "sustain" ]] || exit 0

# ── Sustains M-drev ─────────────────────────────────────────────────────────
#
# Sustain får også et personligt M-drev, og det ligger på en ANDEN server end
# Q- og P-drevet. Derfor kan det ikke følge med i målvalget nedenfor: at
# Qumulo svarer, siger intet om home-serveren, og omvendt.
#
# Indtil nu stod M-drevet slet ikke i drives.conf, og Sustain-grenen rørte
# kun /mnt/Qdrev og /mnt/Personal. /mnt/Mdrev var dermed den ene automount på
# en Sustain-maskine som ingen afvæbnede når serveren ikke kunne nås — altså
# præcis den frysning resten af det her findes for at undgå.
#
# Kører før alt det USERNAME-afhængige med vilje. En maskine opsat før
# USERNAME kom i drives.conf skal stadig kunne få sit M-drev afvæbnet, og
# arm/afvæbn har ikke brug for at vide hvem drevet tilhører.
M_MOUNTPOINT="$(conf_value M_MOUNT_POINT)"
M_MOUNTPOINT="${M_MOUNTPOINT:-/mnt/Mdrev}"
M_SERVER="$(conf_value M_SERVER)"

# Maskiner opsat før de to nøgler fandtes: hvilken server drevet faktisk
# peger på står allerede i fstab, og dén er facit — ikke hvad site.conf
# siger i dag. Uden det her ville rettelsen kun gælde maskiner der kører
# qdrive.sh forfra.
if [[ -z "$M_SERVER" ]]; then
  M_SERVER="$(awk -v mp="$M_MOUNTPOINT" '$2==mp && $3=="cifs"{print $1}' /etc/fstab 2>/dev/null \
              | head -1 | sed 's|^//||; s|/.*||')"
fi

if [[ -n "$M_SERVER" ]] && grep -qE "[[:space:]]${M_MOUNTPOINT}[[:space:]]" /etc/fstab 2>/dev/null; then
  if cifs_host_up "$M_SERVER" 445 3; then
    if ! cifs_automount_active "$M_MOUNTPOINT"; then
      log "${M_SERVER} can be reached again; arming automount for ${M_MOUNTPOINT}."
      cifs_start_automount "$M_MOUNTPOINT"
    fi
  elif cifs_automount_active "$M_MOUNTPOINT"; then
    log "${M_SERVER} cannot be reached; disarming automount for ${M_MOUNTPOINT}."
    cifs_stop_automount "$M_MOUNTPOINT"
  fi
fi

# Bemærk at et utilgængeligt M-drev IKKE giver EX_NO_TARGET. Den kode betyder
# "ingen af brugerens drev kan nås" og udløser en notifikation; Q- og
# P-drevet kan sagtens virke samtidig med at home-serveren ikke svarer, og en
# besked om det ville være støj om et drev der kommer igen af sig selv ved
# næste netværksskift. Afvæbningen ovenfor er det der forhindrer frysningen,
# og den er lydløs.

USERNAME="$(conf_value USERNAME)"
PREV_TARGET="$(conf_value TARGET)"
[[ -n "$USERNAME" ]] || exit 0
id "$USERNAME" >/dev/null 2>&1 || exit 0

UID_NUM="$(id -u "$USERNAME")"
GID_NUM="$(id -g "$USERNAME")"
CREDS_FILE="$(cifs_creds_file_resolve "$USERNAME")"
[[ -r "$CREDS_FILE" ]] || { log "Credentials file missing: ${CREDS_FILE}"; exit 0; }

MOUNTPOINT="/mnt/Qdrev"
P_MOUNTPOINT="/mnt/Personal"

# Kan ingen af målene nås, er den rigtige tilstand ingen automount. Før stod
# der "leaving mounts as-is", hvilket lod stierne blive ved med at være
# autofs-fælder mod en server der ikke svarer — det er den frysning der er
# meldt ind. Hook'en kører ved hvert netværksskift, så de armes igen af sig
# selv, så snart et mål svarer.
if ! sustain_pick_target "$USERNAME"; then
  for mp in "$MOUNTPOINT" "$P_MOUNTPOINT"; do
    if cifs_automount_active "$mp"; then
      log "Neither Qumulo nor the DFS root can be reached; disarming automount for ${mp}."
      cifs_stop_automount "$mp"
    fi
  done
  exit "$EX_NO_TARGET"
fi

# Huskes hver gang navnet kendes, også når målet er DFS eller intet ændres.
# Kendes det kun fra fstab, forsvinder det, når fstab skrives om nedenfor, og
# så finder maskinen aldrig tilbage til Qumulo (se sustain_qumulo_q_share i
# common.sh).
if [[ -n "$QUMULO_SHARE" && "$(conf_value Q_SHARE_QUMULO)" != "$QUMULO_SHARE" ]]; then
  drives_conf_set Q_SHARE_QUMULO "$QUMULO_SHARE"
fi

# Uændret mål er ikke i sig selv grund til at gøre ingenting: er automount'en
# afvæbnet af grenen ovenfor, skal den armes igen, også selvom vi lander på
# samme mål som sidst. Uden det ville drevene aldrig komme tilbage efter en
# tur uden netværk.
if [[ "$TARGET_LABEL" == "$PREV_TARGET" ]] \
   && cifs_automount_active "$MOUNTPOINT" \
   && cifs_automount_active "$P_MOUNTPOINT"; then
  exit 0
fi

log "Network target changed: ${PREV_TARGET:-none} -> ${TARGET_LABEL}. Remounting Q-Drive/P-Drive for ${USERNAME}."

sustain_write_fstab "$MOUNTPOINT" "$P_MOUNTPOINT" "$CREDS_FILE" "$UID_NUM" "$GID_NUM"
systemctl daemon-reload
cifs_start_automount "$MOUNTPOINT"
cifs_start_automount "$P_MOUNTPOINT"

sed -i "s/^TARGET=.*/TARGET=${TARGET_LABEL}/" "$DRIVES_CONF"
log "Remounted using ${TARGET_LABEL} target //${SERVER}"
