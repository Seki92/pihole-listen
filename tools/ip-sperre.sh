#!/usr/bin/env bash
#
# ip-sperre.sh – sperrt bekannte Angreifer-IPs für SSH, RDP, VNC & Co. (nftables)
#
# Holt regelmäßig aktuelle Sperrlisten und lässt neue Verbindungen von diesen
# IPs auf die Fernwartungs-Ports gar nicht erst durch. Ergänzt fail2ban:
# fail2ban sperrt, wer HIER gerade angreift – die Listen sperren, wer
# ANDERSWO schon als Angreifer aufgefallen ist.
#
# Nutzung (als root):
#   ip-sperre.sh               Listen jetzt laden und anwenden
#   ip-sperre.sh --install     installieren, alle 6 Stunden automatisch aktualisieren
#   ip-sperre.sh --status      Stand, Listen, abgewehrte Verbindungsversuche
#   ip-sperre.sh --pruefen IP  zeigt, ob und von welcher Liste eine IP gesperrt wird
#   ip-sperre.sh --trocken     alles berechnen, aber nichts an der Firewall ändern
#   ip-sperre.sh --aus         Sperre sofort aufheben (bis zum nächsten Lauf)
#   ip-sperre.sh --uninstall   alles entfernen
#
# Eigene Ausnahmen: /etc/ip-sperre.erlaubt  (eine IP oder ein Netz pro Zeile)
# Einstellungen dauerhaft ändern: /etc/ip-sperre.conf (überschreibt die Werte unten)
# Ausgesperrt? Über die Web-Konsole des Anbieters anmelden und  ip-sperre.sh --aus
#

set -uo pipefail

# ============================== Einstellungen ==============================

# Geschützte Ports: "ssh" = alle SSH-Ports dieses Servers (automatisch erkannt),
# 3389 = RDP, 5900-5910 = VNC. "alle" = die Listen gelten für jeden Port.
PORTS="ssh 3389 5900-5910"

# Diese Rechner werden nie gesperrt (Namen oder IPs, mit Leerzeichen getrennt).
ERLAUBT_HOSTS="adguard.home-albrecht.com adguardbackup.home-albrecht.com
  dns1.home-albrecht.com dns2.home-albrecht.com dns3.home-albrecht.com
  dns4.home-albrecht.com dns5.home-albrecht.com dns6.home-albrecht.com"

# Sperrlisten: "Name|Adresse". Alle kommen von GitHub und werden dort laufend
# aktualisiert (FireHOL spiegelt Spamhaus, DShield, blocklist.de, GreenSnow).
LISTEN=(
  "Spamhaus DROP|https://raw.githubusercontent.com/firehol/blocklist-ipsets/master/spamhaus_drop.netset"
  "DShield Top-Angreifer|https://raw.githubusercontent.com/firehol/blocklist-ipsets/master/dshield.netset"
  "blocklist.de SSH|https://raw.githubusercontent.com/firehol/blocklist-ipsets/master/blocklist_de_ssh.ipset"
  "GreenSnow|https://raw.githubusercontent.com/firehol/blocklist-ipsets/master/greensnow.ipset"
  "IPsum (auf 3+ Listen)|https://raw.githubusercontent.com/stamparm/ipsum/master/levels/3.txt"
)

INTERVALL="6h"     # wie oft neu geladen wird
MAX_ALTER_TAGE=7   # so lange darf ein gespeicherter Stand genutzt werden, wenn ein Download scheitert

# ===========================================================================

# shellcheck disable=SC1091
[[ -r /etc/ip-sperre.conf ]] && source /etc/ip-sperre.conf

NAME="ip-sperre"
RAW_URL="https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/ip-sperre.sh"
INSTALL_PATH="/usr/local/sbin/${NAME}.sh"
DATEN="${IP_SPERRE_DATEN:-/var/lib/${NAME}}"
ERLAUBT_DATEI="${IP_SPERRE_ERLAUBT:-/etc/${NAME}.erlaubt}"
SERVICE_FILE="/etc/systemd/system/${NAME}.service"
TIMER_FILE="/etc/systemd/system/${NAME}.timer"
CRON_FILE="/etc/cron.d/${NAME}"
F2B_JAIL="/etc/fail2ban/jail.d/auto-update-sshd.local"
TABELLE=(inet ip_sperre)

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

log()  { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { log "WARNUNG: $*"; }
die()  { log "FEHLER: $*" >&2; exit 1; }

require_root() { [[ $EUID -eq 0 ]] || die "Bitte als root ausführen (su -)."; }
has_systemd()  { [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; }

werkzeuge() {
  local fehlt=()
  command -v curl    >/dev/null || fehlt+=(curl)
  command -v python3 >/dev/null || fehlt+=(python3)
  [[ ${TROCKEN:-0} == 1 ]] || command -v nft >/dev/null || fehlt+=(nftables)
  if (( ${#fehlt[@]} )); then
    log "Installiere: ${fehlt[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${fehlt[@]}" >/dev/null \
      || die "Konnte ${fehlt[*]} nicht installieren."
  fi
}

# --------------------------- Ports und Ausnahmen ---------------------------

ports_ausdruck() {
  local p teile=()
  for p in $PORTS; do
    case "$p" in
      alle) echo "alle"; return ;;
      ssh)
        [[ -d /run/sshd ]] || install -d -m 0755 /run/sshd 2>/dev/null
        mapfile -t -O "${#teile[@]}" teile < <(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}')
        (( ${#teile[@]} )) || teile+=(22) ;;
      *)
        [[ $p =~ ^[0-9]+(-[0-9]+)?$ ]] || die "Ungültiger Port in PORTS: '$p'"
        teile+=("$p") ;;
    esac
  done
  printf '%s\n' "${teile[@]}" | sort -u -n | paste -sd, -
}

erlaubt_sammeln() {
  local h
  # 1. eigene Datei
  [[ -r $ERLAUBT_DATEI ]] && sed 's/#.*//' "$ERLAUBT_DATEI" | tr -s ' \t' '\n'
  # 2. feste Rechner (Namen werden aufgelöst)
  for h in $ERLAUBT_HOSTS; do
    if [[ $h =~ ^[0-9./]+$ ]]; then echo "$h"
    else getent ahostsv4 "$h" 2>/dev/null | awk '{print $1}' | sort -u; fi
  done
  # 3. eigene Adressen dieses Servers
  ip -4 -o addr show scope global 2>/dev/null | awk '{split($4, a, "/"); print a[1]}'
  # 4. Ausnahmen aus dem fail2ban-Schutz von auto-update.sh
  [[ -r $F2B_JAIL ]] && awk -F= '/^ignoreip/ {print $2}' "$F2B_JAIL" | tr -s ' \t' '\n'
  # 5. die aktuelle SSH-Verbindung (nur bei Aufruf von Hand)
  [[ -n ${SSH_CLIENT:-} ]] && echo "${SSH_CLIENT%% *}"
  return 0
}

# ------------------------------ Listen laden ------------------------------

listen_laden() { # gibt "Name|Datei" je Liste aus
  local eintrag name url datei
  mkdir -p "$DATEN/listen"
  for eintrag in "${LISTEN[@]}"; do
    name=${eintrag%%|*}; url=${eintrag#*|}
    datei="$DATEN/listen/$(printf '%s' "$name" | tr -c 'A-Za-z0-9' '_').txt"
    if curl -fsSL --max-time 60 --retry 2 -o "$datei.neu" "$url" 2>/dev/null && [[ -s $datei.neu ]]; then
      mv -f "$datei.neu" "$datei"
      printf '%s\n' "$name" > "${datei%.txt}.name"
    else
      rm -f "$datei.neu"
      if [[ -n $(find "$datei" -mtime -"$MAX_ALTER_TAGE" 2>/dev/null) ]]; then
        warn "$name: Download fehlgeschlagen – nutze gespeicherten Stand" >&2
      else
        warn "$name: nicht verfügbar – übersprungen" >&2; continue
      fi
    fi
    printf '%s|%s\n' "$name" "$datei"
  done
}

# Python: Listen zusammenführen, private Netze entfernen, Überlappungen
# zusammenfassen, nftables-Regeln schreiben, Treffer für die SSH-IP melden.
zusammenfuehren() { # zusammenfuehren <regeldatei> <ports> <erlaubt-datei> <listen...>
  python3 - "$@" <<'PYEOF'
import ipaddress, sys
regeldatei, ports, erlaubt_datei, *listen = sys.argv[1:]
geschuetzt = [ipaddress.ip_network(n) for n in (
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
    "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15",
    "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/3")]

def netze(zeilen):
    for z in zeilen:
        z = z.split("#")[0].split(";")[0].strip()
        if not z:
            continue
        try:
            n = ipaddress.ip_network(z.split()[0], strict=False)
        except ValueError:
            continue
        if n.version == 4 and n.prefixlen >= 8:
            yield n

erlaubt = list(netze(open(erlaubt_datei)))
alle, je_liste = [], {}
for eintrag in listen:
    name, datei = eintrag.split("|", 1)
    gefunden = [n for n in netze(open(datei, errors="ignore"))
                if not any(n.overlaps(g) for g in geschuetzt)]
    je_liste[name] = len(gefunden)
    alle += gefunden
gesamt = list(ipaddress.collapse_addresses(alle))
erlaubt_z = list(ipaddress.collapse_addresses(erlaubt))

def block(name, elemente):
    if not elemente:
        return f"  set {name} {{\n    type ipv4_addr\n    flags interval\n  }}\n"
    zeilen = [", ".join(str(e) for e in elemente[i:i + 16]) for i in range(0, len(elemente), 16)]
    return (f"  set {name} {{\n    type ipv4_addr\n    flags interval\n    elements = {{\n      "
            + ",\n      ".join(zeilen) + "\n    }\n  }\n")

if ports == "alle":
    regel = 'ip saddr @sperre counter drop comment "ip-sperre"'
else:
    regel = f'meta l4proto {{ tcp, udp }} th dport {{ {ports} }} ip saddr @sperre counter drop comment "ip-sperre"'

with open(regeldatei, "w") as f:
    f.write("table inet ip_sperre\ndelete table inet ip_sperre\ntable inet ip_sperre {\n")
    f.write(block("sperre", gesamt))
    f.write(block("erlaubt", erlaubt_z))
    f.write("  chain eingang {\n    type filter hook input priority -5; policy accept;\n"
            "    ct state established,related return\n    ip saddr @erlaubt return\n"
            f"    {regel}\n  }}\n}}\n")

for name, anzahl in je_liste.items():
    print(f"LISTE\t{name}\t{anzahl}")
print(f"GESAMT\t{len(gesamt)}\t{sum(n.num_addresses for n in gesamt)}")
print(f"ERLAUBT\t{len(erlaubt_z)}")
# Steht eine erlaubte Adresse auf einer Sperrliste? (z. B. deine eigene IP)
for e in erlaubt:
    if any(e.overlaps(n) for n in gesamt):
        print(f"ERLAUBT_TREFFER\t{e}")
PYEOF
}

# ------------------------------- Aktionen -------------------------------

aktualisieren() {
  require_root; werkzeuge
  mkdir -p "$DATEN"
  local ports regeln="$DATEN/regeln.nft" erl="$DATEN/erlaubt.txt" listen ergebnis
  ports=$(ports_ausdruck) || exit 1
  erlaubt_sammeln > "$erl"
  mapfile -t listen < <(listen_laden)
  (( ${#listen[@]} )) || die "Keine einzige Sperrliste verfügbar – nichts geändert."

  ergebnis=$(zusammenfuehren "$regeln" "$ports" "$erl" "${listen[@]}") || die "Zusammenführen fehlgeschlagen."

  {
    echo "Stand: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "Geschützte Ports: $ports"
    awk -F'\t' '$1 == "LISTE"  {printf "  %-24s %7d Einträge\n", $2, $3}' <<<"$ergebnis"
    awk -F'\t' '$1 == "GESAMT" {printf "Zusammengefasst: %d Netze (%d Adressen)\n", $2, $3}' <<<"$ergebnis"
    awk -F'\t' '$1 == "ERLAUBT"{printf "Ausnahmen: %d\n", $2}' <<<"$ergebnis"
  } > "$DATEN/stand.txt"
  cat "$DATEN/stand.txt"

  # Ausnahmen, die selbst auf einer Sperrliste stehen – vor allem die eigene IP
  local treffer ssh_ip=${SSH_CLIENT:-}
  ssh_ip=${ssh_ip%% *}
  while IFS=$'\t' read -r _ treffer; do
    warn "$treffer steht auf einer Sperrliste, wird aber als Ausnahme durchgelassen."
    if [[ -n $ssh_ip && $treffer == "$ssh_ip/32" ]] && ! grep -qxF "$ssh_ip" "$ERLAUBT_DATEI" 2>/dev/null; then
      printf '%s   # eigene IP, automatisch eingetragen am %s\n' "$ssh_ip" "$(date +%F)" >> "$ERLAUBT_DATEI"
      warn "Deine aktuelle IP $ssh_ip wurde dauerhaft in $ERLAUBT_DATEI eingetragen."
    fi
  done < <(awk -F'\t' '$1 == "ERLAUBT_TREFFER"' <<<"$ergebnis")

  if [[ ${TROCKEN:-0} == 1 ]]; then
    log "Trockenlauf – Firewall nicht geändert. Regeln: $regeln"; return 0
  fi
  nft -f "$regeln" || die "nftables hat die Regeln abgelehnt (läuft der Server in einem Container ohne Firewall-Rechte?)."
  log "Sperre aktiv."
}

pruefen() {
  local ip=${1:-}
  [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "Bitte eine IPv4-Adresse angeben: --pruefen 1.2.3.4"
  [[ -d $DATEN/listen ]] || die "Noch keine Listen geladen – erst  ip-sperre.sh  ausführen."
  python3 - "$ip" "$DATEN/listen" "$DATEN/erlaubt.txt" <<'PYEOF'
import ipaddress, sys, pathlib
ip = ipaddress.ip_address(sys.argv[1])
def enthaelt(datei):
    for z in open(datei, errors="ignore"):
        z = z.split("#")[0].split(";")[0].strip()
        if not z:
            continue
        try:
            if ip in ipaddress.ip_network(z.split()[0], strict=False):
                return z.split()[0]
        except ValueError:
            pass
def name(d):
    n = d.with_suffix(".name")
    return n.read_text().strip() if n.exists() else d.stem
treffer = [(name(d), t) for d in sorted(pathlib.Path(sys.argv[2]).glob("*.txt")) if (t := enthaelt(d))]
ausnahme = pathlib.Path(sys.argv[3]).exists() and enthaelt(sys.argv[3])
for name, eintrag in treffer:
    print(f"  gesperrt durch {name}  (Eintrag {eintrag})")
if not treffer:
    print(f"  {ip} steht auf keiner Sperrliste.")
elif ausnahme:
    print(f"  → wird trotzdem durchgelassen (Ausnahme {ausnahme})")
PYEOF
}

status() {
  if has_systemd && [[ -f $TIMER_FILE ]]; then
    systemctl list-timers "${NAME}.timer" --no-pager | head -2
  elif [[ -f $CRON_FILE ]]; then
    echo "Automatisch per Cron: $(grep -v '^#' "$CRON_FILE" | head -1)"
  else
    echo "Kein automatischer Lauf eingerichtet (ip-sperre.sh --install)."
  fi
  echo
  [[ -r $DATEN/stand.txt ]] && cat "$DATEN/stand.txt"
  echo
  if nft list chain "${TABELLE[@]}" eingang >/dev/null 2>&1; then
    nft list chain "${TABELLE[@]}" eingang | awk '/ip-sperre/ {for (i=1;i<=NF;i++) if ($i=="packets") print "Abgewehrte Pakete seit dem letzten Laden: " $(i+1)}'
  else
    echo "Sperre ist gerade NICHT aktiv."
  fi
}

aus() {
  require_root
  if nft delete table "${TABELLE[@]}" 2>/dev/null; then log "Sperre aufgehoben."; else log "Sperre war nicht aktiv."; fi
  log "Beim nächsten automatischen Lauf wird sie wieder aktiv. Dauerhaft aus: ip-sperre.sh --uninstall"
}

installieren() {
  require_root
  local self; self=$(readlink -f "$0")
  if [[ $0 == /dev/fd/* || $0 == /proc/* || $0 == bash || ! -f $self ]]; then
    # gestartet per  bash <(curl …)  – dann das Skript frisch von GitHub holen
    if ! { curl -fsSL "$RAW_URL" -o "$INSTALL_PATH.neu" && mv -f "$INSTALL_PATH.neu" "$INSTALL_PATH"; }; then
      die "Konnte $RAW_URL nicht laden."
    fi
    chmod 0755 "$INSTALL_PATH"
  elif [[ $self != "$INSTALL_PATH" ]]; then
    install -m 0755 "$self" "$INSTALL_PATH"
  fi
  [[ -f $ERLAUBT_DATEI ]] || printf '# Diese IPs/Netze werden nie gesperrt – eine pro Zeile, z. B.\n# 203.0.113.10\n' > "$ERLAUBT_DATEI"
  if has_systemd; then
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=IP-Sperrlisten gegen SSH/RDP/VNC-Angriffe aktualisieren
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$INSTALL_PATH
EOF
    cat > "$TIMER_FILE" <<EOF
[Unit]
Description=IP-Sperrlisten regelmäßig aktualisieren

[Timer]
OnBootSec=1min
OnUnitActiveSec=$INTERVALL
RandomizedDelaySec=10min

[Install]
WantedBy=timers.target
EOF
    rm -f "$CRON_FILE"
    systemctl daemon-reload
    systemctl enable "${NAME}.timer" >/dev/null 2>&1
    systemctl start "${NAME}.timer"
    echo "Automatisch: beim Start und alle $INTERVALL."
  else
    printf '# IP-Sperrlisten – eingerichtet von %s\n@reboot root sleep 60; %s >/dev/null 2>&1\n17 */6 * * * root %s >/dev/null 2>&1\n' \
      "$INSTALL_PATH" "$INSTALL_PATH" "$INSTALL_PATH" > "$CRON_FILE"
    echo "Automatisch per Cron: beim Start und alle 6 Stunden."
  fi
  echo "Ausnahmen trägst du hier ein: $ERLAUBT_DATEI"
  echo
  "$INSTALL_PATH"
}

deinstallieren() {
  require_root
  has_systemd && systemctl disable --now "${NAME}.timer" >/dev/null 2>&1
  rm -f "$SERVICE_FILE" "$TIMER_FILE" "$CRON_FILE" "$INSTALL_PATH"
  has_systemd && systemctl daemon-reload
  nft delete table "${TABELLE[@]}" 2>/dev/null
  rm -rf "$DATEN"
  echo "IP-Sperre entfernt. Deine Ausnahmen in $ERLAUBT_DATEI bleiben erhalten."
}

case "${1:-}" in
  "")           aktualisieren ;;
  --trocken)    TROCKEN=1 aktualisieren ;;
  --install)    installieren ;;
  --status)     status ;;
  --pruefen)    pruefen "${2:-}" ;;
  --aus)        aus ;;
  --uninstall)  deinstallieren ;;
  -h|--help)    sed -n '3,22p' "$0" ;;
  *)            echo "Unbekannte Option: $1 (siehe --help)"; exit 2 ;;
esac
