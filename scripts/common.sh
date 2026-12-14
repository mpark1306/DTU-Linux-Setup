#!/usr/bin/env bash
###############################################################################
# DTU Linux Setup – Shared helpers for all module scripts
###############################################################################

# ─── Colours / helpers ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'
BOLD='\033[1m'; NC='\033[0m'

banner()  { echo -e "\n${CYAN}${BOLD}=== $1 ===${NC}\n"; }
ok()      { echo -e "${GREEN}✅ $1${NC}"; }
warn()    { echo -e "${YELLOW}⚠️  $1${NC}"; }
fail()    { echo -e "${RED}❌ $1${NC}"; }
# die MSG
# Som fail(), men afslutter. Ligger her fordi tpm2-rebind.sh kaldte den fire
# steder uden at nogen definerede den. Under 'set -e' blev hver fejlvej til
# 'die: command not found', exit 127, og beskeden naaede aldrig brugeren.
die()     { fail "$*"; exit 1; }

need_root() {
  if [[ $EUID -ne 0 ]]; then
    fail "This module must be run as root (use sudo)."
    exit 1
  fi
}

# ─── Site configuration ─────────────────────────────────────────────────────
# Sources /etc/dtu-setup/site.conf (or the department profile) if present, then
# fills in defaults so scripts can reference $SITE_* without repeating fallback
# logic.
#
# Two classes of variable:
#
#   • Values that are the same across every DTU site (AD realm, DTUSecure SSID,
#     WebPrint URL, …) get a real default here.
#   • Values that identify specific infrastructure (file servers, print server,
#     Defender onboarding URL, AD admin group) get NO default. A missing
#     site.conf must stop the module, not make it run against a placeholder
#     host — that is exactly how the 2026.07.01 image shipped broken.
#
# Modules declare what they actually need with site_require (see below).

# Path of the config file that was sourced; empty when none was found.
SITE_CONF_LOADED=""

# site_is_placeholder VALUE
# True when a value is unset, empty, or still holds a template placeholder.
# Such a value must never reach a mount command or a download URL.
#
# Any value containing an <angle-bracketed> token counts, whether it is the
# whole value (`<fileserver>`) or embedded in a URL
# (`https://<defender-host>/download/...`). No legitimate hostname, share or
# URL contains angle brackets, so this is safe to apply broadly.
site_is_placeholder() {
  local v="${1-}"
  [[ -z "$v" ]] && return 0
  [[ "$v" == *"<"*">"* ]] && return 0
  # Text left behind by an over-eager search-and-replace in earlier releases.
  [[ "$v" == *"konfigureret via site.conf"* ]] && return 0
  return 1
}

# site_require VAR [VAR...]
# Stops the module with an actionable message if any named SITE_* variable is
# unset, empty, or still a placeholder. Call it near the top of a module and
# list only the variables that module actually uses.
site_require() {
  local missing=() v
  for v in "$@"; do
    if site_is_placeholder "${!v-}"; then
      missing+=("$v")
    fi
  done
  (( ${#missing[@]} == 0 )) && return 0

  fail "Site configuration is missing or incomplete."
  echo ""
  if [[ -n "$SITE_CONF_LOADED" ]]; then
    echo "  Loaded: $SITE_CONF_LOADED"
    echo "  These variables are unset or still hold a template placeholder:"
  else
    echo "  No site configuration was found. Looked for:"
    echo "    /etc/dtu-setup/dtu-${DTU_DEPARTMENT:-<department>}.env"
    echo "    ${SITE_CONF:-/etc/dtu-setup/site.conf}"
    echo ""
    echo "  This module requires:"
  fi
  for v in "${missing[@]}"; do
    echo "    • $v"
  done
  echo ""
  echo "  Install a site profile, then run the module again:"
  echo "    sudo install -d /etc/dtu-setup"
  echo "    sudo install -m 0644 <profile>.env /etc/dtu-setup/site.conf"
  echo ""
  echo "  See data/site.conf.example for every supported variable. DTU staff"
  echo "  can request the ready-made Sustain / AIT profiles from the maintainer."
  exit 1
}

load_site_conf() {
  local dept="${DTU_DEPARTMENT:-}"
  local dept_conf="/etc/dtu-setup/dtu-${dept}.env"
  local default_conf="${SITE_CONF:-/etc/dtu-setup/site.conf}"

  if [[ -n "$dept" && -r "$dept_conf" ]]; then
    # shellcheck disable=SC1090
    source "$dept_conf"
    SITE_CONF_LOADED="$dept_conf"
  elif [[ -r "$default_conf" ]]; then
    # shellcheck disable=SC1090
    source "$default_conf"
    SITE_CONF_LOADED="$default_conf"
  fi

  # site.conf is often installed straight from a department profile
  # (dtu-ait.env / dtu-sustain.env), which hardcodes DTU_DEPARTMENT itself. That
  # would silently override the department the GUI/env file already chose
  # (e.g. "sustain" script env clobbered by a leftover "ait" in site.conf).
  # The caller-supplied value always wins.
  if [[ -n "$dept" ]]; then
    DTU_DEPARTMENT="$dept"
  fi

  # ── Defaults that are valid at every DTU site ──────────────────────────────
  : "${SITE_AD_DOMAIN:=WIN.DTU.DK}"
  : "${SITE_AD_REALM:=win.dtu.dk}"
  : "${SITE_USERS_BASE:=Users}"
  : "${SITE_MDRIVE_BASE:=Users\$}"
  : "${SITE_SUSTAIN_Q_SHARE:=Qdrev/SUS}"
  : "${SITE_SUSTAIN_P_SUBPATH:=Qdrev/SUS/Personal}"
  : "${SITE_WEBPRINT_URL:=https://webprint.dtu.dk}"
  # Stavet som nettet selv sender det: et WiFi-navn skelner mellem store og
  # små bogstaver, og "DTUSecure" forbandt aldrig.
  : "${SITE_WIFI_SSID:=DTUsecure}"
  : "${SITE_WIFI_IDENTITY_SUFFIX:=@win.dtu.dk}"
  # Tom som standard: det rigtige domaene er DTU's RADIUS-server, og den skal
  # komme fra site.conf, ikke gaettes her. Tom betyder at certifikatet ikke
  # kontrolleres, og wifi.sh siger det hoejt.
  : "${SITE_WIFI_DOMAIN_SUFFIX_MATCH:=}"
  : "${SITE_HELPDESK_URL:=https://serviceportal.dtu.dk}"
  : "${SITE_HELPDESK_EMAIL:=ait@dtu.dk}"

  # ── Site-specific: deliberately no default ─────────────────────────────────
  # Empty means "not configured". Modules that need one call site_require and
  # stop with an actionable message instead of mounting //<fileserver>/...
  : "${SITE_AD_ADMIN_GROUP:=}"
  : "${SITE_FILE_SERVER:=}"
  : "${SITE_FILE_SERVER_QUMULO:=}"
  : "${SITE_MDRIVE_SERVER:=${SITE_FILE_SERVER}}"
  : "${SITE_AIT_O_SHARE:=}"
  # AIT's M- og O-drev ligger på DFS-roden: users/<bruger> eller
  # users/usersN/<bruger>, og Department/<institut>[/<mappe>]. Det er ikke
  # samme opbygning som Sustains Users$/UsersN, derfor egne variabler.
  : "${SITE_AIT_MDRIVE_SHARE:=users}"
  : "${SITE_AIT_O_BASE:=Department}"
  : "${SITE_PRINT_SERVER:=}"
  : "${SITE_DEFENDER_ONBOARDING_URL:=}"
  # Checksum af onboarding-scriptet. Tom = scriptet koeres ukontrolleret, og
  # defender.sh siger det hoejt og skriver den checksum det fik.
  : "${SITE_DEFENDER_ONBOARDING_SHA256:=}"
  # Domænecontrollere for Kerberos, mellemrumsadskilt. Navngives de, slipper
  # klienten for et DNS SRV-opslag ved hver billet — det er dét der gør det
  # første login langsomt på en kold cache. Ingen default: det er konkret
  # infrastruktur, og domain-join.sh lader krb5.conf være hvis den er tom.
  : "${SITE_AD_KDCS:=}"
  # access_provider i sssd.conf. Tom betyder "rør den ikke" — så står det
  # realm join skrev. Sættes den til fx "permit", må enhver domænebruger logge
  # ind på maskinen. Det er en adgangsbeslutning, ikke en hastighedsindstilling,
  # og derfor et bevidst valg i site.conf frem for en default.
  : "${SITE_AD_ACCESS_PROVIDER:=}"
  # Share names on the Qumulo backend. They differ from the DFS paths above
  # and are site-specific, so they get no default either.
  : "${SITE_SUSTAIN_Q_SHARE_QUMULO:=}"
  : "${SITE_SUSTAIN_P_SUBPATH_QUMULO:=${SITE_SUSTAIN_Q_SHARE_QUMULO:+${SITE_SUSTAIN_Q_SHARE_QUMULO}/Personal}}"

  # A template placeholder left in place is worse than no value at all: it
  # produces //<fileserver>/Qdrev/SUS rather than an error. Blank them so
  # site_require reports them as missing.
  local v
  for v in SITE_AD_ADMIN_GROUP SITE_FILE_SERVER SITE_FILE_SERVER_QUMULO \
           SITE_MDRIVE_SERVER SITE_AIT_O_SHARE SITE_PRINT_SERVER \
           SITE_DEFENDER_ONBOARDING_URL SITE_SUSTAIN_Q_SHARE_QUMULO \
           SITE_AD_KDCS SITE_AD_ACCESS_PROVIDER \
           SITE_SUSTAIN_P_SUBPATH_QUMULO; do
    if site_is_placeholder "${!v-}"; then
      printf -v "$v" '%s' ""
    fi
  done

  export SITE_CONF_LOADED
  export SITE_AD_DOMAIN SITE_AD_REALM SITE_AD_ADMIN_GROUP
  export SITE_AD_KDCS SITE_AD_ACCESS_PROVIDER
  export SITE_FILE_SERVER SITE_FILE_SERVER_QUMULO SITE_USERS_BASE
  export SITE_SUSTAIN_Q_SHARE SITE_SUSTAIN_P_SUBPATH SITE_AIT_O_SHARE
  export SITE_SUSTAIN_Q_SHARE_QUMULO SITE_SUSTAIN_P_SUBPATH_QUMULO
  export SITE_MDRIVE_SERVER SITE_MDRIVE_BASE SITE_AIT_MDRIVE_SHARE SITE_AIT_O_BASE
  export SITE_PRINT_SERVER SITE_WEBPRINT_URL
  export SITE_WIFI_SSID SITE_WIFI_IDENTITY_SUFFIX SITE_WIFI_DOMAIN_SUFFIX_MATCH
  export SITE_DEFENDER_ONBOARDING_URL SITE_DEFENDER_ONBOARDING_SHA256
  export SITE_HELPDESK_URL SITE_HELPDESK_EMAIL
}

# Auto-load on source so every module script sees $SITE_* variables.
load_site_conf

# ─── Credential helpers ─────────────────────────────────────────────────────
# Scripts receive credentials via environment variables set by the GUI.
# If not set, fall back to interactive prompts (for CLI usage).
get_username() {
  if [[ -n "${DTU_USERNAME:-}" ]]; then
    echo "$DTU_USERNAME"
  else
    read -rp "Enter domain username (e.g. mpark): " _u
    echo "$_u"
  fi
}

get_password() {
  if [[ -n "${DTU_PASSWORD:-}" ]]; then
    echo "$DTU_PASSWORD"
  else
    read -rsp "Enter password: " _p; echo >&2
    echo "$_p"
  fi
}

get_admin_password() {
  if [[ -n "${DTU_ADMIN_PASSWORD:-}" ]]; then
    echo "$DTU_ADMIN_PASSWORD"
  else
    read -rsp "Enter domain admin password: " _p; echo >&2
    echo "$_p"
  fi
}

# ─── APT lock helper ────────────────────────────────────────────────────────
# Wait for dpkg / apt locks to be released before running apt-get.
# Call: apt_wait  (before the first apt-get in a module)
apt_wait() {
  local max_wait=120   # seconds
  local waited=0
  while fuser /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock &>/dev/null 2>&1; do
    if (( waited == 0 )); then
      warn "Waiting for apt/dpkg lock to be released..."
    fi
    sleep 2
    waited=$((waited + 2))
    if (( waited >= max_wait )); then
      fail "Timed out waiting for apt lock after ${max_wait}s"
      return 1
    fi
  done
}

# ─── Udgave og version ──────────────────────────────────────────────────────
# Fleeten koerer baade 24.04 og 26.04 i overgangsperioden, og de samme
# modulscripts skal virke paa begge. Disse tre er det ene sted der kender
# udgaven, i stedet for et '. /etc/os-release' spredt ud over scriptene.
#
# ROOT-argumentet gaelder alle tre og goer dem chroot-bevidste: imagebygningen
# skal spoerge om chrootens udgave, ikke byggevaertens.
#
# FAELDE: 'v="$(ubuntu_version)"' afslutter et script under 'set -e' naar
# maskinen ikke er Ubuntu, fordi en tildelings status ER substitutionens.
# Skriv 'v="$(ubuntu_version || true)"' og test bagefter om v er tom, eller
# brug version_at_least, som haandterer det selv.

# os_release_value KEY [ROOT]
# Ekkoer vaerdien af KEY. Return 1 hvis hverken filen eller noeglen findes.
#
# Filen kildes ikke ind i vores eget shell. Den saetter ID, VERSION_ID, NAME og
# et dusin andre navne i global scope, hvilket er praecis den faelde de
# spredte '. /etc/os-release'-kald sidder i.
os_release_value() {
  local key="$1" root="${2-}" f v
  for f in "${root}/etc/os-release" "${root}/usr/lib/os-release"; do
    if [[ -r "$f" ]]; then
      v="$(sed -n "s/^${key}=\(.*\)$/\1/p" "$f" | head -1)"
      v="${v%\"}"; v="${v#\"}"
      v="${v%\'}"; v="${v#\'}"
      if [[ -n "$v" ]]; then printf '%s' "$v"; return 0; fi
    fi
  done
  return 1
}

# ubuntu_version [ROOT]
# Ekkoer "24.04" eller "26.04". Return 1 hvis ID ikke er ubuntu, saa et kald
# paa en anden distro giver en tydelig fejl frem for en tom sammenligning der
# tilfaeldigvis er falsk.
ubuntu_version() {
  local root="${1-}" id ver
  id="$(os_release_value ID "$root")" || return 1
  [[ "$id" == "ubuntu" ]] || return 1
  ver="$(os_release_value VERSION_ID "$root")" || return 1
  printf '%s' "$ver"
}

# version_at_least MIN [ROOT]
# Sand hvis maskinens udgave er MIN eller nyere. Bruges til at forgrene:
#   if version_at_least 26.04; then ... fi
#
# Sammenligningen er numerisk per felt. En strengsammenligning rammer
# "24.04 < 26.04" ved held og tager fejl paa "9.10 < 24.04". 10#-praefikset er
# noedvendigt fordi 04 ellers laeses som oktal, hvilket spraenger den dag et
# felt er 08 eller 09.
#
# NB: 'if', ikke '&&'. Under 'set -e' ville en falsk '[[ ]] && x' afslutte hele
# det kaldende script, jf. kommentaren ved cifs_start_automount nedenfor.
version_at_least() {
  local min="$1" root="${2-}" cur
  cur="$(ubuntu_version "$root")" || return 1
  local cur_maj cur_min min_maj min_min
  cur_maj="${cur%%.*}"
  cur_min="${cur#*.}"
  if [[ "$cur_min" == "$cur" ]]; then cur_min=0; fi
  cur_min="${cur_min%%.*}"
  min_maj="${min%%.*}"
  min_min="${min#*.}"
  if [[ "$min_min" == "$min" ]]; then min_min=0; fi
  min_min="${min_min%%.*}"
  if (( 10#$cur_maj > 10#$min_maj )); then return 0; fi
  if (( 10#$cur_maj < 10#$min_maj )); then return 1; fi
  if (( 10#$cur_min >= 10#$min_min )); then return 0; fi
  return 1
}

# in_chroot
# Sand hvis vi koerer i en chroot, fx under imagebygningen. Da er 'uname -r'
# byggemaskinens kerne og ikke maalmaskinens, saa 'linux-headers-$(uname -r)'
# henter headers til en kerne der aldrig kommer til at koere paa maskinen.
#
# systemd-detect-virt findes ikke i enhver minimal chroot, saa der er en
# faldback: i en chroot er /proc/1/root et andet inode end /. Kan ingen af de
# to svare, meldes 'nej', hvilket er den sikre retning: et forkert 'ja' ville
# springe et trin over paa en rigtig maskine.
in_chroot() {
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    if systemd-detect-virt --chroot >/dev/null 2>&1; then return 0; fi
  fi
  local pid1 root
  pid1="$(stat -Lc '%d:%i' /proc/1/root/. 2>/dev/null || true)"
  root="$(stat -Lc '%d:%i' /. 2>/dev/null || true)"
  if [[ -n "$pid1" && -n "$root" && "$pid1" != "$root" ]]; then return 0; fi
  return 1
}

# ─── CIFS mount helpers ─────────────────────────────────────────────────────
# Shared logic for the personal M-Drive (Users0..9 auto-discovery) and any
# fixed CIFS share, used by both the AIT and Sustain profiles on Ubuntu and
# Mirrors the proven approach from mount-mdrive-kubuntu.sh:
#   • real short-lived test-mounts to locate/verify a share (not smbclient ls)
#   • vers=3.0/ntlmssp/nodfs options that avoid the kernel DFS-referral bug
#   • systemd automount with nofail + idle-timeout so boot never hangs
CIFS_MOUNT_OPTS="vers=3.0,sec=ntlmssp,nosharesock,nodfs,iocharset=utf8,serverino"
# Til AIT's M- og O-drev. De ligger på en DFS-rod, og DFS-roden sender videre
# til den server, mappen faktisk ligger på. nodfs forbyder netop det, og så
# findes mappen ikke. Det var derfor vores søgning aldrig fandt M-drevet, mens
# AIT-supportens script med DFS slået til gjorde (test-PC, december 2026).
CIFS_DFS_OPTS="vers=3.1.1,sec=ntlmssp,nosharesock,iocharset=utf8,serverino"
# mount-timeout er det der afgør hvor længe skrivebordet står stille når
# serveren ikke kan nås. En automount afbryder ENHVER adgang til stien —
# Dolphins Places-panel, df, tab-completion, en shell hvis cwd ligger under
# — og kalderen sover uafbrydeligt indtil monteringen lykkes eller timer ud.
#
# Den stod på 30s, og systemd's default er 90s. Begge føles som en frossen
# maskine, og med idle-timeout bliver mountet droppet og forsøgt igen, så
# det gentager sig. 10s er stadig rigeligt til en server der svarer, og kort
# nok til at ligne en langsom mappe frem for et nedbrud.
CIFS_SYSTEMD_OPTS="_netdev,nofail,x-systemd.automount,x-systemd.idle-timeout=600,x-systemd.mount-timeout=10"

# Drevet er monteret med brugerens eget login, så alle, der må åbne mappen, har
# brugerens rettigheder på serveren. Gruppen er brugerens primære, som for alle
# er "domain users". Med 0770 kunne enhver anden domænebruger på maskinen læse
# og skrive i P- og M-drevet. Derfor kun ejeren.
CIFS_OWNER_ONLY="dir_mode=0700,file_mode=0600"

# Hvor ofte klienten spørger serveren, om den er der. Standarden er 60 s, og
# en mappe, der var åben, da nettet forsvandt, hang så i op til 206 s (Dolphin
# frøs på en HP ZBook 14/12 2026). Med 10 s: 56 s. Målt i en VM; udfald på 8,
# 15 og 30 s gav ingen fejl med nogen af dem, og med 10 s kom drevet hurtigere
# tilbage. Hook'en klarer nye adgange; det her er for det, der allerede er åbent.
CIFS_LIVENESS="echo_interval=10"

# ─── CIFS credentials file ──────────────────────────────────────────────────
# The Sustain profile keeps ONE credentials file per user, shared by Q-Drive
# and P-Drive and reused across targets: sustain_pick_target switches $SERVER
# between the Qumulo host and the DFS root at runtime, but the credentials are
# identical on both. The name is therefore derived from SITE_FILE_SERVER
# (configuration, fixed) and never from $SERVER.
#
# Releases up to v1.4.0 wrote the literal path `.smbcred-<fileserver>` — a
# scrubbed placeholder that leaked out of the template and into real machines.
# Writers now use cifs_creds_file; readers use cifs_creds_file_resolve so a
# machine set up by an older release keeps working until qdrive.sh reruns.

CIFS_CREDS_LEGACY_SUFFIX='.smbcred-<fileserver>'

# cifs_creds_file USERNAME → path a writer should create
cifs_creds_file() {
  local user="$1" tag
  tag="$(printf '%s' "${SITE_FILE_SERVER}" | cut -d. -f1)"
  printf '/home/%s/.smbcred-%s' "$user" "$tag"
}

# cifs_creds_file_resolve USERNAME → path a reader should use
# Prefers the current name, falls back to the legacy one if only that exists.
cifs_creds_file_resolve() {
  local user="$1" current legacy
  current="$(cifs_creds_file "$user")"
  legacy="/home/${user}/${CIFS_CREDS_LEGACY_SUFFIX}"
  if [[ -r "$current" ]]; then
    printf '%s' "$current"
  elif [[ -r "$legacy" ]]; then
    printf '%s' "$legacy"
  else
    printf '%s' "$current"
  fi
}

# cifs_creds_drop_legacy USERNAME
# Removes the legacy credentials file once the current one has been written.
# It holds a cleartext domain password, so leaving it behind is a real leak.
cifs_creds_drop_legacy() {
  local legacy="/home/$1/${CIFS_CREDS_LEGACY_SUFFIX}"
  [[ -e "$legacy" ]] || return 0
  rm -f "$legacy" && warn "Removed legacy credentials file ${legacy}"
}

# cifs_test_mount SERVER SHARE_PATH CREDS_FILE UID GID [MOUNT_OPTS]
# Attempts a short-lived CIFS mount to verify a share path is reachable.
# Returns 0 if it mounts (and cleanly unmounts), 2 if the server refused the
# login (mount error 13), 1 for anything else (typically: no such folder).
#
# 2 skal skelnes fra 1: hvert forsøg med en forkert adgangskode er et afvist
# login i AD, og en søgning gennem 17 mapper kan låse kontoen. Kalderne
# stopper derfor ved det første 2.
cifs_test_mount() {
  local server="$1" path="$2" creds="$3" uid="$4" gid="$5" opts="${6:-$CIFS_MOUNT_OPTS}"
  local tmp err
  tmp="$(mktemp -d /tmp/dtu-probe.XXXXXX)"
  if err="$(mount -t cifs "//${server}/${path}" "$tmp" \
       -o "credentials=${creds},uid=${uid},gid=${gid},${opts}" 2>&1 >/dev/null)"; then
    umount "$tmp" 2>/dev/null || umount -l "$tmp" 2>/dev/null || true
    rmdir "$tmp" 2>/dev/null || true
    return 0
  fi
  rmdir "$tmp" 2>/dev/null || true
  [[ "$err" == *"error(13)"* ]] && return 2
  return 1
}

# cifs_fqdn HOST
# Et kort servernavn (fx fileserver) får domænet på. DFS-henvisninger og
# Kerberos regner med det fulde navn.
cifs_fqdn() {
  local host="$1"
  if [[ "$host" == *.* ]]; then
    printf '%s\n' "$host"
  else
    printf '%s.%s\n' "$host" "${SITE_AD_REALM:-win.dtu.dk}"
  fi
}

# ait_o_share ANSWER
# Brugerens svar på "hvilket institut?" som sti på DFS-roden, fx "ADM/IT"
# -> "Department/ADM/IT". Skråstreger og mellemrum i enderne fjernes, og \
# fra Windows-vaner bliver til /. Tomt svar, eller et forsøg på at gå ud af
# Department, giver intet og 1: så sættes O-drevet ikke op.
ait_o_share() {
  local a="$1" part out=""
  a="${a//\\//}"
  a="$(printf '%s' "$a" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  local IFS=/
  for part in $a; do
    part="$(printf '%s' "$part" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$part" ]] && continue
    [[ "$part" == "." || "$part" == ".." ]] && return 1
    [[ "$part" =~ [[:cntrl:],] ]] && return 1
    out="${out:+${out}/}${part}"
  done
  [[ -n "$out" ]] || return 1
  printf '%s/%s\n' "${SITE_AIT_O_BASE:-Department}" "$out"
}

# cifs_host_up HOST [PORT] [TIMEOUT_SEC]
# Fast TCP reachability probe (no mount, no extra packages) used to detect
# whether the current network (wired / DTUSecure WiFi / VPN) can route to
# a given file server at all before attempting a CIFS mount.
# Portforespørgslen laves med Python, ikke med bash.
#
# Bash kan selv åbne en TCP-forbindelse gennem sin indbyggede netværks-
# pseudoenhed. Det er samtidig den primitiv en reverse shell er bygget af, og
# EDR-produkter signerer på den: en shell der åbner en rå TCP socket.
# Funktionelt er det her en portforespørgsel og ikke andet, men signaturen er
# den samme, og den udløste en alert hos DTU's sikkerhedsteam 14/9 2026.
#
# En sti-undtagelse i sensoren ville lære den at ignorere adfærden i stedet
# for at fjerne den, og den ville ikke dække de frittstående scripts, som med
# vilje kopieres til /tmp og køres derfra.
#
# En Python-proces der åbner en socket er derimod hverdagskost. Adfærden er
# den samme: forbind, lykkes eller fejl, inden for timeouten.
#
# Der er med vilje ikke noget tilbagefald til bash-metoden: et tilbagefald
# ville efterlade mønstret i filen, og en scanner der kigger på filindhold
# frem for på processer ville stadig reagere. python3 er en hård afhængighed
# af hele værktøjet — GUI'en er PyQt6 — så den findes på enhver maskine der
# kører det her.
CIFS_PROBE_PY='
import socket, sys
try:
    with socket.create_connection((sys.argv[1], int(sys.argv[2])),
                                  timeout=float(sys.argv[3])):
        pass
except OSError:
    sys.exit(1)
'

cifs_host_up() {
  local host="$1" port="${2:-445}" timeout_s="${3:-3}"
  [[ -n "$host" ]] || return 1
  python3 -c "$CIFS_PROBE_PY" "$host" "$port" "$timeout_s" 2>/dev/null
}

# sustain_pick_target USERNAME
# Picks the Q-Drive/P-Drive CIFS target for the Sustain profile based on
# which server is reachable right now, not just which is configured.
# DTUSecure WiFi and some VPN profiles cannot route to the Qumulo backend
# directly, so falling back to the DFS root keeps Q-Drive (and best-effort
# P-Drive) working there instead of failing outright. Sets SERVER,
# Q_SHARE_PATH, P_SHARE_PATH, CIFS_OPTS, TARGET_LABEL. Returns 1 if neither
# server is reachable.

# Stierne kan overskrives, så testene ikke læser maskinens egne filer.
DTU_DRIVES_CONF="${DTU_DRIVES_CONF:-/etc/dtu-setup/drives.conf}"
DTU_FSTAB="${DTU_FSTAB:-/etc/fstab}"

# drives_conf_set KEY VALUE
# Sætter én nøgle i drives.conf og lader resten stå. Gør intet, hvis filen
# ikke findes: den skrives af qdrive.sh, og uden den er maskinen ikke sat op.
# Værdien går ikke gennem sed, fordi share-navne kan indeholde '$' og '/'.
drives_conf_set() {
  local key="$1" val="$2" f="$DTU_DRIVES_CONF" tmp
  [[ -f "$f" ]] || return 0
  tmp="$(mktemp "${f}.XXXXXX")" || return 0
  grep -v "^${key}=" "$f" > "$tmp" || true
  printf '%s=%s\n' "$key" "$val" >> "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$f"
  return 0
}

# sustain_qumulo_q_share
# Navnet på Qumulo-sharen til Q-drevet, eller tom hvis det ikke kendes.
#
# Profilen er det rigtige sted for det, men siden 24/8 2026 gættes navnet ikke
# længere i koden, og Sustain-profilen i drift manglede nøglen. Så faldt hver
# maskine tilbage til DFS-roden, hvor P-drevet altid fejler med "permission
# denied", og netværks-hook'en skrev fstab om til DFS-roden ved første
# netskift. Derfor bruges også det, maskinen selv har kørt med:
#   1. SITE_SUSTAIN_Q_SHARE_QUMULO fra profilen.
#   2. Q_SHARE_QUMULO i drives.conf, som gemmes hver gang Qumulo vælges, så
#      navnet overlever et ophold på et net, hvor Qumulo ikke kan nås.
#   3. Q-drevets linje i fstab, når den peger på Qumulo-serveren.
sustain_qumulo_q_share() {
  local v="${SITE_SUSTAIN_Q_SHARE_QUMULO:-}"
  if [[ -z "$v" ]]; then
    v="$(sed -n 's/^Q_SHARE_QUMULO=//p' "$DTU_DRIVES_CONF" 2>/dev/null | head -1)"
  fi
  if [[ -z "$v" && -n "${SITE_FILE_SERVER_QUMULO:-}" ]]; then
    v="$(awk -v pre="//${SITE_FILE_SERVER_QUMULO}/" \
           '$2=="/mnt/Qdrev" && $3=="cifs" && index($1, pre)==1 { print substr($1, length(pre)+1); exit }' \
           "$DTU_FSTAB" 2>/dev/null)"
  fi
  if site_is_placeholder "$v"; then v=""; fi
  printf '%s' "$v"
}

# SERVER, Q_SHARE_PATH, P_SHARE_PATH, CIFS_OPTS, TARGET_LABEL and QUMULO_SHARE
# are the function's output: callers read them after it returns. QUMULO_SHARE
# is the Qumulo share if known, whatever the target, so callers can save it
# before they rewrite the fstab line it may have been read from.
# shellcheck disable=SC2034
sustain_pick_target() {
  local user="$1" q_share
  # Called from qdrive.sh, dtu-drives-reselect.sh and deploy-drives-autoswitch.sh.
  # Guard here as well so every caller gets the actionable message rather than
  # "neither server is reachable" when the real problem is a missing site.conf.
  site_require SITE_FILE_SERVER
  # Only usable when both the Qumulo host and its share names are known;
  # otherwise fall through to the DFS root rather than mounting a guessed path.
  q_share="$(sustain_qumulo_q_share)"
  QUMULO_SHARE="$q_share"
  if [[ -n "${SITE_FILE_SERVER_QUMULO:-}" && -n "$q_share" ]] \
     && cifs_host_up "$SITE_FILE_SERVER_QUMULO"; then
    SERVER="$SITE_FILE_SERVER_QUMULO"
    Q_SHARE_PATH="$q_share"
    P_SHARE_PATH="${SITE_SUSTAIN_P_SUBPATH_QUMULO:-${q_share}/Personal}/${user}"
    CIFS_OPTS="vers=3.0,sec=ntlmssp,nosharesock,nodfs"
    TARGET_LABEL="qumulo-direct"
    return 0
  fi
  if [[ -n "${SITE_FILE_SERVER_QUMULO:-}" && -z "$q_share" ]]; then
    warn "SITE_SUSTAIN_Q_SHARE_QUMULO mangler i site-profilen. Bruger DFS-roden, hvor P-drevet fejler med 'permission denied'. Tilføj nøglen til profilen." >&2
  fi
  if cifs_host_up "$SITE_FILE_SERVER"; then
    SERVER="$SITE_FILE_SERVER"
    Q_SHARE_PATH="$SITE_SUSTAIN_Q_SHARE"
    P_SHARE_PATH="${SITE_SUSTAIN_P_SUBPATH}/${user}"
    CIFS_OPTS="serverino"
    TARGET_LABEL="dfs-root"
    return 0
  fi
  return 1
}

# fstab_prune_backups FSTAB
# Beholder de fem nyeste .bak-dtu-kopier. Hook'en skriver fstab om ved hvert
# målskift, altså flere gange om dagen på en bærbar. Tidsstemplet i navnet er
# ældst først, når skallen sorterer.
fstab_prune_backups() {
  local all=("$1".bak-dtu-*)
  if (( ${#all[@]} > 5 )); then
    rm -f -- "${all[@]:0:${#all[@]}-5}"
  fi
  return 0
}

# cifs_tighten_fstab FSTAB
# Retter drev, der blev sat op før CIFS_OWNER_ONLY fandtes. Kun vores egne
# mountpoints: et drev, nogen selv har tilføjet, kan være delt med vilje.
cifs_tighten_fstab() {
  local f="$1" ours='[[:space:]]/mnt/(Qdrev|Personal|Mdrev|Odrev)[[:space:]]+cifs[[:space:]]' lines
  lines="$(grep -E "$ours" "$f" 2>/dev/null)" || return 0
  # Intet at gøre, når alle vores linjer allerede er rettet.
  if ! grep -qE 'dir_mode=0770|file_mode=0660' <<<"$lines" \
     && ! grep -qv 'echo_interval=' <<<"$lines"; then
    return 0
  fi
  cp -a "$f" "${f}.bak-dtu-$(date +%Y%m%d%H%M%S)" || return 1
  sed -i -E "\\#${ours}#{s/dir_mode=0770/dir_mode=0700/; s/file_mode=0660/file_mode=0600/; /echo_interval=/!s/(credentials=[^,[:space:]]*)/\\1,${CIFS_LIVENESS}/}" "$f"
  fstab_prune_backups "$f"
  ok "Network drives: owner-only access and a faster dead-server check (from the next time they are mounted)."
}

# sustain_write_fstab MOUNTPOINT P_MOUNTPOINT CREDS_FILE UID GID
# Writes the Q-Drive/P-Drive fstab lines using the SERVER/Q_SHARE_PATH/
# P_SHARE_PATH/CIFS_OPTS globals set by sustain_pick_target, replacing any
# prior entry for either mountpoint. Shared by qdrive.sh (initial setup)
# and dtu-drives-reselect.sh (re-run after a network change) so both stay
# in sync.
sustain_write_fstab() {
  local mp="$1" p_mp="$2" creds="$3" uid="$4" gid="$5"
  local fstab="/etc/fstab"

  # Back up before rewriting. dtu-drives-reselect.sh calls this from a
  # NetworkManager dispatcher hook, i.e. unattended on every network change —
  # a bad edit there would otherwise be unrecoverable at the next boot.
  cp -a "$fstab" "${fstab}.bak-dtu-$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
  fstab_prune_backups "$fstab"

  # Automount'en skal væk, før mapperne røres. Er den armet mod et mål, der
  # ikke virker, forsøger mkdir/chown at montere det, og mkdir -p fejler med
  # "Already exists" (set på SUS-EL-MPARK1 8/12 2026). Det er netop den
  # tilstand, reparationen og netværks-hook'en kaldes for at rette. Kalderne
  # arm'er igen med cifs_start_automount bagefter.
  cifs_stop_automount "$mp"
  cifs_stop_automount "$p_mp"

  mkdir -p "$mp" "$p_mp"
  chown "$uid:$gid" "$mp" "$p_mp"
  chmod 0700 "$mp" "$p_mp"

  local q_line="//${SERVER}/${Q_SHARE_PATH}  ${mp}  cifs  credentials=${creds},iocharset=utf8,uid=${uid},gid=${gid},${CIFS_OWNER_ONLY},${CIFS_LIVENESS},${CIFS_OPTS},${CIFS_SYSTEMD_OPTS}  0  0"
  local p_line="//${SERVER}/${P_SHARE_PATH}  ${p_mp}  cifs  credentials=${creds},iocharset=utf8,uid=${uid},gid=${gid},${CIFS_OWNER_ONLY},${CIFS_LIVENESS},${CIFS_OPTS},${CIFS_SYSTEMD_OPTS}  0  0"

  sed -i "\|[[:space:]]${mp}[[:space:]].*cifs|d" "$fstab" 2>/dev/null || true
  sed -i "\|[[:space:]]${p_mp}[[:space:]].*cifs|d" "$fstab" 2>/dev/null || true
  printf '%s\n%s\n' "$q_line" "$p_line" >> "$fstab"

  local m
  for m in "$mp" "$p_mp"; do
    if mount | grep -qE "[[:space:]]${m}[[:space:]]"; then
      umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || true
    fi
  done
}

# ait_pick_o_share
# Hvilken O-sti AIT-grenen skal sætte op. Brugerens svar (DTU_AIT_O_PATH)
# vinder, også et tomt, som betyder intet O-drev. Uden svar, fx når scriptet
# køres igen af en reparation, bruges det der blev valgt sidst (O_SHARE i
# drives.conf), og ellers profilens faste SITE_AIT_O_SHARE. Et svar, der ikke
# kan bruges, giver en advarsel på stderr og intet O-drev.
ait_pick_o_share() {
  local share
  if [[ -n "${DTU_AIT_O_PATH+x}" ]]; then
    [[ -n "$DTU_AIT_O_PATH" ]] || return 0
    if share="$(ait_o_share "$DTU_AIT_O_PATH")"; then
      printf '%s\n' "$share"
    else
      warn "'${DTU_AIT_O_PATH}' is not a usable institute folder. Skipping the O-Drive." >&2
    fi
    return 0
  fi
  if [[ -f "$DTU_DRIVES_CONF" ]] && grep -q '^O_SHARE=' "$DTU_DRIVES_CONF"; then
    grep '^O_SHARE=' "$DTU_DRIVES_CONF" | tail -n1 | cut -d= -f2-
    return 0
  fi
  [[ -z "${SITE_AIT_O_SHARE:-}" ]] || printf '%s\n' "$SITE_AIT_O_SHARE"
  return 0
}

# cifs_setup_share SERVER SHARE_PATH MOUNTPOINT CREDS_FILE UID GID [MOUNT_OPTS]
# Creates the mountpoint and writes/refreshes a single /etc/fstab line using
# the shared CIFS + systemd automount options. Any prior line for the same
# mountpoint is removed first, and the share is unmounted for a clean state.
# Mellemrum i stien skrives som \040, ellers deler fstab linjen der.
cifs_setup_share() {
  local server="$1" path="$2" mp="$3" creds="$4" uid="$5" gid="$6" opts="${7:-$CIFS_MOUNT_OPTS}"
  path="${path// /\\040}"
  local fstab="/etc/fstab"
  # Samme grund som i sustain_write_fstab: ingen armet automount under mkdir.
  cifs_stop_automount "$mp"
  mkdir -p "$mp"
  chown "$uid:$gid" "$mp"
  chmod 0700 "$mp"
  local line="//${server}/${path}  ${mp}  cifs  credentials=${creds},uid=${uid},gid=${gid},${CIFS_OWNER_ONLY},${CIFS_LIVENESS},${opts},${CIFS_SYSTEMD_OPTS}  0  0"
  sed -i "\|[[:space:]]${mp}[[:space:]].*cifs|d" "$fstab" 2>/dev/null || true
  printf '%s\n' "$line" >> "$fstab"
  if mount | grep -qE "[[:space:]]${mp}[[:space:]]"; then
    umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true
  fi
}

# cifs_start_automount MOUNTPOINT
# (Re)starts the systemd automount unit derived from the mountpoint path.
cifs_start_automount() {
  local mp="$1" unit
  unit="$(systemd-escape -p --suffix=automount "$mp")"
  systemctl restart "$unit" 2>/dev/null || systemctl start "$unit" || true
}

# cifs_automount_active MOUNTPOINT
# Er automount-enheden for stien slået til lige nu? Bruges til at afgøre om
# et drev skal genarmeres, uden at gemme tilstand i en fil der kan komme ud
# af trit med virkeligheden.
cifs_automount_active() {
  local unit
  unit="$(systemd-escape -p --suffix=automount "$1")"
  systemctl is-active --quiet "$unit"
}

# cifs_stop_automount MOUNTPOINT
# Afmonterer stien OG slår automount'en fra.
#
# At sænke mount-timeout til 10s gjorde frysningerne kortere, ikke færre. Så
# længe automount'en er armet mod en server der ikke svarer, blokerer hver
# eneste adgang til stien i 10 sekunder — og med idle-timeout droppes mountet
# og forsøges igen, så det gentager sig resten af dagen. Dolphins
# Places-panel, df, tab-completion og plasmashells egen mappe-overvågning
# rammer den alle sammen, og en plasmashell der sover uafbrydeligt i kernen
# er præcis det man ser som "Plasma er crashet".
#
# Er målet ikke til at nå, er den rigtige tilstand derfor ingen automount:
# så er /mnt/... en tom mappe der svarer med det samme. Hook'en armer den
# igen, næste gang serveren kan nås.
#
# Rækkefølgen er målt mod en server, der var væk (VM, 10/12 2026). "systemctl
# stop" blokerer i minutter, så længe drevet er monteret, fordi den bruger en
# almindelig umount. "umount -l" kobler drevet fra med det samme, men vender
# selv først tilbage, når kernen har opgivet at logge af serveren. Derfor først
# umount -l gennem systemd-run, så hverken vi, låsen i hook'en eller GUI'en
# venter på den, og derefter enhederne, som så går på et øjeblik.
cifs_stop_automount() {
  local mp="$1" amount_unit mount_unit _
  amount_unit="$(systemd-escape -p --suffix=automount "$mp")"
  mount_unit="$(systemd-escape -p --suffix=mount "$mp")"
  if cifs_is_mounted "$mp"; then
    systemd-run --quiet --no-block --collect umount -l "$mp" 2>/dev/null || true
    for _ in {1..30}; do
      cifs_is_mounted "$mp" || break
      sleep 0.1
    done
  fi
  systemctl stop "$amount_unit" 2>/dev/null || true
  systemctl stop "$mount_unit" 2>/dev/null || true
  # Eksplicit return: en &&-liste som sidste sætning ville give 1 og tage
  # kalderen ned under set -e.
  return 0
}

# cifs_is_mounted MOUNTPOINT
# Læser kernens tabel og rører ikke selve stien: det kan blokere, når serveren
# er væk, og en armet automount ville blive udløst. Kun cifs tæller, for
# automount'en står også i tabellen.
cifs_is_mounted() {
  awk -v mp="$1" '$2==mp && ($3=="cifs" || $3=="smb3") { found=1 } END { exit !found }' \
    "${DTU_MOUNTS:-/proc/self/mounts}" 2>/dev/null
}

# cifs_find_mdrive_subdir SERVER USERS_BASE USERNAME CREDS_FILE UID GID CACHE_FILE
# Locates the user's personal M-Drive folder by test-mounting
# USERS_BASE/Users0..Users9/USERNAME, honouring a cache file. Echoes the
# matching subdir (e.g. "Users7") on stdout and returns 0; returns 1 if none,
# 2 as soon as the server refuses the login (see cifs_test_mount).
cifs_find_mdrive_subdir() {
  local server="$1" base="$2" user="$3" creds="$4" uid="$5" gid="$6" cache="$7"
  local d cached rc
  if [[ -f "$cache" ]]; then
    cached="$(cat "$cache")"
    rc=0; cifs_test_mount "$server" "${base}/${cached}/${user}" "$creds" "$uid" "$gid" || rc=$?
    [[ $rc -eq 2 ]] && return 2
    if [[ $rc -eq 0 ]]; then
      printf '%s' "$cached"; return 0
    fi
  fi
  for d in Users0 Users1 Users2 Users3 Users4 Users5 Users6 Users7 Users8 Users9; do
    rc=0; cifs_test_mount "$server" "${base}/${d}/${user}" "$creds" "$uid" "$gid" || rc=$?
    [[ $rc -eq 2 ]] && return 2
    if [[ $rc -eq 0 ]]; then
      mkdir -p "$(dirname "$cache")"
      printf '%s' "$d" > "$cache"
      chown -R "$uid:$gid" "$(dirname "$cache")"
      printf '%s' "$d"; return 0
    fi
  done
  return 1
}

# cifs_find_mdrive_path SERVER SHARE USERNAME CREDS_FILE UID GID CACHE_FILE
# AIT's M-drev, i den rækkefølge AIT-supporten selv leder: SHARE/<bruger>,
# så SHARE/users1..users15/<bruger> og til sidst SHARE/users0/<bruger>, alle
# med DFS slået til. Den sidst fundne sti gemmes i CACHE_FILE og prøves først.
# Skriver stien (fx "users/users7/mpark") og giver 0; 1 hvis den ikke findes,
# 2 straks serveren afviser login'et.
cifs_find_mdrive_path() {
  local server="$1" share="$2" user="$3" creds="$4" uid="$5" gid="$6" cache="$7"
  local cand rc i
  local -a cands=()
  if [[ -s "$cache" ]]; then
    cands+=("$(cat "$cache")")
  fi
  cands+=("${share}/${user}")
  for i in {1..15} 0; do
    cands+=("${share}/users${i}/${user}")
  done
  for cand in "${cands[@]}"; do
    rc=0; cifs_test_mount "$server" "$cand" "$creds" "$uid" "$gid" "$CIFS_DFS_OPTS" || rc=$?
    [[ $rc -eq 2 ]] && return 2
    if [[ $rc -eq 0 ]]; then
      mkdir -p "$(dirname "$cache")"
      printf '%s' "$cand" > "$cache"
      chown -R "$uid:$gid" "$(dirname "$cache")" 2>/dev/null || true
      printf '%s\n' "$cand"; return 0
    fi
  done
  return 1
}

# ─── Resolve SCRIPT_DIR ─────────────────────────────────────────────────────
# Each module script should call: SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Then source common.sh: source "${SCRIPT_DIR}/../common.sh"
