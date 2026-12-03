#!/usr/bin/env bash
###############################################################################
# DTU – Ubuntu 24.04 – Module: Printers
#
#   Sustain → to CUPS FollowMe-køer via SMB på printserveren:
#             FollowMe-MFP-KM-PCL (A3/A4) og FollowMe-Plot-HPZ9-PCL (plakat)
#   AIT     → WebPrint desktop webapp (https://webprint.dtu.dk)
#
# Env: DTU_DEPARTMENT (sustain|ait)
#      DTU_USERNAME, DTU_PASSWORD (only required for Sustain)
###############################################################################
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../common.sh"
need_root

DEPARTMENT="${DTU_DEPARTMENT:-sustain}"

# ─────────────────────────────────────────────────────────────────────────────
# AIT: install WebPrint as a standalone desktop webapp
# ─────────────────────────────────────────────────────────────────────────────
if [[ "$DEPARTMENT" == "ait" ]]; then
  banner "DTU AIT WebPrint webapp"

  WEBPRINT_URL="${SITE_WEBPRINT_URL}"
  ICON_NAME="dtu-webprint"
  ICON_DST="/usr/share/pixmaps/${ICON_NAME}.png"
  WRAPPER="/usr/local/bin/dtu-webprint"
  DESKTOP="/usr/share/applications/${ICON_NAME}.desktop"

  echo "[1/4] Locating dtuprint.png icon..."
  ICON_SRC=""
  for cand in \
      "${SCRIPT_DIR}/../../data/dtuprint.png" \
      "/opt/dtu-sustain-setup/data/dtuprint.png" \
      "/usr/share/dtu-sustain-setup/data/dtuprint.png" \
      "/usr/local/share/dtu-sustain-setup/data/dtuprint.png"; do
    if [[ -f "$cand" ]]; then
      ICON_SRC="$cand"
      break
    fi
  done
  if [[ -z "$ICON_SRC" ]]; then
    warn "dtuprint.png not found; installing without an icon."
  else
    install -D -m 0644 "$ICON_SRC" "$ICON_DST"
    echo "    icon: $ICON_DST"
  fi

  echo "[2/4] Making sure a supported browser is installed..."
  if ! command -v chromium-browser >/dev/null 2>&1 \
     && ! command -v chromium >/dev/null 2>&1 \
     && ! command -v google-chrome >/dev/null 2>&1 \
     && ! command -v microsoft-edge >/dev/null 2>&1 \
     && ! command -v brave-browser >/dev/null 2>&1; then
    apt_wait
    apt-get install -y chromium-browser 2>/dev/null \
      || snap install chromium 2>/dev/null \
      || warn "Could not install chromium; falling back to Firefox."
  fi

  echo "[3/4] Skriver wrapper-script ${WRAPPER}..."
  cat > "$WRAPPER" <<WRAPEOF
#!/usr/bin/env bash
# DTU WebPrint launcher – opens https://webprint.dtu.dk as a standalone app.
set -e
URL="${WEBPRINT_URL}"

# Prefer Chromium-based browsers (--app gives a true windowed app, no tabs).
for browser in chromium-browser chromium google-chrome microsoft-edge brave-browser; do
  if command -v "\$browser" >/dev/null 2>&1; then
    exec "\$browser" --app="\$URL" --class=DTU-WebPrint --user-data-dir="\$HOME/.config/dtu-webprint"
  fi
done

# Snap chromium
if command -v snap >/dev/null 2>&1 && snap list chromium >/dev/null 2>&1; then
  exec chromium --app="\$URL" --class=DTU-WebPrint --user-data-dir="\$HOME/.config/dtu-webprint"
fi

# Firefox fallback (separate profile so it opens its own window)
if command -v firefox >/dev/null 2>&1; then
  PROFILE="\$HOME/.mozilla/firefox-dtu-webprint"
  mkdir -p "\$PROFILE"
  exec firefox --no-remote --class=DTU-WebPrint --profile "\$PROFILE" --new-window "\$URL"
fi

# Last resort
xdg-open "\$URL"
WRAPEOF
  chmod 0755 "$WRAPPER"

  echo "[4/4] Skriver desktop entry ${DESKTOP}..."
  cat > "$DESKTOP" <<DESKEOF
[Desktop Entry]
Type=Application
Name=DTU WebPrint
GenericName=Print Portal
Comment=Send documents to DTU's web print portal
Exec=${WRAPPER}
Icon=${ICON_NAME}
Terminal=false
Categories=Office;Network;Printing;
StartupNotify=true
StartupWMClass=DTU-WebPrint
Keywords=print;webprint;dtu;
DESKEOF
  chmod 0644 "$DESKTOP"

  # Refresh desktop database so the entry shows up immediately
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q /usr/share/applications 2>/dev/null || true
  fi
  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -q /usr/share/icons/hicolor 2>/dev/null || true
  fi

  ok "DTU WebPrint webapp installeret."
  echo "    Start fra menu: 'DTU WebPrint'  eller fra terminal: dtu-webprint"
  exit 0
fi

# ─────────────────────────────────────────────────────────────────────────────
# Sustain: classic CUPS FollowMe setup
# ─────────────────────────────────────────────────────────────────────────────
banner "DTU Sustain FollowMe Printers"

# Require credentials via environment (interactive prompts hang in GUI)
if [[ -z "${DTU_USERNAME:-}" || -z "${DTU_PASSWORD:-}" ]]; then
  fail "DTU_USERNAME and DTU_PASSWORD must be set. Run via the GUI or export them."
  exit 1
fi

U="$DTU_USERNAME"
P="$DTU_PASSWORD"

PPD_FILE="${SCRIPT_DIR}/../../data/KOC751iUX.ppd"
if [[ ! -f "$PPD_FILE" ]]; then
  PPD_FILE="/opt/dtu-sustain-setup/data/KOC751iUX.ppd"
fi
if [[ ! -f "$PPD_FILE" ]]; then
  fail "KOC751iUX.ppd not found. Reinstall DTU Linux Setup or run from the repository checkout."
  exit 1
fi

# Plotteren har sin egen PPD. Konica-driveren ovenfor kender hverken
# rullestørrelser, medietyper eller trimmeren, og serveren sender jobbet
# videre som det kommer, så det er PPD'en her der bestemmer hvad der kommer
# ud af plotteren.
PLOT_PPD_FILE="${SCRIPT_DIR}/../../data/hp-designjet-Z9dr-44in-ps.ppd"
if [[ ! -f "$PLOT_PPD_FILE" ]]; then
  PLOT_PPD_FILE="/opt/dtu-sustain-setup/data/hp-designjet-Z9dr-44in-ps.ppd"
fi

# The Sustain queues point at a site-specific print server — refuse to create
# CUPS queues against a placeholder host.
site_require SITE_PRINT_SERVER

PRINT_SERVER="${SITE_PRINT_SERVER}"
CREDS_FILE="/etc/cups/print-sustain.creds"

COMMON_DEFAULTS=(
  -o PageSize=A4
  -o InputSlot=AutoSelect
  -o MediaType=Plain
  -o Collate=True
  -o KMDuplex=2Sided
  -o SelectColor=Auto
  -o TextPureBlack=Auto
  -o TextScreen=Auto
  -o GlossyMode=False
  -o AutoTrapping=False
  -o BlackOverPrint=Off
  -o OutputBin=Default
  -o Binding=LeftBinding
  -o PaperSources=None
  -o Finisher=None
  -o KOPunch=None
  -o ZFoldUnit=None
  -o PostInserter=None
  -o SaddleUnit=None
  -o PrinterHDD=HDD
)

echo "[1/8] Installing packages..."
apt_wait
apt-get update -qq || warn "apt-get update reported errors (likely a broken third-party repository); continuing."
apt-get install -y cups smbclient openprinting-ppds samba-common-bin

echo "[2/8] Enabling CUPS..."
systemctl enable --now cups

echo "[3/8] Disabling cups-browsed (if present)..."
systemctl disable --now cups-browsed 2>/dev/null || true

echo "[4/8] Writing credentials..."
# umask 077 i en subshell, saa filen er 0600 fra foerste byte. Foer blev den
# oprettet med roots umask, altsaa 0644, og foerst sat til 640 bagefter. I det
# vindue kunne enhver lokal bruger laese domaenekodeordet i klartekst.
# Samme moenster som scripts/standalone/sustain-printers.sh.
( umask 077
  cat > "${CREDS_FILE}" <<CREDS
username=WIN\\\\${U}
password=${P}
CREDS
)
chown root:lp "${CREDS_FILE}"
chmod 640 "${CREDS_FILE}"
if [[ "$(stat -c '%U:%G %a' "$CREDS_FILE")" != "root:lp 640" ]]; then
  die "${CREDS_FILE} is not root:lp 640."
fi

echo "[5/8] Installing smbspool-auth backend..."
cat > /usr/lib/cups/backend/smbspool-auth <<'BACKEND'
#!/usr/bin/env bash
set -euo pipefail
if [ $# -eq 0 ]; then exit 0; fi
USER_LINE=$(grep -E "^username=" "$CREDS" | head -n1 | cut -d= -f2-)
PASS_LINE=$(grep -E "^password=" "$CREDS" | head -n1 | cut -d= -f2-)
DOMAIN="${USER_LINE%%\\*}"
UNAME="${USER_LINE##*\\}"
URI="${DEVICE_URI#smbspool-auth://}"
export DEVICE_URI="smb://${DOMAIN}/${UNAME}:${PASS_LINE}@${URI}"
exec /usr/bin/smbspool "$@"
BACKEND
sed -i "3i CREDS=\"${CREDS_FILE}\"" /usr/lib/cups/backend/smbspool-auth
chmod 755 /usr/lib/cups/backend/smbspool-auth
rm -f /usr/lib/cups/backend/smb-auth 2>/dev/null || true

echo "[6/8] Removing old queues..."
# Sustain og Construct lukkede de gamle køer i november 2026. FollowMe-MFP-PCL
# findes ikke længere på printserveren, og BYG-PHP03-PCL sendte direkte til
# plotteren uden om FollowMe. Begge fjernes, så en maskine der er sat op
# tidligere ikke står med køer der taber hvert job. FollowMe-Plot-PS er en
# endnu ældre plotterkø.
for q in FollowMe-MFP-PCL FollowMe-Plot-PS BYG-PHP03-PCL \
         FollowMe-MFP-KM-PCL FollowMe-Plot-HPZ9-PCL; do
  lpadmin -x "$q" 2>/dev/null || true
done

echo "[7/8] Adding FollowMe printers..."
lpadmin -p FollowMe-MFP-KM-PCL -E \
  -v "smbspool-auth://${PRINT_SERVER}/FollowMe-MFP-KM-PCL" \
  -P "$PPD_FILE" \
  -D "FollowMe A3/A4 (Sustain)" \
  -L "FollowMe" \
  "${COMMON_DEFAULTS[@]}" \
  -o job-sheets=none,none
ok "FollowMe-MFP-KM-PCL added."

# ── Plakatplotter ────────────────────────────────────────────────────────
#
# Plotteren (HP DesignJet Z9dr 44in) står nu bag FollowMe som de andre
# printere: samme server, samme credentials, og jobbet frigives med kortet
# ved plotteren. Serverens egen driver er HP's V4-driver, men køen tager
# imod PostScript fra Linux, så HP's PS-PPD bruges her.
#
# COMMON_DEFAULTS bruges bevidst IKKE her. De er Konica-specifikke
# (KMDuplex, TextPureBlack, GlossyMode …) og findes ikke i HP'ens PPD;
# lpadmin ville afvise dem.
#
# HPAutoScaling sættes heller ikke. Et A4-job kom ud som A2 på plotteren,
# og kun HPAutoScaling=A4 fik det ned på A4. Som standard på køen ville det
# skalere hver plakat ned til A4. Den der skal printe A4 på plotteren,
# vælger "Print Document on: A4" i dialogen. orientation-requested må ikke
# sættes oven i: så kom siden ud i cirka A5.
if [[ ! -f "$PLOT_PPD_FILE" ]]; then
  fail "hp-designjet-Z9dr-44in-ps.ppd was not found; cannot create FollowMe-Plot-HPZ9-PCL."
else
  lpadmin -p FollowMe-Plot-HPZ9-PCL -E \
    -v "smbspool-auth://${PRINT_SERVER}/FollowMe-Plot-HPZ9-PCL" \
    -P "$PLOT_PPD_FILE" \
    -D "FollowMe Poster HP Z9 (Sustain)" \
    -L "FollowMe" \
    -o PageSize=A4 \
    -o job-sheets=none,none
  ok "FollowMe-Plot-HPZ9-PCL added."
fi

systemctl restart cups

echo "[8/8] Installing print-manager + test page..."
apt-get install -y print-manager 2>/dev/null || true
lp -d FollowMe-MFP-KM-PCL /usr/share/cups/data/testprint >/dev/null || true

ok "FollowMe printers configured."
echo "    Check with: lpstat -W completed | head"
