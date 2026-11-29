#!/usr/bin/env bash
#
# dns-zugang.sh – dns1 bis dns6 beantworten DNS-Anfragen nur noch für deine Hauptserver
#
# Offene DNS-Server werden für DDoS-Angriffe missbraucht. Dieses Skript trägt
# auf allen SERVER aus /etc/listen-update.conf unter "Zugelassene Clients" nur
# noch adguard und adguardbackup ein (plus Adressen, die du mitgibst, z. B. den
# Uptime-Kuma-Server). Die Weboberfläche und listen-update.sh sind nicht betroffen.
#
# Sicherheitsnetz: Vorher wird der alte Stand gesichert. Danach fragt das Skript
# über beide Hauptserver Testdomains ab – kommt keine Antwort, stellt es den alten
# Stand sofort automatisch wieder her.
#
# Nutzung (auf server1741599491 als root):
#   dns-zugang.sh [weitere IPs …]   einschränken, z. B. dns-zugang.sh 203.0.113.5
#   dns-zugang.sh --ja [IPs …]      ohne Rückfrage einschränken
#   dns-zugang.sh --status          zeigt die zugelassenen Clients je Server
#   dns-zugang.sh --zurueck         alten Stand auf allen Servern wiederherstellen
#
# Per GitHub:  bash <(curl -fsSL https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/dns-zugang.sh) [Option]
#

set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

HAUPTSERVER="${DNS_ZUGANG_HAUPTSERVER:-adguard.home-albrecht.com adguardbackup.home-albrecht.com}"
TESTDOMAINS="wikipedia.org debian.org heise.de github.com"
KONFIG="${LISTEN_UPDATE_CONF:-/etc/listen-update.conf}"
SICHERUNG="${DNS_ZUGANG_SICHERUNG:-/var/backups/dns-zugang}"

info()    { printf '   %s\n' "$*"; }
abbruch() { printf '\nABBRUCH: %s\n' "$*" >&2; exit 1; }
ja()      { local a=""; { : </dev/tty; } 2>/dev/null || return 1; read -rp "$1 [j/N]: " a </dev/tty || return 1; [[ $a =~ ^[jJyY] ]]; }

[[ $EUID -eq 0 ]] || abbruch "Bitte als root ausführen (su -)."
[[ -r $KONFIG ]] || abbruch "$KONFIG nicht gefunden – bitte auf server1741599491 ausführen."
for p in curl jq python3 dig; do
  command -v "$p" >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -q \
    "$([[ $p == dig ]] && echo dnsutils || echo "$p")" >/dev/null
done
# shellcheck source=/dev/null
source "$KONFIG"
declare -p NUR_UPDATE_SERVER >/dev/null 2>&1 || NUR_UPDATE_SERVER=()

agh() { # agh GET|POST pfad [json]
  local cred args=(-fsS --max-time 30 -K - -X "$1")
  cred="$AGH_USER:$AGH_PASS"; cred=${cred//\\/\\\\}; cred=${cred//\"/\\\"}
  [[ -n ${3:-} ]] && args+=(-H 'Content-Type: application/json' --data "$3")
  printf 'user = "%s"\n' "$cred" | curl "${args[@]}" "$AGH_URL/control/$2"
}
anmelden() {
  IFS='|' read -r AGH_URL AGH_USER AGH_PASS <<<"$1"; AGH_URL=${AGH_URL%/}
  HOST=${AGH_URL#*://}; HOST=${HOST%%/*}; DATEINAME=${HOST//[^A-Za-z0-9.-]/_}
}

# Adressen eines Hauptservers: IPv4 einzeln, IPv6 als /64-Netz
adressen_von() {
  getent ahostsv4 "$1" | awk '{print $1}' | sort -u
  getent ahostsv6 "$1" | awk '$1 !~ /^::ffff:/ {print $1}' | sort -u \
    | python3 -c 'import sys, ipaddress; [print(ipaddress.ip_network(l.strip() + "/64", strict=False)) for l in sys.stdin if l.strip()]'
}

# Antworten beide Hauptserver noch? (Cache der Hauptserver wird vorher geleert)
# test_ueber_hauptserver udp|tls|https  → gibt "ok/gesamt" aus
test_ueber_hauptserver() {
  local art=$1 h d ok=0 gesamt=0 eintrag opt=()
  case "$art" in
    udp)   opt=(+time=4 +tries=2) ;;
    tls)   opt=(+tls +time=5 +tries=1) ;;      # DNS-over-TLS, Port 853
    https) opt=(+https +time=5 +tries=1) ;;    # DNS-over-HTTPS, /dns-query
  esac
  for eintrag in "${NUR_UPDATE_SERVER[@]}"; do anmelden "$eintrag"; agh POST cache_clear '{}' >/dev/null 2>&1; done
  for h in $HAUPTSERVER; do
    for d in $TESTDOMAINS; do
      gesamt=$((gesamt + 1))
      dig "${opt[@]}" +short A "$d" @"$h" 2>/dev/null | grep -qE '^[0-9.]+$' && ok=$((ok + 1))
    done
  done
  echo "$ok/$gesamt"
  (( ok * 2 > gesamt ))   # mehr als die Hälfte muss klappen
}

art_name() { case "$1" in udp) echo "DNS (Port 53)";; tls) echo "DNS-over-TLS";; https) echo "DNS-over-HTTPS";; esac; }

# Sucht einen Weg, über den die Hauptserver diesem Server antworten → setzt TESTART
testweg_finden() {
  local art erg
  TESTART=""
  for art in udp tls https; do
    if erg=$(test_ueber_hauptserver "$art"); then
      printf '   %-16s %s Antworten – OK\n' "$(art_name "$art"):" "$erg"; TESTART=$art; return 0
    fi
    printf '   %-16s %s Antworten\n' "$(art_name "$art"):" "$erg"
  done
  return 1
}

zurueck() {
  local eintrag datei n=0
  for eintrag in "${SERVER[@]}"; do
    anmelden "$eintrag"; datei="$SICHERUNG/$DATEINAME.json"
    [[ -r $datei ]] || { info "$HOST: keine Sicherung vorhanden – übersprungen"; continue; }
    if agh POST access/set "$(cat "$datei")" >/dev/null 2>&1; then info "$HOST: alter Stand wiederhergestellt"; n=$((n + 1))
    else info "$HOST: FEHLER beim Wiederherstellen"; fi
  done
  echo "   $n Server zurückgesetzt."
}

status() {
  local eintrag
  for eintrag in "${SERVER[@]}"; do
    anmelden "$eintrag"
    printf '   %-28s %s\n' "$HOST" "$(agh GET access/list 2>/dev/null | jq -r '(.allowed_clients // []) | if length == 0 then "alle (keine Einschränkung)" else join(", ") end' 2>/dev/null || echo 'nicht erreichbar')"
  done
}

einschraenken() {
  local a h adr erlaubt json eintrag liste=() vorher_ok=0 fehler=0 ips=()
  for a in "$@"; do
    if [[ $a == --ja ]]; then DNS_ZUGANG_JA=1; else ips+=("$a"); fi
  done
  set -- "${ips[@]}"
  for a in "$@"; do
    python3 -c 'import sys, ipaddress; ipaddress.ip_network(sys.argv[1], strict=False)' "$a" 2>/dev/null \
      || abbruch "'$a' ist keine gültige IP-Adresse oder kein Netz."
  done
  for h in $HAUPTSERVER; do
    mapfile -t adr < <(adressen_von "$h")
    (( ${#adr[@]} )) || abbruch "$h ließ sich nicht auflösen – nichts geändert."
    liste+=("${adr[@]}")
  done
  liste+=(127.0.0.1 ::1 "$@")   # der Server selbst darf sich immer fragen
  mapfile -t liste < <(printf '%s\n' "${liste[@]}" | awk 'NF && !seen[$0]++')
  erlaubt=$(printf '%s\n' "${liste[@]}" | jq -R . | jq -sc .)

  printf '\n== Diese Adressen dürfen danach dns1 bis dns6 abfragen:\n'
  printf '   %s\n' "${liste[@]}"
  printf '\n== Vorab-Test über die Hauptserver\n'
  if testweg_finden; then
    vorher_ok=1
  else
    info "Die Hauptserver antworten diesem Server über keinen Weg – das ist für die"
    info "Änderung egal, ich kann sie danach nur nicht automatisch prüfen."
    info "Prüfe danach selbst: Läuft das Internet zu Hause, und zeigt das Abfrageprotokoll"
    info "von dns1 weiter Anfragen von 65.109.171.103 und 45.146.254.179? Sonst: --zurueck"
  fi
  echo
  [[ ${DNS_ZUGANG_JA:-0} == 1 ]] || ja "Auf allen ${#SERVER[@]} DNS-Servern so einschränken?" || abbruch "Nichts geändert."

  mkdir -p "$SICHERUNG"; chmod 700 "$SICHERUNG"
  echo
  for eintrag in "${SERVER[@]}"; do
    anmelden "$eintrag"
    if ! json=$(agh GET access/list 2>/dev/null) || ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$json"; then
      info "$HOST: nicht erreichbar oder Login falsch – übersprungen"; fehler=1; continue
    fi
    # Nur den ALLERERSTEN Stand sichern, damit --zurueck immer zum Original führt
    [[ -e $SICHERUNG/$DATEINAME.json ]] || printf '%s\n' "$json" > "$SICHERUNG/$DATEINAME.json"
    if agh POST access/set "$(jq -c --argjson e "$erlaubt" \
          '{allowed_clients: $e, disallowed_clients: (.disallowed_clients // []), blocked_hosts: (.blocked_hosts // [])}' <<<"$json")" >/dev/null 2>&1; then
      info "$HOST: eingeschränkt"
    else
      info "$HOST: FEHLER beim Setzen"; fehler=1
    fi
  done

  if (( vorher_ok )); then
    printf '\n== Test danach über die Hauptserver (%s): ' "$(art_name "$TESTART")"
    local nachher
    if nachher=$(test_ueber_hauptserver "$TESTART"); then
      echo "$nachher Antworten – alles funktioniert."
    else
      echo "$nachher Antworten – FEHLER!"
      echo "   Die Hauptserver bekommen keine Antworten mehr. Stelle den alten Stand wieder her ..."
      zurueck; exit 1
    fi
  fi
  (( fehler )) && echo "   Achtung: Nicht alle Server konnten geändert werden (siehe oben)."
  printf '\n   Rückgängig jederzeit mit:  dns-zugang.sh --zurueck\n'
}

case "${1:-}" in
  --status)  status ;;
  --zurueck) zurueck ;;
  -h|--help) sed -n '3,22p' "$0" 2>/dev/null || echo "siehe Kopf des Skripts" ;;
  --ja)      einschraenken "$@" ;;
  --*)       echo "Unbekannte Option: $1 (siehe --help)"; exit 2 ;;
  *)         einschraenken "$@" ;;
esac
