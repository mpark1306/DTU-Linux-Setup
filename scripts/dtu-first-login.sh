#!/usr/bin/env bash
###############################################################################
# DTU – First-Login User Setup
# Deployed to /usr/local/bin/dtu-first-login.sh
#
# Runs on the user's first login via an autostart .desktop entry.
# Shows a welcome dialog, collects domain credentials, then
# runs Q/O-Drive, FollowMe and WiFi setup via pkexec.
###############################################################################
set -euo pipefail

MARKER="$HOME/.config/dtu-sustain-setup-done"

# Egen markør for skiftet af den lokale administratorkode.
#
# Den er adskilt fra MARKER, fordi de to ting kan gå galt hver for sig:
# afbryder brugeren resten af opsætningen, skal koden stadig skiftes, og
# færdiggør brugeren opsætningen uden at skifte koden, skal vi spørge igen
# ved næste login.
#
# Og den ligger systemvidt, ikke i $HOME. Der er én lokal administratorkonto
# på maskinen, ikke én per bruger. Lå markøren i hjemmemappen, ville bruger
# nummer to på en delt maskine blive bedt om at sætte en ny kode oven i den
# bruger nummer et lige har valgt, uden at nogen af dem vidste det.
ADMIN_PW_MARKER="/var/lib/dtu-setup/admin-password-changed"

# Rester fra dengang autostart-posten blev lagt i /etc/skel og kopieret ind i
# hver ny hjemmemappe. Den ligger nu i /etc/xdg/autostart og gælder alle
# sessioner; en per-bruger-kopi ville køre dialogen to gange.
STALE_USER_ENTRY="$HOME/.config/autostart/dtu-first-login.desktop"
rm -f "$STALE_USER_ENTRY" 2>/dev/null || true

# ── Read department config (written by qdrive.sh during admin setup) ─────────
DEPARTMENT="sustain"
if [[ -f /etc/dtu-setup/department ]]; then
  DEPARTMENT=$(cat /etc/dtu-setup/department)
fi
export DTU_DEPARTMENT="$DEPARTMENT"

# ── Already completed? ───────────────────────────────────────────────────────
#
# Bemaerk at der IKKE afsluttes her naar MARKER findes. Adgangskodetrinnet
# laengere nede har sin egen markoer og skal kunne koere paa en maskine hvor
# resten af opsaetningen for laengst er gjort. Den rigtige exit ligger lige
# foer velkomstdialogen.
if [[ -f "$MARKER" && -f "$ADMIN_PW_MARKER" ]]; then
    exit 0
fi

# ── Only for domain users ────────────────────────────────────────────────────
#
# Autostart-posten ligger systemvidt, så den udløses også for den lokale
# admin-konto der satte maskinen op. Opsætningen her henter netværksdrev og
# printere for en WIN-konto og giver ingen mening for en lokal bruger — og
# skrev den en markør, ville den rigtige bruger aldrig få dialogen.
#
# En domænebruger findes i getent, men ikke i /etc/passwd: den kommer fra
# SSSD. Det er den skelnen der tæller her, ikke UID-intervallet.
if grep -q "^${USER}:" /etc/passwd 2>/dev/null; then
    exit 0
fi
if ! getent passwd "$USER" >/dev/null 2>&1; then
    exit 0
fi

# ── Detect dialog tool ───────────────────────────────────────────────────────
if command -v kdialog &>/dev/null; then
    DIALOG="kdialog"
elif command -v zenity &>/dev/null; then
    DIALOG="zenity"
else
    echo "ERROR: Neither kdialog nor zenity found." >&2
    exit 1
fi

# ── Helper functions ─────────────────────────────────────────────────────────
show_message() {
    local title="$1" msg="$2"
    if [[ "$DIALOG" == "kdialog" ]]; then
        kdialog --title "$title" --msgbox "$msg"
    else
        zenity --info --title="$title" --text="$msg" --width=450
    fi
}

show_error() {
    local title="$1" msg="$2"
    if [[ "$DIALOG" == "kdialog" ]]; then
        kdialog --title "$title" --error "$msg"
    else
        zenity --error --title="$title" --text="$msg" --width=450
    fi
}

get_text() {
    local title="$1" label="$2" default="${3:-}"
    if [[ "$DIALOG" == "kdialog" ]]; then
        kdialog --title "$title" --inputbox "$label" "$default"
    else
        zenity --entry --title="$title" --text="$label" --entry-text="$default" --width=400
    fi
}

get_password() {
    local title="$1" label="$2"
    if [[ "$DIALOG" == "kdialog" ]]; then
        kdialog --title "$title" --password "$label"
    else
        zenity --password --title="$title" --width=400
    fi
}

ask_yesno() {
    local title="$1" msg="$2"
    if [[ "$DIALOG" == "kdialog" ]]; then
        kdialog --title "$title" --yesno "$msg"
    else
        zenity --question --title="$title" --text="$msg" --width=450
    fi
}

# Bjælken lukkes over D-Bus. 26.04 har kun qdbus6, 24.04 har qdbus. Uden den
# rigtige blev bjælken stående, også når arbejdet var færdigt, og det lignede
# et program, der hang (HP ZBook, 14/12 2026).
QDBUS="$(command -v qdbus6 || command -v qdbus || command -v qdbus-qt6 || echo qdbus)"

show_progress() {
    local title="$1" msg="$2" pid="$3" rc=0
    if [[ "$DIALOG" == "kdialog" ]]; then
        local dbusref
        dbusref=$(kdialog --title "$title" --progressbar "$msg" 0)
        # shellcheck disable=SC2086 # dbusref er to ord: tjeneste og sti
        "$QDBUS" $dbusref showCancelButton false 2>/dev/null || true
        wait "$pid" 2>/dev/null || rc=$?
        # shellcheck disable=SC2086
        "$QDBUS" $dbusref close 2>/dev/null || true
        return $rc
    else
        (
            while kill -0 "$pid" 2>/dev/null; do
                echo "# $msg"
                sleep 1
            done
        ) | zenity --progress --title="$title" --text="$msg" \
                   --pulsate --auto-close --no-cancel --width=400 2>/dev/null || true
        wait "$pid" 2>/dev/null || rc=$?
        return $rc
    fi
}

# ── Keyboard layout ─────────────────────────────────────────────────────────
#
# WHY THIS IS ASKED BEFORE THE PASSWORD
#
# The image ships with one layout. A user with a different physical keyboard
# types their domain password through the wrong map, the server rejects it,
# and nothing on screen explains why: the password field shows dots either
# way. So the layout is chosen first, applied to the running session
# immediately, and only then is the password asked for.
#
# WHAT "DEFAULT" MEANS HERE
#
# The layout is written to the system, not to this user's profile, because
# the login screen has to have it too. SDDM runs on X, and the X server reads
# /etc/X11/xorg.conf.d/00-keyboard.conf, which is exactly what
# "localectl set-x11-keymap" writes, along with /etc/default/keyboard for the
# console. Setting it per user in KDE would fix the session and leave the
# login screen on the old layout, which is the half that matters when you are
# typing a password you cannot see.

# Display name and xkb code in one list, so the two cannot drift apart.
KEYBOARD_CHOICES=(
    "Danish|dk"
    "English (US)|us"
    "English (UK)|gb"
    "German|de"
    "Norwegian|no"
    "Swedish|se"
    "Finnish|fi"
    "Icelandic|is"
    "French|fr"
    "Spanish|es"
    "Italian|it"
    "Dutch|nl"
    "Polish|pl"
    "Portuguese|pt"
    "Greek|gr"
    "Turkish|tr"
)

current_keyboard_layout() {
    local layout=""
    if command -v localectl >/dev/null 2>&1; then
        layout="$(localectl status 2>/dev/null \
                  | awk -F: '/X11 Layout/{gsub(/[[:space:]]/,"",$2); print $2; exit}')"
    fi
    if [[ -z "$layout" && -r /etc/default/keyboard ]]; then
        layout="$(awk -F'"' '/^XKBLAYOUT=/{print $2; exit}' /etc/default/keyboard)"
    fi
    # A machine can carry several layouts, "dk,us". The first one is the
    # active default, and that is what the dialog should preselect.
    layout="${layout%%,*}"
    printf '%s\n' "${layout:-dk}"
}

keyboard_name_for_code() {
    local code="$1" entry
    for entry in "${KEYBOARD_CHOICES[@]}"; do
        if [[ "${entry##*|}" == "$code" ]]; then
            printf '%s\n' "${entry%%|*}"
            return 0
        fi
    done
    return 1
}

keyboard_code_for_name() {
    local name="$1" entry
    for entry in "${KEYBOARD_CHOICES[@]}"; do
        if [[ "${entry%%|*}" == "$name" ]]; then
            printf '%s\n' "${entry##*|}"
            return 0
        fi
    done
    return 1
}

ask_keyboard_layout() {
    local current="$1" default_name names=() entry valgt
    for entry in "${KEYBOARD_CHOICES[@]}"; do
        names+=("${entry%%|*}")
    done
    if ! default_name="$(keyboard_name_for_code "$current")"; then
        default_name="${names[0]}"
    fi

    if [[ "$DIALOG" == "kdialog" ]]; then
        valgt="$(kdialog --title "${DEPT_LABEL} – Keyboard layout" \
                         --combobox "Which keyboard layout does this machine use?" \
                         "${names[@]}" --default "$default_name")" || return 1
    else
        valgt="$(zenity --list --title="${DEPT_LABEL} – Keyboard layout" \
                        --text="Which keyboard layout does this machine use?" \
                        --column="Layout" "${names[@]}" --height=420)" || return 1
    fi
    [[ -n "$valgt" ]] || return 1
    keyboard_code_for_name "$valgt"
}

apply_keyboard_layout() {
    local code="$1" model=""

    if [[ -r /etc/default/keyboard ]]; then
        model="$(awk -F'"' '/^XKBMODEL=/{print $2; exit}' /etc/default/keyboard)"
    fi
    if [[ -z "$model" ]]; then
        model="pc105"
    fi

    # First try localectl as the user. The PolicyKit module already grants
    # domain users org.freedesktop.locale1.set-keyboard, so on a fully set up
    # machine this succeeds with no prompt at all.
    if command -v localectl >/dev/null 2>&1 \
       && localectl set-x11-keymap "$code" "$model" "" "" 2>/dev/null; then
        return 0
    fi

    # Otherwise do it with rights. The two files written here are the same
    # two that systemd-localed would have written; this is the fallback for a
    # machine where the polkit rules are not in place yet, which is exactly
    # the machine a first login happens on.
    pkexec bash -s <<WRAPEOF || return 1
#!/usr/bin/env bash
set -euo pipefail
code=$(printf '%q' "$code")
model=$(printf '%q' "$model")

if command -v localectl >/dev/null 2>&1 \
   && localectl set-x11-keymap "\$code" "\$model" "" ""; then
    exit 0
fi

printf 'XKBMODEL="%s"\nXKBLAYOUT="%s"\nXKBVARIANT=""\nXKBOPTIONS=""\nBACKSPACE="guess"\n' \
    "\$model" "\$code" > /etc/default/keyboard

install -d -m 0755 /etc/X11/xorg.conf.d
printf 'Section "InputClass"\n        Identifier "system-keyboard"\n        MatchIsKeyboard "on"\n        Option "XkbLayout" "%s"\n        Option "XkbModel" "%s"\nEndSection\n' \
    "\$code" "\$model" > /etc/X11/xorg.conf.d/00-keyboard.conf
chmod 0644 /etc/X11/xorg.conf.d/00-keyboard.conf
WRAPEOF
}

choose_keyboard_layout() {
    local current code navn
    current="$(current_keyboard_layout)"

    if ! code="$(ask_keyboard_layout "$current")"; then
        # Cancelled. Keeping the current layout is a valid answer, and the
        # user has to be able to get past this dialog to reach the rest of
        # the setup.
        return 0
    fi
    if [[ "$code" == "$current" ]]; then
        return 0
    fi

    if ! apply_keyboard_layout "$code"; then
        show_error "Keyboard layout" \
          "The keyboard layout could not be changed.

The machine keeps the layout it had. You can change it later in
System Settings under Keyboard."
        return 0
    fi

    # Apply it to the session that is running right now, so the password the
    # user types in the next dialog goes through the layout they just picked.
    if command -v setxkbmap >/dev/null 2>&1; then
        setxkbmap "$code" 2>/dev/null || true
    fi

    if ! navn="$(keyboard_name_for_code "$code")"; then
        navn="$code"
    fi
    show_message "Keyboard layout" \
      "The keyboard layout is now ${navn}.

This applies to the login screen as well, so the next time you sign in, your
password is typed with this layout."
}

# ── Den lokale administratorkonto ────────────────────────────────────────────
#
# HVORFOR
#
# Billedet udrulles med den samme lokale administratorkode på hver eneste
# maskine. Én kode der slipper ud, er dermed en kode til hele flåden. Det
# eneste sted den med sikkerhed kan skiftes til noget maskinen selv ejer, er
# her: ved første login, hvor der sidder et menneske foran skærmen.
#
# Koden forlader aldrig maskinen og skrives ingen steder. Den der vælger den,
# er også den der skal huske den.
ADMIN_PW_MINLEN=12
ADMIN_PW_MAXLEN=128
ADMIN_PW_MINCLASSES=3     # ud af små, store, cifre, tegn

# Kontoen hedder ikke det samme overalt. admin-mpark, admin-alton og
# administrator er alle set i flåden, så navnet gættes ikke. Den findes ud fra
# hvad den ER: en lokal konto med rigtig skal, UID i brugerintervallet, og
# ret til at hæve rettigheder.
find_local_admin() {
    local grupper navn uid skal fundet=()
    grupper=",$(getent group sudo 2>/dev/null | cut -d: -f4),$(getent group admin 2>/dev/null | cut -d: -f4),"

    while IFS=: read -r navn _ uid _ _ _ skal; do
        [[ "$uid" =~ ^[0-9]+$ ]] || continue
        (( uid >= 1000 && uid < 60000 )) || continue
        case "$skal" in
            */nologin|*/false|*/sync) continue ;;
        esac
        fundet+=("$navn")
        if [[ "$grupper" == *",${navn},"* ]]; then
            printf '%s\n' "$navn"
            return 0
        fi
    done < /etc/passwd

    # Ingen af de lokale konti stod i sudo eller admin. Er der præcis én lokal
    # konto tilbage, er det den. Er der flere, gættes der ikke: så springes
    # trinnet over og nogen kigger på maskinen i stedet for at vi skifter kode
    # på den forkerte konto.
    if (( ${#fundet[@]} == 1 )); then
        printf '%s\n' "${fundet[0]}"
        return 0
    fi
    return 1
}

# Returnerer en forklaring på hvorfor koden ikke dur, eller ingenting hvis den
# er i orden. Teksten er det brugeren får at se, så den skal sige hvad der
# mangler, ikke hvilken regel der blev brudt.
password_problem() {
    local pw="$1" konto="$2" klasser=0

    if (( ${#pw} < ADMIN_PW_MINLEN )); then
        printf 'The password must be at least %s characters long. Yours is %s.' \
               "$ADMIN_PW_MINLEN" "${#pw}"
        return 0
    fi
    if (( ${#pw} > ADMIN_PW_MAXLEN )); then
        printf 'The password can be at most %s characters long.' "$ADMIN_PW_MAXLEN"
        return 0
    fi
    if [[ "$pw" =~ ^[[:space:]] || "$pw" =~ [[:space:]]$ ]]; then
        printf 'The password cannot begin or end with a space. It is far too easy to mistype afterwards.'
        return 0
    fi

    # "if" og ikke "[[ ... ]] && klasser=...". Den korte form returnerer 1 når
    # testen er falsk, og under "set -e" afslutter det scriptet. Det er præcis
    # den fejl der væltede fix-login-screen.sh ude hos en bruger.
    if [[ "$pw" == *[[:lower:]]* ]];  then klasser=$(( klasser + 1 )); fi
    if [[ "$pw" == *[[:upper:]]* ]];  then klasser=$(( klasser + 1 )); fi
    if [[ "$pw" == *[[:digit:]]* ]];  then klasser=$(( klasser + 1 )); fi
    if [[ "$pw" == *[^[:alnum:]]* ]]; then klasser=$(( klasser + 1 )); fi
    if (( klasser < ADMIN_PW_MINCLASSES )); then
        printf 'The password must contain at least %s of these four: lower case, upper case, digits, symbols.' \
               "$ADMIN_PW_MINCLASSES"
        return 0
    fi

    local pw_lower="${pw,,}"
    if [[ "$pw_lower" == *"${konto,,}"* ]]; then
        printf 'The password cannot contain the account name "%s".' "$konto"
        return 0
    fi
    local brugernavn="${DTU_USERNAME:-$USER}"
    if [[ -n "$brugernavn" && "$pw_lower" == *"${brugernavn,,}"* ]]; then
        printf 'The password cannot contain your username.'
        return 0
    fi
    # Den lokale konto og domænekontoen skal kunne kompromitteres hver for sig.
    # Er koden den samme, er der kun én af dem.
    if [[ -n "${DTU_PASSWORD:-}" && "$pw" == "${DTU_PASSWORD}" ]]; then
        printf 'The password cannot be the same as your WIN domain password. The two accounts must stand on their own.'
        return 0
    fi
    return 0
}

change_local_admin_password() {
    if [[ "$DEPARTMENT" != "sustain" ]]; then
        return 0
    fi
    if [[ -f "$ADMIN_PW_MARKER" ]]; then
        return 0
    fi

    local konto
    if ! konto="$(find_local_admin)"; then
        echo "No single local administrator account found. Skipping the password change." >&2
        return 0
    fi

    show_message "${DEPT_LABEL} – Local administrator password" \
      "This machine has a local administrator account called \"${konto}\".

It is used when you install software or change system settings, and right now
it has the same password as every other new DTU machine. Please choose a new
one that applies only to this machine.

Requirements:
  • at least ${ADMIN_PW_MINLEN} characters
  • at least ${ADMIN_PW_MINCLASSES} of these four: lower case, upper case, digits, symbols
  • not your username, and not your domain password

Write it down somewhere safe. It cannot be looked up afterwards."

    local forsoeg ny gentag problem
    for forsoeg in 1 2 3; do
        # "if ! VAR=$(...)" og ikke en almindelig tildeling: trykker brugeren
        # Annullér, fejler kdialog, og under "set -e" ville en tildeling
        # afslutte hele scriptet midt i opsætningen.
        if ! ny="$(get_password "${DEPT_LABEL} – New password for ${konto}" \
                                "Choose a new password for the local account \"${konto}\":")"; then
            ny=""
        fi
        if [[ -z "$ny" ]]; then
            show_message "Skipped" \
              "The password for \"${konto}\" has not been changed.

You will be asked again the next time you log in."
            return 0
        fi

        problem="$(password_problem "$ny" "$konto")"
        if [[ -n "$problem" ]]; then
            show_error "That password cannot be used" "$problem

Please try again (attempt ${forsoeg} of 3)."
            continue
        fi

        if ! gentag="$(get_password "${DEPT_LABEL} – Repeat" \
                                    "Type the same password once more:")"; then
            gentag=""
        fi
        if [[ "$ny" != "$gentag" ]]; then
            show_error "The two entries do not match" \
              "The two entries were not the same.

Please try again (attempt ${forsoeg} of 3)."
            continue
        fi

        # Samme mønster som drev-opsætningen nedenfor: rørlagt til "bash -s",
        # ikke skrevet til en fil i /tmp. Koden når hverken disken eller en
        # proceslinje: printf er en indbygget kommando, og chpasswd læser den
        # på sin standardinddata.
        local rc=0
        pkexec bash -s <<WRAPEOF || rc=$?
#!/usr/bin/env bash
set -euo pipefail
konto=$(printf '%q' "$konto")
kode=$(printf '%q' "$ny")
# Mappen først, koden bagefter. Fejler noget af forarbejdet, skal det fejle
# INDEN koden er skiftet: ellers ville brugeren få at vide at det gik galt,
# på en maskine hvor koden allerede var ny.
install -d -m 0755 /var/lib/dtu-setup
printf '%s:%s\n' "\$konto" "\$kode" | chpasswd
printf '%s %s\n' "\$(date '+%F %T')" "\$konto" > $(printf '%q' "$ADMIN_PW_MARKER")
chmod 0644 $(printf '%q' "$ADMIN_PW_MARKER")
WRAPEOF
        unset ny gentag

        if (( rc == 0 )); then
            show_message "Password changed" \
              "The local administrator account \"${konto}\" now uses your new password.

This is the password to use whenever the machine asks for an administrator
password to install software or change system settings.

Remember to write it down somewhere safe."
            return 0
        fi

        show_error "The password could not be changed" \
          "The password for \"${konto}\" was not changed.

Either the administrator prompt was cancelled, or the system rejected the
password. You will be asked again the next time you log in.

Contact IT support if this keeps happening."
        return 0
    done

    show_error "The password was not changed" \
      "No valid password was chosen after three attempts.

You will be asked again the next time you log in."
    return 0
}

# ── Department labels ────────────────────────────────────────────────────────
if [[ "$DEPARTMENT" == "ait" ]]; then
  DEPT_LABEL="DTU AIT"
  DRIVE_TEXT="the O and M network drives"
  # AIT printer gennem WebPrint, ikke FollowMe-køer (se followme.sh).
  PRINT_TEXT="DTU WebPrint"
else
  DEPT_LABEL="DTU Sustain"
  DRIVE_TEXT="the Q and P network drives"
  PRINT_TEXT="the FollowMe printers"
fi
WIFI_TEXT="DTUSecure Wi-Fi (connects automatically)"

# ── Hvad mangler for denne bruger ────────────────────────────────────────────
#
# Hvert trin spørges, om det allerede virker, i stedet for at én markør
# afgør det hele. Lykkedes drevene fra programmet efter et mislykket første
# login, kom velkomsten igen ved hvert login og ville sætte alt op forfra,
# med nye prøvemonteringer mod drevene (HP ZBook, 14/12 2026).
DTU_DRIVES_CONF="${DTU_DRIVES_CONF:-/etc/dtu-setup/drives.conf}"
DTU_FSTAB="${DTU_FSTAB:-/etc/fstab}"

# Drevene er sat op til netop denne bruger, og credentials-filen findes.
drives_done() {
    local owner creds
    owner="$(sed -n 's/^USERNAME=//p' "$DTU_DRIVES_CONF" 2>/dev/null | head -1)"
    [[ -n "$owner" && "${owner,,}" == "${USER,,}" ]] || return 1
    creds="$(awk '$3=="cifs" { n=split($4, o, ","); for (i=1;i<=n;i++)
               if (o[i] ~ /^credentials=/) { sub(/^credentials=/, "", o[i]); print o[i]; exit } }' \
             "$DTU_FSTAB" 2>/dev/null)"
    [[ -n "$creds" && -r "$creds" ]]
}

printers_done() {
    if [[ "$DEPARTMENT" == "ait" ]]; then
        [[ -f /usr/share/applications/dtu-webprint.desktop ]]
    else
        lpstat -e 2>/dev/null | grep -qx 'FollowMe-MFP-KM-PCL'
    fi
}

# Ingen WiFi-enhed er ikke noget at sætte op. Ellers: en DTUSecure-profil i
# brugerens eget navn. Identiteten er ikke hemmelig, så brugeren kan læse den.
wifi_done() {
    local uuid type ssid ident
    nmcli -t -f DEVICE,TYPE device 2>/dev/null | grep -q ':wifi$' || return 0
    while IFS=: read -r uuid type; do
        [[ "$type" == 802-11-wireless ]] || continue
        ssid="$(nmcli -g 802-11-wireless.ssid connection show uuid "$uuid" 2>/dev/null)"
        ident="$(nmcli -g 802-1x.identity connection show uuid "$uuid" 2>/dev/null)"
        if [[ "${ssid,,}" == dtusecure && "${ident%%@*}" == "${USER%%@*}" ]]; then
            return 0
        fi
    done < <(nmcli -t -f UUID,TYPE connection show 2>/dev/null)
    return 1
}

missing_steps() {
    drives_done   || echo drives
    printers_done || echo printers
    wifi_done     || echo wifi
    return 0
}

MISSING=" $(missing_steps | tr '\n' ' ')"
needs() { [[ "$MISSING" == *" $1 "* ]]; }

# Intet mangler: markér som færdig, uden velkomst og uden spørgsmål om
# adgangskoden. Kun skiftet af den lokale administratorkode kan stå tilbage.
if [[ -z "${MISSING// }" ]]; then
    change_local_admin_password
    mkdir -p "$(dirname "$MARKER")"
    date '+%F %T' > "$MARKER"
    exit 0
fi

# ── Er resten af opsætningen allerede kørt? ──────────────────────────────────
#
# Så mangler kun kodeskiftet. Maskiner der blev sat op før dette trin fandtes,
# skal have det ved næste login, uden at få velkomstdialogen og spørgsmålet om
# domæneoplysninger igen.
if [[ -f "$MARKER" ]]; then
    change_local_admin_password
    exit 0
fi

WELCOME_LIST=""
if needs drives;   then WELCOME_LIST+="  • ${DRIVE_TEXT}"$'\n'; fi
if needs printers; then WELCOME_LIST+="  • ${PRINT_TEXT}"$'\n'; fi
if needs wifi;     then WELCOME_LIST+="  • ${WIFI_TEXT}"$'\n'; fi

# ── Welcome dialog ───────────────────────────────────────────────────────────
show_message "Welcome to ${DEPT_LABEL}" \
  "Welcome to your new DTU Linux workstation.

To finish the setup we need your WIN domain credentials.

This will set up:
${WELCOME_LIST}
Press OK to continue."

# ── Keyboard layout, before anything is typed ────────────────────────────────
choose_keyboard_layout

# ── Collect credentials ──────────────────────────────────────────────────────
# Den konto brugeren er logget ind med. SSSD koerer med
# use_fully_qualified_names=False, saa $USER er WIN-brugernavnet; et eventuelt
# @domaene skaeres af for en sikkerheds skyld.
LOGIN_USER="${USER%%@*}"
DTU_USERNAME=$(get_text "${DEPT_LABEL} – Login" "Enter your WIN domain username (for example mpark):" "$LOGIN_USER")
if [[ -z "$DTU_USERNAME" ]]; then
    show_error "Error" "A username is required. The setup will run again at your next login."
    exit 1
fi

DTU_PASSWORD=$(get_password "${DEPT_LABEL} – Login" "Enter your WIN domain password:")
if [[ -z "$DTU_PASSWORD" ]]; then
    show_error "Error" "A password is required. The setup will run again at your next login."
    exit 1
fi

export DTU_USERNAME DTU_PASSWORD

# ── AIT: hvilket institut skal O-drevet åbne? ────────────────────────────────
# O-drevet ligger under Department/<institut>[/<mappe>], og én supporter
# dækker flere institutter, så det kan ikke stå i profilen. Forslaget er det,
# der blev valgt sidst. Annullér betyder "ikke noget svar": så bruger qdrive.sh
# sidste valg eller profilen. Et tomt svar betyder intet O-drev.
O_PATH_EXPORT=""
# ait_o_question: skriver export-linjen til qdrive-wrapperen, eller intet.
ait_o_question() {
    local last answer
    last="$(sed -n 's|^O_SHARE=Department/||p' "$DTU_DRIVES_CONF" 2>/dev/null | tail -n1)"
    answer="$(get_text "${DEPT_LABEL} – O-Drive" \
        "Which institute folder should the O-Drive open?

Type the folder under Department, for example ADM or ADM/IT.
Leave it empty if you do not want an O-Drive." "$last")" || return 0
    printf 'export DTU_AIT_O_PATH=%q\n' "$answer"
}
if [[ "$DEPARTMENT" == "ait" ]] && needs drives; then
    O_PATH_EXPORT="$(ait_o_question)"
fi

# ── Find scripts directory ───────────────────────────────────────────────────
SCRIPTS_DIR=""
for candidate in \
    /opt/dtu-sustain-setup/scripts/ubuntu \
    /usr/share/dtu-sustain-setup/scripts/ubuntu \
    /usr/local/share/dtu-sustain-setup/scripts/ubuntu; do
    if [[ -d "$candidate" ]]; then
        SCRIPTS_DIR="$candidate"
        break
    fi
done

if [[ -z "$SCRIPTS_DIR" ]]; then
    show_error "Error" "Cannot find the DTU setup scripts.\nPlease contact IT support."
    exit 1
fi

# ── Run drive setup ──────────────────────────────────────────────────────────
# Kun når det mangler for brugeren (se missing_steps).
if needs drives; then
QDRIVE_LOG=$(mktemp /tmp/dtu-qdrive-XXXXXX.log)
QDRIVE_SCRIPT="${SCRIPTS_DIR}/qdrive.sh"

if [[ -f "$QDRIVE_SCRIPT" ]]; then
    # The log is opened here, by this user's shell, and root writes through the
    # descriptor it inherits. Root must not open it by path: with
    # fs.protected_regular=2 (Ubuntu's default) root may not open a file another
    # user owns in /tmp, so the module never started (seen 14 Dec 2026).
    # pkexec's own refusal ends up in the log too.
    #
    # Piped to `bash -s` rather than written to a file in /tmp. A wrapper file
    # is owned by this (unprivileged) user but read by root only *after* the
    # PolicyKit prompt is answered, leaving a window in which another process
    # running as the same user could swap its contents and have its own code
    # run as root. It also keeps the domain password off the filesystem.
    pkexec bash -s <<WRAPEOF >"${QDRIVE_LOG}" 2>&1 &
#!/usr/bin/env bash
export HOME=/root
export DTU_USERNAME=$(printf '%q' "$DTU_USERNAME")
export DTU_PASSWORD=$(printf '%q' "$DTU_PASSWORD")
export DTU_DEPARTMENT=$(printf '%q' "$DEPARTMENT")
${O_PATH_EXPORT:-}
bash $(printf '%q' "$QDRIVE_SCRIPT")
WRAPEOF
    QDRIVE_PID=$!
    show_progress "${DEPT_LABEL}" "Setting up ${DRIVE_TEXT}..." "$QDRIVE_PID" || true
    QDRIVE_RC=0
    wait "$QDRIVE_PID" 2>/dev/null || QDRIVE_RC=$?

    if [[ $QDRIVE_RC -eq 0 ]]; then
        show_message "Network drives" "Your ${DRIVE_TEXT} are set up.

The drives are available whenever you are on the network.
Files in Desktop, Documents and Pictures are synced up automatically once the
drive can be reached."
    else
        show_error "Drive error" "Setting up the drives failed.\n\nLog: $QDRIVE_LOG\n\nPlease contact IT support."
    fi
else
    show_error "Error" "Drive script not found: $QDRIVE_SCRIPT"
fi
fi

# ── Run FollowMe setup ───────────────────────────────────────────────────────
# Kun når det mangler for brugeren (se missing_steps).
if needs printers; then
FOLLOWME_LOG=$(mktemp /tmp/dtu-followme-XXXXXX.log)
FOLLOWME_SCRIPT="${SCRIPTS_DIR}/followme.sh"

if [[ -f "$FOLLOWME_SCRIPT" ]]; then
    # See the note on the Q-Drive block above: piped, not written to /tmp.
    pkexec bash -s <<WRAPEOF >"${FOLLOWME_LOG}" 2>&1 &
#!/usr/bin/env bash
export HOME=/root
export DTU_USERNAME=$(printf '%q' "$DTU_USERNAME")
export DTU_PASSWORD=$(printf '%q' "$DTU_PASSWORD")
export DTU_DEPARTMENT=$(printf '%q' "$DEPARTMENT")
bash $(printf '%q' "$FOLLOWME_SCRIPT")
WRAPEOF
    FOLLOWME_PID=$!
    show_progress "${DEPT_LABEL}" "Setting up FollowMe printers..." "$FOLLOWME_PID" || true
    FOLLOWME_RC=0
    wait "$FOLLOWME_PID" 2>/dev/null || FOLLOWME_RC=$?

    if [[ $FOLLOWME_RC -eq 0 ]]; then
        show_message "Printers" "The printers are configured.\n\n  • FollowMe-MFP-KM-PCL (A3/A4)\n  • FollowMe-Plot-HPZ9-PCL (poster)\n\nRelease the job with your card at the printer."
    else
        show_error "FollowMe error" "Setting up FollowMe failed.\n\nLog: $FOLLOWME_LOG\n\nPlease contact IT support."
    fi
else
    show_error "Error" "FollowMe script not found: $FOLLOWME_SCRIPT"
fi
fi

# ── Run WiFi setup ───────────────────────────────────────────────────────────
# Kun når det mangler for brugeren (se missing_steps).
if needs wifi; then
WIFI_LOG=$(mktemp /tmp/dtu-wifi-XXXXXX.log)
WIFI_SCRIPT="${SCRIPTS_DIR}/wifi.sh"

# Maskinen blev sat op af en admin, og DTUSecure-profilen blev lagt ind med
# admins egne domaeneoplysninger. Her erstattes den af en profil i den
# indloggede brugers navn: wifi.sh opretter den nye, kontrollerer den, og
# fjerner derefter ALLE gamle profiler for SSID'et, ogsaa én admin lagde ind i
# Plasmas netvaerksvindue under et andet navn.
#
# Identiteten er den konto brugeren er logget ind med, ikke det navn der blev
# tastet ovenfor. Er de to forskellige, kan vi ikke vide om kodeordet hoerer
# til den indloggede konto, og saa roeres WiFi'en ikke. At saette én persons
# navn sammen med en andens kodeord giver bare en WiFi der ikke virker.
WIFI_SKIPPED=""
if [[ "${DTU_USERNAME,,}" != "${LOGIN_USER,,}" ]]; then
    WIFI_SKIPPED=1
    show_error "Wi-Fi not changed" "You are logged in as '${LOGIN_USER}' but typed the username '${DTU_USERNAME}'.

The Wi-Fi is set up for the account you are logged in with, and we cannot tell whether the password you typed belongs to it. The Wi-Fi was left as it was.

Contact IT support if the machine does not connect to DTUSecure."
fi

if [[ -z "$WIFI_SKIPPED" && -f "$WIFI_SCRIPT" ]]; then
    # See the note on the Q-Drive block above: piped, not written to /tmp.
    pkexec bash -s <<WRAPEOF >"${WIFI_LOG}" 2>&1 &
#!/usr/bin/env bash
export HOME=/root
export DTU_USERNAME=$(printf '%q' "$DTU_USERNAME")
export DTU_PASSWORD=$(printf '%q' "$DTU_PASSWORD")
export DTU_WIFI_USER=$(printf '%q' "$LOGIN_USER")
export DTU_DEPARTMENT=$(printf '%q' "$DEPARTMENT")
bash $(printf '%q' "$WIFI_SCRIPT")
WRAPEOF
    WIFI_PID=$!
    show_progress "${DEPT_LABEL}" "Setting up DTUSecure Wi-Fi..." "$WIFI_PID" || true
    WIFI_RC=0
    wait "$WIFI_PID" 2>/dev/null || WIFI_RC=$?

    if [[ $WIFI_RC -eq 0 ]]; then
        show_message "DTUSecure Wi-Fi" "DTUSecure Wi-Fi is now set up with your own account, ${LOGIN_USER}.\n\nThe machine connects to DTUSecure automatically when you are in range and not on a cable. The account used when the machine was prepared has been removed from it."
    else
        show_error "Wi-Fi error" "Setting up DTUSecure Wi-Fi failed.\n\nLog: $WIFI_LOG\n\nYou can still use the machine. Contact IT support about the Wi-Fi."
    fi
elif [[ -z "$WIFI_SKIPPED" ]]; then
    echo "Wi-Fi script not found: $WIFI_SCRIPT, skipping." >&2
fi
fi

# ── Skift koden på den lokale administratorkonto ─────────────────────────────
#
# Til sidst, og ikke først. Brugeren har på dette tidspunkt set hvad maskinen
# er, og har lige tastet sin domænekode. Bad vi om en ny administratorkode som
# det allerførste, ville den blive valgt i blinde og glemt inden frokost.
change_local_admin_password

# ── Mark as done ─────────────────────────────────────────────────────────────
# Markøren skrives kun, når intet mangler. Fejlede et trin, prøves netop det
# igen ved næste login, og de trin der lykkedes, røres ikke. Før blev den
# skrevet til sidst uanset hvad, så et trin, der fejlede, kom aldrig igen.
STILL_MISSING="$(missing_steps | tr '\n' ' ')"
if [[ -z "${STILL_MISSING// }" ]]; then
    mkdir -p "$(dirname "$MARKER")"
    date '+%F %T' > "$MARKER"
else
    show_message "${DEPT_LABEL} – Not finished" "Part of the setup did not finish. It will be tried again the next time you log in.

Contact IT support if this keeps happening."
    exit 0
fi

show_message "${DEPT_LABEL} – Finished" \
    "The setup is complete.

Your network drives, printers and Wi-Fi are ready to use.

Enjoy your new machine."

exit 0
