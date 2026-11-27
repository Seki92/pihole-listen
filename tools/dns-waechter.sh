#!/usr/bin/env bash
#
# dns-waechter.sh – Frühwarnung, wenn deine DNS-Server wichtige Adressen sperren
#
# Fragt alle 5 Minuten über beide Hauptserver (adguard, adguardbackup) eine Liste
# wichtiger Adressen ab. Wird eine davon gesperrt (0.0.0.0) oder gar nicht mehr
# aufgelöst, meldet das Skript das an einen Push-Monitor in Uptime Kuma – und
# Uptime Kuma schickt dir eine Nachricht aufs Handy.
#
# Vorbereitung in Uptime Kuma:
#   Neuer Monitor → Typ "Push" → Name "DNS-Wächter" → Heartbeat-Intervall 360 s
#   → die angezeigte Push-URL kopieren
#
# Nutzung (als root):
#   dns-waechter.sh --install "PUSH-URL"   einrichten (prüft alle 5 Minuten)
#   dns-waechter.sh                        jetzt einmal prüfen
#   dns-waechter.sh --uninstall            entfernen
#
# Wichtige Adressen bearbeiten: /etc/dns-waechter.domains (eine pro Zeile)
#
# Per GitHub:  bash <(curl -fsSL https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/dns-waechter.sh) --install "PUSH-URL"
#

set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

NAME="dns-waechter"
RAW_URL="https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/${NAME}.sh"
INSTALL_PATH="/usr/local/sbin/${NAME}.sh"
KONF="${DNS_WAECHTER_KONF:-/etc/${NAME}.conf}"
DOMAINS_DATEI="${DNS_WAECHTER_DOMAINS:-/etc/${NAME}.domains}"
SERVICE_FILE="/etc/systemd/system/${NAME}.service"
TIMER_FILE="/etc/systemd/system/${NAME}.timer"
CRON_FILE="/etc/cron.d/${NAME}"

HAUPTSERVER="adguard.home-albrecht.com adguardbackup.home-albrecht.com"
VERGLEICH="9.9.9.10"   # Quad9 ohne Filter: klappt eine Adresse auch dort nicht, ist es kein Sperrproblem
KUMA_PUSH_URL=""
# shellcheck source=/dev/null
[[ -r $KONF ]] && source "$KONF"

STANDARD_DOMAINS="# Wichtige Adressen – eine pro Zeile. Wird eine davon gesperrt, gibt es Alarm.
# Allgemein
www.google.de
www.youtube.com
i.ytimg.com
www.amazon.de
m.media-amazon.com
www.paypal.com
web.whatsapp.com
github.com
raw.githubusercontent.com
# Vet-Concept (Shop-Artikel und Empfehlungen)
vet-concept.search.websale.net
services.crosssell.info
# Spiel
gpassport.globallap.com
gpassport.laasglobal.com"

abbruch() { printf 'ABBRUCH: %s\n' "$*" >&2; exit 1; }
has_systemd() { [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; }

# pruefe SERVER DOMAIN → "ok MS" | "gesperrt" | "fehler STATUS"
pruefe() {
  local out status ips ms
  out=$(dig +time=3 +tries=2 +noall +comments +answer +stats A "$2" @"$1" 2>/dev/null)
  status=$(grep -o 'status: [A-Z]*' <<<"$out" | head -1); status=${status#status: }
  ips=$(awk '$4 == "A" {print $5}' <<<"$out")
  ms=$(awk '/Query time:/ {print $4; exit}' <<<"$out")
  if [[ -z $status ]]; then echo "fehler keine-Antwort"
  elif grep -qxE '0\.0\.0\.0|127\.0\.0\.1' <<<"$ips"; then echo "gesperrt"
  elif [[ $status == NXDOMAIN ]]; then echo "fehler NXDOMAIN"
  elif [[ $status != NOERROR ]]; then echo "fehler $status"
  elif [[ -z $ips ]]; then echo "ok ${ms:-0}"           # z. B. nur CNAME/AAAA – keine Sperre
  else echo "ok ${ms:-0}"; fi
}

pruefen() {
  [[ -r $DOMAINS_DATEI ]] || { printf '%s\n' "$STANDARD_DOMAINS" > "$DOMAINS_DATEI"; }
  command -v dig >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -q dnsutils >/dev/null
  local s d e probleme=() summe=0 n=0
  mapfile -t domains < <(sed 's/#.*//; s/[[:space:]]//g; /^$/d' "$DOMAINS_DATEI")
  for s in $HAUPTSERVER; do
    for d in "${domains[@]}"; do
      e=$(pruefe "$s" "$d")
      if [[ $e != ok* ]]; then sleep 5; e=$(pruefe "$s" "$d"); fi   # zweiter Versuch gegen Fehlalarme
      case "$e" in
        ok*) summe=$(( summe + ${e#ok } )); n=$((n + 1)) ;;
        *)   # Nur Alarm, wenn die Adresse ohne Filter funktioniert – sonst ist sie gerade einfach weg
             if [[ $(pruefe "$VERGLEICH" "$d") == ok* ]]; then
               probleme+=("${s%%.*}: $d ${e/fehler /Fehler }")
             else
               printf '   Hinweis: %s ist auch ohne Filter nicht erreichbar – kein Alarm\n' "$d"
             fi ;;
      esac
    done
  done
  local ping=$(( n > 0 ? summe / n : 0 )) status msg
  if (( ${#probleme[@]} )); then
    status=down; msg="${#probleme[@]} Problem(e): $(printf '%s; ' "${probleme[@]}")"; msg=${msg%; }
  else
    status=up; msg="keine Sperren bei ${#domains[@]} Adressen über ${HAUPTSERVER// /, }"
  fi
  printf '%s  %s – %s (Ø %s ms)\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${status^^}" "$msg" "$ping"
  if [[ -n $KUMA_PUSH_URL ]]; then
    curl -fsS -G --max-time 15 --data-urlencode "status=$status" --data-urlencode "msg=${msg:0:250}" \
      --data-urlencode "ping=$ping" "${KUMA_PUSH_URL%%\?*}" >/dev/null || echo "   (Meldung an Uptime Kuma fehlgeschlagen)"
  fi
  [[ $status == up ]]
}

installieren() {
  [[ $EUID -eq 0 ]] || abbruch "Bitte als root ausführen (su -)."
  local url=${1:-$KUMA_PUSH_URL}
  [[ $url =~ ^https?://.+/api/push/ ]] || abbruch "Bitte die Push-URL aus Uptime Kuma angeben: --install \"https://…/api/push/…\""
  local self; self=$(readlink -f "$0")
  if [[ $0 == /dev/fd/* || $0 == /proc/* || ! -f $self ]]; then
    if ! { curl -fsSL "$RAW_URL" -o "$INSTALL_PATH.neu" && mv -f "$INSTALL_PATH.neu" "$INSTALL_PATH"; }; then
      abbruch "Konnte $RAW_URL nicht laden."
    fi
  elif [[ $self != "$INSTALL_PATH" ]]; then
    install -m 0755 "$self" "$INSTALL_PATH"
  fi
  chmod 0755 "$INSTALL_PATH"
  printf 'KUMA_PUSH_URL="%s"\nHAUPTSERVER="%s"\n' "${url%%\?*}" "$HAUPTSERVER" > "$KONF"; chmod 600 "$KONF"
  [[ -r $DOMAINS_DATEI ]] || printf '%s\n' "$STANDARD_DOMAINS" > "$DOMAINS_DATEI"
  if has_systemd; then
    printf '[Unit]\nDescription=DNS-Wächter: wichtige Adressen über die Hauptserver prüfen\nWants=network-online.target\nAfter=network-online.target\n\n[Service]\nType=oneshot\nExecStart=%s\n' \
      "$INSTALL_PATH" > "$SERVICE_FILE"
    printf '[Unit]\nDescription=DNS-Wächter alle 5 Minuten\n\n[Timer]\nOnBootSec=2min\nOnUnitActiveSec=5min\n\n[Install]\nWantedBy=timers.target\n' > "$TIMER_FILE"
    rm -f "$CRON_FILE"
    systemctl daemon-reload; systemctl enable "${NAME}.timer" >/dev/null 2>&1; systemctl start "${NAME}.timer"
  else
    printf '# DNS-Wächter\n*/5 * * * * root %s >/dev/null 2>&1\n' "$INSTALL_PATH" > "$CRON_FILE"
  fi
  echo "Eingerichtet: prüft alle 5 Minuten. Adressen bearbeiten: $DOMAINS_DATEI"
  echo "Erster Lauf:"
  KUMA_PUSH_URL=${url%%\?*} pruefen
}

deinstallieren() {
  has_systemd && systemctl disable --now "${NAME}.timer" >/dev/null 2>&1
  rm -f "$SERVICE_FILE" "$TIMER_FILE" "$CRON_FILE" "$INSTALL_PATH" "$KONF"
  has_systemd && systemctl daemon-reload
  echo "DNS-Wächter entfernt (die Adressliste $DOMAINS_DATEI bleibt)."
}

case "${1:-}" in
  "")           pruefen ;;
  --install)    installieren "${2:-}" ;;
  --uninstall)  deinstallieren ;;
  -h|--help)    sed -n '3,22p' "$0" 2>/dev/null || echo "siehe Kopf des Skripts" ;;
  *)            echo "Unbekannte Option: $1 (siehe --help)"; exit 2 ;;
esac
