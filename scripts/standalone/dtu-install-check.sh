#!/usr/bin/env bash
###############################################################################
# DTU Linux – tjek af en ny installation
#
# Går en nyinstalleret maskine igennem og skriver én tekstfil med en
# opsummering øverst og detaljerne nedenunder. Læser kun: ingen ændringer, og
# ingen login-forsøg mod domænet eller filserverne.
#
#   sudo bash dtu-install-check.sh [MAPPE]
#
#   MAPPE   Hvor filen lægges. Standard: mappen scriptet ligger i, fx en
#           USB-nøgle, ellers /tmp.
#
# Kan også køres i live-sessionen, efter at installeren er færdig eller har
# fejlet. Så samler den installerens log, som ellers forsvinder ved genstart.
#
# Adgangskoder, nøgler og værdierne i site.conf kommer ikke med. Filen
# indeholder maskinnavn og interne servernavne: del den kun med IT.
###############################################################################
# Bevidst uden -e: en kommando, der fejler, er et fund og ikke et stop.
set -uo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Kør med sudo: sudo bash $0" >&2
  exit 1
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIR="${1:-$HERE}"
[[ -d "$DIR" && -w "$DIR" ]] || DIR=/tmp
OUT="${DIR%/}/dtu-tjek-$(hostname -s)-$(date +%Y%m%d-%H%M%S).txt"
DET="$(mktemp)"; SUM="$(mktemp)"
trap 'rm -f "$DET" "$SUM"' EXIT
BAD=0; NOTE=0

ok()   { printf '[OK]   %s\n' "$*" >> "$SUM"; }
fejl() { printf '[FEJL] %s\n' "$*" >> "$SUM"; BAD=$((BAD + 1)); }
obs()  { printf '[OBS]  %s\n' "$*" >> "$SUM"; NOTE=$((NOTE + 1)); }
sec()  { printf '\n\n######## %s ########\n' "$1" >> "$DET"; }
# Maskerer alt, der ligner en adgangskode eller et token.
redact() { sed -E 's/((pass(word|phrase)?|secret|token|psk)[[:space:]]*[=:][[:space:]]*).*/\1<skjult>/I'; }
run() { # run TITEL KOMMANDO...
  local t="$1" rc; shift
  printf '\n-- %s\n' "$t" >> "$DET"
  timeout 40 "$@" 2>&1 | redact >> "$DET"; rc="${PIPESTATUS[0]}"
  [[ "$rc" -eq 0 ]] || printf '[exit %s]\n' "$rc" >> "$DET"
  return 0
}

echo "Tjekker maskinen ..."

# ── Live-session eller installeret? ─────────────────────────────────────────
LIVE=0
if grep -qE 'boot=casper|/casper/' /proc/cmdline || [[ -d /rofs ]]; then LIVE=1; fi

sec "Maskinen"
run "Model" bash -c 'cat /sys/class/dmi/id/{sys_vendor,product_name,bios_version,bios_date}'
run "Kerne og oppetid" bash -c 'uname -r; uptime'
run "Image-version" cat /etc/dtu-image-version
run "Diske" lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,TRAN,MODEL,MOUNTPOINTS
run "Krypterede enheder, der er åbne" dmsetup info -c
run "USB-enheder" lsusb

sec "Installerens log"
# I live-sessionen ligger den i en hjemmemappe, på maskinen i /var/log/installer.
LOGS=()
while IFS= read -r f; do LOGS+=("$f"); done < <(
  find /root /home /var/log /tmp -xdev \( -name 'session.log' -path '*alamares*' \
    -o -path '/var/log/installer/*' -type f ! -name '*.gz' ! -name 'casper.log' ! -name syslog \) 2>/dev/null)
CALA=""
for f in "${LOGS[@]}"; do
  if grep -q 'Starting job' "$f" 2>/dev/null; then CALA="$f"; fi
done
if [[ -n "$CALA" ]]; then
  run "Trin, advarsler og fejl ($CALA)" bash -c 'grep -nE "Starting job|ERROR|WARNING" "$1" | tail -70' _ "$CALA"
  run "Oprydningstrinnet" bash -c 'grep -A60 "Unmounting file systems" "$1" | tail -70' _ "$CALA"
  first="$(grep -E 'ERROR: *Installation failed' "$CALA" | tail -1 | sed 's/.*ERROR: *//')"
  if [[ -n "$first" ]]; then
    case "$first" in
      *"close encrypted partition"*)
        # Set 11/12 2026 på en HP ZBook: installeren mistede diskens navn og
        # kørte cryptsetup close "". Alt andet var gjort, også afmonteringen.
        if grep -q 'QList("cryptsetup", "close", "")' "$CALA"; then
          obs "Installeren kendte ikke navnet på den krypterede disk og kunne ikke lukke den. Kendt fejl i installeren: installationen er færdig."
        else
          obs "Installeren kunne ikke lukke den krypterede disk. Det er det sidste trin, så installationen er færdig."
        fi ;;
      *) fejl "Installeren stoppede: $first" ;;
    esac
  else
    # Installeren gemmer loggen på maskinen før det sidste trin, så en fejl i
    # oprydningen kan kun ses i live-sessionen.
    if [[ $LIVE -eq 1 ]]; then ok "Installerens log har ingen fejl"
    else ok "Installerens gemte log har ingen fejl (det sidste trin er ikke med i den)"; fi
  fi
else
  obs "Installerens log blev ikke fundet"
fi

if [[ $LIVE -eq 1 ]]; then
  obs "Det her er live-sessionen. Kør scriptet igen på den installerede maskine."
else
  # ── Disk og kryptering ────────────────────────────────────────────────────
  sec "Disk, boot og kryptering"
  run "Mounts" bash -c 'for m in / /boot /boot/efi; do findmnt -no TARGET,SOURCE,FSTYPE,SIZE,USE% "$m"; done'
  run "crypttab (kun navne og stier)" cat /etc/crypttab
  run "EFI-opstart" efibootmgr
  BOOTSRC="$(findmnt -no SOURCE /boot 2>/dev/null || findmnt -no SOURCE /)"
  case "$BOOTSRC" in
    /dev/mmcblk*) fejl "Maskinen kører fra et SD-kort ($BOOTSRC), ikke den interne disk" ;;
    *) ok "Starter fra $BOOTSRC" ;;
  esac
  ROOTDEV="$(findmnt -no SOURCE / | sed 's/\[.*//')"
  if lsblk -nso TYPE "$ROOTDEV" 2>/dev/null | grep -q crypt; then
    ok "Disken er krypteret"
    LUKS="$(lsblk -nrpso NAME,FSTYPE "$ROOTDEV" | awk '$2=="crypto_LUKS"{print $1; exit}')"
    run "LUKS-nøglepladser (uden nøgler)" bash -c 'cryptsetup luksDump "$1" | grep -E "^Version|^  [0-9]+: |Cipher:|PBKDF:"' _ "$LUKS"
  else
    fejl "Disken er IKKE krypteret"
  fi
  # Ligger en nøglefil i initramfs på en ukrypteret /boot, kan enhver med
  # adgang til disken låse den op. Kun filnavne, aldrig indhold.
  IMG="/boot/initrd.img-$(uname -r)"
  LIST="$(lsinitramfs "$IMG" 2>/dev/null)"
  KEYS="$(printf '%s\n' "$LIST" | grep -iE 'keyfile|cryptroot/.*key' | grep -v 'kbd\|keymap')"
  printf '\n-- Nøglefiler i %s\n%s\n' "$IMG" "${KEYS:-ingen}" >> "$DET"
  BOOTTYPE="$(lsblk -nso TYPE "$BOOTSRC" 2>/dev/null | grep -c crypt)"
  if [[ -n "$KEYS" && "$BOOTTYPE" -eq 0 ]]; then
    fejl "En nøglefil til disken ligger i initramfs på en ukrypteret /boot: krypteringen beskytter ikke"
  elif [[ -n "$KEYS" ]]; then obs "Der ligger en nøglefil i initramfs"
  elif [[ "$LIST" == *cryptsetup* ]]; then ok "Ingen nøglefil i initramfs"
  else obs "Kunne ikke læse indholdet af $IMG, så nøglefilen er ikke tjekket"; fi
  if grep -q 'keyscript=/bin/cat' /etc/crypttab 2>/dev/null; then
    obs "crypttab bruger keyscript=/bin/cat: kan give ekstra krypteringsskærme ved opstart"
  fi
  if [[ "$(mokutil --sb-state 2>/dev/null)" == *enabled* ]]; then ok "Secure Boot er slået til"; else obs "Secure Boot er ikke slået til"; fi
  if [[ -e /dev/tpmrm0 ]]; then ok "TPM 2 findes"; else obs "Ingen TPM 2 fundet"; fi

  # ── Systemet ──────────────────────────────────────────────────────────────
  sec "Pakker og tjenester"
  AUDIT="$(dpkg --audit 2>&1)"; printf '\n-- dpkg --audit\n%s\n' "${AUDIT:-ingen}" >> "$DET"
  if [[ -z "$AUDIT" ]]; then ok "Ingen halvinstallerede pakker"; else fejl "dpkg --audit melder problemer"; fi
  if dpkg-query -W -f='${db:Status-Abbrev}' calamares 2>/dev/null | grep -q '^ii'; then
    fejl "Installeren (calamares) er ikke fjernet: de sidste trin kørte ikke"
  else ok "Installeren er fjernet"; fi
  if [[ -e /etc/apt/sources.list.d/cdrom.sources ]]; then fejl "cdrom.sources er der stadig"; else ok "Installationsmediet er fjernet som pakkekilde"; fi
  run "Pakkekilder" ls -la /etc/apt/sources.list.d
  run "Versioner" dpkg-query -W -f='${Package} ${Version} ${db:Status-Abbrev}\n' repairbooth cifs-utils sssd realmd cryptsetup-initramfs clevis-initramfs mdatp flatpak
  # shellcheck disable=SC2046 # ét navn pr. ord er meningen
  FAILED="$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
  if [[ -z "${FAILED// }" ]]; then ok "Ingen fejlede tjenester"; else obs "Fejlede tjenester: $FAILED"; fi
  run "Fejlede tjenester" systemctl --failed --no-pager
  run "Fejl fra kernen i denne opstart" bash -c 'journalctl -k -b -p err --no-pager | tail -30'

  # ── DTU ───────────────────────────────────────────────────────────────────
  sec "DTU-opsætning"
  DEPT="$(cat /etc/dtu-setup/department 2>/dev/null)"
  run "/etc/dtu-setup" ls -la /etc/dtu-setup
  run "Installeret DTU Linux Setup" bash -c 'cat /etc/dtu-setup/installed-ref; grep __version__ /opt/dtu-sustain-setup/dtu_sustain_setup/__init__.py'
  run "Nøgler sat i site.conf (kun navne)" bash -c "sed -nE 's/^(DTU_DEPARTMENT|SITE_[A-Z0-9_]+)=.+/\1/p' /etc/dtu-setup/site.conf"
  if [[ -n "$DEPT" ]]; then ok "Afdeling: $DEPT"; else fejl "/etc/dtu-setup/department mangler"; fi
  if [[ ! -r /etc/dtu-setup/site.conf ]]; then fejl "site.conf mangler"
  elif grep -qE '^[A-Z_]+=.*<[^>]+>' /etc/dtu-setup/site.conf; then fejl "site.conf har pladsholdere, der ikke er udfyldt"
  else ok "site.conf er på plads"; fi
  if [[ "$DEPT" == sustain ]]; then
    if grep -qE "^SITE_SUSTAIN_Q_SHARE_QUMULO=[\"']?[^\"'[:space:]]" /etc/dtu-setup/site.conf 2>/dev/null; then ok "Sustains Qumulo-share er sat"
    else fejl "SITE_SUSTAIN_Q_SHARE_QUMULO mangler: P-drevet vil ikke virke"; fi
  fi

  sec "Domæne"
  run "realm list" realm list
  if realm list 2>/dev/null | grep -q 'domain-name'; then
    ok "Meldt ind i domænet"
    if systemctl is-active --quiet sssd; then ok "SSSD kører"; else fejl "SSSD kører ikke"; fi
  else obs "Ikke meldt ind i domænet endnu"; fi
  run "Tid" timedatectl

  # Her røres mapperne ikke: hver adgang kan være et login-forsøg.
  sec "Netværksdrev"
  run "drives.conf" cat /etc/dtu-setup/drives.conf
  run "CIFS-linjer i fstab" grep -E '[[:space:]]cifs[[:space:]]' /etc/fstab
  run "Monteret nu" findmnt -t cifs,smb3,autofs -o TARGET,SOURCE,FSTYPE
  run "Automounts" systemctl list-units --type=automount --all --no-pager --plain
  run "Netværks-hook'ens log" tail -40 /var/log/dtu-drives-reselect.log
  if [[ -f /etc/dtu-setup/drives.conf ]]; then
    TARGET="$(sed -n 's/^TARGET=//p' /etc/dtu-setup/drives.conf)"
    case "$TARGET" in
      dfs-root) obs "Drevene bruger DFS-roden, hvor P-drevet fejler. Er maskinen på et net, hvor Qumulo kan nås?" ;;
      *) ok "Drevene er sat op (mål: ${TARGET:-ukendt})" ;;
    esac
    if [[ -f /usr/local/bin/dtu-drives-reselect.sh && ! -f /usr/local/lib/dtu-setup/common.sh ]]; then
      obs "Netværks-hook'en mangler common.sh (kendt fejl til og med v1.9.4): drevene skifter ikke ved netskift"
    fi
    if grep -E '[[:space:]]cifs[[:space:]]' /etc/fstab | grep -q 'dir_mode=0770'; then
      obs "Drevene kan åbnes af andre domænebrugere (rettet efter v1.9.4)"
    fi
  else obs "Netværksdrevene er ikke sat op endnu"; fi

  sec "Net"
  run "Enheder" nmcli device
  run "Aktive forbindelser" nmcli -t -f NAME,TYPE,DEVICE connection show --active
  run "DNS" bash -c 'ls -l /etc/resolv.conf; resolvectl status | head -30'
fi

{
  echo "DTU Linux: tjek af installation"
  echo "Maskine:   $(hostname)   Tidspunkt: $(date '+%Y-%m-%d %H:%M')"
  echo "Kørt i:    $([[ $LIVE -eq 1 ]] && echo 'live-sessionen' || echo 'det installerede system')"
  echo "Resultat:  $BAD fejl, $NOTE at se på"
  echo ""
  cat "$SUM" "$DET"
} > "$OUT"
chmod 600 "$OUT" 2>/dev/null
if [[ -n "${SUDO_USER:-}" ]]; then chown "$SUDO_USER": "$OUT" 2>/dev/null; fi
sync

echo ""
sed -n '1,/^$/p' "$OUT"
cat "$SUM"
echo ""
echo "Gemt i: $OUT"
