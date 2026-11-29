#!/usr/bin/env bash
#
# ssh-schluessel-verteilen.sh – deinen öffentlichen SSH-Schlüssel auf alle Server bringen
#
# Der Schlüssel wird in deiner SSH-App erzeugt (dort bleibt der private Teil).
# Dieses Skript trägt nur den ÖFFENTLICHEN Teil auf allen Servern ein – über die
# normale Passwort-Anmeldung. Kennt jeder Server dasselbe Passwort, gibst du es
# einmal ein; sonst fragt ssh bei jedem Server einzeln.
#
# Nutzung (auf einem deiner Linux-Server, als der Benutzer, mit dem du dich anmeldest
# oder als root):
#   ssh-schluessel-verteilen.sh "ssh-ed25519 AAAA… name"
#
# Zielserver stehen in ~/.ssh-ziele (eine Zeile je Server: benutzer@host oder
# benutzer@host:port). Fehlt die Datei, wird sie mit deinen 8 DNS-Servern angelegt
# und du kannst weitere Server ergänzen.
#
# Per GitHub:  bash <(curl -fsSL https://raw.githubusercontent.com/Seki92/pihole-listen/master/tools/ssh-schluessel-verteilen.sh) "ssh-ed25519 AAAA…"
#

set -uo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

ZIELE="${SSH_ZIELE:-$HOME/.ssh-ziele}"
STANDARD_HOSTS="adguard adguardbackup dns1 dns2 dns3 dns4 dns5 dns6"
DOMAIN="home-albrecht.com"

abbruch() { printf '\nABBRUCH: %s\n' "$*" >&2; exit 1; }

KEY="${1:-}"
if [[ -z $KEY ]]; then
  echo "Füge deinen ÖFFENTLICHEN Schlüssel ein (beginnt mit ssh-ed25519 …) und drücke Enter:"
  read -r KEY </dev/tty || abbruch "Kein Schlüssel angegeben."
fi
[[ $KEY == *"PRIVATE KEY"* ]] && abbruch "Das ist dein PRIVATER Schlüssel – der darf nirgends hin. Bitte den öffentlichen nehmen."
ssh-keygen -l -f /dev/stdin <<<"$KEY" >/dev/null 2>&1 || abbruch "Das ist kein gültiger öffentlicher SSH-Schlüssel."
echo "Schlüssel: $(ssh-keygen -l -f /dev/stdin <<<"$KEY")"

# Zielliste anlegen, falls es sie noch nicht gibt
if [[ ! -s $ZIELE ]]; then
  benutzer=$(logname 2>/dev/null || who am i 2>/dev/null | awk '{print $1}')
  benutzer=${benutzer:-$(id -un)}
  eingabe=""; { : </dev/tty; } 2>/dev/null && read -rp "Mit welchem Benutzer meldest du dich auf deinen Servern an? [$benutzer]: " eingabe </dev/tty
  benutzer=${eingabe:-$benutzer}
  {
    echo "# Server für ssh-schluessel-verteilen.sh – eine Zeile je Server: benutzer@host oder benutzer@host:port"
    for h in $STANDARD_HOSTS; do echo "$benutzer@$h.$DOMAIN"; done
  } > "$ZIELE"
  echo "Zielliste angelegt: $ZIELE (weitere Server kannst du dort ergänzen)"
fi
mapfile -t ziele < <(sed 's/#.*//; s/[[:space:]]//g; /^$/d' "$ZIELE")
(( ${#ziele[@]} )) || abbruch "$ZIELE enthält keine Server."
printf '\nZiel: %s Server aus %s\n' "${#ziele[@]}" "$ZIELE"

# Einmal-Passwort (optional)
PASSWORT="${SSHPASS:-}"
if [[ -z $PASSWORT ]]; then
  { : </dev/tty; } 2>/dev/null && read -rsp "SSH-Passwort für alle Server (leer lassen = bei jedem Server einzeln fragen): " PASSWORT </dev/tty
  echo
fi
if [[ -n $PASSWORT ]] && ! command -v sshpass >/dev/null; then
  if [[ $EUID -eq 0 ]]; then DEBIAN_FRONTEND=noninteractive apt-get install -y -q sshpass >/dev/null 2>&1; fi
  command -v sshpass >/dev/null || { echo "(sshpass fehlt – ssh fragt bei jedem Server selbst nach dem Passwort)"; PASSWORT=""; }
fi

# Auf dem Zielserver: Schlüssel anhängen, falls noch nicht vorhanden (läuft mit sh/dash und bash)
# shellcheck disable=SC2016
REMOTE='umask 077; mkdir -p ~/.ssh && touch ~/.ssh/authorized_keys && chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys && if grep -qF "$1" ~/.ssh/authorized_keys; then echo SCHON_DA; else printf "%s\n" "$2" >> ~/.ssh/authorized_keys && echo EINGETRAGEN; fi'
q() { printf "'%s'" "${1//\'/\'\\\'\'}"; }   # sicheres Quoting für die entfernte Shell
BEFEHL="sh -c $(q "$REMOTE") _ $(q "$(awk '{print $2}' <<<"$KEY")") $(q "$KEY")"

ok=0; fehler=()
for ziel in "${ziele[@]}"; do
  port=22; adresse=$ziel
  if [[ $ziel =~ ^(.+):([0-9]+)$ ]]; then adresse=${BASH_REMATCH[1]}; port=${BASH_REMATCH[2]}; fi
  printf '  %s ... ' "$ziel"
  opts=(-p "$port" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
  erg=""
  if [[ -n $PASSWORT ]]; then
    # shellcheck disable=SC2029  # Befehl ist absichtlich hier fertig zusammengesetzt
    erg=$(SSHPASS=$PASSWORT sshpass -e ssh "${opts[@]}" -o NumberOfPasswordPrompts=1 "$adresse" "$BEFEHL" 2>/dev/null </dev/null)
  fi
  if [[ $erg != *EINGETRAGEN* && $erg != *SCHON_DA* ]]; then
    [[ -n $PASSWORT ]] && printf '(anderes Passwort?) '
    # shellcheck disable=SC2029
    erg=$(ssh "${opts[@]}" "$adresse" "$BEFEHL" 2>/dev/null </dev/tty)
  fi
  case "$erg" in
    *EINGETRAGEN*) echo "eingetragen"; ok=$((ok + 1)) ;;
    *SCHON_DA*)    echo "war schon da"; ok=$((ok + 1)) ;;
    *)             echo "FEHLER (nicht erreichbar oder Anmeldung abgelehnt)"; fehler+=("$ziel") ;;
  esac
done
unset PASSWORT SSHPASS

printf '\nFertig: %s von %s Servern haben deinen Schlüssel.\n' "$ok" "${#ziele[@]}"
(( ${#fehler[@]} )) && printf 'Nicht geklappt: %s\n' "${fehler[*]}"
cat <<'EOF'

Nächster Schritt: In der SSH-App bei jedem Server den Schlüssel auswählen und neu
verbinden. Klappt die Anmeldung ohne Passwort, kannst du dort ssh-haerten.sh starten.
EOF
