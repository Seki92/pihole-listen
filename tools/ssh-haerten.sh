#!/usr/bin/env bash
#
# ssh-haerten.sh – SSH nur noch mit Schlüssel, ohne dass du dich aussperrst
#
# Ablauf:
#   1. Prüft, ob der Benutzer, mit dem du dich per SSH anmeldest, einen
#      Schlüssel hinterlegt hat und sich damit schon angemeldet hat.
#   2. Schaltet den Passwort-Login ab (root nur noch per Schlüssel).
#   3. Macht das nach 5 Minuten AUTOMATISCH rückgängig – außer du bestätigst
#      aus einer NEUEN SSH-Verbindung:  ssh-haerten.sh --bestaetigen
#      Klappt die neue Anmeldung nicht, wartest du einfach 5 Minuten.
#
# Nutzung (als root):
#   ssh-haerten.sh                     prüfen und härten (mit Rückfallschutz)
#   ssh-haerten.sh --pruefen           nur prüfen, nichts ändern
#   ssh-haerten.sh --schluessel BENUTZER "ssh-ed25519 AAAA…"   Schlüssel hinterlegen
#   ssh-haerten.sh --bestaetigen       Härtung behalten (aus der NEUEN Verbindung)
#   ssh-haerten.sh --sofort            sofort abschalten, ohne Prüfung und Rückfallschutz
#   ssh-haerten.sh --zurueck           Passwort-Login wieder erlauben
#
# Per GitHub:  bash <(curl -fsSL https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/ssh-haerten.sh) [Option]
#

set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

DATEI="/etc/ssh/sshd_config.d/00-haertung.conf"
FRIST_MIN=${SSH_HAERTEN_FRIST:-5}
RUECK_UNIT="ssh-haerten-zurueck"
ZEIT_MARKE="/run/ssh-haerten.zeit"
OK_MARKE="/run/ssh-haerten.ok"

info()    { printf '   %s\n' "$*"; }
warn()    { printf '   WARNUNG: %s\n' "$*"; }
abbruch() { printf '\nABBRUCH: %s\n' "$*" >&2; exit 1; }
ja()      { local a=""; { : </dev/tty; } 2>/dev/null || return 1; read -rp "$1 [j/N]: " a </dev/tty || return 1; [[ $a =~ ^[jJyY] ]]; }

require_root() { [[ $EUID -eq 0 ]] || abbruch "Bitte als root ausführen (su -)."; }
has_systemd()  { [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; }

ssh_neu_laden() {
  if has_systemd; then
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null
  else
    service ssh reload 2>/dev/null || service sshd reload 2>/dev/null
  fi
}

# Mit welchem Benutzer bist du per SSH hereingekommen? (auch nach "su -")
login_benutzer() {
  local u="${SSH_HAERTEN_BENUTZER:-}"
  [[ -z $u ]] && u=$(logname 2>/dev/null)
  [[ -z $u ]] && u=$(who am i 2>/dev/null | awk '{print $1}')
  [[ -z $u ]] && u=${SUDO_USER:-root}
  echo "$u"
}

schluessel_anzahl() { # gültige Schlüssel in authorized_keys des Benutzers
  local home d n=0
  home=$(getent passwd "$1" | cut -d: -f6) || { echo 0; return; }
  for d in "$home/.ssh/authorized_keys" "$home/.ssh/authorized_keys2"; do
    [[ -r $d ]] || continue
    n=$(( n + $(grep -cE '(^|[ ,"])(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp[0-9]+|sk-[a-z0-9-]+@openssh\.com) AAAA' "$d" || true) ))
  done
  echo "$n"
}

ssh_log() { # Anmelde-Meldungen von sshd (Journal und auth.log)
  { journalctl -q --no-pager --since "${1:-30d ago}" _COMM=sshd _COMM=sshd-session 2>/dev/null
    [[ -z ${1:-} ]] && cat /var/log/auth.log /var/log/auth.log.1 2>/dev/null; } || true
}

ANMELDUNGEN=""
anmeldungen() { # anmeldungen BENUTZER publickey|password
  local art=$2; [[ $art == password ]] && art="(password|keyboard-interactive/pam)"
  [[ -n $ANMELDUNGEN ]] || ANMELDUNGEN=$(ssh_log | grep 'Accepted ' ; echo "-")
  grep -cE "Accepted $art for $1 from" <<<"$ANMELDUNGEN" || true
}

benutzer_liste() { # root + echte Benutzer mit Login-Shell
  getent passwd | awk -F: '($1 == "root" || $3 >= 1000) && $7 !~ /(nologin|false|sync)$/ {print $1}'
}

pruefen() { # gibt 0 zurück, wenn gehärtet werden darf
  local login u k pk pw ok=0
  login=$(login_benutzer)
  printf '\n== Bestandsaufnahme (Anmeldungen der letzten 30 Tage)\n'
  printf '   %-14s %10s %18s %16s\n' "Benutzer" "Schlüssel" "per Schlüssel" "per Passwort"
  while read -r u; do
    k=$(schluessel_anzahl "$u"); pk=$(anmeldungen "$u" publickey); pw=$(anmeldungen "$u" password)
    printf '   %-14s %10s %18s %16s%s\n' "$u" "$k" "$pk" "$pw" "$([[ $u == "$login" ]] && echo '   ← du')"
    if [[ $u != "$login" && $k -eq 0 && $pw -gt 0 ]]; then
      warn "$u meldet sich per Passwort an und hat keinen Schlüssel – wäre danach ausgesperrt."
    fi
  done < <({ benutzer_liste; echo "$login"; } | sort -u)
  echo
  if (( $(schluessel_anzahl "$login") == 0 )); then
    warn "Für '$login' (damit meldest du dich an) ist KEIN Schlüssel hinterlegt."
    info "Erzeuge in deiner SSH-App einen Schlüssel (Typ ed25519), kopiere den öffentlichen Teil"
    info "(beginnt mit ssh-ed25519) und hinterlege ihn so:"
    info "  ssh-haerten.sh --schluessel $login \"ssh-ed25519 AAAA… name\""
    info "Dann in der App den Schlüssel für diesen Server auswählen, neu verbinden und dieses Skript erneut starten."
    ok=1
  elif (( $(anmeldungen "$login" publickey) == 0 )); then
    warn "'$login' hat zwar einen Schlüssel, hat sich damit laut Protokoll aber noch nie angemeldet."
    info "Stell in der App den Schlüssel ein, melde dich einmal damit an und starte das Skript dann erneut."
    ok=2
  else
    info "OK: '$login' hat einen Schlüssel und meldet sich damit an."
  fi
  return $ok
}

haerten() {
  require_root
  command -v sshd >/dev/null || abbruch "Kein SSH-Server (sshd) gefunden."
  grep -qiE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config \
    || abbruch "/etc/ssh/sshd_config bindet sshd_config.d nicht ein – bitte melden, dann passe ich das an."

  local r; pruefen; r=$?
  if (( r == 1 )); then abbruch "Erst einen Schlüssel hinterlegen (siehe oben)."; fi
  if (( r == 2 )); then
    echo; ja "Trotzdem härten? Der 5-Minuten-Rückfallschutz bleibt aktiv" || abbruch "Nichts geändert."
  fi

  printf '\n== Härte SSH\n'
  install -d -m 0755 "$(dirname "$DATEI")"
  cat > "$DATEI" <<'EOF'
# Angelegt von ssh-haerten.sh – rückgängig:  ssh-haerten.sh --zurueck
# Steht absichtlich vorne (00-…), damit spätere Dateien wie 50-cloud-init.conf es nicht aufheben.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
PubkeyAuthentication yes
MaxAuthTries 3
EOF
  [[ -d /run/sshd ]] || install -d -m 0755 /run/sshd
  if ! sshd -t 2>/tmp/ssh-haerten.fehler; then
    rm -f "$DATEI"
    abbruch "sshd lehnt die Einstellung ab: $(cat /tmp/ssh-haerten.fehler). Nichts geändert."
  fi
  local wirksam; wirksam=$(sshd -T 2>/dev/null)
  if ! grep -qx 'passwordauthentication no' <<<"$wirksam"; then
    warn "Eine andere Einstellung erlaubt weiter Passwörter:"
    grep -rinH 'PasswordAuthentication' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/ 2>/dev/null | sed 's/^/     /'
  fi

  # Rückfallschutz: nach FRIST_MIN Minuten automatisch zurück, wenn nicht bestätigt
  date +%s > "$ZEIT_MARKE"; rm -f "$OK_MARKE"
  local zurueck="rm -f '$DATEI'; systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || service ssh reload 2>/dev/null || service sshd reload"
  if has_systemd && command -v systemd-run >/dev/null; then
    systemctl stop "$RUECK_UNIT.timer" 2>/dev/null; systemctl reset-failed "$RUECK_UNIT.service" 2>/dev/null
    systemd-run --quiet --unit="$RUECK_UNIT" --on-active="${FRIST_MIN}min" /bin/sh -c "$zurueck" \
      || { rm -f "$DATEI"; abbruch "Rückfallschutz ließ sich nicht einrichten – nichts geändert."; }
  else
    nohup sh -c "sleep $(( FRIST_MIN * 60 )); [ -f '$OK_MARKE' ] || { $zurueck; }" >/dev/null 2>&1 &
  fi

  ssh_neu_laden || { rm -f "$DATEI"; abbruch "SSH ließ sich nicht neu laden – zurückgesetzt."; }
  cat <<EOF

   Passwort-Login ist jetzt AUS. Deine aktuelle Verbindung bleibt bestehen.

   Jetzt innerhalb von $FRIST_MIN Minuten:
     1. Diese Verbindung offen lassen.
     2. In der App eine NEUE Verbindung zu diesem Server öffnen (mit Schlüssel).
     3. Dort ausführen:   ssh-haerten.sh --bestaetigen
        (oder per GitHub: bash <(curl -fsSL https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/ssh-haerten.sh) --bestaetigen)

   Klappt die neue Verbindung nicht: nichts tun. Nach $FRIST_MIN Minuten ist der
   Passwort-Login automatisch wieder an.
EOF
}

bestaetigen() {
  require_root
  [[ -f $DATEI ]] || abbruch "Es ist keine Härtung aktiv – wurde sie schon automatisch zurückgesetzt?"
  local login seit n
  login=$(login_benutzer)
  if [[ -r $ZEIT_MARKE ]] && command -v journalctl >/dev/null; then
    seit=$(date -d "@$(cat "$ZEIT_MARKE")" '+%Y-%m-%d %H:%M:%S')
    n=$(ssh_log "$seit" | grep 'Accepted ' | grep -c "Accepted publickey for $login from" || true)
    if (( n == 0 )) && [[ ${1:-} != --trotzdem ]]; then
      abbruch "Seit der Härtung gab es keine neue Anmeldung per Schlüssel. Bitte aus einer NEUEN Verbindung bestätigen (falls du sicher bist: --bestaetigen --trotzdem)."
    fi
  fi
  if has_systemd; then systemctl stop "$RUECK_UNIT.timer" 2>/dev/null; fi
  touch "$OK_MARKE"
  printf '\n   Bestätigt: SSH bleibt nur mit Schlüssel erreichbar.\n'
}

# Ohne Prüfung und ohne 5-Minuten-Rückfall: einfach Passwort-Login abschalten
sofort() {
  require_root
  command -v sshd >/dev/null || abbruch "Kein SSH-Server (sshd) gefunden."
  grep -qiE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config \
    || abbruch "/etc/ssh/sshd_config bindet sshd_config.d nicht ein."
  printf '# Angelegt von ssh-haerten.sh --sofort – rückgängig: ssh-haerten.sh --zurueck\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin prohibit-password\nPubkeyAuthentication yes\nMaxAuthTries 3\n' > "$DATEI"
  [[ -d /run/sshd ]] || install -d -m 0755 /run/sshd
  sshd -t 2>/dev/null || { rm -f "$DATEI"; abbruch "sshd lehnt die Einstellung ab – nichts geändert."; }
  ssh_neu_laden || { rm -f "$DATEI"; abbruch "SSH ließ sich nicht neu laden – nichts geändert."; }
  local wirksam; wirksam=$(sshd -T 2>/dev/null)
  if grep -qx 'passwordauthentication no' <<<"$wirksam"; then
    echo "   $(hostname): Passwort-Login AUS – nur noch Schlüssel."
  else
    echo "   $(hostname): WARNUNG – eine andere Einstellung erlaubt weiter Passwörter."
  fi
}

zurueck() {
  require_root
  if has_systemd; then systemctl stop "$RUECK_UNIT.timer" 2>/dev/null; fi
  touch "$OK_MARKE"
  if [[ -f $DATEI ]]; then rm -f "$DATEI"; ssh_neu_laden; echo "   Passwort-Login ist wieder erlaubt."
  else echo "   Es war keine Härtung aktiv."; fi
}

schluessel() { # schluessel BENUTZER "SCHLÜSSEL"
  require_root
  local u=${1:-} key=${2:-} home
  [[ -n $u && -n $key ]] || abbruch "Nutzung: ssh-haerten.sh --schluessel BENUTZER \"ssh-ed25519 AAAA…\""
  home=$(getent passwd "$u" | cut -d: -f6) || abbruch "Benutzer '$u' gibt es nicht."
  ssh-keygen -l -f /dev/stdin <<<"$key" >/dev/null 2>&1 || abbruch "Das ist kein gültiger öffentlicher SSH-Schlüssel."
  install -d -m 0700 -o "$u" -g "$(id -gn "$u")" "$home/.ssh"
  touch "$home/.ssh/authorized_keys"
  if grep -qF "$(awk '{print $2}' <<<"$key")" "$home/.ssh/authorized_keys"; then
    echo "   Der Schlüssel ist für $u schon hinterlegt."
  else
    printf '%s\n' "$key" >> "$home/.ssh/authorized_keys"
    echo "   Schlüssel für $u hinterlegt: $(ssh-keygen -l -f /dev/stdin <<<"$key")"
  fi
  chown "$u:$(id -gn "$u")" "$home/.ssh/authorized_keys"; chmod 0600 "$home/.ssh/authorized_keys"
}

case "${1:-}" in
  "")             haerten ;;
  --pruefen)      require_root; pruefen; exit 0 ;;
  --schluessel)   schluessel "${2:-}" "${3:-}" ;;
  --bestaetigen)  bestaetigen "${2:-}" ;;
  --sofort)       sofort ;;
  --zurueck)      zurueck ;;
  -h|--help)      sed -n '3,22p' "$0" 2>/dev/null || echo "siehe Kopf des Skripts" ;;
  *)              echo "Unbekannte Option: $1 (siehe --help)"; exit 2 ;;
esac
