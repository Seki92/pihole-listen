#!/usr/bin/env bash
#
# nextcloud-https.sh – Let's-Encrypt-Zertifikat für die Nextcloud (Apache) einrichten
#
#   1. Prüft, ob der Name auf diesen Server zeigt (A und ggf. AAAA)
#   2. Trägt den Namen in die Apache-Seite der Nextcloud ein (Sicherung vorher)
#   3. Holt das Zertifikat mit certbot: Weiterleitung http → https und HSTS
#      (Verlängerung läuft danach automatisch über certbot.timer)
#   4. Nextcloud: Name als vertrauenswürdige Domain, overwrite.cli.url auf https,
#      eingebautes Nextcloud Office (Collabora) auf https umstellen
#   5. Prüft das Ergebnis
#
# Nutzung (auf dem Nextcloud-Server als root):
#   bash <(curl -fsSL https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/nextcloud-https.sh) [domain]
#   Standard-Domain: nextcloud.home-albrecht.com     Anderer Pfad: NC_DIR=/pfad …
#

set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
NC="${NC_DIR:-/var/www/nextcloud}"
DOMAIN="${1:-nextcloud.home-albrecht.com}"; DOMAIN=${DOMAIN,,}

schritt() { printf '\n== %s\n' "$*"; }
ok()      { printf '   OK: %s\n' "$*"; }
warn()    { printf '   WARNUNG: %s\n' "$*"; }
abbruch() { printf '\nABBRUCH: %s\n' "$*" >&2; exit 1; }
occ()     { runuser -u www-data -- php "$NC/occ" "$@"; }
apt_install() { DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@" >/dev/null 2>&1; }

[[ $EUID -eq 0 ]] || abbruch "Bitte als root ausführen (su -)."
[[ $DOMAIN =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] || abbruch "Ungültiger Name: $DOMAIN"
[[ -f $NC/occ ]] || abbruch "Keine Nextcloud unter $NC gefunden."
command -v apache2ctl >/dev/null || abbruch "Kein Apache gefunden – dieses Skript ist für Apache."
occ status >/dev/null 2>&1 || abbruch "occ funktioniert nicht."
command -v dig >/dev/null || apt_install dnsutils
command -v jq >/dev/null || apt_install jq
sicherung="/root/nextcloud-https-sicherung.$(date +%Y%m%d-%H%M%S)"
if ! { mkdir -p "$sicherung" && cp -a "$NC/config/config.php" /etc/apache2/sites-available /etc/apache2/sites-enabled "$sicherung/"; }; then
  abbruch "Sicherung fehlgeschlagen."
fi
echo "Sicherung (config.php + Apache-Seiten): $sicherung"

# ---------------------------------------------------------------- 1. DNS
schritt "1. Zeigt $DOMAIN auf diesen Server?"
eigene4=$(ip -o -4 addr show scope global | awk '{split($4, a, "/"); print a[1]}')
eigene6=$(ip -o -6 addr show scope global | awk '{split($4, a, "/"); print a[1]}')
a4=$(dig +short A "$DOMAIN" @1.1.1.1 2>/dev/null | grep -E '^[0-9.]+$')
a6=$(dig +short AAAA "$DOMAIN" @1.1.1.1 2>/dev/null | grep -E '^[0-9a-f:]+$')
[[ -n $a4 ]] || abbruch "$DOMAIN hat (noch) keinen A-Eintrag. Eintrag prüfen und ein paar Minuten warten."
for ip in $a4; do
  grep -qxF "$ip" <<<"$eigene4" || abbruch "$DOMAIN zeigt auf $ip – dieser Server hat aber: $(paste -sd' ' <<<"$eigene4")"
done
ok "A-Eintrag: $(paste -sd' ' <<<"$a4")"
for ip in $a6; do
  grep -qxiF "$ip" <<<"$eigene6" || abbruch "$DOMAIN hat einen AAAA-Eintrag ($ip), der nicht zu diesem Server gehört – Let's Encrypt würde dort prüfen. AAAA-Eintrag löschen oder korrigieren."
done
[[ -n $a6 ]] && ok "AAAA-Eintrag: $(paste -sd' ' <<<"$a6")"

if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw allow 80/tcp >/dev/null && ufw allow 443/tcp >/dev/null && ok "Firewall (ufw): Ports 80 und 443 offen"
fi

# ---------------------------------------------------------------- 2. Apache-Seite
schritt "2. Apache-Seite der Nextcloud"
nc_re="DocumentRoot[[:space:]]+\"?${NC%/}/?\"?[[:space:]]*$"
seite=""; neu_angelegt=0
for f in /etc/apache2/sites-enabled/*.conf; do
  [[ -e $f ]] || continue
  grep -qE "<VirtualHost[^>]*:80>" "$f" && grep -qE "$nc_re" "$f" && { seite=$(readlink -f "$f"); break; }
done
if [[ -n $seite ]]; then
  if grep -qiE "^[[:space:]]*Server(Name|Alias)[[:space:]].*\b${DOMAIN//./\\.}\b" "$seite"; then
    ok "$DOMAIN steht schon in $seite"
  else
    if grep -qiE '^[[:space:]]*ServerName[[:space:]]' "$seite"; then eintrag="ServerAlias $DOMAIN"; else eintrag="ServerName $DOMAIN"; fi
    awk -v e="    $eintrag" '{print} !x && /<VirtualHost[^>]*:80>/ {print e; x=1}' "$seite" > "$seite.neu" && mv "$seite.neu" "$seite"
    ok "\"$eintrag\" in $seite eingetragen"
  fi
else
  seite=/etc/apache2/sites-available/nextcloud.conf
  cat > "$seite" <<EOF
# Angelegt von nextcloud-https.sh
<VirtualHost *:80>
    ServerName $DOMAIN
    DocumentRoot $NC
    <Directory $NC/>
        Require all granted
        AllowOverride All
        Options FollowSymLinks MultiViews
        <IfModule mod_dav.c>
            Dav off
        </IfModule>
    </Directory>
</VirtualHost>
EOF
  a2ensite -q nextcloud >/dev/null 2>&1; neu_angelegt=1
  ok "Neue Apache-Seite angelegt: $seite"
fi
if apache2ctl configtest >/dev/null 2>&1; then
  systemctl reload apache2 && ok "Apache neu geladen"
else
  apache2ctl configtest 2>&1 | tail -3 | sed 's/^/     /'
  [[ $neu_angelegt -eq 1 ]] && { a2dissite -q nextcloud >/dev/null 2>&1; rm -f "$seite"; }
  cp -a "$sicherung/sites-available/." /etc/apache2/sites-available/
  cp -a "$sicherung/sites-enabled/." /etc/apache2/sites-enabled/
  abbruch "Apache-Konfiguration fehlerhaft – Änderung zurückgenommen."
fi

# ---------------------------------------------------------------- 3. Zertifikat
schritt "3. Zertifikat von Let's Encrypt"
apt_install certbot python3-certbot-apache
command -v certbot >/dev/null || abbruch "certbot ließ sich nicht installieren."
a2enmod -q ssl headers >/dev/null 2>&1
if out=$(certbot --apache -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email \
                 --redirect --hsts --keep-until-expiring 2>&1); then
  ok "Zertifikat eingerichtet (http → https, HSTS an)"
else
  printf '%s\n' "$out" | grep -vE '^\s*$' | tail -n 12 | sed 's/^/     /'
  echo
  echo "   Häufigste Gründe: Port 80 von außen gesperrt (Firewall beim Anbieter), Name zeigt noch nicht"
  echo "   überall auf den Server (ein paar Minuten warten), zu viele Versuche (1 Stunde warten)."
  abbruch "certbot ist fehlgeschlagen – Nextcloud läuft unverändert per http weiter."
fi
systemctl enable --now certbot.timer >/dev/null 2>&1 && ok "Automatische Verlängerung aktiv (certbot.timer)"

# ---------------------------------------------------------------- 4. Nextcloud
schritt "4. Nextcloud auf https umstellen"
td=$(occ config:system:get trusted_domains 2>/dev/null)
if grep -qxF "$DOMAIN" <<<"$td"; then
  ok "$DOMAIN ist schon vertrauenswürdige Domain"
else
  i=$(grep -c . <<<"$td")
  occ config:system:set trusted_domains "$i" --value="$DOMAIN" >/dev/null && ok "$DOMAIN als vertrauenswürdige Domain eingetragen"
fi
occ config:system:set overwrite.cli.url --value="https://$DOMAIN" >/dev/null && ok "overwrite.cli.url = https://$DOMAIN"
occ maintenance:update:htaccess >/dev/null 2>&1
wopi=$(occ config:app:get richdocuments wopi_url 2>/dev/null)
if [[ $wopi == *richdocumentscode*proxy.php* ]]; then
  neu="https://$DOMAIN/apps/richdocumentscode/proxy.php?req="
  if [[ $wopi != "$neu" ]]; then
    occ config:app:set richdocuments wopi_url --value="$neu" >/dev/null
    occ richdocuments:activate-config >/dev/null 2>&1
    ok "Nextcloud Office (eingebautes Collabora) auf https umgestellt"
  fi
elif [[ -n $wopi ]]; then
  echo "   Hinweis: Nextcloud Office nutzt $wopi – falls Office nicht mehr öffnet, das in den Einstellungen anpassen"
fi

# ---------------------------------------------------------------- 5. Prüfen
schritt "5. Prüfen"
code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "https://$DOMAIN/status.php")
if [[ $code == 200 ]]; then ok "https://$DOMAIN antwortet"; else warn "https://$DOMAIN antwortet mit $code"; fi
hsts=$(curl -sI -m 15 "https://$DOMAIN/status.php" | grep -i '^strict-transport-security' | tr -d '\r')
if [[ -n $hsts ]]; then ok "HSTS: ${hsts#*: }"; else warn "HSTS-Header fehlt"; fi
umleitung=$(curl -s -o /dev/null -m 15 -w '%{http_code} %{redirect_url}' "http://$DOMAIN/")
if [[ $umleitung == 30[1278]\ https://* ]]; then ok "http leitet auf https weiter"; else warn "http-Weiterleitung: $umleitung"; fi
ablauf=$(echo | openssl s_client -connect "$DOMAIN:443" -servername "$DOMAIN" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null)
[[ -n $ablauf ]] && ok "Zertifikat gültig bis ${ablauf#notAfter=} (wird automatisch verlängert)"
pruef=$(occ setupchecks --output=json 2>/dev/null)
offen=$(jq -r '.[] | .[] | select(.severity == "warning" or .severity == "error") | "⚠ " + (.name // "?") + ": " + ((.description // "") | split("\n")[0])' <<<"$pruef" 2>/dev/null)
if [[ -n $offen ]]; then echo "   Nextcloud meldet noch:"; printf '%s\n' "$offen" | sed 's/^/     /'; else ok "Nextcloud meldet nichts mehr – alles grün"; fi
echo
echo "Fertig. Nextcloud jetzt unter:  https://$DOMAIN"
echo "In der Handy-App und am PC-Client die Adresse auf https://$DOMAIN ändern (Konto neu hinzufügen)."
