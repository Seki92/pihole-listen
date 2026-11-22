#!/usr/bin/env bash
# =============================================================================
# ki-server-einrichten.sh – lokale KI (Ollama) auf einem Server ohne Grafikkarte
# =============================================================================
# Als root auf dem KI-Server ausführen:
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/ki-server-einrichten.sh)
#
# Was passiert:
#   1. Die Hardware wird angezeigt (CPU, RAM, freier Platz).
#   2. Ollama wird mit dem offiziellen Installationsskript installiert.
#   3. Ollama lauscht auf Port 11434 – erreichbar NUR vom Portainer-Server
#      (Ollama selbst hat kein Passwort). Die Regel gilt auch nach Neustarts.
#   4. Kontextlänge 32768 Tokens (genug für Websuche), das Modell bleibt
#      24 Stunden im Arbeitsspeicher, damit Antworten nicht erst laden müssen.
#   5. Das Modell wird geladen (Standard: qwen3.6:35b-a3b, rund 24 GB) und
#      die Geschwindigkeit gemessen.
#
# Ohne Rückfragen:
#   PORTAINER_IP=1.2.3.4 MODELL=qwen3.6:35b-a3b ki-server-einrichten.sh
#
# Geschwindigkeit optimieren (probiert Einstellungen durch, behält nur, was hilft):
#   bash <(curl -fsSL …/ki-server-einrichten.sh) --tempo
#
# Erlaubte IPs später ändern: /etc/ollama-erlaubt bearbeiten (mit Leerzeichen
# getrennt), dann: systemctl restart ollama-firewall
# =============================================================================
set -euo pipefail

# Nach "su" ohne "-" fehlt /usr/sbin im Suchpfad (useradd, iptables, unbound-checkconf …)
export PATH="/usr/local/sbin:/usr/sbin:/sbin:$PATH"

MODELL="${MODELL:-qwen3.6:35b-a3b}"
KONTEXT="${KONTEXT:-32768}"
ERLAUBT_DATEI=/etc/ollama-erlaubt
DROPIN=/etc/systemd/system/ollama.service.d/einstellungen.conf
FW_SKRIPT=/usr/local/sbin/ollama-firewall
FW_UNIT=/etc/systemd/system/ollama-firewall.service
API=http://127.0.0.1:11434

schritt() { printf '\n== %s\n' "$*"; }
info()    { printf '   %s\n' "$*"; }
warn()    { printf '   WARNUNG: %s\n' "$*" >&2; }
abbruch() { printf '\nABBRUCH: %s\n' "$*" >&2; exit 1; }

TTY=/dev/tty
{ : <"$TTY"; } 2>/dev/null || TTY=/dev/stdin

ist_ipv4() {
  local ip=$1 teil teile
  [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -ra teile <<<"$ip"
  for teil in "${teile[@]}"; do (( 10#$teil <= 255 )) || return 1; done
}

pakete() {
  local fehlt=() eintrag
  for eintrag in "$@"; do command -v "${eintrag%%:*}" >/dev/null || fehlt+=("${eintrag#*:}"); done
  (( ${#fehlt[@]} )) || return 0
  info "Installiere: ${fehlt[*]}"
  apt-get update -q >/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${fehlt[@]}" >/dev/null
}

# -----------------------------------------------------------------------------
hardware_zeigen() {
  local cpu kerne sockel numa ram avx
  cpu=$(lscpu | sed -n 's/^Model name:[[:space:]]*//p' | head -1)
  kerne=$(nproc)
  sockel=$(lscpu | sed -n 's/^Socket(s):[[:space:]]*//p' | head -1)
  numa=$(lscpu | sed -n 's/^NUMA node(s):[[:space:]]*//p' | head -1)
  ram=$(awk '/^MemTotal:/ {printf "%d", $2 / 1024 / 1024}' /proc/meminfo)
  if grep -qw avx512f /proc/cpuinfo; then avx="AVX-512 (schnell)"
  elif grep -qw avx2 /proc/cpuinfo; then avx="AVX2 (gut)"
  elif grep -qw avx /proc/cpuinfo; then avx="nur AVX (alt, deutlich langsamer)"
  else avx="kein AVX (zu alt für Ollama)"; fi
  info "CPU:       ${cpu:-unbekannt}"
  info "Threads:   $kerne   Sockel: ${sockel:-?}   NUMA-Knoten: ${numa:-?}"
  info "RAM:       ${ram} GB"
  info "Befehle:   $avx"
  info "Frei auf /: $(df -BG --output=avail / | tail -1 | tr -d ' ')"
  (( ram >= 32 )) || abbruch "Weniger als 32 GB RAM – dafür ist dieses Skript nicht gedacht."
}

erlaubte_ip_festlegen() {
  local ip=${PORTAINER_IP:-}
  if [[ -z $ip && -s $ERLAUBT_DATEI ]]; then
    ip=$(<"$ERLAUBT_DATEI")
    info "Erlaubte IPs aus $ERLAUBT_DATEI: $ip"
    return 0
  fi
  while [[ -z $ip ]] || ! ist_ipv4 "$ip"; do
    [[ -n $ip ]] && info "Das ist keine gültige IPv4-Adresse."
    read -rp "IPv4-Adresse des Portainer-Servers (dort läuft später n8n): " ip <"$TTY"
  done
  printf '%s\n' "$ip" >"$ERLAUBT_DATEI"
  info "Nur $ip (und dieser Server selbst) darf Ollama erreichen."
}

firewall_einrichten() {
  pakete iptables:iptables
  cat >"$FW_SKRIPT" <<'EOF'
#!/bin/sh
# Lässt Ollama (Port 11434) nur von den IPs in /etc/ollama-erlaubt zu.
# Angelegt von ki-server-einrichten.sh
set -e
ERLAUBT=$(cat /etc/ollama-erlaubt 2>/dev/null || true)
for T in iptables ip6tables; do
  command -v "$T" >/dev/null 2>&1 || continue
  "$T" -N OLLAMA_SCHUTZ 2>/dev/null || true
  "$T" -F OLLAMA_SCHUTZ
  "$T" -C INPUT -p tcp --dport 11434 -j OLLAMA_SCHUTZ 2>/dev/null \
    || "$T" -I INPUT -p tcp --dport 11434 -j OLLAMA_SCHUTZ
done
iptables -A OLLAMA_SCHUTZ -s 127.0.0.0/8 -j ACCEPT
for IP in $ERLAUBT; do iptables -A OLLAMA_SCHUTZ -s "$IP" -j ACCEPT; done
iptables -A OLLAMA_SCHUTZ -j DROP
if command -v ip6tables >/dev/null 2>&1; then
  ip6tables -A OLLAMA_SCHUTZ -s ::1 -j ACCEPT
  ip6tables -A OLLAMA_SCHUTZ -j DROP
fi
EOF
  chmod 755 "$FW_SKRIPT"
  cat >"$FW_UNIT" <<EOF
[Unit]
Description=Firewall-Regel für Ollama (Port 11434)
Wants=network-pre.target
Before=network-pre.target ollama.service

[Service]
Type=oneshot
ExecStart=$FW_SKRIPT
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable ollama-firewall >/dev/null 2>&1
  systemctl restart ollama-firewall
  info "Firewall-Regel aktiv, sie wird bei jedem Start neu gesetzt."
}

ollama_installieren() {
  pakete curl:curl jq:jq zstd:zstd
  if command -v ollama >/dev/null && id ollama >/dev/null 2>&1 \
     && [[ -f /etc/systemd/system/ollama.service ]]; then
    info "Ollama ist schon installiert ($(ollama --version 2>/dev/null | tail -1)). Übersprungen."
  else
    # Ein von Hand gestartetes "ollama serve" würde den Port blockieren
    pkill -x ollama 2>/dev/null && sleep 2 || true
    curl -fsSL https://ollama.com/install.sh | sh
    id ollama >/dev/null 2>&1 || abbruch "Der Benutzer ollama wurde nicht angelegt. Bitte mit 'su -' (mit Minus) root werden und erneut starten."
  fi
  mkdir -p "$(dirname "$DROPIN")"
  cat >"$DROPIN" <<EOF
[Unit]
Wants=ollama-firewall.service
After=ollama-firewall.service

[Service]
# Im Netz erreichbar; wer darf, regelt ollama-firewall
Environment="OLLAMA_HOST=0.0.0.0:11434"
# Platz für Websuche-Ergebnisse
Environment="OLLAMA_CONTEXT_LENGTH=$KONTEXT"
# Modell im RAM halten, damit Antworten nicht erst laden müssen
Environment="OLLAMA_KEEP_ALIVE=24h"
EOF
  systemctl daemon-reload
  systemctl enable ollama >/dev/null 2>&1
  systemctl restart ollama
  local _
  for _ in $(seq 1 30); do curl -fsS -m 2 "$API/api/version" >/dev/null 2>&1 && break; sleep 1; done
  curl -fsS -m 2 "$API/api/version" >/dev/null || abbruch "Ollama antwortet nicht. Prüfen mit: journalctl -u ollama -n 50"
  info "Ollama läuft: Version $(curl -fsS "$API/api/version" | jq -r .version)"
}

modell_laden() {
  local frei
  frei=$(df -BG --output=avail /usr/share 2>/dev/null | tail -1 | tr -dc '0-9')
  if (( ${frei:-0} < 35 )); then
    abbruch "Nur ${frei:-?} GB frei für die Modelle (/usr/share/ollama). Das Modell braucht rund 25 GB."
  fi
  info "Lade $MODELL – das dauert je nach Leitung einige Minuten."
  ollama pull "$MODELL"
}

TPS=0; PPS=0
# Misst Schreib- und Lesegeschwindigkeit. Eine Zufallszahl am Anfang sorgt dafür,
# dass Ollama nichts aus dem Zwischenspeicher nimmt und ehrlich neu liest.
geschwindigkeit_messen() {
  local antwort text text_lang zeigen=${1:-ja}
  text_lang=$(printf '%.0s Ein DNS-Server übersetzt Namen wie example.com in IP-Adressen. Fragt ein Gerät nach einer Adresse, schaut der Server zuerst in seinem Zwischenspeicher nach. Kennt er die Antwort nicht, fragt er andere Server, bis er die zuständige Stelle gefunden hat. Werbeblocker wie AdGuard beantworten Anfragen nach bekannten Werbe- und Schadseiten absichtlich mit einer leeren Antwort, sodass diese Inhalte gar nicht erst geladen werden.' {1..6})
  antwort=$(curl -fsS -m 1800 "$API/api/generate" -d "$(jq -cn --arg m "$MODELL" --arg t "$text_lang" --arg n "$RANDOM$RANDOM" \
    '{model: $m, prompt: ("Testlauf " + $n + ". Fasse diesen Text in drei kurzen Sätzen zusammen:\n\n" + $t), stream: false, think: false, options: {num_predict: 120}}')") \
    || { warn "Testfrage fehlgeschlagen. Prüfen mit: journalctl -u ollama -n 50"; TPS=0; PPS=0; return 1; }
  TPS=$(jq -r 'if .eval_duration > 0 then (.eval_count / (.eval_duration / 1e9) * 10 | floor / 10) else 0 end' <<<"$antwort")
  PPS=$(jq -r 'if (.prompt_eval_duration // 0) > 0 then (.prompt_eval_count / (.prompt_eval_duration / 1e9) | floor) else 0 end' <<<"$antwort")
  if [[ $zeigen == ja ]]; then
    text=$(jq -r '.response' <<<"$antwort")
    printf '\n   Antwort: %s\n\n' "$(fold -s -w 70 <<<"$text" | sed '2,$s/^/            /')"
  fi
  info "Schreiben: $TPS Tokens/s   Lesen: $PPS Tokens/s"
}

# -----------------------------------------------------------------------------
# --tempo: Einstellungen nacheinander ausprobieren und nur behalten, was hilft
# -----------------------------------------------------------------------------
TEMPO_DROPIN=/etc/systemd/system/ollama.service.d/tempo.conf

tempo_schreiben() { # tempo_schreiben NUMA(0/1) FA(0/1)
  local numa=$1 fa=$2 bin
  bin=$(command -v ollama)
  {
    echo "# Angelegt von ki-server-einrichten.sh --tempo"
    echo "[Service]"
    echo "# Ein Platz: Folgefragen nutzen den Zwischenspeicher der letzten Anfrage"
    echo 'Environment="OLLAMA_NUM_PARALLEL=1"'
    if (( fa )); then
      echo 'Environment="OLLAMA_FLASH_ATTENTION=1"'
      echo 'Environment="OLLAMA_KV_CACHE_TYPE=q8_0"'
    fi
    if (( numa )); then
      echo "# Speicher gleichmäßig über beide CPU-Sockel verteilen"
      echo "ExecStart="
      echo "ExecStart=/usr/bin/numactl --interleave=all $bin serve"
    fi
  } >"$TEMPO_DROPIN"
}

ollama_neu_starten() {
  local _
  systemctl daemon-reload
  systemctl restart ollama
  for _ in $(seq 1 60); do curl -fsS -m 2 "$API/api/version" >/dev/null 2>&1 && break; sleep 1; done
  # Modell laden, damit die Ladezeit nicht in die Messung fällt
  curl -fsS -m 900 "$API/api/generate" -d "$(jq -cn --arg m "$MODELL" '{model: $m, prompt: "Hi", stream: false, think: false, options: {num_predict: 1}}')" >/dev/null \
    || abbruch "Ollama startet mit diesen Einstellungen nicht. Zurücksetzen mit: rm $TEMPO_DROPIN && systemctl daemon-reload && systemctl restart ollama"
}

besser_als() { # besser_als TPS PPS ALT_TPS ALT_PPS → wahr, wenn im Schnitt mind. 3 % schneller
  awk -v t="$1" -v p="$2" -v at="$3" -v ap="$4" 'BEGIN { exit !(at > 0 && ap > 0 && ((t/at + p/ap) / 2) > 1.03) }'
}

tempo_optimieren() {
  local numa_knoten numa=0 fa=0 bt bp
  pakete curl:curl jq:jq
  command -v ollama >/dev/null || abbruch "Ollama ist nicht installiert. Erst das Skript ohne --tempo ausführen."
  numa_knoten=$(lscpu | sed -n 's/^NUMA node(s):[[:space:]]*//p' | head -1)

  schritt "1/3 Ausgangswert"
  tempo_schreiben 0 0
  ollama_neu_starten
  geschwindigkeit_messen nein
  bt=$TPS; bp=$PPS

  schritt "2/3 Speicher über beide CPU-Sockel verteilen (NUMA)"
  if (( ${numa_knoten:-1} > 1 )); then
    pakete numactl:numactl
    tempo_schreiben 1 0
    ollama_neu_starten
    geschwindigkeit_messen nein
    if besser_als "$TPS" "$PPS" "$bt" "$bp"; then
      numa=1; bt=$TPS; bp=$PPS; info "→ schneller, wird behalten."
    else
      info "→ bringt nichts, wird verworfen."
    fi
  else
    info "Nur ein NUMA-Knoten – übersprungen."
  fi

  schritt "3/3 Flash Attention und kompakter Zwischenspeicher"
  tempo_schreiben "$numa" 1
  ollama_neu_starten
  geschwindigkeit_messen nein
  if besser_als "$TPS" "$PPS" "$bt" "$bp"; then
    fa=1; bt=$TPS; bp=$PPS; info "→ schneller, wird behalten."
  else
    info "→ bringt nichts, wird verworfen."
  fi

  tempo_schreiben "$numa" "$fa"
  ollama_neu_starten
  printf '\nFertig. Behalten: NUMA-Verteilung %s, Flash Attention %s, ein Platz für Anfragen (Zwischenspeicher).\n' \
    "$( ((numa)) && echo ja || echo nein)" "$( ((fa)) && echo ja || echo nein)"
  printf '  Bester Wert: Schreiben %s Tokens/s, Lesen %s Tokens/s\n' "$bt" "$bp"
  printf '  Rückgängig:  rm %s && systemctl daemon-reload && systemctl restart ollama\n' "$TEMPO_DROPIN"
}

# -----------------------------------------------------------------------------
(( EUID == 0 )) || abbruch "Bitte als root starten"
command -v apt-get >/dev/null || abbruch "Dieses Skript ist für Debian und Ubuntu (apt-get fehlt)"
command -v systemctl >/dev/null || abbruch "systemd wird benötigt"

if [[ ${1:-} == --tempo ]]; then
  tempo_optimieren
  exit 0
fi

schritt "1/5 Hardware"
hardware_zeigen

schritt "2/5 Wer darf die KI erreichen?"
erlaubte_ip_festlegen

schritt "3/5 Firewall für Port 11434"
firewall_einrichten

schritt "4/5 Ollama installieren"
ollama_installieren

schritt "5/5 Modell laden und testen"
modell_laden
info "Testaufgabe an $MODELL (ohne Nachdenk-Modus), kann auf alten CPUs einige Minuten dauern ..."
geschwindigkeit_messen || true

printf '\nFertig. Ollama läuft mit %s.\n' "$MODELL"
printf '  Test vom Portainer-Server:  curl http://%s:11434   → "Ollama is running"\n' \
  "$(hostname -I | awk '{print $1}')"
printf '  Zustand:                    systemctl status ollama\n'
printf '  Chat im Terminal:           ollama run %s\n' "$MODELL"
printf '  Schneller machen:           %s --tempo\n' "ki-server-einrichten.sh"
