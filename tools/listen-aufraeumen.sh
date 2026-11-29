#!/usr/bin/env bash
#
# listen-aufraeumen.sh – überflüssige und schädliche Listen auf allen DNS-Servern abschalten
#
# Schaltet auf allen SERVER aus /etc/listen-update.conf Listen ab, die doppelt
# sind, zu viel sperren, für andere Länder gedacht sind, IP-Adressen statt
# Domains sperren oder Werbung wieder freigeben. Die Adressen landen in
# AUS_LISTEN, damit listen-update.sh sie auch künftig aus lässt.
# Nichts wird gelöscht – jede Liste lässt sich in AdGuard wieder einschalten.
#
# Nutzung (auf server1741599491 als root):
#   listen-aufraeumen.sh --zeigen   nur anzeigen: was wäre betroffen, wo unterscheiden sich die Server
#   listen-aufraeumen.sh            anzeigen, nachfragen, abschalten
#   listen-aufraeumen.sh --ja       ohne Rückfrage
#
# Per GitHub:  bash <(curl -fsSL https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/listen-aufraeumen.sh) [Option]
#

set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
KONFIG="${LISTEN_UPDATE_CONF:-/etc/listen-update.conf}"

# "Grund|Ende der Adresse" – trifft jede Liste, deren URL so endet (Groß/klein egal)
REG="/HostlistsRegistry/assets"
AUS=(
  # --- doppelt zu HaGeZi Pro++ / zu aggressiv ---
  "doppelt zu Pro++, sperrt zu viel|$REG/filter_49.txt"                 # HaGeZi Ultimate
  "in Pro++ schon enthalten|/adblock/multi.txt"                          # HaGeZi Multi Normal ("security")
  "doppelt zu Pro++|$REG/filter_33.txt"                                  # Steven Black
  "doppelt zu Pro++|/StevenBlack/hosts/master/hosts"
  "doppelt zu Pro++|$REG/filter_4.txt"                                   # Dan Pollock
  "doppelt zu Pro++|$REG/filter_3.txt"                                   # Peter Lowe
  "doppelt zu Pro++|$REG/filter_53.txt"                                  # AWAvenue
  "doppelt zur HaGeZi-Pop-Up-Liste|$REG/filter_59.txt"                   # AdGuard DNS Popup Hosts
  "Medium-Version reicht|$REG/filter_44.txt"                             # Threat Intelligence voll
  "Medium-Version reicht|/adblock/tif.txt"
  "Medium-Version reicht|/adblock/tif.mini.txt"
  # --- sperren Dinge, die du nutzen willst ---
  "sperrt Premiumize|$REG/filter_46.txt"                                 # Anti-Piracy
  "sperrt Kurzlinks (bit.ly, t.co …)|$REG/filter_68.txt"                 # URL Shortener
  "sperrt DuckDNS & Co.|$REG/filter_54.txt"                              # DynDNS
  "sperrt VPN-, Proxy- und DoH-Dienste|$REG/filter_52.txt"               # Bypass
  # --- Listen für andere Länder ---
  "Liste für andere Länder|$REG/filter_29.txt"  "Liste für andere Länder|$REG/filter_21.txt"
  "Liste für andere Länder|$REG/filter_35.txt"  "Liste für andere Länder|$REG/filter_22.txt"
  "Liste für andere Länder|$REG/filter_19.txt"  "Liste für andere Länder|$REG/filter_43.txt"
  "Liste für andere Länder|$REG/filter_25.txt"  "Liste für andere Länder|$REG/filter_15.txt"
  "Liste für andere Länder|$REG/filter_36.txt"  "Liste für andere Länder|$REG/filter_20.txt"
  "Liste für andere Länder|$REG/filter_13.txt"  "Liste für andere Länder|$REG/filter_41.txt"
  "Liste für andere Länder|$REG/filter_14.txt"  "Liste für andere Länder|$REG/filter_17.txt"
  "Liste für andere Länder|$REG/filter_16.txt"  "Liste für andere Länder|$REG/filter_26.txt"
  "Liste für andere Länder|$REG/filter_40.txt"  "Liste für andere Länder|$REG/filter_62.txt"
  "Browser-Filter, nicht für DNS|/filters.adtidy.org/extension/chromium/filters/224.txt"
  "Browser-Filter, nicht für DNS|/filters.adtidy.org/extension/chromium/filters/2.txt"
  "Browser-Filter, nicht für DNS|/filters.adtidy.org/extension/chromium/filters/3.txt"
  # --- IP-Listen: sperren DNS-Antworten nach IP, treffen oft CDNs (Streaming!) ---
  "IP-Liste – gehört in die Firewall (ip-sperre.sh)|/blocklist-ipsets/master/blocklist_net_ua.ipset"
  "IP-Liste – gehört in die Firewall (ip-sperre.sh)|/Malicious-IP-Addresses/main/lists/main.txt"
  "IP-Liste – gehört in die Firewall (ip-sperre.sh)|/ipblocklist/refs/heads/main/outbound.txt"
  "IP-Liste – gehört in die Firewall (ip-sperre.sh)|/ipblocklist/refs/heads/main/inbound.txt"
  "IP-Liste – gehört in die Firewall (ip-sperre.sh)|/ipsum/refs/heads/master/ipsum.txt"
  "IP-Liste – gehört in die Firewall (ip-sperre.sh)|/malicious-ip/refs/heads/main/full-40k.txt"
  "IP-Liste – gehört in die Firewall (ip-sperre.sh)|/malicious-ip/refs/heads/main/full-300k-aa.txt"
  "IP-Liste – gehört in die Firewall (ip-sperre.sh)|/malicious-ip/refs/heads/main/full-300k-ab.txt"
  # --- früher schon abgeschaltet: dauerhaft aus lassen ---
  "früher abgeschaltet|$REG/filter_70.txt"  "früher abgeschaltet|$REG/filter_27.txt"
  "früher abgeschaltet|$REG/filter_69.txt"  "früher abgeschaltet|$REG/filter_57.txt"
  "früher abgeschaltet|$REG/filter_42.txt"  "früher abgeschaltet|$REG/filter_1.txt"
  "früher abgeschaltet|$REG/filter_30.txt"  "früher abgeschaltet|$REG/filter_18.txt"
  # --- Freigabelisten, die Werbung wieder freigeben ---
  "Freigabe: 180 Werbe-Domains mit \$important|/hl2guide/AdGuard-Home-Whitelist/main/whitelist.txt"
  "Freigabe: 46 Werbe-Domains mit \$important|/hl2guide/AdGuard-Home-Whitelist/main/whitelist_slim.txt"
  "Freigabe: 58 Werbe-Domains mit \$important|/ralf89/adguard/refs/heads/main/whitelist"
  "Freigabe: 114 Werbe-/Partner-Domains (u. a. adservice.google.*)|/adblock/whitelist-referral.txt"
  "Freigabe: leer|/mertcangokgoz/AdGuardHome-Whitelist/refs/heads/main/whitelist.txt"
  "Freigabe: ~55.000 Werbe-Domains|/Filters/PrivacyGate-whitelist.txt"
  "Freigabe: ~5.000 Werbe-Domains|/leiser1968/Pihole-listen/main/Whiteliste"
  "Freigabe: ~4.800 Werbe-Domains|/hg1978/AdGuard-Home-Whitelist/refs/heads/master/whitelist.txt"
  "Freigabe: Werbe-Domains|/cparsell/Blocklists-Whitelists/refs/heads/main/whitelist.txt"
  "Freigabe: Werbe-Domains|/ZG089/Re-Malwack/refs/heads/main/whitelist.txt"
)

abbruch() { printf '\nABBRUCH: %s\n' "$*" >&2; exit 1; }
ja()      { local a=""; { : </dev/tty; } 2>/dev/null || return 1; read -rp "$1 [j/N]: " a </dev/tty || return 1; [[ $a =~ ^[jJyY] ]]; }

[[ $EUID -eq 0 ]] || abbruch "Bitte als root ausführen (su -)."
[[ -r $KONFIG ]] || abbruch "$KONFIG nicht gefunden – bitte auf server1741599491 ausführen."
command -v jq >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -q jq >/dev/null
# shellcheck source=/dev/null
source "$KONFIG"
declare -p AUS_LISTEN >/dev/null 2>&1 || AUS_LISTEN=()
declare -p EXTRA_BLOCKLISTEN >/dev/null 2>&1 || EXTRA_BLOCKLISTEN=()

MODUS=aendern; JA=0
for a in "$@"; do case "$a" in --zeigen) MODUS=zeigen ;; --ja) JA=1 ;; *) abbruch "Unbekannte Option: $a" ;; esac; done

agh() {
  local cred; cred="$AGH_USER:$AGH_PASS"; cred=${cred//\\/\\\\}; cred=${cred//\"/\\\"}
  printf 'user = "%s"\n' "$cred" | curl -fsS --max-time 30 -K - "$AGH_URL/control/$1"
}

# Muster als JSON für jq: [{grund, ende}]
muster=$(printf '%s\n' "${AUS[@]}" | jq -R 'split("|") | {grund: .[0], ende: (.[1] | ascii_downcase)}' | jq -cs .)

# Alle Server abfragen → Zeilen: server<TAB>art<TAB>an<TAB>name<TAB>url<TAB>grund
alle=""
# shellcheck disable=SC2153  # SERVER kommt aus der Konfiguration
for eintrag in "${SERVER[@]}"; do
  IFS='|' read -r AGH_URL AGH_USER AGH_PASS <<<"$eintrag"; AGH_URL=${AGH_URL%/}
  host=${AGH_URL#*://}; host=${host%%[:/]*}; host=${host%%.*}
  if ! st=$(agh filtering/status 2>/dev/null) || ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$st"; then
    echo "   $host: nicht erreichbar oder Login falsch – übersprungen"; continue
  fi
  alle+=$(jq -r --arg h "$host" --argjson m "$muster" '
    ([(.filters // [])[] | . + {art: "Sperre"}] + [(.whitelist_filters // [])[] | . + {art: "Freigabe"}])[]
    | . as $l
    | ([$m[] | . as $x | select($l.url | ascii_downcase | endswith($x.ende))] | .[0].grund // "") as $g
    | [$h, .art, (if .enabled then "AN" else "aus" end), .name, .url, $g] | @tsv' <<<"$st")$'\n'
done
[[ -n ${alle//$'\n'/} ]] || abbruch "Kein Server erreichbar."
server_liste=$(cut -f1 <<<"$alle" | awk 'NF' | sort -u | paste -sd' ' -)

printf '\n== Wird abgeschaltet (AN auf: …)\n'
treffer=$(awk -F'\t' '$6 != "" && $3 == "AN"' <<<"$alle")
if [[ -z $treffer ]]; then
  echo "   nichts – alles schon sauber."
else
  awk -F'\t' '{k=$2 "\t" $4 "\t" $6; s[k]=s[k] " " $1} END {for (k in s) {split(k, t, "\t"); printf "   %-8s %-45s %-48s auf:%s\n", t[1], substr(t[2],1,45), t[3], s[k]}}' <<<"$treffer" | sort
fi

printf '\n== Bleibt an, aber nicht auf allen Servern gleich (Server: %s)\n' "$server_liste"
anzahl=$(wc -w <<<"$server_liste")
abw=$(awk -F'\t' -v n="$anzahl" '$6 == "" && $3 == "AN" {k=$2 "\t" $4; c[k]++; s[k]=s[k] " " $1} END {for (k in c) if (c[k] < n) {split(k, t, "\t"); printf "   %-8s %-45s nur auf:%s\n", t[1], substr(t[2],1,45), s[k]}}' <<<"$alle" | sort)
echo "${abw:-   keine Unterschiede}"

[[ $MODUS == zeigen ]] && exit 0
[[ -z $treffer ]] && exit 0

echo
(( JA )) || ja "Diese Listen auf allen Servern abschalten?" || abbruch "Nichts geändert."

cp -a "$KONFIG" "$KONFIG.vor-aufraeumen.$(date +%Y%m%d-%H%M%S)"
mapfile -t urls < <(awk -F'\t' '$6 != "" {print $5}' <<<"$alle" | sort -u)
neu=0
for u in "${urls[@]}"; do
  # steht die Liste in EXTRA_BLOCKLISTEN, würde listen-update sie wieder einschalten → dort auskommentieren
  if printf '%s\n' "${EXTRA_BLOCKLISTEN[@]}" | grep -qF "|$u"; then
    awk -v u="$u" 'index($0, "|" u "\"") && $0 !~ /^[[:space:]]*#/ {print "# (listen-aufraeumen) " $0; next} {print}' "$KONFIG" > "$KONFIG.tmp" \
      && cat "$KONFIG.tmp" > "$KONFIG" && rm -f "$KONFIG.tmp"
    echo "   aus EXTRA_BLOCKLISTEN genommen: $u"
  fi
  if ! printf '%s\n' "${AUS_LISTEN[@]}" | grep -qxF "$u"; then
    printf 'AUS_LISTEN+=("%s")   # listen-aufraeumen %s\n' "$u" "$(date +%F)" >> "$KONFIG"; neu=$((neu + 1))
  fi
done
echo "   $neu Adressen neu in AUS_LISTEN eingetragen (Sicherung: $KONFIG.vor-aufraeumen.*)"

echo; echo "Schalte jetzt auf allen Servern ab und leere die Caches ..."
listen-update.sh --nur-server --cache-leeren
