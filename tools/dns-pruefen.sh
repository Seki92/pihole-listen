#!/usr/bin/env bash
#
# dns-pruefen.sh – findet heraus, warum Apps oder Seiten über die AdGuard-Server nicht gehen
#
#   1. Fragt die Domains direkt über die Hauptserver ab (DNS-over-TLS) und vergleicht mit einem
#      ungefilterten Resolver (Quad9 9.9.9.10): gesperrt, Fehler oder Zeitüberschreitung?
#   2. Prüft auf ALLEN Servern (Hauptserver + dns1–6), ob eine Filterregel die Domains sperrt –
#      mit Regel und Name der Liste
#   3. Zeigt aus dem Abfrageprotokoll der Hauptserver, was die Geräte zuletzt für diese Domains
#      bekommen haben (gesperrt, SERVFAIL, langsam)
#   4. Zeigt Einstellungen, die so etwas auslösen: Ratelimit, gesperrte Dienste, Client-Regeln
#   5. Bietet an, gefundene Sperren auf allen Servern mit einer Freigabe-Regel aufzuheben
#
# Nutzung (auf server1741599491, wo /etc/listen-update.conf liegt):
#   dns-pruefen.sh                         alle bekannten Dienste prüfen
#   dns-pruefen.sh streaming               Netflix, Disney+, Sky/WOW, Paramount+ (+ Conviva)
#   dns-pruefen.sh whatsapp youtube        einzelne Dienste: whatsapp youtube netflix disney sky wow paramount
#   dns-pruefen.sh beispiel.de …           eigene Domains prüfen
#   dns-pruefen.sh --ja …                  Freigaben ohne Rückfrage eintragen
#
# Per GitHub:  bash <(curl -fsSL https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/dns-pruefen.sh) [domain …]
#

set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
KONFIG="${LISTEN_UPDATE_CONF:-/etc/listen-update.conf}"

# Je Dienst: Testdomains (werden direkt geprüft) | Domain-Endungen (für das Abfrageprotokoll und Freigaben)
declare -A TEST=(
  [whatsapp]="g.whatsapp.net e1.whatsapp.net mmg.whatsapp.net media-fra3-1.cdn.whatsapp.net pps.whatsapp.net static.whatsapp.net v.whatsapp.net graph.whatsapp.com web.whatsapp.com"
  [youtube]="www.youtube.com m.youtube.com youtubei.googleapis.com i.ytimg.com i9.ytimg.com s.ytimg.com yt3.ggpht.com yt4.ggpht.com yt3.googleusercontent.com redirector.googlevideo.com jnn-pa.googleapis.com"
  [netflix]="www.netflix.com api-global.netflix.com secure.netflix.com appboot.netflix.com android.prod.cloud.netflix.com nrdp.prod.cloud.netflix.com push.prod.netflix.com ichnaea.netflix.com customerevents.netflix.com assets.nflxext.com occ-0-1001-1360.1.nflxso.net"
  [disney]="www.disneyplus.com disney.api.edge.bamgrid.com global.edge.bamgrid.com disney.playback.edge.bamgrid.com prod-static.disney-plus.net appconfigs.disney-plus.net cdn.registerdisney.go.com"
  [sky]="www.sky.de skygo.sky.de www.wowtv.de wowtv.de web.static.nowtv.com"
  [paramount]="www.paramountplus.com saa.paramountplus.com saa.cbsi.com vod-gcs-cedexis.cbsaavideo.com thumbnails.cbsig.net bakery.pplus.paramount.tech"
  [conviva]="cws.conviva.com livepass.conviva.com"
)
declare -A ENDUNG=(
  [whatsapp]="whatsapp.net whatsapp.com"
  [youtube]="youtube.com ytimg.com ggpht.com googlevideo.com youtubei.googleapis.com jnn-pa.googleapis.com yt3.googleusercontent.com"
  [netflix]="netflix.com netflix.net nflxvideo.net nflximg.net nflximg.com nflxext.com nflxso.net"
  [disney]="disneyplus.com disney-plus.net bamgrid.com dssott.com disneystreaming.com registerdisney.go.com"
  [sky]="sky.de wowtv.de nowtv.com sky.com"
  [paramount]="paramountplus.com paramount.tech cbsi.com cbsaavideo.com cbsivideo.com cbsig.net"
  [conviva]="conviva.com"
)
ALLE_DIENSTE="whatsapp youtube netflix disney sky paramount conviva"
# Server, die bei Streaming-Domains NICHT antworten sollten (falsche Region → Apps sperren)
AUSLAND="${AUSLAND:-dns3 dns6}"

schritt() { printf '\n== %s\n' "$*"; }
abbruch() { printf '\nABBRUCH: %s\n' "$*" >&2; exit 1; }
ja()      { local a=""; { : </dev/tty; } 2>/dev/null || return 1; read -rp "$1 [j/N]: " a </dev/tty || return 1; [[ $a =~ ^[jJyY] ]]; }

JA=0; DIENSTE=""; EIGENE=""
for a in "$@"; do
  case "${a,,}" in
    --ja)              JA=1 ;;
    -*)                abbruch "Unbekannte Option: $a" ;;
    wow)               DIENSTE+=" sky" ;;
    disney+|disneyplus) DIENSTE+=" disney" ;;
    paramount+)        DIENSTE+=" paramount" ;;
    streaming)         DIENSTE+=" netflix disney sky paramount conviva" ;;
    alles|alle)        DIENSTE+=" $ALLE_DIENSTE" ;;
    *.*)               EIGENE+=" ${a,,}" ;;
    *) if [[ -n ${TEST[${a,,}]:-} ]]; then DIENSTE+=" ${a,,}"
       else abbruch "Unbekannt: $a   (Dienste: $ALLE_DIENSTE streaming wow – oder eine Domain)"; fi ;;
  esac
done
[[ -n $DIENSTE || -n $EIGENE ]] || DIENSTE=$ALLE_DIENSTE
DIENSTE=$(tr ' ' '\n' <<<"$DIENSTE" | awk 'NF && !s[$0]++' | paste -sd' ' -)
DOMAINS=(); ENDUNGEN=()
for d in $DIENSTE; do
  read -ra t <<<"${TEST[$d]}";   DOMAINS+=("${t[@]}")
  read -ra t <<<"${ENDUNG[$d]}"; ENDUNGEN+=("${t[@]}")
done
for d in $EIGENE; do DOMAINS+=("$d"); ENDUNGEN+=("$d"); done

[[ $EUID -eq 0 ]] || abbruch "Bitte als root ausführen (su -)."
[[ -r $KONFIG ]] || abbruch "$KONFIG nicht gefunden – bitte auf server1741599491 ausführen."
for p in jq:jq dig:dnsutils; do
  command -v "${p%%:*}" >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${p#*:}" >/dev/null 2>&1
done
# shellcheck source=/dev/null
source "$KONFIG"
declare -p SERVER >/dev/null 2>&1 || SERVER=()
declare -p NUR_UPDATE_SERVER >/dev/null 2>&1 || NUR_UPDATE_SERVER=()

agh() { # agh GET|POST pfad [json]
  local cred args=(-fsS --max-time 30 -K - -X "$1")
  cred="$AGH_USER:$AGH_PASS"; cred=${cred//\\/\\\\}; cred=${cred//\"/\\\"}
  [[ -n ${3:-} ]] && args+=(-H 'Content-Type: application/json' --data "$3")
  printf 'user = "%s"\n' "$cred" | curl "${args[@]}" "$AGH_URL/control/$2"
}
anmelden() {
  IFS='|' read -r AGH_URL AGH_USER AGH_PASS <<<"$1"; AGH_URL=${AGH_URL%/}
  HOST=${AGH_URL#*://}; HOST=${HOST%%[:/]*}; KURZ=${HOST%%.*}
}
# Aus einer Sperrregel die Domain machen, die freigegeben werden muss
freigabe_fuer() { # regel getestete_domain
  local r=$1 d=$2
  if   [[ $r =~ ^\|\|?([A-Za-z0-9.*_-]+)\^ ]];                then d=${BASH_REMATCH[1]}
  elif [[ $r =~ ^[0-9a-fA-F:.]+[[:space:]]+([A-Za-z0-9._-]+) ]]; then d=${BASH_REMATCH[1]}
  elif [[ $r =~ ^([A-Za-z0-9._-]+)$ ]];                        then d=${BASH_REMATCH[1]}
  fi
  d=${d#\*.}; [[ $d == *'*'* || $d != *.* ]] && d=$2
  # shellcheck disable=SC2016  # $important gehört zur Regel
  printf '@@||%s^$important' "${d,,}"
}

HAUPT=(); for e in "${NUR_UPDATE_SERVER[@]}"; do anmelden "$e"; HAUPT+=("$HOST"); done
echo "Hauptserver: ${HAUPT[*]:-keine}   Edge-Server: ${#SERVER[@]}   Dienste: ${DIENSTE:-–}${EIGENE:+  eigene:$EIGENE}   (${#DOMAINS[@]} Testdomains)"

# ---------------------------------------------------------------- 1. Direkte Abfrage
schritt "1. Abfrage über die Hauptserver (DNS-over-TLS) im Vergleich zu Quad9 ungefiltert"
for e in "${NUR_UPDATE_SERVER[@]}"; do anmelden "$e"; agh POST cache_clear '{}' >/dev/null 2>&1; done
probleme1=0
for d in "${DOMAINS[@]}"; do
  ref=$(dig +short +time=3 +tries=1 A "$d" @9.9.9.10 2>/dev/null | grep -E '^[0-9.]+$' | head -1)
  [[ -n $ref ]] || { printf '   %-34s (existiert auch ungefiltert nicht – übersprungen)\n' "$d"; continue; }
  for h in "${HAUPT[@]}"; do
    t0=$(date +%s%N)
    antw=$(dig +tls +time=5 +tries=1 A "$d" @"$h" 2>&1)
    ms=$(( ($(date +%s%N) - t0) / 1000000 ))
    status=$(grep -oE 'status: [A-Z]+' <<<"$antw" | head -1); status=${status#status: }
    ip=$(awk '/IN[[:space:]]+A[[:space:]]/ {print $NF; exit}' <<<"$antw")
    if [[ -z $status ]]; then           befund="KEINE ANTWORT (Zeitüberschreitung)"
    elif [[ $status != NOERROR ]]; then befund="FEHLER $status"
    elif [[ -z $ip ]]; then             befund="LEER (keine Adresse)"
    elif [[ $ip == 0.0.0.0 || $ip == 127.0.0.1 ]]; then befund="GESPERRT ($ip)"
    elif (( ms > 1500 )); then          befund="langsam (${ms} ms)"
    else befund=""; fi
    if [[ -n $befund ]]; then printf '   %-34s %-28s %s\n' "$d" "${h%%.*}" "$befund"; probleme1=$((probleme1 + 1)); fi
  done
done
[[ $probleme1 -eq 0 ]] && echo "   alle Domains werden über beide Hauptserver normal aufgelöst"

# ---------------------------------------------------------------- 2. Filterregeln
schritt "2. Filterregeln auf allen Servern"
treffer=""   # Zeilen: server<TAB>domain<TAB>grund<TAB>regel<TAB>liste
for e in "${NUR_UPDATE_SERVER[@]}" "${SERVER[@]}"; do
  anmelden "$e"
  if ! st=$(agh GET filtering/status 2>/dev/null) || ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$st"; then
    printf '   %-12s nicht erreichbar oder Login falsch\n' "$KURZ"; continue
  fi
  namen=$(jq -c '[((.filters // []) + (.whitelist_filters // []))[] | {key: (.id | tostring), value: .name}] | from_entries' <<<"$st")
  n=0
  for d in "${DOMAINS[@]}"; do
    erg=$(agh GET "filtering/check_host?name=$d" 2>/dev/null) || continue
    zeile=$(jq -r --arg s "$KURZ" --arg d "$d" --argjson n "$namen" '
      select((.reason // "") | test("^(Filtered|Rewrite)"))
      | .reason as $g | (.rules // []) as $r
      | if ($r | length) > 0 then
          $r[] | [$s, $d, $g, .text,
                  ($n[(.filter_list_id | tostring)] // (if .filter_list_id == 0 then "Eigene Regeln" else "Liste \(.filter_list_id)" end))]
        else
          [$s, $d, $g, ((.service_name // .rule // "") + " " + (.cname // "") + " " + ((.ip_addrs // []) | join(","))), ""]
        end
      | @tsv' <<<"$erg" 2>/dev/null)
    if [[ -n $zeile ]]; then treffer+="$zeile"$'\n'; n=$((n + 1)); fi
  done
  printf '   %-12s %s\n' "$KURZ" "$([[ $n -eq 0 ]] && echo "keine Sperre" || echo "$n Sperre(n)")"
done
if [[ -n ${treffer//$'\n'/} ]]; then
  echo
  echo "   Gefundene Sperren (Domain → Grund, Regel, Liste, Server):"
  awk -F'\t' 'NF {k = $2 "\t" $3 "\t" $4 "\t" $5; s[k] = s[k] " " $1}
              END {for (k in s) {split(k, t, "\t"); printf "   %-32s %-22s %-38s %-30s auf:%s\n", t[1], t[2], substr(t[3],1,38), substr(t[4],1,30), s[k]}}' <<<"$treffer" | sort
fi

# ---------------------------------------------------------------- 3. Abfrageprotokoll
schritt "3. Was die Geräte zuletzt bekommen haben (Abfrageprotokoll der Hauptserver)"
endungen_json=$(printf '%s\n' "${ENDUNGEN[@]}" | jq -R . | jq -cs .)
ausland_json=$(tr ' ' '\n' <<<"$AUSLAND" | awk NF | jq -R . | jq -cs .)
ql_treffer=""   # gesperrte Einträge aus dem Protokoll – gleiche Spalten wie $treffer
for e in "${NUR_UPDATE_SERVER[@]}"; do
  anmelden "$e"
  letzte=$(agh GET "querylog?limit=1" 2>/dev/null | jq -r '(.data // [])[0] | select(.) | "\(.time[0:19] | sub("T"; " ")) von \(.client)"' 2>/dev/null)
  echo "   $KURZ: letzte Anfrage überhaupt: ${letzte:-keine im Protokoll}"
  alle="[]"
  for w in "${ENDUNGEN[@]}"; do
    ql=$(agh GET "querylog?search=$w&limit=300&response_status=all" 2>/dev/null) || continue
    alle=$(jq -c --argjson a "$alle" '$a + (.data // [])' <<<"$ql" 2>/dev/null || echo "$alle")
  done
  # nur Domains, die wirklich auf eine der Endungen enden; doppelte Einträge entfernen
  alle=$(jq -c --argjson s "$endungen_json" '
    unique_by([.time, .question.name, .question.type])
    | [.[] | (.question.name // "" | ascii_downcase | rtrimstr(".")) as $n
           | select(any($s[]; . as $x | $n == $x or ($n | endswith("." + $x)))) | .question.name = $n]' <<<"$alle" 2>/dev/null || echo "[]")
  ql_treffer+=$(jq -r --arg k "$KURZ" '.[] | select((.reason // "") == "FilteredBlackList")
                 | [$k, .question.name, .reason, ((.rules // [])[0].text // ""), "Abfrageprotokoll"] | @tsv' <<<"$alle" 2>/dev/null)$'\n'
  jq -r --argjson aus "$ausland_json" '
    ("#\t\(length)\t\([.[] | select((.upstream // "") as $u | any($aus[]; . as $a | $u | test($a)))] | length)"),
    ([.[] | select(((.reason // "") | test("^Filtered")) or ((.status // "NOERROR") != "NOERROR")
                   or (((.elapsedMs // "0") | tonumber? // 0) > 1500))
      | {d: .question.name,
         art: (if (.reason // "" | test("^Filtered")) then "gesperrt (\(.reason))"
               elif (.status // "NOERROR") != "NOERROR" then "Fehler \(.status)" else "langsam" end),
         t: (.time // ""), up: (.upstream // "")}]
     | group_by([.d, .art])[] | (sort_by(.t) | last) as $l
     | [length, $l.d, $l.art, ($l.t[0:16] | sub("T"; " ")), $l.up] | @tsv)' <<<"$alle" 2>/dev/null \
  | awk -F'\t' -v s="$KURZ" -v aus="$AUSLAND" '
      $1 == "#" {gesamt = $2; ausland = $3; next}
      {z[++n] = sprintf("     %5d×  %-38s %-30s zuletzt %s  %s", $1, $2, $3, $4, $5)}
      END {printf "   %s: %d passende Anfragen, davon %d Domain(s) mit Problem\n", s, gesamt, n
           if (ausland > 0) printf "     ACHTUNG: %d davon wurden über %s beantwortet (Ausland → Streaming-Apps sperren oft)\n", ausland, aus
           for (i = 1; i <= n && i <= 30; i++) print z[i]}'
done

# ---------------------------------------------------------------- 4. Einstellungen
schritt "4. Einstellungen, die Sperren oder Aussetzer auslösen können"
RL_FIX=()   # Edge-Server mit Ratelimit, die nur noch die Hauptserver fragen dürfen
for e in "${NUR_UPDATE_SERVER[@]}" "${SERVER[@]}"; do
  anmelden "$e"
  info=$(agh GET dns_info 2>/dev/null) || { printf '   %-12s nicht erreichbar\n' "$KURZ"; continue; }
  rl=$(jq -r '.ratelimit // "?"' <<<"$info")
  zugang=$(agh GET access/list 2>/dev/null)
  erlaubt=$(jq -r '(.allowed_clients // []) | length' <<<"$zugang" 2>/dev/null); erlaubt=${erlaubt:-0}
  gesperrt=$(jq -r '(.disallowed_clients // []) | length' <<<"$zugang" 2>/dev/null); gesperrt=${gesperrt:-0}
  if [[ " ${SERVER[*]} " == *" $e "* && $rl =~ ^[1-9][0-9]*$ && $erlaubt -gt 0 ]]; then RL_FIX+=("$e"); fi
  dienste=$(agh GET blocked_services/get 2>/dev/null | jq -r '(.ids // []) | join(" ")' 2>/dev/null)
  [[ -n $dienste ]] || dienste=$(agh GET blocked_services/list 2>/dev/null | jq -r 'if type == "array" then join(" ") else "" end' 2>/dev/null)
  clients=$(agh GET clients 2>/dev/null | jq -r '[(.clients // [])[]
              | select((.use_global_blocked_services == false and ((.blocked_services // []) | length) > 0)
                       or .filtering_enabled == false)
              | "\(.name): " + (if .filtering_enabled == false then "Filter aus" else "sperrt " + ((.blocked_services // []) | join(",")) end)]
              | join("; ")' 2>/dev/null)
  printf '   %-12s Ratelimit %-4s  Zugang: %s  gesperrte Dienste: %-14s %s\n' "$KURZ" "$rl" \
    "$([[ $erlaubt -gt 0 ]] && echo "nur $erlaubt Adresse(n)" || echo "offen")$([[ $gesperrt -gt 0 ]] && echo ", $gesperrt gesperrt")" \
    "${dienste:-keine}" "${clients:+Clients: $clients}"
done
echo "   (Ratelimit = erlaubte Anfragen pro Sekunde je Absender; 0 = aus. Bei den Edge-Servern sind die"
echo "    Hauptserver der einzige Absender – ein Ratelimit dort bremst ALLE Geräte.)"

# ---------------------------------------------------------------- 5. Freigeben
regeln=$(while IFS=$'\t' read -r _ d g r _; do
           [[ -n $d && $g == FilteredBlackList ]] && freigabe_fuer "$r" "$d" && echo
         done <<<"$treffer"$'\n'"$ql_treffer" | sort -u)
if [[ -n $regeln ]]; then
  schritt "5. Freigeben"
  echo "   Diese Regeln würden auf allen Servern unter 'Eigene Filterregeln' eingetragen:"
  printf '%s\n' "$regeln" | sed 's/^/     /'
  if [[ $JA -eq 1 ]] || ja "   Eintragen?"; then
    rjson=$(printf '%s\n' "$regeln" | jq -R . | jq -cs .)
    for e in "${NUR_UPDATE_SERVER[@]}" "${SERVER[@]}"; do
      anmelden "$e"
      st=$(agh GET filtering/status 2>/dev/null) || { printf '   %-12s nicht erreichbar\n' "$KURZ"; continue; }
      neu=$(jq -c --argjson r "$rjson" '{rules: (((.user_rules // []) | map(select(. != ""))) + ($r - (.user_rules // [])))}' <<<"$st")
      if agh POST filtering/set_rules "$neu" >/dev/null 2>&1; then
        agh POST cache_clear '{}' >/dev/null 2>&1
        printf '   %-12s OK\n' "$KURZ"
      else
        printf '   %-12s FEHLER beim Speichern\n' "$KURZ"
      fi
    done
    echo "   Fertig. Am Handy einmal den Flugmodus an- und ausschalten (leert den DNS-Speicher)."
  fi
fi

if [[ ${#RL_FIX[@]} -gt 0 ]]; then
  schritt "Ratelimit auf den Edge-Servern"
  echo "   ${#RL_FIX[@]} Edge-Server bremsen ihre einzigen Absender – die Hauptserver. Da sie ohnehin nur"
  echo "   noch die Hauptserver fragen dürfen, ist das Ratelimit dort überflüssig."
  if [[ $JA -eq 1 ]] || ja "   Ratelimit dort abschalten (0)?"; then
    for e in "${RL_FIX[@]}"; do
      anmelden "$e"
      if agh POST dns_config '{"ratelimit":0}' >/dev/null 2>&1; then printf '   %-12s OK\n' "$KURZ"
      else printf '   %-12s FEHLER\n' "$KURZ"; fi
    done
  fi
fi
echo
