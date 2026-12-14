#!/usr/bin/env bash
###############################################################################
# DTU Sustain – Ubuntu 24.04 – Module: Q-Drive & P-Drive CIFS mount
# Env: DTU_USERNAME, DTU_PASSWORD (optional – falls back to interactive)
###############################################################################
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../common.sh"
need_root

banner "Network drives – map CIFS shares"

# Every profile mounts something from the site file server. Without it the
# mount would target //<fileserver>/... and fail with a confusing CIFS error.
site_require SITE_FILE_SERVER

# Require credentials via environment (interactive prompts hang in GUI)
if [[ -z "${DTU_USERNAME:-}" || -z "${DTU_PASSWORD:-}" ]]; then
  fail "DTU_USERNAME and DTU_PASSWORD must be set. Run via the GUI or export them."
  exit 1
fi

USERNAME="$DTU_USERNAME"
PASSWORD="$DTU_PASSWORD"
DEPARTMENT="${DTU_DEPARTMENT:-sustain}"

# ─────────────────────────────────────────────────────────────────────────────
# AIT profile: M-Drive (personal) + O-Drive (institute, chosen by the user)
# Begge ligger på DFS-roden og monteres med DFS slået til (CIFS_DFS_OPTS):
#   M: users/<bruger>, users/users1..15/<bruger>, users/users0/<bruger>
#   O: Department/<institut>[/<mappe>]
# Sådan som AIT-supporten fandt dem på en test-PC (december 2026). O-drevet
# kan vi ikke gætte, fordi én supporter dækker flere institutter, så brugeren
# skriver det selv (DTU_AIT_O_PATH).
# ─────────────────────────────────────────────────────────────────────────────
if [[ "$DEPARTMENT" == "ait" ]]; then
  banner "O-Drive & M-Drive – AIT CIFS mount"

  DOMAIN="WIN"
  # AIT's personal M-Drive and shared O-Drive both live on the central
  # personal-home server (SITE_MDRIVE_SERVER, e.g. the Qumulo backend).
  SERVER="$(cifs_fqdn "${SITE_MDRIVE_SERVER:-$SITE_FILE_SERVER}")"
  USERS_BASE="${SITE_AIT_MDRIVE_SHARE:-users}"
  # O-drevet: brugerens svar vinder, også et tomt (= intet O-drev). Uden svar,
  # fx når hook'en eller en reparation kører scriptet igen, bruges det der
  # blev valgt sidst, og ellers profilens faste share.
  O_SHARE="$(ait_pick_o_share)"
  M_MOUNTPOINT="/mnt/Mdrev"
  O_MOUNTPOINT="/mnt/Odrev"
  FSTAB_FILE="/etc/fstab"

  if ! id "$USERNAME" >/dev/null 2>&1; then
    fail "User '$USERNAME' not found on this machine."
    exit 1
  fi

  UID_NUM="$(id -u "$USERNAME")"
  GID_NUM="$(id -g "$USERNAME")"
  HOME_DIR="/home/$USERNAME"
  CREDS_FILE="${HOME_DIR}/.smbcred-$(printf '%s' "$SERVER" | cut -d. -f1)"

  if [ ! -d "$HOME_DIR" ]; then
    echo "Creating home directory for $USERNAME..."
    mkdir -p "$HOME_DIR"
    chown "$UID_NUM":"$GID_NUM" "$HOME_DIR"
    chmod 0700 "$HOME_DIR"
  fi

  echo "Using UID=$UID_NUM GID=$GID_NUM  server=$SERVER"

  echo "[1/7] Installing cifs-utils..."
  apt_wait
  apt-get update -qq 2>/dev/null || true
  apt-get install -y cifs-utils >/dev/null

  echo "[2/7] Writing credentials file (chmod 600)..."
  install -o "$USERNAME" -g "$GID_NUM" -m 600 /dev/null "$CREDS_FILE"
  cat > "$CREDS_FILE" <<EOF
username=${USERNAME}
password=${PASSWORD}
domain=${DOMAIN}
EOF
  chown "$USERNAME":"$GID_NUM" "$CREDS_FILE"
  chmod 600 "$CREDS_FILE"

  # One fstab backup up front (both shares edited below)
  [[ -f "$FSTAB_FILE" ]] && cp -a "$FSTAB_FILE" "${FSTAB_FILE}.dtu.bak.$(date +%s)"

  echo "[3/7] Looking for your personal M-Drive folder under //${SERVER}/${USERS_BASE} (test-mount)..."
  M_CACHE="${HOME_DIR}/.config/dtu-setup/ait-mdrive-path"
  M_RC=0
  M_SHARE="$(cifs_find_mdrive_path "$SERVER" "$USERS_BASE" "$USERNAME" "$CREDS_FILE" "$UID_NUM" "$GID_NUM" "$M_CACHE")" || M_RC=$?
  if [[ $M_RC -eq 2 ]]; then
    # Stop efter første afvisning: hvert forsøg mere er endnu et forkert
    # login i AD, og nok af dem låser kontoen.
    fail "The server refused the login for '${USERNAME}'. Check the password and try again (stopped after one attempt so the account is not locked)."
    exit 1
  elif [[ $M_RC -ne 0 ]]; then
    fail "Could not find '${USERNAME}' under ${USERS_BASE}, ${USERS_BASE}/users1-15 or ${USERS_BASE}/users0 on //${SERVER}."
    exit 1
  fi
  ok "M-Drive personal folder: ${M_SHARE}"

  echo "[4/7] Writing M-Drive fstab entry..."
  cifs_setup_share "$SERVER" "$M_SHARE" "$M_MOUNTPOINT" "$CREDS_FILE" "$UID_NUM" "$GID_NUM" "$CIFS_DFS_OPTS"
  ok "M-Drive → ${M_MOUNTPOINT}"

  echo "[5/7] Verifying + writing O-Drive fstab entry..."
  if [[ -n "$O_SHARE" ]]; then
    # Et forkert institut skal ikke ende i fstab: så ville /mnt/Odrev være en
    # mappe, der aldrig monteres, og hvert klik på den ville vente på timeout.
    if cifs_test_mount "$SERVER" "$O_SHARE" "$CREDS_FILE" "$UID_NUM" "$GID_NUM" "$CIFS_DFS_OPTS"; then
      ok "O-Drive reachable: ${O_SHARE}"
      cifs_setup_share "$SERVER" "$O_SHARE" "$O_MOUNTPOINT" "$CREDS_FILE" "$UID_NUM" "$GID_NUM" "$CIFS_DFS_OPTS"
      ok "O-Drive → ${O_MOUNTPOINT}"
    else
      warn "Could not open //${SERVER}/${O_SHARE} (wrong institute name, or no access). The O-Drive is not set up."
      O_SHARE=""
    fi
  else
    echo "    No institute folder chosen, so no O-Drive."
  fi
  if [[ -z "$O_SHARE" ]] && grep -qE "[[:space:]]${O_MOUNTPOINT}[[:space:]]+cifs" "$FSTAB_FILE" 2>/dev/null; then
    cifs_stop_automount "$O_MOUNTPOINT"
    sed -i "\|[[:space:]]${O_MOUNTPOINT}[[:space:]].*cifs|d" "$FSTAB_FILE"
    warn "Removed the previous O-Drive entry."
  fi

  echo "[6/7] Reloading systemd and starting automount units..."
  systemctl daemon-reload
  cifs_start_automount "$M_MOUNTPOINT"
  [[ -n "$O_SHARE" ]] && cifs_start_automount "$O_MOUNTPOINT"

  echo "[7/7] Saving department config..."
  DTU_SETUP_DIR="/etc/dtu-setup"
  mkdir -p "$DTU_SETUP_DIR"
  echo "ait" > "${DTU_SETUP_DIR}/department"
  # drives.conf læses af sync-homedir OG af netværksskift-hook'en. Den skal
  # derfor være fuldstændig, og den skal være skrevet før hook'en kaldes
  # nedenfor — ellers kører første kørsel mod en halv fil.
  #
  # SERVER er ny og ikke kosmetik: hook'en skal kunne spørge om filserveren
  # svarer, uden at læse site.conf og uden at gætte. Uden den kunne den ikke
  # afgøre om automount'en skulle armes eller afvæbnes.
  {
    echo "DEPARTMENT=ait"
    echo "USERNAME=${USERNAME}"
    echo "SERVER=${SERVER}"
    echo "TARGET=ait-direct"
    echo "MOUNT_POINT=${M_MOUNTPOINT}"
    echo "REMOTE_BASE=${M_MOUNTPOINT}"
    # if, ikke [[ ]] && echo: en falsk &&-liste som sidste sætning i gruppen
    # ville give exit 1 og tage scriptet ned på set -e når O-drevet er fravalgt.
    if [[ -n "$O_SHARE" ]]; then
      echo "O_MOUNT_POINT=${O_MOUNTPOINT}"
      echo "O_SHARE=${O_SHARE}"
    fi
  } > "${DTU_SETUP_DIR}/drives.conf"
  chmod 644 "${DTU_SETUP_DIR}/drives.conf"

  # Trigger the automounts by touching the mountpoints
  ls "$M_MOUNTPOINT" >/dev/null 2>&1 && ok "M-Drive reachable at ${M_MOUNTPOINT}" \
    || warn "M-Drive not mounted on first access yet. Try: ls ${M_MOUNTPOINT}"
  if [[ -n "$O_SHARE" ]]; then
    ls "$O_MOUNTPOINT" >/dev/null 2>&1 && ok "O-Drive reachable at ${O_MOUNTPOINT}" \
      || warn "O-Drive not mounted on first access yet. Try: ls ${O_MOUNTPOINT}"
  fi

  ok "AIT O-Drive & M-Drive configured."
  echo "    M-Drive: //${SERVER}/${M_SHARE} → ${M_MOUNTPOINT}"
  if [[ -n "$O_SHARE" ]]; then echo "    O-Drive: //${SERVER}/${O_SHARE} → ${O_MOUNTPOINT}"; fi
  echo "    Local home folders (Desktop, Documents etc.) are NOT symlinked."
  echo "    sync-homedir.sh syncs them to M-Drive when the drive is reachable."

  # Netværksskift-hook'en lå efter denne grens exit 0 og gjaldt derfor kun
  # Sustain. AIT havde ingen: skiftede maskinen mellem kabel, DTUSecure og
  # VPN, blev drevene ved med at pege på et mål der ikke kunne nås, og hver
  # adgang til /mnt blokerede indtil mount-timeouten. Det er den frysning
  # der er meldt ind.
  "${SCRIPT_DIR}/../deploy-drives-autoswitch.sh"

  exit 0
fi

# ─────────────────────────────────────────────────────────────────────────────
# Sustain profile (default)
#
# We mount directly against the Qumulo backend (SITE_FILE_SERVER_QUMULO)
# instead of the DFS root (SITE_FILE_SERVER), because DFS referral
# resolution in the Linux kernel CIFS client is unreliable — particularly
# over VPN (split tunnel) and on kernels 6.19+. Symptom: Q-drive mounts but
# /mnt/Personal fails with "mount.cifs: permission denied" because the
# Personal/<user> path is a DFS junction to Qumulo.
# ─────────────────────────────────────────────────────────────────────────────
DOMAIN="WIN"
# Prefer the direct Qumulo target; fall back to the DFS root when Qumulo
# isn't reachable on the current network (DTUSecure WiFi and some VPN
# profiles cannot route to it — see dtu-drives-reselect.sh, which re-picks
# the target automatically whenever the network changes).
if ! sustain_pick_target "$USERNAME"; then
  fail "Neither Qumulo (${SITE_FILE_SERVER_QUMULO:-unset}) nor the DFS root (${SITE_FILE_SERVER}) is reachable on port 445 right now."
  fail "Check network/VPN and re-run this module."
  exit 1
fi
ok "Using ${TARGET_LABEL} target: //${SERVER}"
SHARE_PATH="$Q_SHARE_PATH"
MOUNTPOINT="/mnt/Qdrev"
P_MOUNTPOINT="/mnt/Personal"
CREDS_FILE="$(cifs_creds_file "$USERNAME")"
FSTAB_FILE="/etc/fstab"

if ! id "$USERNAME" >/dev/null 2>&1; then
  fail "User '$USERNAME' not found on this machine."
  exit 1
fi

UID_NUM="$(id -u "$USERNAME")"
GID_NUM="$(id -g "$USERNAME")"
HOME_DIR="/home/$USERNAME"

# Domain user may not have logged in yet — create home dir if missing
if [ ! -d "$HOME_DIR" ]; then
  echo "Creating home directory for $USERNAME..."
  mkdir -p "$HOME_DIR"
  chown "$UID_NUM":"$GID_NUM" "$HOME_DIR"
  chmod 0700 "$HOME_DIR"
fi

echo "Using UID=$UID_NUM GID=$GID_NUM"

echo "[1/8] Installing cifs-utils..."
apt_wait
apt-get update -qq 2>/dev/null || true
apt-get install -y cifs-utils smbclient >/dev/null

echo "[2/8] Creating mountpoints..."
# Stop automounts first: armed against a target that no longer works, they
# make mkdir trigger a failing mount (see sustain_write_fstab in common.sh).
cifs_stop_automount "$MOUNTPOINT"
cifs_stop_automount "$P_MOUNTPOINT"
mkdir -p "$MOUNTPOINT"
chown "$UID_NUM":"$GID_NUM" "$MOUNTPOINT"
chmod 0700 "$MOUNTPOINT"
mkdir -p "$P_MOUNTPOINT"
chown "$UID_NUM":"$GID_NUM" "$P_MOUNTPOINT"
chmod 0700 "$P_MOUNTPOINT"

echo "[3/8] Writing credentials file (chmod 600)..."
install -o "$USERNAME" -g "$GID_NUM" -m 600 /dev/null "$CREDS_FILE"
cat > "$CREDS_FILE" <<EOF
username=${USERNAME}
password=${PASSWORD}
domain=${DOMAIN}
EOF
chown "$USERNAME":"$GID_NUM" "$CREDS_FILE"
chmod 600 "$CREDS_FILE"
cifs_creds_drop_legacy "$USERNAME"

echo "[4/8] Ensuring /etc/fstab entry for Q-Drive..."
FSTAB_LINE="//${SERVER}/${SHARE_PATH}  ${MOUNTPOINT}  cifs  credentials=${CREDS_FILE},iocharset=utf8,uid=${UID_NUM},gid=${GID_NUM},${CIFS_OWNER_ONLY},${CIFS_LIVENESS},${CIFS_OPTS},${CIFS_SYSTEMD_OPTS}  0  0"

# Remove any prior entry for this mountpoint or for the legacy DFS path.
sed -i "\|[[:space:]]${MOUNTPOINT}[[:space:]].*cifs|d" "$FSTAB_FILE" 2>/dev/null || true
sed -i "\|//${SITE_FILE_SERVER}/${SITE_SUSTAIN_Q_SHARE}[[:space:]]|d" "$FSTAB_FILE" 2>/dev/null || true
echo "$FSTAB_LINE" >> "$FSTAB_FILE"

if mount | grep -qE "[[:space:]]${MOUNTPOINT}[[:space:]]"; then
  echo "Already mounted — unmounting for clean state..."
  umount "$MOUNTPOINT" || true
fi

echo "[5/8] Ensuring /etc/fstab entry for P-Drive..."
P_FSTAB_LINE="//${SERVER}/${P_SHARE_PATH}  ${P_MOUNTPOINT}  cifs  credentials=${CREDS_FILE},iocharset=utf8,uid=${UID_NUM},gid=${GID_NUM},${CIFS_OWNER_ONLY},${CIFS_LIVENESS},${CIFS_OPTS},${CIFS_SYSTEMD_OPTS}  0  0"

sed -i "\|[[:space:]]${P_MOUNTPOINT}[[:space:]].*cifs|d" "$FSTAB_FILE" 2>/dev/null || true
sed -i "\|//${SITE_FILE_SERVER}/${SITE_SUSTAIN_P_SUBPATH}/|d" "$FSTAB_FILE" 2>/dev/null || true
echo "$P_FSTAB_LINE" >> "$FSTAB_FILE"

if mount | grep -qE "[[:space:]]${P_MOUNTPOINT}[[:space:]]"; then
  echo "Already mounted — unmounting for clean state..."
  umount "$P_MOUNTPOINT" || true
fi

# ─── M-Drive (personal home share on Users0-9) ──────────────────────────────
# The personal M: drive lives on the central home server (SITE_MDRIVE_SERVER)
# and applies to Sustain users too. Mounted on request via the same proven
# test-mount discovery as the AIT profile, but NOT used by sync-homedir
# (sync continues to target the P-Drive on Qumulo).
M_SERVER="${SITE_MDRIVE_SERVER:-$SITE_FILE_SERVER}"
M_USERS_BASE="${SITE_MDRIVE_BASE:-Users\$}"
M_MOUNTPOINT="/mnt/Mdrev"
M_SUBDIR=""

echo "[5b/8] Scanning ${M_USERS_BASE} for M-Drive on //${M_SERVER} (test-mount)..."
M_CACHE="${HOME_DIR}/.config/dtu-setup/sustain-mdrive-subdir"
M_RC=0
M_SUBDIR="$(cifs_find_mdrive_subdir "$M_SERVER" "$M_USERS_BASE" "$USERNAME" "$CREDS_FILE" "$UID_NUM" "$GID_NUM" "$M_CACHE")" || M_RC=$?
if [[ $M_RC -eq 0 ]]; then
  M_SHARE_PATH="${M_USERS_BASE}/${M_SUBDIR}/${USERNAME}"
  ok "M-Drive personal folder: ${M_SHARE_PATH}"
  echo "[5c/8] Writing M-Drive fstab entry..."
  cifs_setup_share "$M_SERVER" "$M_SHARE_PATH" "$M_MOUNTPOINT" "$CREDS_FILE" "$UID_NUM" "$GID_NUM"
  ok "M-Drive → ${M_MOUNTPOINT}"
else
  M_SUBDIR=""
  if [[ $M_RC -eq 2 ]]; then
    warn "//${M_SERVER} refused the login for '$USERNAME'. Stopped after one attempt so the account is not locked. Skipping M-Drive."
  else
    warn "Could not test-mount M-Drive for '$USERNAME' under ${M_USERS_BASE}/Users0-9 on //${M_SERVER}. Skipping M-Drive."
  fi
fi

echo "[6/8] Reloading systemd and starting automount units..."
systemctl daemon-reload
systemctl restart mnt-Qdrev.automount 2>/dev/null || systemctl start mnt-Qdrev.automount || true
systemctl restart mnt-Personal.automount 2>/dev/null || systemctl start mnt-Personal.automount || true
if [[ -n "${M_SUBDIR:-}" ]]; then
  cifs_start_automount "$M_MOUNTPOINT"
fi

echo "[7/7] Saving department config..."
DTU_SETUP_DIR="/etc/dtu-setup"
mkdir -p "$DTU_SETUP_DIR"
echo "sustain" > "${DTU_SETUP_DIR}/department"
{
  echo "DEPARTMENT=sustain"
  echo "USERNAME=${USERNAME}"
  echo "TARGET=${TARGET_LABEL}"
  echo "MOUNT_POINT=${MOUNTPOINT}"
  echo "REMOTE_BASE=${MOUNTPOINT}/Personal/${USERNAME}"
  # Qumulo-sharen huskes, så netværks-hook'en kan finde tilbage til Qumulo
  # efter et ophold på DFS-roden, også hvis profilen mangler nøglen. Skrives
  # uanset målet: filen laves forfra her, så ellers glemmes navnet, når
  # modulet køres på et net uden Qumulo.
  if [[ -n "$QUMULO_SHARE" ]]; then
    echo "Q_SHARE_QUMULO=${QUMULO_SHARE}"
  fi
  # M-drevet ligger på en anden server end Q/P, så netværksskift-hook'en kan
  # ikke udlede af målvalget om DEN svarer. Uden de to linjer var /mnt/Mdrev
  # den ene automount på maskinen som ingen holdt øje med, og den blev derfor
  # ved med at være armet mod en server der ikke kunne nås.
  #
  # Kun når drevet faktisk blev sat op: står nøglerne der uden et drev bag,
  # ville reselect lede efter en fstab-linje der ikke findes.
  if [[ -n "${M_SUBDIR:-}" ]]; then
    echo "M_SERVER=${M_SERVER}"
    echo "M_MOUNT_POINT=${M_MOUNTPOINT}"
  fi
} > "${DTU_SETUP_DIR}/drives.conf"
chmod 644 "${DTU_SETUP_DIR}/drives.conf"

"${SCRIPT_DIR}/../deploy-drives-autoswitch.sh"

ok "Q-Drive & P-Drive configured."
echo "    Q-Drive: //${SERVER}/${SHARE_PATH} → ${MOUNTPOINT}"
echo "    P-Drive: //${SERVER}/${P_SHARE_PATH} → ${P_MOUNTPOINT}"
if [[ -n "${M_SUBDIR:-}" ]]; then
  echo "    M-Drive: //${M_SERVER}/${M_SHARE_PATH} → ${M_MOUNTPOINT} (no sync)"
fi
echo "    Local home folders (Desktop, Documents etc.) are NOT symlinked."
echo "    sync-homedir.sh syncs them to P-Drive when the drive is reachable."
echo "    Target auto-switches between Qumulo-direct and DFS-root on network change."
