#!/usr/bin/env bash
#
# nextcloud-reparieren.sh – behebt die Punkte aus "occ setupchecks" (klassische Installation, Apache)
#
# Was es macht (jeder Schritt wird geprüft, config.php wird vorher gesichert):
#   1. Hintergrundjobs: auf Cron umstellen, Cronjob für www-data anlegen, einmal sofort ausführen
#   2. Datenbank: fehlende Indizes/Spalten/Schlüssel ergänzen
#   3. Dateitypen: ausstehende Mimetype-Migrationen ausführen
#   4. Cache: APCu (lokal) + Redis (Dateisperren) einrichten – schneller, weniger Datenbanklast
#   5. Einstellungen: Telefonregion DE, Wartungsfenster nachts
#   6. Webserver: .well-known-Weiterleitungen (Kalender/Kontakte), nötige Apache-Module
#   7. Zwei-Faktor-Anmeldung (TOTP-App) installieren – einschalten musst du sie selbst
#   8. Apps aktualisieren (behebt z. B. defekte Libresign-Version)
#   9. Virenscanner: ClamAV einrichten, damit files_antivirus Uploads nicht mehr blockiert
#      (zu wenig RAM → files_antivirus wird abgeschaltet); defekter G-DATA-Scanner wird abgeschaltet
#  10. Log: häufigste Fehler zeigen, Loglevel prüfen, riesiges altes Log packen
#  11. Zum Schluss: was Nextcloud noch meldet
#
# Nutzung (auf dem Nextcloud-Server als root):
#   bash <(curl -fsSL https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/nextcloud-reparieren.sh)
#   Anderer Pfad:  NC_DIR=/pfad/zur/nextcloud bash <(curl -fsSL …)
#   Schneller zweiter Lauf (ohne Sofortlauf der Hintergrundjobs und ohne die lange Reparatur):  … --kurz
#

set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
NC="${NC_DIR:-/var/www/nextcloud}"

schritt() { printf '\n== %s\n' "$*"; }
ok()      { printf '   OK: %s\n' "$*"; }
warn()    { printf '   WARNUNG: %s\n' "$*"; }
abbruch() { printf '\nABBRUCH: %s\n' "$*" >&2; exit 1; }
occ()     { runuser -u www-data -- php "$NC/occ" "$@"; }
apt_install() { DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@" >/dev/null 2>&1; }
hat_modul() { local m; m=$(php -m 2>/dev/null); grep -qix "$1" <<<"$m"; }

KURZ=0
case "${1:-}" in
  --kurz) KURZ=1 ;;
  "") ;;
  *) abbruch "Unbekannte Option: $1   (erlaubt: --kurz)" ;;
esac
[[ $EUID -eq 0 ]] || abbruch "Bitte als root ausführen (su -)."
[[ -f $NC/occ ]] || abbruch "Keine Nextcloud unter $NC gefunden. Pfad angeben: NC_DIR=/pfad/zur/nextcloud vor den Befehl setzen."
occ status >/dev/null 2>&1 || abbruch "occ funktioniert nicht – bitte die Ausgabe von: runuser -u www-data -- php $NC/occ status"
PHPV=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')
sicherung="/root/nextcloud-config.php.$(date +%Y%m%d-%H%M%S)"
cp -a "$NC/config/config.php" "$sicherung" || abbruch "Konnte config.php nicht sichern."
echo "config.php gesichert: $sicherung   (zurück: cp -a $sicherung $NC/config/config.php)"

# ---------------------------------------------------------------- 1. Cron
schritt "1. Hintergrundjobs"
occ background:cron >/dev/null 2>&1 && ok "Modus auf Cron gestellt"
weg=$(zcat -f /var/log/apt/history.log* 2>/dev/null | awk -v RS= '/(Remove|Purge):[^\n]*[ ,]cron:/ {
        match($0, /Start-Date: [^\n]*/); d = substr($0, RSTART + 12, RLENGTH - 12)
        c = "?"; if (match($0, /Commandline: [^\n]*/)) c = substr($0, RSTART + 13, RLENGTH - 13)
        print "     cron wurde entfernt am " d " durch: " c }')
[[ -n $weg ]] && { echo "   Info aus der Paket-Historie:"; printf '%s\n' "$weg"; }
if ! command -v crontab >/dev/null; then
  warn "cron war gar nicht installiert – deshalb liefen die Hintergrundjobs nicht. Wird installiert."
  apt_install cron
  command -v crontab >/dev/null || abbruch "cron ließ sich nicht installieren: apt-get install cron"
fi
apt-mark manual cron >/dev/null 2>&1     # schützt cron davor, von "apt autoremove" entfernt zu werden
zeile="*/5 * * * * php -f $NC/cron.php"
tab=$(crontab -u www-data -l 2>/dev/null)
if grep -qF "$NC/cron.php" <<<"$tab"; then
  ok "Cronjob für www-data ist eingetragen"
else
  printf '%s\n%s\n' "$tab" "$zeile" | sed '/^$/d' | crontab -u www-data - && ok "Cronjob angelegt: $zeile"
fi
systemctl enable --now cron >/dev/null 2>&1 && ok "Cron-Dienst läuft"
if [[ $KURZ -eq 1 ]]; then
  ok "Sofortlauf übersprungen (--kurz)"
else
echo "   Führe die Hintergrundjobs jetzt einmal aus (kann ein paar Minuten dauern) ..."
if out=$(timeout 900 runuser -u www-data -- php -f "$NC/cron.php" 2>&1) && [[ -z $out ]]; then
  ok "Hintergrundjobs gelaufen"
else
  warn "cron.php meldet etwas – vermutlich der Grund, warum es seit Tagen nicht lief:"
  printf '%s\n' "${out:-(Abbruch nach 15 Minuten oder Fehlercode ohne Meldung)}" | tail -n 15 | sed 's/^/     /'
fi
fi
letzter=$(occ config:app:get core lastcron 2>/dev/null)
[[ $letzter =~ ^[0-9]+$ ]] && echo "   Letzter Lauf laut Nextcloud: $(date -d "@$letzter" '+%d.%m.%Y %H:%M')"

# ---------------------------------------------------------------- 2. Datenbank
schritt "2. Datenbank"
db() { if occ "$1" >/dev/null 2>&1; then ok "$2"; else warn "$1 fehlgeschlagen"; fi; }
db db:add-missing-indices      "fehlende Indizes ergänzt"
db db:add-missing-columns      "fehlende Spalten ergänzt"
db db:add-missing-primary-keys "fehlende Schlüssel ergänzt"

# ---------------------------------------------------------------- 3. Mimetypes
schritt "3. Dateitypen (Mimetype-Migration)"
if [[ $KURZ -eq 1 ]]; then
  ok "übersprungen (--kurz)"
else
echo "   Läuft (bis zu 30 Minuten) ..."
if timeout 1800 runuser -u www-data -- php "$NC/occ" maintenance:repair --include-expensive >/dev/null 2>&1; then
  ok "Reparatur inkl. Mimetype-Migration durchgelaufen"
else
  warn "maintenance:repair --include-expensive ist nicht sauber durchgelaufen"
fi
fi

# ---------------------------------------------------------------- 4. Cache
schritt "4. Cache (APCu + Redis)"
apt_install "php$PHPV-apcu" "php$PHPV-redis"
apcu_ini="/etc/php/$PHPV/mods-available/apcu.ini"
if [[ -f $apcu_ini ]] && ! grep -q '^apc.enable_cli' "$apcu_ini"; then
  echo 'apc.enable_cli=1' >> "$apcu_ini"     # nötig, damit occ und cron.php mit APCu laufen
fi
systemctl restart "php$PHPV-fpm" >/dev/null 2>&1
if hat_modul apcu; then
  occ config:system:set memcache.local --value='\OC\Memcache\APCu' >/dev/null 2>&1
  if occ status >/dev/null 2>&1; then ok "APCu als lokaler Cache aktiv"
  else occ config:system:delete memcache.local >/dev/null 2>&1; warn "APCu machte Probleme – wieder ausgeschaltet"; fi
else
  warn "APCu ließ sich nicht installieren – übersprungen"
fi
rconf=/etc/redis/redis.conf
redis_pw=$(awk '$1=="requirepass" {print $2}' "$rconf" 2>/dev/null | tr -d '"')
redis_sock=$(awk '$1=="unixsocket" {print $2}' "$rconf" 2>/dev/null)
auth=(); [[ -n $redis_pw ]] && auth=(-a "$redis_pw" --no-auth-warning)
rhost=""; rport=""
if [[ $(redis-cli -h 127.0.0.1 -p 6379 "${auth[@]}" ping 2>/dev/null) == PONG ]]; then
  rhost=127.0.0.1; rport=6379
elif [[ -n $redis_sock && $(runuser -u www-data -- redis-cli -s "$redis_sock" "${auth[@]}" ping 2>/dev/null) == PONG ]]; then
  rhost=$redis_sock; rport=0
fi
if [[ -n $rhost ]] && hat_modul redis; then
  occ config:system:set redis host --value="$rhost" >/dev/null 2>&1
  occ config:system:set redis port --value="$rport" --type=integer >/dev/null 2>&1
  [[ -n $redis_pw ]] && occ config:system:set redis password --value="$redis_pw" >/dev/null 2>&1
  occ config:system:set memcache.locking --value='\OC\Memcache\Redis' >/dev/null 2>&1
  occ config:system:set memcache.distributed --value='\OC\Memcache\Redis' >/dev/null 2>&1
  if occ status >/dev/null 2>&1; then
    ok "Redis für Dateisperren und verteilten Cache aktiv ($rhost)"
  else
    occ config:system:delete memcache.locking >/dev/null 2>&1
    occ config:system:delete memcache.distributed >/dev/null 2>&1
    warn "Redis machte Probleme – wieder ausgeschaltet"
  fi
else
  warn "Redis antwortet nicht (127.0.0.1:6379 / Socket) oder die PHP-Erweiterung fehlt – übersprungen"
fi

# ---------------------------------------------------------------- 5. Einstellungen
schritt "5. Einstellungen"
occ config:system:set default_phone_region --value=DE >/dev/null 2>&1 && ok "Telefonregion: DE"
occ config:system:set maintenance_window_start --type=integer --value=1 >/dev/null 2>&1 \
  && ok "Wartungsfenster: ab 1 Uhr UTC (2 Uhr deutscher Zeit)"

# ---------------------------------------------------------------- 6. Webserver
schritt "6. Webserver (.well-known für Kalender/Kontakte)"
if command -v apache2ctl >/dev/null; then
  a2enmod -q rewrite headers env dir mime >/dev/null 2>&1 && ok "Apache-Module rewrite/headers/env/dir/mime aktiv"
  occ maintenance:update:htaccess >/dev/null 2>&1 && ok ".htaccess aktualisiert"
  systemctl reload apache2 >/dev/null 2>&1
  basis=$(occ config:system:get overwrite.cli.url 2>/dev/null)
  wurzel=$(sed -E 's#^(https?://[^/]+).*#\1#' <<<"${basis:-http://127.0.0.1}")
  wk() { curl -s -o /dev/null -m 10 -w '%{http_code}' "$wurzel/.well-known/caldav"; }
  if [[ $(wk) =~ ^30[1278]$ ]]; then
    ok ".well-known leitet korrekt weiter"
  else
    # .htaccess wird nicht beachtet → AllowOverride All für das Nextcloud-Verzeichnis setzen
    datei=/etc/apache2/conf-available/nextcloud-verzeichnis.conf
    cat > "$datei" <<EOF
# Angelegt von nextcloud-reparieren.sh – damit die .htaccess von Nextcloud wirkt
<Directory $NC/>
  Require all granted
  AllowOverride All
  Options FollowSymLinks MultiViews
  <IfModule mod_dav.c>
    Dav off
  </IfModule>
</Directory>
EOF
    a2enconf -q nextcloud-verzeichnis >/dev/null 2>&1
    if apache2ctl configtest >/dev/null 2>&1 && systemctl reload apache2 && sleep 1 && [[ $(wk) =~ ^30[1278]$ ]]; then
      ok ".well-known leitet jetzt korrekt weiter (AllowOverride All gesetzt)"
    else
      a2disconf -q nextcloud-verzeichnis >/dev/null 2>&1; rm -f "$datei"; systemctl reload apache2 >/dev/null 2>&1
      warn ".well-known geht noch nicht (Antwort: $(wk)) – bitte Ausgabe von: grep -rn -i -B2 -A4 'Directory' /etc/apache2/sites-enabled/"
    fi
  fi
else
  warn "Kein Apache gefunden – übersprungen"
fi

# ---------------------------------------------------------------- 7. 2FA
schritt "7. Zwei-Faktor-Anmeldung"
if occ app:install twofactor_totp >/dev/null 2>&1 || occ app:enable twofactor_totp >/dev/null 2>&1; then
  ok "TOTP-App da – einschalten: Persönliche Einstellungen → Sicherheit → TOTP aktivieren"
else
  warn "TOTP-App ließ sich nicht installieren"
fi

# ---------------------------------------------------------------- 8. Apps
schritt "8. Apps aktualisieren"
command -v jq >/dev/null || apt_install jq
an=$(occ app:list --enabled --output=json 2>/dev/null)
app_an() { jq -e --arg a "$1" '.enabled | has($a)' >/dev/null 2>&1 <<<"$an"; }
neu=$(timeout 600 runuser -u www-data -- php "$NC/occ" app:update --all 2>&1 | grep -iE 'updated|aktualisiert' || true)
if [[ -n $neu ]]; then printf '%s\n' "$neu" | sed 's/^/   OK: /'; else ok "alle Apps aktuell"; fi

# ---------------------------------------------------------------- 9. Virenscanner
schritt "9. Virenscanner"
if app_an files_antivirus; then
  mem_ges=$(awk '/^MemTotal/ {print int($2/1024)}' /proc/meminfo)
  mem_frei=$(awk '/^MemAvailable/ {print int($2/1024)}' /proc/meminfo)
  if ! systemctl is-active -q clamav-daemon && (( mem_ges < 4000 || mem_frei < 2000 )); then
    occ app:disable files_antivirus >/dev/null 2>&1
    warn "Zu wenig RAM für ClamAV (${mem_ges} MB gesamt, ${mem_frei} MB frei) – files_antivirus abgeschaltet, damit Uploads wieder gehen"
  else
    echo "   files_antivirus ist an, aber ClamAV fehlte → Uploads wurden blockiert. Richte ClamAV ein ..."
    apt_install clamav-daemon clamav-freshclam
    apt-mark manual clamav-daemon clamav-freshclam >/dev/null 2>&1
    systemctl enable --now clamav-freshclam >/dev/null 2>&1
    printf '   Lade Virendatenbank (beim ersten Mal 2–10 Minuten) '
    for _ in $(seq 120); do
      compgen -G '/var/lib/clamav/daily.c[lv]d' >/dev/null && compgen -G '/var/lib/clamav/main.c[lv]d' >/dev/null && break
      printf '.'; sleep 5
    done; echo
    systemctl enable clamav-daemon >/dev/null 2>&1; systemctl restart clamav-daemon >/dev/null 2>&1
    sock=$(awk '$1 == "LocalSocket" {print $2}' /etc/clamav/clamd.conf 2>/dev/null); sock=${sock:-/var/run/clamav/clamd.ctl}
    printf '   Warte auf den Scanner '
    for _ in $(seq 60); do [[ -S $sock ]] && break; printf '.'; sleep 3; done; echo
    if [[ -S $sock ]] && clamdscan --no-summary - </etc/hostname 2>/dev/null | grep -q 'OK$'; then
      max=$(awk '$1 == "StreamMaxLength" {print $2}' /etc/clamav/clamd.conf 2>/dev/null)
      case ${max:-25M} in
        *[Mm]) max=$(( ${max%[Mm]} * 1024 * 1024 )) ;;
        *[Kk]) max=$(( ${max%[Kk]} * 1024 )) ;;
        *[!0-9]*|"") max=26214400 ;;
      esac
      occ config:app:set files_antivirus av_mode --value=socket >/dev/null 2>&1
      occ config:app:set files_antivirus av_socket --value="$sock" >/dev/null 2>&1
      occ config:app:set files_antivirus av_stream_max_length --value="$max" >/dev/null 2>&1
      occ config:app:set files_antivirus av_max_file_size --value=-1 >/dev/null 2>&1
      ok "ClamAV läuft, files_antivirus nutzt jetzt $sock – Uploads werden geprüft statt blockiert"
      if app_an gdatavaas; then
        occ app:disable gdatavaas >/dev/null 2>&1
        ok "G-DATA-Scanner (gdatavaas, bekam keinen Zugang/Token) abgeschaltet – ClamAV übernimmt"
      fi
    else
      occ app:disable files_antivirus >/dev/null 2>&1
      warn "ClamAV startet nicht – files_antivirus abgeschaltet, damit Uploads wieder gehen. Status: systemctl status clamav-daemon"
    fi
  fi
else
  ok "files_antivirus ist aus – nichts zu tun"
  if app_an gdatavaas; then echo "   Hinweis: G-DATA-Scanner (gdatavaas) ist an, bekommt aber teils keinen Token"; fi
fi

# ---------------------------------------------------------------- 10. Log
schritt "10. Nextcloud-Log"
log=$(occ config:system:get logfile 2>/dev/null)
[[ -n $log ]] || log="$(occ config:system:get datadirectory 2>/dev/null)/nextcloud.log"
if ! command -v jq >/dev/null; then
  warn "jq fehlt (apt-get install jq) – Log-Auswertung übersprungen"
elif [[ -r $log ]]; then
  echo "   Logdatei: $log ($(du -h "$log" | cut -f1))"
  fehler=$(grep -E '"level":[34][,}]' "$log" \
    | jq -rR 'fromjson? | "\(.time // "?")\t\(.app // "?"): \((.message // "" | tostring | gsub("\\s+"; " "))[0:130])"' 2>/dev/null \
    | awk -F'\t' '{n[$2]++; t[$2]=$1} END {for (k in n) printf "%8d  zuletzt %s  %s\n", n[k], substr(t[k],1,16), k}' \
    | sed 's/zuletzt \(....-..-..\)T/zuletzt \1 /' | sort -rn | head -10)
  if [[ -n $fehler ]]; then echo "   Häufigste Fehler (Anzahl, letztes Auftreten in UTC, Meldung):"; printf '%s\n' "$fehler"
  else echo "   keine Einträge mit Stufe Fehler/Fatal"; fi

  stufe=$(occ config:system:get loglevel 2>/dev/null)
  if [[ $stufe =~ ^[01]$ ]]; then occ config:system:set loglevel --value=2 --type=integer >/dev/null 2>&1 && ok "Loglevel von $stufe auf 2 (Warnungen) gesetzt"; fi
  rot=$(occ config:system:get log_rotate_size 2>/dev/null)
  if [[ $rot == 0 ]]; then occ config:system:set log_rotate_size --value=104857600 --type=integer >/dev/null 2>&1 && ok "Log-Rotation bei 100 MB eingeschaltet"; fi

  groesse=$(stat -c %s "$log")
  if (( groesse > 500 * 1024 * 1024 )); then
    besitzer=$(stat -c %U:%G "$log"); alt="$log.bis-$(date +%Y%m%d-%H%M)"
    frei=$(df --output=avail -B1 "$(dirname "$log")" | tail -n 1)
    if mv "$log" "$alt" && install -o "${besitzer%:*}" -g "${besitzer#*:}" -m 640 /dev/null "$log"; then
      if (( frei > groesse / 4 )); then
        setsid nohup nice -n 19 gzip "$alt" >/dev/null 2>&1 < /dev/null &
        ok "Altes Log ($(numfmt --to=iec "$groesse")) beiseitegelegt → $alt.gz (wird im Hintergrund gepackt), neues Log ist leer"
      else
        ok "Altes Log beiseitegelegt → $alt (zu wenig Platz zum Packen – löschen mit: rm $alt)"
      fi
    else
      warn "Konnte das Log nicht beiseitelegen"
    fi
  fi
else
  echo "   Log nicht gefunden ($log)"
fi

# ---------------------------------------------------------------- 11. Ergebnis
schritt "11. Was Nextcloud jetzt noch meldet"
pruef=$(occ setupchecks --output=json 2>/dev/null)   # Exit-Code ist bei Warnungen ≠ 0 – daher nur die Ausgabe auswerten
if jq -e 'type == "object"' >/dev/null 2>&1 <<<"$pruef"; then
  offen=$(jq -r '.[] | .[] | select(.severity == "warning" or .severity == "error")
                 | (if .severity == "error" then "✗ " else "⚠ " end) + (.name // "?") + ": "
                   + ((.description // "") | gsub("\\n+"; "\n       "))' <<<"$pruef" 2>/dev/null)
else   # Fallback: Textausgabe, Warnzeilen samt eingerückter Details
  offen=$(occ setupchecks 2>/dev/null | awk '/✓|ℹ/ || /:[[:space:]]*$/ {z=0} /⚠|✗/ {z=1} z' | sed 's/^[[:space:]]*//')
fi
if [[ -n $offen ]]; then printf '%s\n' "$offen" | sed 's/^/   /'; else echo "   nichts mehr – alles grün"; fi
echo
echo "Fertig. Offen bleibt HTTPS mit eigener Domain (dann verschwindet auch die HSTS-Warnung)."
