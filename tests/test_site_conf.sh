#!/usr/bin/env bash
###############################################################################
# Smoke tests for the site-configuration layer in scripts/common.sh
#
# Covers the failure mode that shipped the broken 2026.07.01 image: a missing
# or placeholder-filled site.conf must stop a module, never silently produce
# //<fileserver>/... Run with: bash tests/test_site_conf.sh
###############################################################################
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMMON="${REPO_ROOT}/scripts/common.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok_()   { printf '  \033[0;32m✓\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad_()  { printf '  \033[0;31m✗\033[0m %s\n' "$1"; printf '      %s\n' "${2:-}"; FAIL=$((FAIL+1)); }
check() { # check DESCRIPTION EXPECTED ACTUAL
  if [[ "$2" == "$3" ]]; then ok_ "$1"; else bad_ "$1" "forventet [$2], fik [$3]"; fi
}

# Run a snippet with common.sh sourced against a given SITE_CONF.
with_conf() { # with_conf CONF_FILE SNIPPET
  SITE_CONF="$1" DTU_DEPARTMENT="${DTU_DEPARTMENT:-}" \
  DTU_DRIVES_CONF="${DTU_DRIVES_CONF:-$TMP/ingen-drives.conf}" \
  DTU_FSTAB="${DTU_FSTAB:-$TMP/ingen-fstab}" bash -c "
    source '$COMMON' >/dev/null 2>&1
    $2" 2>&1
}

echo "── site_is_placeholder ──────────────────────────────────────────"
: > "$TMP/empty.conf"
for v in "<fileserver>" "https://<defender-host>/x.py" "konfigureret via site.conf" ""; do
  out="$(with_conf "$TMP/empty.conf" "site_is_placeholder '$v' && echo YES || echo NO")"
  check "afviser [$v]" "YES" "$out"
done
for v in "fs.example.invalid" "https://def.example.invalid/onboard.py" "SOME-Admin-Group.invalid" 'share$/SUB' 'Users$'; do
  out="$(with_conf "$TMP/empty.conf" "site_is_placeholder '$v' && echo YES || echo NO")"
  check "accepterer [$v]" "NO" "$out"
done

echo
echo "── load_site_conf: placeholders tømmes, ægte værdier overlever ──"
cat > "$TMP/mixed.conf" <<'EOF'
SITE_FILE_SERVER="<fileserver>"
SITE_PRINT_SERVER="print.example.invalid"
SITE_DEFENDER_ONBOARDING_URL="https://<defender-host>/onboard.py"
SITE_AD_ADMIN_GROUP="Real-Admins.invalid"
EOF
check "placeholder-hostname tømmes"  ""                  "$(with_conf "$TMP/mixed.conf" 'printf "%s" "$SITE_FILE_SERVER"')"
check "ægte printserver bevares"     "print.example.invalid" "$(with_conf "$TMP/mixed.conf" 'printf "%s" "$SITE_PRINT_SERVER"')"
check "placeholder-i-URL tømmes"     ""                  "$(with_conf "$TMP/mixed.conf" 'printf "%s" "$SITE_DEFENDER_ONBOARDING_URL"')"
check "ægte admingruppe bevares"     "Real-Admins.invalid"       "$(with_conf "$TMP/mixed.conf" 'printf "%s" "$SITE_AD_ADMIN_GROUP"')"
check "site-uafhængig default sat"   "DTUsecure"         "$(with_conf "$TMP/mixed.conf" 'printf "%s" "$SITE_WIFI_SSID"')"
check "SITE_CONF_LOADED sat"         "$TMP/mixed.conf"   "$(with_conf "$TMP/mixed.conf" 'printf "%s" "$SITE_CONF_LOADED"')"

echo
echo "── site_require ─────────────────────────────────────────────────"
# site_require kalder exit, så kaldet skal isoleres i en subshell for at
# exitkoden kan aflæses — at det er nødvendigt er netop pointen med testen.
rc="$(with_conf "$TMP/mixed.conf" '( site_require SITE_FILE_SERVER ) >/dev/null 2>&1; echo $?')"
check "stopper (exit 1) ved manglende variabel" "1" "$rc"
rc="$(with_conf "$TMP/mixed.conf" 'site_require SITE_PRINT_SERVER >/dev/null 2>&1; echo $?')"
check "tillader (exit 0) ved gyldig variabel"   "0" "$rc"
msg="$(with_conf "$TMP/mixed.conf" 'site_require SITE_FILE_SERVER 2>&1 || true')"
case "$msg" in *SITE_FILE_SERVER*) ok_ "fejlbesked navngiver variablen";;
               *) bad_ "fejlbesked navngiver variablen" "fik: $msg";; esac
case "$msg" in *"$TMP/mixed.conf"*) ok_ "fejlbesked viser hvilken fil der blev læst";;
               *) bad_ "fejlbesked viser hvilken fil der blev læst" "fik: $msg";; esac

nofile="$(SITE_CONF="$TMP/findes-ikke.conf" bash -c "source '$COMMON'; site_require SITE_FILE_SERVER 2>&1 || true")"
case "$nofile" in *"No site configuration was found"*) ok_ "melder tydeligt når ingen config findes";;
                  *) bad_ "melder tydeligt når ingen config findes" "fik: $nofile";; esac

echo
echo "── cifs_creds_file: ingen placeholder i stien ───────────────────"
cat > "$TMP/good.conf" <<'EOF'
SITE_FILE_SERVER="fs.example.invalid"
EOF
p="$(with_conf "$TMP/good.conf" 'printf "%s" "$(cifs_creds_file testuser)"')"
check "afledt af SITE_FILE_SERVER" "/home/testuser/.smbcred-fs" "$p"
case "$p" in *"<"*) bad_ "sti indeholder ingen vinkelparentes" "fik: $p";;
             *) ok_ "sti indeholder ingen vinkelparentes";; esac

echo
echo "── sustain_pick_target: gætter aldrig en share-sti ──────────────"
cat > "$TMP/qumulo.conf" <<'EOF'
SITE_FILE_SERVER="dfs.example.invalid"
SITE_FILE_SERVER_QUMULO="qum.example.invalid"
SITE_SUSTAIN_Q_SHARE_QUMULO="ex-q$"
EOF
out="$(with_conf "$TMP/qumulo.conf" 'cifs_host_up() { true; }; sustain_pick_target u >/dev/null; printf "%s|%s|%s" "$TARGET_LABEL" "$Q_SHARE_PATH" "$P_SHARE_PATH"')"
check "Qumulo-mål når share er konfigureret" 'qumulo-direct|ex-q$|ex-q$/Personal/u' "$out"

cat > "$TMP/noqshare.conf" <<'EOF'
SITE_FILE_SERVER="dfs.example.invalid"
SITE_FILE_SERVER_QUMULO="qum.example.invalid"
EOF
out="$(with_conf "$TMP/noqshare.conf" 'cifs_host_up() { true; }; sustain_pick_target u >/dev/null 2>&1; printf "%s" "$TARGET_LABEL"')"
check "falder tilbage til DFS uden Qumulo-share" "dfs-root" "$out"

out="$(with_conf "$TMP/qumulo.conf" 'cifs_host_up() { false; }; sustain_pick_target u >/dev/null 2>&1; echo $?')"
check "fejler når ingen server kan nås" "1" "$out"

echo
echo "── sustain_pick_target: Qumulo-share fra maskinens egen tilstand ─"
# Profilen i drift manglede SITE_SUSTAIN_Q_SHARE_QUMULO, så alle faldt
# tilbage til DFS-roden, hvor P-drevet fejler (SUS-EL-MPARK1, 8/12 2026).
printf '%s\n' 'DEPARTMENT=sustain' 'Q_SHARE_QUMULO=mem-q$' > "$TMP/drives.conf"
out="$(DTU_DRIVES_CONF="$TMP/drives.conf" with_conf "$TMP/noqshare.conf" 'cifs_host_up() { true; }; sustain_pick_target u >/dev/null 2>&1; printf "%s|%s|%s" "$TARGET_LABEL" "$Q_SHARE_PATH" "$P_SHARE_PATH"')"
check "share fra drives.conf giver Qumulo" 'qumulo-direct|mem-q$|mem-q$/Personal/u' "$out"

out="$(DTU_DRIVES_CONF="$TMP/drives.conf" with_conf "$TMP/qumulo.conf" 'cifs_host_up() { true; }; sustain_pick_target u >/dev/null; printf "%s" "$Q_SHARE_PATH"')"
check "profilen vinder over drives.conf" 'ex-q$' "$out"

printf '%s\n' \
  '//other.example.invalid/wrong-q$  /mnt/Qdrev  cifs  credentials=/x  0  0' \
  '//qum.example.invalid/fst-q$  /mnt/Qdrev  cifs  credentials=/x  0  0' \
  '//qum.example.invalid/fst-q$/Personal/u  /mnt/Personal  cifs  credentials=/x  0  0' \
  > "$TMP/fstab"
out="$(DTU_FSTAB="$TMP/fstab" with_conf "$TMP/noqshare.conf" 'cifs_host_up() { true; }; sustain_pick_target u >/dev/null 2>&1; printf "%s|%s|%s" "$TARGET_LABEL" "$Q_SHARE_PATH" "$P_SHARE_PATH"')"
check "share fra fstab, kun fra Qumulo-serverens linje" 'qumulo-direct|fst-q$|fst-q$/Personal/u' "$out"

# Maskinen kører med Qumulo, men er på et net uden. fstab skrives om til
# DFS-roden lige bagefter, så navnet skal gives videre nu, ellers er det væk.
out="$(DTU_FSTAB="$TMP/fstab" with_conf "$TMP/noqshare.conf" 'cifs_host_up() { [[ "$1" != qum.* ]]; }; sustain_pick_target u >/dev/null 2>&1; printf "%s|%s" "$TARGET_LABEL" "${QUMULO_SHARE:-}"')"
check "share-navnet gives videre, også når målet er DFS" 'dfs-root|fst-q$' "$out"

printf '%s\n' '//dfs.example.invalid/Qdrev/X  /mnt/Qdrev  cifs  credentials=/x  0  0' > "$TMP/fstab-dfs"
out="$(DTU_FSTAB="$TMP/fstab-dfs" with_conf "$TMP/noqshare.conf" 'cifs_host_up() { true; }; sustain_pick_target u >/dev/null 2>&1; printf "%s" "$TARGET_LABEL"')"
check "en DFS-linje i fstab giver ikke et Qumulo-mål" "dfs-root" "$out"

msg="$(with_conf "$TMP/noqshare.conf" 'cifs_host_up() { true; }; sustain_pick_target u 2>&1 >/dev/null')"
case "$msg" in *SITE_SUSTAIN_Q_SHARE_QUMULO*) ok_ "advarer på stderr, når Qumulo-sharen mangler";;
               *) bad_ "advarer på stderr, når Qumulo-sharen mangler" "fik: $msg";; esac
msg="$(with_conf "$TMP/qumulo.conf" 'cifs_host_up() { true; }; sustain_pick_target u 2>&1 >/dev/null')"
check "ingen advarsel, når sharen er konfigureret" "" "$msg"

echo
echo "── drives_conf_set ──────────────────────────────────────────────"
printf '%s\n' 'DEPARTMENT=sustain' 'TARGET=dfs-root' 'Q_SHARE_QUMULO=old' > "$TMP/set.conf"
DTU_DRIVES_CONF="$TMP/set.conf" with_conf "$TMP/empty.conf" 'drives_conf_set Q_SHARE_QUMULO "a-q\$/sub"' >/dev/null
check "erstatter nøglen, også med \$ og /" 'a-q$/sub' "$(sed -n 's/^Q_SHARE_QUMULO=//p' "$TMP/set.conf")"
check "nøglen står én gang" "1" "$(grep -c '^Q_SHARE_QUMULO=' "$TMP/set.conf")"
check "andre nøgler bevares" "sustain|dfs-root" "$(sed -n 's/^DEPARTMENT=//p' "$TMP/set.conf")|$(sed -n 's/^TARGET=//p' "$TMP/set.conf")"
DTU_DRIVES_CONF="$TMP/findes-ikke.conf" with_conf "$TMP/empty.conf" 'drives_conf_set X y' >/dev/null
if [[ -e "$TMP/findes-ikke.conf" ]]; then bad_ "opretter ikke en manglende drives.conf" "filen blev oprettet"
else ok_ "opretter ikke en manglende drives.conf"; fi

echo
echo "─────────────────────────────────────────────────────────────────"
printf "%d bestået, %d fejlet\n" "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
