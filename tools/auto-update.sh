#!/usr/bin/env bash
#
# auto-update.sh – Tägliche automatische Updates für Debian- und Ubuntu-Server
#
# Was das Skript bei jedem Lauf macht:
#   1. Paketlisten aktualisieren                        (apt-get update)
#   2. Alle Pakete aktualisieren und neu benötigte
#      Pakete mitinstallieren – inkl. Webserver und PHP (apt-get full-upgrade)
#   3. Nicht mehr benötigte Pakete entfernen, Cache aufräumen
#   4. SSH-Schutz: fail2ban installieren/aktuell halten, sshd-Jail einrichten
#      und die SSH-Konfiguration auf unsichere Einstellungen prüfen
#   5. Webserver (Apache/nginx), PHP-FPM, SSH & Co. prüfen: Konfigtest,
#      läuft der Dienst? Falls nicht -> Neustart versuchen
#   6. Hinweis, wenn eine neuere PHP-Version verfügbar ist
#   7. Optional: automatischer Neustart, wenn ein Update das verlangt
#
# Nutzung (als root bzw. mit sudo):
#   ./auto-update.sh              Update jetzt einmal ausführen
#   ./auto-update.sh --install    Skript installieren und täglich ausführen lassen
#   ./auto-update.sh --uninstall  Täglichen Lauf wieder entfernen
#   ./auto-update.sh --status     Nächsten Lauf und letzte Log-Einträge anzeigen
#
# Log: /var/log/auto-update.log
#
# Per GitHub:  bash <(curl -fsSL https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/auto-update.sh) --install
#

set -uo pipefail

# ============================== Einstellungen ==============================

RUN_TIME="03:30"           # Uhrzeit des täglichen Laufs (HH:MM). Nach Änderung
                           # einmal erneut "--install" ausführen.
AUTO_REBOOT="false"        # "true" = automatisch neu starten, wenn ein Update
                           # das verlangt (z. B. neuer Kernel)
REBOOT_DELAY_MIN=5         # Minuten Vorwarnung vor dem automatischen Neustart

# --- SSH-Schutz (fail2ban) ---
SSH_PROTECTION="true"      # "false" = fail2ban nicht anfassen
F2B_MAXRETRY=5             # Fehlversuche, bis eine IP gesperrt wird ...
F2B_FINDTIME="10m"         # ... innerhalb dieses Zeitraums
F2B_BANTIME="1h"           # erste Sperre; Wiederholungstäter werden länger gesperrt
F2B_IGNOREIP=""            # eigene IPs/Netze, die nie gesperrt werden sollen,
                           # mit Leerzeichen getrennt, z. B. "203.0.113.10 10.0.0.0/8"

# --- Dienste, die nach dem Update laufen müssen (nur wenn vorhanden) ---
WATCH_SERVICES="apache2 nginx php*-fpm ssh fail2ban mariadb mysql AdGuardHome unbound docker"
# Diese Pakete entfernt "apt autoremove" nie – auch wenn sie nur als Abhängigkeit markiert sind
# (sonst kann z. B. cron verschwinden und Nextcloud-Hintergrundjobs laufen nicht mehr)
PROTECT_PACKAGES="cron cron-daemon-common anacron systemd-cron openssh-server fail2ban nftables iptables rsyslog sudo curl ca-certificates apache2 nginx mariadb-server mysql-server redis-server unbound docker-ce"

LOG_FILE="/var/log/auto-update.log"

# ===========================================================================

NAME="auto-update"
RAW_URL="https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/${NAME}.sh"
INSTALL_PATH="/usr/local/sbin/${NAME}.sh"
SERVICE_FILE="/etc/systemd/system/${NAME}.service"
TIMER_FILE="/etc/systemd/system/${NAME}.timer"
CRON_FILE="/etc/cron.d/${NAME}"
LOGROTATE_FILE="/etc/logrotate.d/${NAME}"
F2B_JAIL_FILE="/etc/fail2ban/jail.d/${NAME}-sshd.local"
LOCK_FILE="/run/${NAME}.lock"

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

APT_OPTS=(
  -y -q
  -o Dpkg::Options::=--force-confdef   # bei geänderten Konfig-Dateien nicht nachfragen,
  -o Dpkg::Options::=--force-confold   # sondern die eigene Konfiguration behalten
  -o DPkg::Lock::Timeout=600           # bis zu 10 Min. auf andere apt-Prozesse warten
)

WARNINGS=0

# ------------------------------ Hilfsfunktionen ------------------------------

log()  { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { log "WARNUNG: $*"; WARNINGS=$((WARNINGS + 1)); }
die()  { log "FEHLER: $*" >&2; exit 1; }

require_root() { [[ $EUID -eq 0 ]] || die "Bitte als root bzw. mit sudo ausführen."; }

require_apt() {
  command -v apt-get >/dev/null 2>&1 \
    || die "apt-get nicht gefunden – dieses Skript ist nur für Debian/Ubuntu."
}

has_systemd() { [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; }

pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"; }

# Befehl bis zu 3x versuchen (z. B. bei kurzen Netzwerkproblemen oder gesperrtem apt)
retry() {
  local attempt
  for attempt in 1 2 3; do
    "$@" && return 0
    log "Versuch ${attempt}/3 fehlgeschlagen: $*"
    (( attempt < 3 )) && sleep 60
  done
  return 1
}

# ------------------------------- SSH-Schutz -------------------------------

SSHD_CFG=""

# Effektive sshd-Konfiguration laden. /run/sshd muss existieren, sonst bricht
# "sshd -T" ab (z. B. Ubuntu 24.04 mit Socket-Aktivierung vor dem ersten Login).
load_sshd_config() {
  [[ -d /run/sshd ]] || install -d -m 0755 /run/sshd
  SSHD_CFG=$(sshd -T 2>/dev/null)
}

sshd_value() { awk -v k="$1" '$1 == k {print $2}' <<<"$SSHD_CFG"; }

# SSH-Port(s), z. B. "22" oder "22,2222"
ssh_ports() {
  local ports
  ports=$(sshd_value port | sort -un | paste -sd, -)
  echo "${ports:-ssh}"
}

setup_fail2ban() {
  [[ $SSH_PROTECTION == "true" ]] || return 0

  if ! command -v sshd >/dev/null 2>&1; then
    log "Kein SSH-Server installiert – fail2ban wird übersprungen."
    return 0
  fi
  load_sshd_config

  if ! pkg_installed fail2ban; then
    log "fail2ban ist nicht installiert – wird jetzt installiert ..."
    if ! retry apt-get "${APT_OPTS[@]}" install fail2ban python3-systemd; then
      warn "fail2ban konnte nicht installiert werden."
      return 0
    fi
  fi

  # Jail-Datei für sshd erzeugen. Liest die Logs direkt aus dem systemd-Journal
  # (funktioniert auch auf Debian 12+, wo es kein /var/log/auth.log mehr gibt).
  local backend="systemd"
  has_systemd || backend="auto"

  local new_conf
  new_conf=$(cat <<EOF
# Wird von ${INSTALL_PATH} verwaltet und bei jedem Lauf neu geschrieben.
# Werte bitte oben im Skript ändern (F2B_*), nicht hier.
[sshd]
enabled  = true
port     = $(ssh_ports)
backend  = ${backend}
maxretry = ${F2B_MAXRETRY}
findtime = ${F2B_FINDTIME}
bantime  = ${F2B_BANTIME}
# Wiederholungstäter bekommen jedes Mal eine längere Sperre (max. 1 Woche)
bantime.increment = true
bantime.maxtime   = 1w
ignoreip = 127.0.0.1/8 ::1 ${F2B_IGNOREIP}
EOF
)

  mkdir -p "$(dirname "$F2B_JAIL_FILE")"
  if [[ ! -f $F2B_JAIL_FILE ]] || [[ "$(cat "$F2B_JAIL_FILE")" != "$new_conf" ]]; then
    printf '%s\n' "$new_conf" > "$F2B_JAIL_FILE"
    log "fail2ban-Konfiguration für SSH geschrieben: $F2B_JAIL_FILE"
    if has_systemd; then
      systemctl enable fail2ban >/dev/null 2>&1 || true
      systemctl restart fail2ban || warn "fail2ban konnte nicht neu gestartet werden."
    else
      service fail2ban restart >/dev/null 2>&1 || warn "fail2ban konnte nicht neu gestartet werden."
    fi
  fi

  # Prüfen, ob der Jail wirklich aktiv ist (fail2ban braucht nach Neustart ein paar Sekunden)
  local _
  for _ in {1..15}; do
    fail2ban-client status sshd >/dev/null 2>&1 && break
    sleep 1
  done
  if fail2ban-client status sshd >/dev/null 2>&1; then
    local banned
    banned=$(fail2ban-client status sshd 2>/dev/null | awk -F': *' '/Currently banned/ {print $2}')
    log "SSH-Schutz aktiv (fail2ban). Aktuell gesperrte IPs: ${banned:-0}"
  else
    warn "fail2ban-Jail 'sshd' ist NICHT aktiv. Prüfen mit: fail2ban-client status sshd"
  fi
}

# Nur prüfen und warnen – nichts automatisch ändern, damit man sich nicht aussperrt
audit_ssh_config() {
  command -v sshd >/dev/null 2>&1 || return 0
  load_sshd_config
  if [[ -z $SSHD_CFG ]]; then
    warn "SSH-Konfiguration ist fehlerhaft – Details mit: sshd -t"
    return 0
  fi

  local root_login pw_auth empty_pw
  root_login=$(sshd_value permitrootlogin)
  pw_auth=$(sshd_value passwordauthentication)
  empty_pw=$(sshd_value permitemptypasswords)

  [[ $empty_pw == "yes" ]] && warn "SSH: Leere Passwörter sind erlaubt (PermitEmptyPasswords yes)."
  [[ $root_login == "yes" ]] && warn "SSH: Root-Login mit Passwort ist erlaubt (empfohlen: PermitRootLogin prohibit-password)."
  [[ $pw_auth == "yes" ]] && log "Hinweis SSH: Passwort-Login ist an. Mit SSH-Keys und 'PasswordAuthentication no' wäre es sicherer."
  return 0
}

# ------------------------- Webserver / PHP / Dienste -------------------------

# Vor dem Update: anzeigen, welche wichtigen Pakete ein Update bekommen
log_important_updates() {
  local list
  list=$(apt list --upgradable 2>/dev/null \
    | grep -E '^(apache2|nginx|php|libapache2-mod-php|openssh|fail2ban|openssl|libssl|mariadb|mysql)' \
    | cut -d/ -f1 | paste -sd' ' -)
  if [[ -n $list ]]; then
    log "Wichtige Updates dabei: $list"
  fi
}

# Webserver-Konfiguration testen. Gibt 1 zurück, wenn die Konfiguration kaputt ist.
webserver_configtest() {
  local unit=$1 out
  case "$unit" in
    apache2.service)
      out=$(apache2ctl configtest 2>&1) || { warn "Apache-Konfiguration fehlerhaft: $out"; return 1; } ;;
    nginx.service)
      out=$(nginx -t 2>&1) || { warn "nginx-Konfiguration fehlerhaft: $out"; return 1; } ;;
  esac
  return 0
}

check_services() {
  if ! has_systemd; then
    log "Kein systemd – Dienst-Prüfung wird übersprungen."
    return 0
  fi

  local pattern patterns unit name socket units=() seen=" "
  read -ra patterns <<<"$WATCH_SERVICES"     # read -a: Muster wie php*-fpm werden nicht expandiert
  for pattern in "${patterns[@]}"; do
    while read -r unit _; do
      [[ -n $unit ]] || continue
      # Aliase (z. B. mysql -> mariadb) auf den echten Namen auflösen, Doppelte überspringen
      name=$(systemctl show -p Id --value "$unit" 2>/dev/null)
      name=${name:-$unit}
      [[ $seen == *" $name "* ]] && continue
      seen+="$name "
      units+=("$name")
    done < <(systemctl list-unit-files --type=service --no-legend "${pattern}.service" 2>/dev/null)
  done

  for unit in "${units[@]}"; do
    # Ubuntu 24.04+: ssh läuft per Socket-Aktivierung – dann ist das Socket entscheidend
    socket="${unit%.service}.socket"
    if systemctl is-active --quiet "$socket" 2>/dev/null; then
      log "OK: $socket (Socket-Aktivierung)"
      continue
    fi

    # Nur Dienste prüfen, die beim Booten starten sollen
    [[ $(systemctl is-enabled "$unit" 2>/dev/null) == "enabled" ]] || continue

    if systemctl is-active --quiet "$unit"; then
      webserver_configtest "$unit" && log "OK: $unit läuft"
      continue
    fi

    warn "$unit läuft nicht – versuche Neustart ..."
    webserver_configtest "$unit" || continue   # kaputte Konfig: Neustart bringt nichts
    if systemctl restart "$unit" && sleep 3 && systemctl is-active --quiet "$unit"; then
      log "$unit erfolgreich neu gestartet."
    else
      warn "$unit konnte NICHT gestartet werden! Details: journalctl -u $unit -n 50"
    fi
  done
}

php_info() {
  command -v php >/dev/null 2>&1 || return 0
  local current newest
  current=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null) || return 0
  log "PHP-Version (CLI): $(php -r 'echo PHP_VERSION;' 2>/dev/null)"

  # Neuere PHP-Hauptversion im Repository? Nur Hinweis – ein Versionswechsel
  # kann Webseiten brechen und sollte bewusst von Hand gemacht werden.
  newest=$(apt-cache pkgnames php 2>/dev/null | grep -E '^php[0-9]+\.[0-9]+$' \
    | sed 's/^php//' | sort -V | tail -n1)
  if [[ -n $newest && $newest != "$current" ]] \
     && [[ $(printf '%s\n%s\n' "$current" "$newest" | sort -V | tail -n1) == "$newest" ]]; then
    log "Hinweis: PHP ${newest} ist verfügbar (aktiv: ${current}). Wechsel bitte manuell testen."
  fi
}

# ------------------------------- Neustart -------------------------------

reboot_needed() {
  [[ -f /var/run/reboot-required ]] && return 0

  # Debian legt die Datei oft nicht an -> zusätzlich Kernel-Version vergleichen
  local running newest
  running=$(uname -r)
  newest=$(find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' 2>/dev/null \
    | sed 's/^vmlinuz-//' | sort -V | tail -n1)
  [[ -n $newest && $newest != "$running" ]] \
    && [[ $(printf '%s\n%s\n' "$running" "$newest" | sort -V | tail -n1) == "$newest" ]]
}

handle_reboot() {
  reboot_needed || return 0
  local pkgs=""
  [[ -f /var/run/reboot-required.pkgs ]] && pkgs=$(sort -u /var/run/reboot-required.pkgs | paste -sd' ' -)
  log "Neustart erforderlich${pkgs:+ (wegen: $pkgs)}."

  if [[ $AUTO_REBOOT == "true" ]]; then
    log "Automatischer Neustart in ${REBOOT_DELAY_MIN} Minuten."
    shutdown -r "+${REBOOT_DELAY_MIN}" "Automatischer Neustart nach System-Update" \
      || warn "Neustart konnte nicht geplant werden."
  else
    log "AUTO_REBOOT ist aus – bitte bei Gelegenheit manuell neu starten."
  fi
}

# ------------------------------- Update-Lauf -------------------------------

protect_packages() {
  local p auto
  auto=$(apt-mark showauto 2>/dev/null)
  # shellcheck disable=SC2086
  for p in $PROTECT_PACKAGES $(dpkg-query -W -f='${Package}\n' 'php*-fpm' 2>/dev/null); do
    if grep -qxF "$p" <<<"$auto"; then
      apt-mark manual "$p" >/dev/null 2>&1 && log "Vor autoremove geschützt: $p"
    fi
  done
}

do_update() {
  export DEBIAN_FRONTEND=noninteractive
  export NEEDRESTART_MODE=a           # Ubuntu: betroffene Dienste automatisch neu starten
  export APT_LISTCHANGES_FRONTEND=none

  local failed=0
  log "===== Update gestartet auf $(hostname) ====="

  # Falls ein früherer Lauf abgebrochen wurde: halb installierte Pakete fertigstellen
  dpkg --force-confdef --force-confold --configure -a >/dev/null 2>&1 || true

  log "Paketlisten aktualisieren ..."
  if ! retry apt-get "${APT_OPTS[@]}" update; then
    log "Paketlisten konnten nicht geladen werden – Abbruch."
    log "===== Update FEHLGESCHLAGEN ====="
    return 1
  fi

  log_important_updates

  log "Pakete aktualisieren und neue Abhängigkeiten installieren ..."
  if ! retry apt-get "${APT_OPTS[@]}" full-upgrade; then
    failed=1
    log "full-upgrade fehlgeschlagen – versuche Reparatur ..."
    apt-get "${APT_OPTS[@]}" --fix-broken install \
      && apt-get "${APT_OPTS[@]}" full-upgrade \
      && failed=0
  fi

  log "Nicht mehr benötigte Pakete entfernen ..."
  protect_packages
  local weg
  weg=$(apt-get -s autoremove --purge 2>/dev/null | awk '/^(Remv|Purg) / {printf "%s ", $2}')
  [[ -n $weg ]] && log "Wird entfernt: $weg"
  apt-get "${APT_OPTS[@]}" autoremove --purge || failed=1
  apt-get "${APT_OPTS[@]}" autoclean || failed=1

  log "--- SSH-Schutz ---"
  setup_fail2ban
  audit_ssh_config

  log "--- Dienste prüfen ---"
  check_services
  php_info

  handle_reboot

  if (( failed )); then
    log "===== Update mit FEHLERN beendet ====="
    return 1
  fi
  if (( WARNINGS > 0 )); then
    log "===== Update fertig, aber mit ${WARNINGS} Warnung(en) – siehe oben ====="
    return 2
  fi
  log "===== Update erfolgreich beendet ====="
}

run_update() {
  require_root
  require_apt

  # Verhindern, dass zwei Läufe gleichzeitig starten
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    echo "Es läuft bereits ein Update – breche ab."
    exit 0
  fi

  touch "$LOG_FILE" && chmod 640 "$LOG_FILE"
  # 9>&- : Lock nicht an gestartete Dienste vererben (sonst bliebe es nach dem Lauf gesperrt)
  do_update 9>&- 2>&1 | tee -a "$LOG_FILE" 9>&-
  exit "${PIPESTATUS[0]}"
}

# --------------------------- Installation / Status ---------------------------

install_job() {
  require_root
  require_apt

  [[ $RUN_TIME =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] \
    || die "RUN_TIME muss im Format HH:MM sein (aktuell: '$RUN_TIME')."

  local self
  self=$(readlink -f "$0")
  if [[ $0 == /dev/fd/* || $0 == /proc/* || ! -f $self ]]; then
    # gestartet per  bash <(curl …)  – Skript frisch von GitHub holen
    if ! { curl -fsSL "$RAW_URL" -o "$INSTALL_PATH.neu" && mv -f "$INSTALL_PATH.neu" "$INSTALL_PATH"; }; then
      die "Konnte $RAW_URL nicht laden."
    fi
    chmod 0755 "$INSTALL_PATH"
  elif [[ $self != "$INSTALL_PATH" ]]; then
    install -m 0755 "$self" "$INSTALL_PATH"
  fi
  echo "Skript installiert: $INSTALL_PATH"

  cat > "$LOGROTATE_FILE" <<EOF
$LOG_FILE {
    weekly
    rotate 8
    compress
    missingok
    notifempty
}
EOF

  if has_systemd; then
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Tägliches System-Update (apt, Webserver, PHP, SSH-Schutz)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$INSTALL_PATH
Nice=10
# Exit-Code 2 = fertig mit Warnungen -> nicht als Fehler werten
SuccessExitStatus=2
EOF

    cat > "$TIMER_FILE" <<EOF
[Unit]
Description=Täglicher Timer für $NAME

[Timer]
OnCalendar=*-*-* ${RUN_TIME}:00
RandomizedDelaySec=15min
Persistent=true

[Install]
WantedBy=timers.target
EOF
    rm -f "$CRON_FILE"
    systemctl daemon-reload
    systemctl enable --now "${NAME}.timer"
    echo "Täglicher systemd-Timer eingerichtet: ${RUN_TIME} Uhr (+ bis zu 15 Min. Zufallsverzögerung)."
    echo "Ein verpasster Lauf (Server war aus) wird beim nächsten Start nachgeholt."
    echo
    systemctl list-timers "${NAME}.timer" --no-pager
  else
    local hour=${RUN_TIME%%:*} minute=${RUN_TIME##*:}
    cat > "$CRON_FILE" <<EOF
# Tägliches System-Update – eingerichtet von $INSTALL_PATH
SHELL=/bin/bash
$((10#$minute)) $((10#$hour)) * * * root $INSTALL_PATH >/dev/null 2>&1
EOF
    chmod 644 "$CRON_FILE"
    echo "Kein systemd gefunden – täglicher Cronjob eingerichtet (${RUN_TIME} Uhr): $CRON_FILE"
    command -v cron >/dev/null 2>&1 \
      || echo "WARNUNG: cron scheint nicht installiert zu sein:  apt-get install cron"
  fi

  echo
  echo "Ersten Lauf jetzt starten:  sudo $INSTALL_PATH"
  echo "Log ansehen:                sudo tail -f $LOG_FILE"
}

uninstall_job() {
  require_root
  if has_systemd; then
    systemctl disable --now "${NAME}.timer" 2>/dev/null || true
  fi
  rm -f "$SERVICE_FILE" "$TIMER_FILE" "$CRON_FILE" "$LOGROTATE_FILE" "$INSTALL_PATH"
  has_systemd && systemctl daemon-reload
  echo "Täglicher Lauf entfernt. Log ($LOG_FILE) und fail2ban bleiben erhalten."
  echo "fail2ban-Regel für SSH ggf. selbst löschen: $F2B_JAIL_FILE"
}

show_status() {
  if has_systemd && [[ -f $TIMER_FILE ]]; then
    systemctl list-timers "${NAME}.timer" --no-pager
  elif [[ -f $CRON_FILE ]]; then
    echo "Cronjob aktiv:"
    grep -v '^#' "$CRON_FILE"
  else
    echo "Kein täglicher Lauf eingerichtet. Einrichten mit:  sudo $0 --install"
  fi

  if command -v fail2ban-client >/dev/null 2>&1; then
    echo
    fail2ban-client status sshd 2>/dev/null || echo "fail2ban-Jail 'sshd' ist nicht aktiv."
  fi

  if [[ -r $LOG_FILE ]]; then
    echo
    echo "Letzte Meldungen des Skripts (komplettes Log inkl. apt-Ausgabe: $LOG_FILE):"
    grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2} ' "$LOG_FILE" | tail -n 25
  fi
}

usage() {
  cat <<EOF
Nutzung: sudo $0 [Option]

  (ohne)        Update jetzt einmal ausführen
  --install     Skript nach $INSTALL_PATH installieren und täglich ausführen
  --uninstall   Täglichen Lauf wieder entfernen
  --status      Nächsten Lauf, SSH-Schutz und letzte Log-Einträge anzeigen
  --help        Diese Hilfe
EOF
}

case "${1:-}" in
  "")           run_update ;;
  --install)    install_job ;;
  --uninstall)  uninstall_job ;;
  --status)     show_status ;;
  -h|--help)    usage ;;
  *)            echo "Unbekannte Option: $1"; echo; usage; exit 2 ;;
esac
