#!/usr/bin/env bash
###############################################################################
# DTU Linux – netværksdrev-diagnose (AIT og Sustain)
#
# Samler alt, der skal bruges til at fejlfinde O-, M-, Q- og P-drev på én
# maskine, i én mappe og ét tar.gz-arkiv. Ændrer intet på maskinen: ingen
# mounts, ingen ændringer i fstab, konfiguration eller tjenester.
#
#   sudo bash dtu-drives-diag.sh [--user BRUGER] [--test] [--out MAPPE]
#
#   --user BRUGER  Domænebrugeren, drevene tilhører. Standard: USERNAME i
#                  drives.conf, ellers den, der kørte sudo.
#   --test         Udløser hver CIFS-automount én gang og gemmer kernens svar.
#                  Det er ét login-forsøg pr. drev med den gemte adgangskode.
#                  Er den forkert, tæller hvert forsøg mod AD's spærregrænse,
#                  så kør ikke --test flere gange i træk.
#   --out MAPPE    Hvor rapporten lægges, fx USB-nøglen. Standard: mappen
#                  scriptet ligger i, hvis den er skrivbar, ellers /tmp.
#
# Dækker begge opsætninger:
#   • DTU Linux Setup (qdrive.sh): /etc/dtu-setup/drives.conf
#   • ait-drives fra imaget:       /etc/ait-drives/drives.conf, /usr/local/bin/ait-drives
#
# Adgangskoder kommer aldrig med. Credentials-filer beskrives (ejer,
# rettigheder, alder, hvilke nøgler, brugernavn), men password-linjen læses
# kun for at se, om den er tom. password=… i fstab og konfiguration maskeres.
# Rapporten indeholder interne servernavne: del den kun med IT.
###############################################################################
# Bevidst uden -e: en kommando, der fejler, er et fund og ikke et stop.
set -uo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Kør med sudo: sudo bash $0 $*" >&2
  exit 1
fi

DIAG_USER=""
DO_TEST=0
OUT_BASE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --user|--out)
      [[ $# -ge 2 && -n "$2" ]] || { echo "$1 kræver en værdi" >&2; exit 2; }
      if [[ "$1" == --user ]]; then DIAG_USER="$2"; else OUT_BASE="$2"; fi
      shift 2 ;;
    --test) DO_TEST=1; shift ;;
    -h|--help) sed -n '3,27p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Ukendt argument: $1 (se --help)" >&2; exit 2 ;;
  esac
done

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST="$(hostname -s 2>/dev/null || hostname)"
STAMP="$(date +%Y%m%d-%H%M%S)"
if [[ -z "$OUT_BASE" ]]; then
  if [[ -w "$HERE" ]]; then OUT_BASE="$HERE"; else OUT_BASE=/tmp; fi
fi
OUT="${OUT_BASE%/}/drev-diag-${HOST}-${STAMP}"
FILES="$OUT/filer"
REPORT="$OUT/rapport.txt"
SUMMARY="$OUT/opsummering.txt"
mkdir -p "$FILES" || { echo "Kan ikke oprette $OUT" >&2; exit 1; }

FINDINGS=()
KRB_OK=()
find_() { FINDINGS+=("$1"); }

# Maskerer alt, der ligner en adgangskode eller et token.
redact() {
  sed -E 's/((pass(word)?|secret|token|psk)[[:space:]]*[=:][[:space:]]*)[^,[:space:]]+/\1<skjult>/Ig'
}

sec() { printf '\n\n######## %s ########\n' "$1" >> "$REPORT"; }

# run TITEL KOMMANDO...  Kører med timeout, gemmer output og exitkode.
run() {
  local title="$1"; shift
  printf '\n── %s\n$ %s\n' "$title" "$*" >> "$REPORT"
  timeout 25 "$@" 2>&1 | redact >> "$REPORT"
  local rc="${PIPESTATUS[0]}"
  [[ "$rc" -eq 0 ]] || printf '[exit %s]\n' "$rc" >> "$REPORT"
  return 0
}

# Gemmer en kopi af en fil (maskeret) under filer/.
keep() {
  local src="$1" name
  [[ -f "$src" ]] || return 0
  name="$(printf '%s' "$src" | sed 's|^/||; s|/|__|g')"
  redact < "$src" > "$FILES/$name" 2>/dev/null
  return 0
}

conf_get() { # conf_get FIL NØGLE: værdien uden anførselstegn, eller tom
  [[ -r "$1" ]] || return 0
  sed -n "s/^[[:space:]]*$2=//p" "$1" 2>/dev/null | tail -1 | sed -E "s/^[\"']//; s/[\"'][[:space:]]*$//"
}

PROBE_PY='
import socket, sys
try:
    with socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=float(sys.argv[3])):
        pass
except OSError as e:
    print(e); sys.exit(1)
'
port_open() { timeout 10 python3 -c "$PROBE_PY" "$1" "${2:-445}" 4 2>&1; }

echo "Samler drev-diagnose til $OUT ..."
{
  echo "Drev-diagnose for ${HOST}"
  echo "Tidspunkt: $(date -Is)"
  echo "Kørt af: ${SUDO_USER:-root}   --test: $([[ $DO_TEST -eq 1 ]] && echo ja || echo nej)"
} > "$REPORT"

# ── Konfiguration og hvem drevene tilhører ──────────────────────────────────
DTU_DIR=/etc/dtu-setup
DTU_DRIVES="$DTU_DIR/drives.conf"
AIT_DRIVES=/etc/ait-drives/drives.conf
DEPT="$(cat "$DTU_DIR/department" 2>/dev/null)"
PROFILE=""
for f in "$DTU_DIR/dtu-${DEPT}.env" "$DTU_DIR/site.conf"; do
  [[ -n "$DEPT" || "$f" == */site.conf ]] || continue
  if [[ -r "$f" ]]; then PROFILE="$f"; break; fi
done

if [[ -z "$DIAG_USER" ]]; then
  DIAG_USER="$(conf_get "$DTU_DRIVES" USERNAME)"
  [[ -n "$DIAG_USER" ]] || DIAG_USER="$(conf_get "$AIT_DRIVES" USERNAME)"
  [[ -n "$DIAG_USER" ]] || DIAG_USER="$(conf_get "$AIT_DRIVES" USER)"
  [[ -n "$DIAG_USER" ]] || DIAG_USER="${SUDO_USER:-}"
fi

REALM_DOMAIN="$(timeout 10 realm list 2>/dev/null | sed -n 's/^[[:space:]]*domain-name: //p' | head -1)"
[[ -n "$REALM_DOMAIN" ]] || REALM_DOMAIN="$(conf_get "$PROFILE" SITE_AD_REALM)"
[[ -n "$REALM_DOMAIN" ]] || REALM_DOMAIN="win.dtu.dk"
REALM_UC="$(printf '%s' "$REALM_DOMAIN" | tr '[:lower:]' '[:upper:]')"

sec "1. System og versioner"
run "OS" cat /etc/os-release
run "Kerne" uname -a
run "Oppetid" uptime
for f in /etc/dtu-image-version "$DTU_DIR/installed-ref" "$DTU_DIR/ait-drives-version" "$DTU_DIR/department"; do
  run "$f" cat "$f"
done
run "Pakker" bash -c 'dpkg-query -W -f="\${Package} \${Version} \${db:Status-Abbrev}\n" cifs-utils keyutils smbclient sssd sssd-ad realmd adcli krb5-user ldap-utils "linux-image-$(uname -r)" dtu-sustain-setup repairbooth sudo sudo-rs coreutils rust-coreutils 2>&1'
run "ls-implementering (GNU eller Rust)" bash -c 'ls --version 2>&1 | head -1'
run "CIFS-modul" bash -c 'lsmod | grep -iE "^cifs|^smb" ; modinfo cifs 2>/dev/null | grep -E "^(version|filename)"'
run "request-key til cifs.upcall" bash -c 'ls -l /etc/request-key.d/ 2>&1; cat /etc/request-key.d/cifs* 2>/dev/null'

sec "2. DTU-konfiguration"
run "$DTU_DIR" ls -la "$DTU_DIR"
run "/etc/ait-drives" ls -la /etc/ait-drives
echo "Afdeling: ${DEPT:-ikke sat}   Profil læst: ${PROFILE:-ingen}   Bruger: ${DIAG_USER:-ukendt}   Domæne: $REALM_DOMAIN" >> "$REPORT"
for f in "$DTU_DIR"/*.env "$DTU_DIR/site.conf" "$DTU_DRIVES" "$AIT_DRIVES"; do
  [[ -f "$f" ]] || continue
  run "$f (uden kommentarer)" grep -vE '^[[:space:]]*(#|$)' "$f"
  keep "$f"
done
[[ -n "$DEPT" ]] || find_ "/etc/dtu-setup/department mangler: maskinen ved ikke, om den er AIT eller Sustain."
[[ -n "$PROFILE" ]] || find_ "Ingen site-profil fundet ($DTU_DIR/dtu-${DEPT:-<afdeling>}.env eller site.conf)."
if [[ ! -f "$DTU_DRIVES" && ! -f "$AIT_DRIVES" ]]; then
  find_ "Ingen drives.conf: drevene er aldrig sat op (hverken DTU Linux Setup eller ait-drives)."
fi
if [[ -f "$DTU_DRIVES" && -f "$AIT_DRIVES" ]]; then
  find_ "Både DTU Linux Setup og ait-drives har en drives.conf. To værktøjer kan sætte de samme drev op hver deres vej."
fi
if [[ -f "$AIT_DRIVES" ]] && grep -q "Seed skrevet af imaget" "$AIT_DRIVES"; then
  find_ "ait-drives står stadig med imagets seed: 'sudo ait-drives --user <bruger>' er aldrig kørt."
fi

sec "3. Værktøjer og netværks-hooks"
run "Drev-værktøjer i /usr/local/bin" bash -c 'ls -la /usr/local/bin | grep -iE "dtu|ait|drive|common"'
if [[ -x /usr/local/bin/ait-drives ]]; then
  run "ait-drives --version" /usr/local/bin/ait-drives --version
  run "ait-drives sha256" sha256sum /usr/local/bin/ait-drives
  keep /usr/local/bin/ait-drives
fi
if [[ -f /usr/local/bin/dtu-drives-reselect.sh && ! -f /usr/local/lib/dtu-setup/common.sh && ! -f /usr/local/bin/common.sh ]]; then
  find_ "Kendt fejl: /usr/local/bin/dtu-drives-reselect.sh mangler common.sh og stopper ved hvert netskift. Opdatér DTU Linux Setup, og kør Network Drives-modulet igen."
fi
run "NetworkManager dispatcher.d" ls -la /etc/NetworkManager/dispatcher.d
for f in /etc/NetworkManager/dispatcher.d/*; do
  [[ -f "$f" ]] || continue
  if grep -qiE "dtu|ait|cifs|drive" "$f" 2>/dev/null; then keep "$f"; fi
done
run "systemd-enheder fra drev-værktøjerne" bash -c 'systemctl list-unit-files --no-pager 2>/dev/null | grep -iE "ait|dtu|drive|sync-home"'

sec "4. fstab og mountpoints"
run "CIFS-linjer i /etc/fstab" grep -nE '^[^#].*[[:space:]]cifs[[:space:]]' /etc/fstab
run "fstab-sikkerhedskopier" bash -c 'ls -la /etc/fstab* 2>&1'
keep /etc/fstab
run "Monteret lige nu (cifs og autofs)" findmnt -t cifs,smb3,autofs
run "/mnt" ls -la /mnt

MPS=(); SRCS=(); OPTS=()
while read -r src mp fstype opts _; do
  [[ "$src" == \#* || -z "$src" ]] && continue
  [[ "$fstype" == cifs || "$fstype" == smb3 ]] || continue
  SRCS+=("$src"); MPS+=("$mp"); OPTS+=("$opts")
done < /etc/fstab
[[ ${#MPS[@]} -gt 0 ]] || find_ "Ingen CIFS-linjer i /etc/fstab: ingen drev er sat op på maskinen."

sec "5. systemd-automount pr. drev"
for i in "${!MPS[@]}"; do
  mp="${MPS[$i]}"
  au="$(systemd-escape -p --suffix=automount "$mp")"
  mu="$(systemd-escape -p --suffix=mount "$mp")"
  echo "" >> "$REPORT"
  echo "=== ${mp}  ←  ${SRCS[$i]}" >> "$REPORT"
  echo "Options: $(printf '%s' "${OPTS[$i]}" | redact)" >> "$REPORT"
  run "$au" systemctl show -p LoadState,ActiveState,SubState,Result "$au"
  run "$mu" systemctl show -p LoadState,ActiveState,SubState,Result,ExecMainStatus "$mu"
  run "journal for $mu (denne opstart)" journalctl -b -u "$mu" -u "$au" --no-pager -n 60
  state="$(systemctl show -p ActiveState --value "$au" 2>/dev/null)"
  # Tom betyder, at systemd ikke kunne spørges. Det er ikke et fund om drevet.
  if [[ -n "$state" && "$state" != active ]]; then
    find_ "${mp}: automount er '${state}', ikke active. Stien monteres ikke ved adgang."
  fi
  case "${OPTS[$i]}" in *x-systemd.automount*) ;; *) find_ "${mp}: fstab-linjen har ikke x-systemd.automount." ;; esac
done
run "Fejlede enheder" systemctl --failed --no-pager

sec "6. Credentials-filer (uden adgangskoder)"
CREDS=()
for o in "${OPTS[@]}"; do
  c="$(printf '%s' "$o" | tr ',' '\n' | sed -n 's/^cred\(entials\)\{0,1\}=//p' | head -1)"
  [[ -n "$c" ]] || continue
  case " ${CREDS[*]} " in *" $c "*) ;; *) CREDS+=("$c") ;; esac
done
for c in "${CREDS[@]}"; do
  echo "" >> "$REPORT"
  echo "=== $c" >> "$REPORT"
  if [[ ! -f "$c" ]]; then
    echo "FINDES IKKE" >> "$REPORT"
    find_ "Credentials-filen $c fra fstab findes ikke."
    continue
  fi
  stat -c 'Ejer %U:%G  rettigheder %a  ændret %y  størrelse %s' "$c" >> "$REPORT"
  age_days=$(( ( $(date +%s) - $(stat -c %Y "$c") ) / 86400 ))
  echo "Alder: ${age_days} dage" >> "$REPORT"
  echo "Nøgler: $(sed -n 's/^\([A-Za-z_]*\)=.*/\1/p' "$c" | tr '\n' ' ')" >> "$REPORT"
  cu="$(sed -n 's/^user\(name\)\{0,1\}=//p' "$c" | head -1 | tr -d '\r')"
  cd_="$(sed -n 's/^\(domain\|workgroup\)=//p' "$c" | head -1 | tr -d '\r')"
  echo "username=${cu}  domain=${cd_}" >> "$REPORT"
  if grep -qE '^pass(word)?=.+' "$c"; then
    # Kun længden. Den kan holdes op mod den rigtige adgangskode uden at vise den.
    plen="$(awk '/^pass(word)?=/{sub(/^[^=]*=/, ""); print length($0); exit}' "$c")"
    echo "password: udfyldt, ${plen} tegn" >> "$REPORT"
    CREDS_PW_LEN="$plen"
  else
    echo "password: TOM eller mangler" >> "$REPORT"
    find_ "Credentials-filen $c har ingen adgangskode."
  fi
  if grep -q $'\r' "$c"; then
    find_ "Credentials-filen $c har Windows-linjeskift (CRLF). mount.cifs læser så adgangskoden med et ekstra tegn."
  fi
  if grep -qE '[[:space:]]+$' "$c"; then
    find_ "Credentials-filen $c har mellemrum i slutningen af en linje."
  fi
  if [[ -n "$DIAG_USER" && -n "$cu" && "${cu,,}" != "${DIAG_USER,,}" ]]; then
    find_ "Credentials-filen $c er til '${cu}', men drevene tilhører '${DIAG_USER}'."
  fi
  CREDS_AGE_EPOCH="$(stat -c %Y "$c")"
done

sec "7. Brugeren og domænet"
if [[ -n "$DIAG_USER" ]]; then
  run "id $DIAG_USER" id "$DIAG_USER"
  run "getent passwd $DIAG_USER" getent passwd "$DIAG_USER"
  uh="$(getent passwd "$DIAG_USER" | cut -d: -f6)"
  for f in "$uh/.config/dtu-setup/ait-mdrive-subdir" "$uh/.config/dtu-setup/sustain-mdrive-subdir"; do
    [[ -f "$f" ]] && run "$f" cat "$f"
  done
  [[ -n "$uh" ]] && run "smbcred-filer i hjemmemappen" bash -c 'ls -la "$1"/.smbcred* 2>&1' _ "$uh"
fi
run "realm list" realm list
run "sssd" systemctl status sssd --no-pager -n 20
if command -v sssctl >/dev/null 2>&1; then
  run "sssctl domain-status" sssctl domain-status "$REALM_DOMAIN"
fi
run "Tid" timedatectl
run "Tidssynkronisering" bash -c 'timedatectl timesync-status 2>/dev/null || chronyc tracking 2>/dev/null'
if [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" != yes ]]; then
  find_ "Uret er ikke synkroniseret (NTP). Kerberos og AD afviser login, når uret går mere end 5 minutter forkert."
fi

# Spærret konto og skiftet adgangskode, uden at bruge en adgangskode: med
# maskinens egen konto (keytab) slås brugeren op i AD. Det er ikke et
# login-forsøg for brugeren og tæller ikke mod spærregrænsen.
if [[ -n "$DIAG_USER" ]] && command -v ldapsearch >/dev/null 2>&1 && command -v kinit >/dev/null 2>&1; then
  princ="$(klist -k /etc/krb5.keytab 2>/dev/null | awk '$2 ~ /\$@/ {print $2; exit}')"
  if [[ -n "$princ" ]]; then
    cc="$(mktemp /tmp/diag-cc.XXXXXX)"
    if KRB5CCNAME="FILE:$cc" timeout 15 kinit -k "$princ" >/dev/null 2>&1; then
      base="DC=$(printf '%s' "$REALM_DOMAIN" | sed 's/\./,DC=/g')"
      ad_out="$(KRB5CCNAME="FILE:$cc" timeout 20 ldapsearch -LLL -Q -Y GSSAPI -H "ldap://${REALM_DOMAIN}" -b "$base" \
        "(sAMAccountName=${DIAG_USER})" pwdLastSet lockoutTime badPwdCount badPasswordTime userAccountControl \
        msDS-User-Account-Control-Computed msDS-UserPasswordExpiryTimeComputed accountExpires 2>&1)"
      ad_txt="$(printf '%s\n' "$ad_out" | python3 -c '
import sys, datetime
def ft(v):
    v = int(v)
    if v in (0, 9223372036854775807): return "aldrig/0"
    return (datetime.datetime(1601,1,1) + datetime.timedelta(microseconds=v//10)).strftime("%Y-%m-%d %H:%M:%S UTC")
for line in sys.stdin:
    line = line.rstrip("\n")
    k, _, v = line.partition(": ")
    if k in ("pwdLastSet","lockoutTime","badPasswordTime","accountExpires","msDS-UserPasswordExpiryTimeComputed") and v.strip("-").isdigit():
        print(f"{k}: {v}  ({ft(v)})")
    else:
        print(line)
' 2>&1)"
      printf '\n── AD-opslag med maskinkontoen (%s)\n%s\n' "$princ" "$ad_txt" >> "$REPORT"
      computed="$(printf '%s\n' "$ad_out" | sed -n 's/^msDS-User-Account-Control-Computed: //p')"
      uac="$(printf '%s\n' "$ad_out" | sed -n 's/^userAccountControl: //p')"
      pls="$(printf '%s\n' "$ad_out" | sed -n 's/^pwdLastSet: //p')"
      if [[ -n "$computed" ]] && (( computed & 16 )); then
        find_ "AD: kontoen '${DIAG_USER}' er SPÆRRET lige nu (for mange forkerte adgangskoder)."
      fi
      if [[ -n "$computed" ]] && (( computed & 8388608 )); then
        find_ "AD: adgangskoden for '${DIAG_USER}' er UDLØBET."
      fi
      if [[ -n "$uac" ]] && (( uac & 2 )); then
        find_ "AD: kontoen '${DIAG_USER}' er DEAKTIVERET."
      fi
      if [[ -n "$pls" && -n "${CREDS_AGE_EPOCH:-}" && "$pls" =~ ^[0-9]+$ ]]; then
        pls_epoch=$(( pls / 10000000 - 11644473600 ))
        if (( pls_epoch > CREDS_AGE_EPOCH )); then
          find_ "Adgangskoden blev skiftet $(date -d "@$pls_epoch" '+%Y-%m-%d %H:%M'), EFTER credentials-filen blev skrevet $(date -d "@$CREDS_AGE_EPOCH" '+%Y-%m-%d %H:%M'). Drevene logger ind med den gamle adgangskode."
        fi
      fi
    else
      echo "AD-opslag sprunget over: kinit -k med $princ fejlede." >> "$REPORT"
    fi
    rm -f "$cc"
  fi
else
  echo "AD-opslag sprunget over (mangler ldapsearch/kinit eller bruger)." >> "$REPORT"
fi

sec "8. Netværk"
run "Adresser" ip -br addr
run "Ruter" ip route
run "Aktive forbindelser" nmcli -t -f NAME,TYPE,DEVICE connection show --active
run "VPN og tunneler" bash -c 'ip -br link | grep -iE "cscotun|tun|wg|tailscale|vpn"; pgrep -a "vpnagentd|openconnect|tailscaled|openvpn"'
run "resolv.conf" ls -l /etc/resolv.conf
run "resolv.conf indhold" cat /etc/resolv.conf
run "DNS (resolvectl)" resolvectl status
if [[ ! -L /etc/resolv.conf ]]; then
  find_ "/etc/resolv.conf er ikke et symlink (kendt Tailscale-fejl): DNS-søgedomænet kan mangle, og korte servernavne slås så ikke op."
fi

sec "9. Filservere: navneopslag og port 445"
SERVERS=()
add_server() { local s="$1"; [[ -n "$s" ]] || return 0; case " ${SERVERS[*]} " in *" $s "*) ;; *) SERVERS+=("$s") ;; esac; return 0; }
for s in "${SRCS[@]}"; do add_server "$(printf '%s' "$s" | sed 's|^//||; s|/.*||')"; done
for k in SITE_FILE_SERVER SITE_FILE_SERVER_QUMULO SITE_MDRIVE_SERVER; do add_server "$(conf_get "$PROFILE" "$k")"; done
for k in SERVER M_SERVER; do add_server "$(conf_get "$DTU_DRIVES" "$k")"; add_server "$(conf_get "$AIT_DRIVES" "$k")"; done
FSTAB_SERVERS=" $(for s in "${SRCS[@]}"; do printf '%s ' "$(printf '%s' "$s" | sed 's|^//||; s|/.*||')"; done)"
for s in "${SERVERS[@]}"; do
  echo "" >> "$REPORT"
  echo "=== $s" >> "$REPORT"
  names=("$s")
  [[ "$s" == *.* ]] || names+=("${s}.${REALM_DOMAIN}")
  for n in "${names[@]}"; do
    addr="$(timeout 10 getent ahostsv4 "$n" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')"
    echo "DNS $n: ${addr:-INTET SVAR}" >> "$REPORT"
  done
  addr="$(timeout 10 getent ahostsv4 "$s" 2>/dev/null | awk 'NR==1{print $1}')"
  in_fstab=0; [[ "$FSTAB_SERVERS" == *" $s "* ]] && in_fstab=1
  if [[ -z "$addr" ]]; then
    echo "Port 445: ikke testet (intet navneopslag)" >> "$REPORT"
    [[ $in_fstab -eq 1 ]] && find_ "Servernavnet '$s' fra fstab kan ikke slås op i DNS på det nuværende net."
    continue
  fi
  if res="$(port_open "$s" 445)"; then
    echo "Port 445: åben" >> "$REPORT"
  else
    echo "Port 445: LUKKET ($res)" >> "$REPORT"
    [[ $in_fstab -eq 1 ]] && find_ "Filserveren '$s' fra fstab svarer ikke på port 445 fra det nuværende net (VPN? DTUSecure?)."
  fi
done

# Kerberos: brugerens egen billet fra login, uden adgangskode. En afvist
# billet tæller ikke som et forkert login i AD, så det her kan køres, også når
# kontoen er tæt på at blive spærret. Svaret skiller tre tilfælde ad:
#   virker              adgang og konto er i orden: adgangskoden i filen er forkert
#   revoked             kontoen er spærret eller deaktiveret
#   access denied       kontoen er i orden, men har ikke adgang til mappen
if [[ -n "$DIAG_USER" ]] && id "$DIAG_USER" >/dev/null 2>&1; then
  uid="$(id -u "$DIAG_USER")"
  CC=()
  for ccf in /tmp/krb5cc_"${uid}"*; do
    if [[ -f "$ccf" ]]; then CC=(env KRB5CCNAME="FILE:$ccf"); break; fi
  done
  # Uden en fil bruges standardstedet, fx SSSD's KCM.
  asuser() { timeout 25 sudo -u "$DIAG_USER" "${CC[@]}" "$@" 2>&1; }
  run "Kerberos-billet" sudo -u "$DIAG_USER" "${CC[@]}" klist
  if ! sudo -u "$DIAG_USER" "${CC[@]}" klist -s 2>/dev/null; then
    find_ "${DIAG_USER} har ingen gyldig Kerberos-billet. Log ud og ind som ${DIAG_USER}, og kør scriptet igen fra den session, så kan kontoen testes uden adgangskode."
  else
    for s in "${SERVERS[@]}"; do
      fq="$s"; [[ "$s" == *.* ]] || fq="${s}.${REALM_DOMAIN}"
      out="$(asuser kvno "cifs/${fq}@${REALM_UC}")"
      printf '\n── kvno cifs/%s\n%s\n' "$fq" "$out" >> "$REPORT"
      if [[ "$out" == *"revoked"* ]]; then
        find_ "Kerberos svarer 'credentials have been revoked' for ${DIAG_USER}: kontoen er spærret eller deaktiveret i AD."
        KRB_REVOKED=1
        break
      fi
    done
    # Hver CIFS-linje i fstab, listet med billetten i stedet for filen.
    if [[ -z "${KRB_REVOKED:-}" ]] && command -v smbclient >/dev/null 2>&1; then
      for i in "${!SRCS[@]}"; do
        src="${SRCS[$i]#//}"; host="${src%%/*}"; rest="${src#*/}"
        share="${rest%%/*}"; sub=""; [[ "$rest" == */* ]] && sub="${rest#*/}"
        out="$(asuser smbclient "//${host}/${share}" --use-kerberos=required -c "ls \"${sub:+${sub}/}*\"" | tail -8)"
        printf '\n── %s med Kerberos-billet (smbclient)\n%s\n' "${MPS[$i]}" "$out" >> "$REPORT"
        case "$out" in
          *NT_STATUS_ACCESS_DENIED*) find_ "${MPS[$i]}: kontoen er i orden, men har ikke adgang til //${host}/${rest}." ;;
          *NT_STATUS_BAD_NETWORK_NAME*|*NT_STATUS_OBJECT_PATH_NOT_FOUND*|*NT_STATUS_OBJECT_NAME_NOT_FOUND*)
            find_ "${MPS[$i]}: //${host}/${rest} findes ikke på serveren." ;;
          *NT_STATUS_*|*failed*|*rror*) find_ "${MPS[$i]}: Kerberos-testen fejlede: $(printf '%s' "$out" | grep -m1 -oE 'NT_STATUS_[A-Z_]+|[^ ]*failed[^.]*')" ;;
          *) KRB_OK+=("${MPS[$i]}") ;;
        esac
      done
      if [[ ${#KRB_OK[@]} -gt 0 ]]; then
        find_ "Med Kerberos-billetten virker ${KRB_OK[*]}: konto og adgang er i orden. Afviser drevet alligevel login, er adgangskoden i credentials-filen forkert${CREDS_PW_LEN:+ (den har ${CREDS_PW_LEN} tegn)}. Kør Network Drives igen, og skriv adgangskoden omhyggeligt."
      fi
    fi
  fi
fi

sec "10. Kernens CIFS-log og drev-logs"
journalctl -k -b --no-pager 2>/dev/null | grep -iE 'cifs|smb|autofs' | tail -400 > "$FILES/kerne-cifs-denne-opstart.txt"
journalctl -k -b -1 --no-pager 2>/dev/null | grep -iE 'cifs|smb|autofs' | tail -200 > "$FILES/kerne-cifs-forrige-opstart.txt"
journalctl -b --no-pager 2>/dev/null | grep -iE 'mount\.cifs|cifs|ait-drives|dtu-drives|qdrive|autofs|automount' | redact | tail -400 > "$FILES/journal-drev.txt"
journalctl -b -u NetworkManager-dispatcher --no-pager -n 200 2>/dev/null | redact > "$FILES/nm-dispatcher.txt"
run "Seneste CIFS-linjer fra kernen" tail -60 "$FILES/kerne-cifs-denne-opstart.txt"
[[ -r /proc/fs/cifs/DebugData ]] && run "/proc/fs/cifs/DebugData" cat /proc/fs/cifs/DebugData
for f in /var/log/dtu-drives-reselect.log /var/log/ait-drives*.log /var/log/ait-drives/*.log /tmp/dtu-qdrive-*.log /tmp/ait-drives*.log; do
  [[ -f "$f" ]] || continue
  run "$f (sidste 80 linjer)" tail -80 "$f"
  keep "$f"
done

# ── --test: én adgang pr. drev, kernens svar gemmes ─────────────────────────
if [[ $DO_TEST -eq 1 && ${#MPS[@]} -gt 0 ]]; then
  sec "11. Test: én adgang pr. drev"
  echo "Tester ${#MPS[@]} drev, ét login-forsøg hver ..."
  for mp in "${MPS[@]}"; do
    cursor="$(journalctl -k -n 0 --show-cursor --no-pager 2>/dev/null | sed -n 's/^-- cursor: //p')"
    t0=$(date +%s)
    timeout 30 ls -A "$mp" >/dev/null 2>"$FILES/test-ls.err"; rc=$?
    t1=$(date +%s)
    printf '\n=== %s: ls exit %s efter %ss (%s)\n' "$mp" "$rc" "$((t1 - t0))" "$(tr '\n' ' ' < "$FILES/test-ls.err")" >> "$REPORT"
    findmnt "$mp" >> "$REPORT" 2>&1
    if [[ -n "$cursor" ]]; then
      journalctl -k --after-cursor="$cursor" --no-pager 2>/dev/null >> "$REPORT"
      journalctl -k --after-cursor="$cursor" --no-pager 2>/dev/null >> "$FILES/kerne-cifs-denne-opstart.txt"
    fi
    if [[ $rc -eq 0 ]] && findmnt -t cifs,smb3 "$mp" >/dev/null 2>&1; then
      echo "→ monteret" >> "$REPORT"
    else
      find_ "Test: ${mp} kunne ikke monteres (ls exit ${rc}). Se afsnit 11 i rapporten."
    fi
  done
  rm -f "$FILES/test-ls.err"
fi

# ── Kernens fejlkoder oversat ───────────────────────────────────────────────
KLOG="$FILES/kerne-cifs-denne-opstart.txt"
hint() { if grep -qiE "$1" "$KLOG" 2>/dev/null; then find_ "Kerneloggen: $2"; fi; return 0; }
NFAIL="$(grep -ciE 'STATUS_LOGON_FAILURE' "$KLOG" 2>/dev/null)"
if [[ "${NFAIL:-0}" -gt 0 ]]; then
  find_ "Kerneloggen: ${NFAIL} afviste logins siden opstart (forkert brugernavn eller adgangskode i credentials-filen, eller spærret konto). Hvert er et forkert forsøg i AD: prøv ikke at åbne drevene igen, før årsagen er fundet."
fi
hint 'STATUS_ACCOUNT_LOCKED_OUT' "AD-kontoen er spærret."
hint 'STATUS_PASSWORD_EXPIRED|STATUS_PASSWORD_MUST_CHANGE' "adgangskoden er udløbet eller skal skiftes."
hint 'STATUS_ACCOUNT_DISABLED' "AD-kontoen er deaktiveret."
hint 'STATUS_BAD_NETWORK_NAME|tree connect.*-2([^0-9]|$)|return code = -2([^0-9]|$)' "sharen eller stien findes ikke på serveren (forkert share-navn, eller forkert UsersN-mappe til M-drevet)."
# Ikke "return code = -13" alene: det står også efter et afvist login.
hint 'STATUS_ACCESS_DENIED|TCon.*-13' "adgang nægtet til sharen (rettigheder, eller en DFS-sti monteret med nodfs)."
# Ikke "DFS" alene: servernavne som ait-pdfs indeholder det.
hint 'DFS referral|get_dfs_referral|-EREMOTE|return code = -66' "DFS-henvisning fejler: stien er et DFS-link, som klienten ikke kan følge."
hint 'return code = -112|Host is down' "serveren svarer ikke (host down)."
hint 'return code = -113|No route to host' "ingen rute til serveren fra det nuværende net."
hint 'return code = -110|timed out' "timeout mod serveren."
hint 'return code = -95|Operation not supported' "SMB-version eller sikkerhedsindstilling understøttes ikke (vers=/sec=)."
hint 'key.*-126|cifs.upcall|Required key not available' "Kerberos-mount (sec=krb5) fandt ingen billet."

# ── Opsummering og arkiv ────────────────────────────────────────────────────
{
  echo "Drev-diagnose for ${HOST}, $(date '+%Y-%m-%d %H:%M')"
  echo "Afdeling: ${DEPT:-ikke sat}   Bruger: ${DIAG_USER:-ukendt}   Drev i fstab: ${#MPS[@]}"
  for i in "${!MPS[@]}"; do echo "  ${MPS[$i]}  ←  ${SRCS[$i]}"; done
  echo ""
  if [[ ${#FINDINGS[@]} -eq 0 ]]; then
    echo "Ingen automatiske fund. Se rapport.txt og kerneloggen under filer/."
  else
    echo "Automatiske fund:"
    for f in "${FINDINGS[@]}"; do echo "  • $f"; done
  fi
  [[ $DO_TEST -eq 1 ]] || { echo ""; echo "Kør med --test for at få kernens svar på én adgang pr. drev."; }
} > "$SUMMARY"
cat "$SUMMARY" "$REPORT" > "$OUT/.tmp" && mv "$OUT/.tmp" "$REPORT"

tar -czf "${OUT}.tar.gz" -C "$(dirname "$OUT")" "$(basename "$OUT")" 2>/dev/null
if [[ -n "${SUDO_USER:-}" ]]; then
  chown -R "$SUDO_USER": "$OUT" "${OUT}.tar.gz" 2>/dev/null
fi

echo ""
cat "$SUMMARY"
echo ""
echo "Rapport: $OUT/rapport.txt"
echo "Arkiv:   ${OUT}.tar.gz"
