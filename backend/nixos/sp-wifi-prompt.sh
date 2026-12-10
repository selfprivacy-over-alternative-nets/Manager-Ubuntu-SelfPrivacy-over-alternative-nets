#!/usr/bin/env bash
# The wifi prompt of an installed SelfPrivacy server (dev-dashboard req 213). sp-wifi-prompt.nix says what runs it, and when.
#   sp-wifi-prompt.sh watch     the look that runs all the time (selfprivacy-online-watch): online? if not, look for wifis every
#                               minute and, after SP_WIFI_AFTER seconds, start the prompt
#   sp-wifi-prompt.sh prompt    the prompt on the screen (selfprivacy-wifi-prompt, on tty1)
#   sp-wifi-prompt.sh online    exits 0 when this server is online (to look by hand, over SSH)
# Environment: SP_WIFI_AFTER (seconds without internet before the prompt; 120), SP_WIFI_CHECK (host:port that must answer; the
# place this server takes its software from, cache.nixos.org:443).
#
# A wifi picked here becomes a NetworkManager connection like the one the installer wrote for the stick's wifi: saved for root
# only, joined by itself after every start. nmcli makes the connection (it writes the wifi's name the way NetworkManager reads it),
# then its password is written into that connection's file, as the installer writes the stick's: never on a command line (which
# every user of the server could read), and with no secret agent — after a wrong password NetworkManager asks an agent again and
# again for a new one (that ask does not count against auth-retries), where without one it gives up at once and says so.
set -u
umask 077
export LC_ALL=C   # nmcli's messages in English (the answers below are matched on them); a password's length in bytes, as WPA counts it
AFTER=${SP_WIFI_AFTER:-120}
CHECK=${SP_WIFI_CHECK:-cache.nixos.org:443}
PROMPT_UNIT=selfprivacy-wifi-prompt.service
B=$'\e[1m' G=$'\e[1;32m' R=$'\e[1;31m' Y=$'\e[1;33m' O=$'\e[0m'
TAB=$'\t'
log(){ echo "$*" >&2; }   # to the journal: in the prompt, stdout is the screen

now(){ local u; read -r u _ < /proc/uptime; echo "${u%.*}"; }   # seconds since the start (the clock may jump once it is online)
routes(){ { ip route show default; ip -6 route show default; } 2>/dev/null | sed 's/ expires [0-9]*sec//'; }   # (IPv6: counts down)
has_route(){ [ -n "$(routes)" ]; }
reaches(){ timeout 8 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "${CHECK%:*}" "${CHECK##*:}" 2>/dev/null; }
online(){ has_route && reaches; }

how(){   # how the server is online now: "by cable", 'by wifi "<name>"' — the way to the check's host (a cable without internet
         # can hold a default route too)
  local dev t s addr
  addr=$(getent ahosts "${CHECK%:*}" 2>/dev/null | awk 'NR == 1 { print $1 }')
  dev=$({ [ -z "$addr" ] || ip route get "$addr"; ip route show default; ip -6 route show default; } 2>/dev/null \
    | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
  t=$(nmcli -g GENERAL.TYPE device show "$dev" 2>/dev/null)
  case $t in
    ethernet) echo "by cable" ;;
    wifi) s=$(nmcli --escape no -t -f ACTIVE,SSID device wifi list ifname "$dev" --rescan no 2>/dev/null | sed -n 's/^yes://p' | head -1)
          echo "by wifi \"$s\"" ;;
    *) echo "through ${dev:-the network}" ;;
  esac
}

cable(){   # the cable, in words
  local t st s=""
  while IFS=: read -r t st; do
    [ "$t" = ethernet ] || continue
    case $st in
      connected*) s="plugged in, but no internet through it" ;;
      connecting*) [ -n "$s" ] || s="plugged in, getting an address" ;;
    esac
  done < <(nmcli -t -f TYPE,STATE device 2>/dev/null)
  echo "${s:-none}"
}

wifi_devices(){ nmcli -t -f TYPE device 2>/dev/null | grep -cx wifi; }

saved_wifis(){   # "<uuid><TAB><name>" for every wifi this server has saved
  local u t
  while IFS=: read -r u t; do
    [ "$t" = 802-11-wireless ] || continue
    printf '%s\t%s\n' "$u" "$(nmcli --escape no -g 802-11-wireless.ssid connection show uuid "$u" 2>/dev/null)"
  done < <(nmcli -t -f UUID,TYPE connection show 2>/dev/null)
}

joined_wifi(){ nmcli --escape no -t -f ACTIVE,SSID device wifi list --rescan no 2>/dev/null | sed -n 's/^yes://p' | head -1; }

scan(){   # "<signal><TAB><security><TAB><name>" for every wifi in range, strongest first, each name once (hidden ones have none)
  local out
  out=$(nmcli --escape no -t -f SIGNAL,SECURITY,SSID device wifi list --rescan yes 2>/dev/null) \
    || out=$(nmcli --escape no -t -f SIGNAL,SECURITY,SSID device wifi list --rescan no 2>/dev/null)
  printf '%s\n' "$out" | awk -F: '
    { sig = $1; sec = $2; name = substr($0, length($1) + length($2) + 3) }
    name == "" || name == "--" { next }
    !(name in best) || sig + 0 > best[name] + 0 { best[name] = sig; secs[name] = sec }
    END { for (n in best) printf "%s\t%s\t%s\n", best[n], secs[n], n }' | sort -t "$TAB" -k1,1nr | head -20
}

# ── watch ────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
watch(){
  local since="" last_scan=0 last_ok=0 last_routes="" t ok r
  echo "online = a default route, and $CHECK answers; without internet for ${AFTER}s the screen asks for a wifi"
  while :; do
    t=$(now); ok=0; r=$(routes)
    if [ -n "$r" ]; then
      # online at the last look and the very same routes still there (a wifi that goes takes its route along; a cable without
      # internet keeps its own): the next connection in 10 minutes, no traffic in between
      if [ "$last_ok" -gt 0 ] && [ $((t - last_ok)) -lt 600 ] && [ "$r" = "$last_routes" ]; then ok=1
      elif reaches; then ok=1; last_ok=$t; last_routes=$r
      fi
    fi
    if [ "$ok" = 1 ]; then
      [ -z "$since" ] || echo "online again, $(how)"
      since=""
      sleep 30
      continue
    fi
    last_ok=0
    if [ -z "$since" ]; then
      since=$t
      echo "no internet (cable: $(cable)) — if that lasts ${AFTER}s, the screen asks for a wifi"
    fi
    # look for wifis: NetworkManager joins a saved one by itself as soon as it shows up
    if [ $((t - last_scan)) -ge 60 ]; then nmcli device wifi rescan >/dev/null 2>&1; last_scan=$t; fi
    if [ $((t - since)) -ge "$AFTER" ] && ! systemctl -q is-active "$PROMPT_UNIT"; then
      echo "no internet for $((t - since))s: the screen asks for a wifi"
      systemctl --no-block start "$PROMPT_UNIT"
    fi
    sleep 10
  done
}

# ── prompt ───────────────────────────────────────────────────────────────────────────────────────────────────────────────────
LIST=() MSG="" DONE=0

draw(){   # the screen: the state, the wifis in range (into LIST), the question
  local line sig sec name bars i=0 names joined known="" k
  printf '\e[H\e[2J\e[3J%sSelfPrivacy has no internet.%s Looking for wifis ...\n' "$B" "$O"
  LIST=()
  [ "$(wifi_devices)" -eq 0 ] || mapfile -t LIST < <(scan)
  names=$(for line in "${LIST[@]}"; do printf '%s\n' "${line#*"$TAB"*"$TAB"}"; done)
  joined=$(joined_wifi)
  while IFS="$TAB" read -r _ k; do
    [ -n "$k" ] || continue
    if [ "$k" = "$joined" ]; then known+=" · wifi \"$k\": joined, but no internet through it"
    elif grep -qxF -- "$k" <<<"$names"; then known+=" · wifi \"$k\": in range, but not joined"
    else known+=" · wifi \"$k\": not found"
    fi
  done < <(saved_wifis | sort -t "$TAB" -k2 -u)
  printf '\e[H\e[2J\e[3J%sSelfPrivacy has no internet.%s  Cable: %s%s\n' "$B" "$O" "$(cable)" "$known"
  if [ "$(wifi_devices)" -eq 0 ]; then
    printf 'This computer shows no wifi (or has no driver for it): plug in a cable.\nStill trying by itself every minute.\n\n'
  else
    printf 'Still trying by itself every minute. Plug in a cable, or pick a wifi:\n\n'
    for line in "${LIST[@]}"; do
      i=$((i + 1)); sig=${line%%"$TAB"*}; sec=${line#*"$TAB"}; sec=${sec%%"$TAB"*}; name=${line#*"$TAB"*"$TAB"}
      bars="█   "; [ "$sig" -lt 30 ] || bars="██  "; [ "$sig" -lt 55 ] || bars="███ "; [ "$sig" -lt 80 ] || bars="████"
      printf '  %2d  %-32s %s%s\n' "$i" "$name" "$bars" "$([ -n "$sec" ] && [ "$sec" != "--" ] || echo "  (no password)")"
    done
    [ "$i" -gt 0 ] || printf '      (no wifi in range)\n'
    printf '   0  a wifi not in this list (type its name)\n\n'
  fi
  [ -z "$MSG" ] || printf '%s\n\n' "$MSG"
  MSG=""
  if [ "$(wifi_devices)" -eq 0 ]; then printf '(Enter: look again) '
  else printf 'Number (Enter alone: look for wifis again): '
  fi
}

finish(){   # <words>: the prompt closes — said for 10 seconds, then the login text comes back
  printf '\n\n%s%s%s\nThis screen goes back to its normal text in 10 seconds.\n' "$G" "$1" "$O"
  log "$1 — the wifi prompt closes"
  DONE=1
  sleep 10
}

kf_escape(){   # a value as a key file's string: backslash, space and tab escaped (GLib drops unescaped spaces at a value's ends)
  local s=$1
  s=${s//\\/\\\\}; s=${s// /\\s}; s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

join_wifi(){   # <name> <security as nmcli shows it; "?" = not known (a wifi not in the list)> — sets MSG, or finishes
  local name=$1 sec=$2 key pw="" uuid out rc f tmp esc l u k
  case $sec in
    *802.1X*) MSG="${R}\"$name\" asks for a user name as well (a company's or a school's wifi): this screen cannot join it.${O} Pick another, or plug in a cable."; return ;;
    *WEP*) MSG="${R}\"$name\" uses WEP, an old kind of wifi this screen does not join.${O} Pick another, or plug in a cable."; return ;;
    "" | "--") key="" ;;
    *OWE*) key=owe ;;
    *WPA1* | *WPA2*) key=wpa-psk ;;
    *WPA3*) key=sae ;;
    "?") key="?" ;;
    *) key=wpa-psk ;;
  esac
  if [ -n "$key" ] && [ "$key" != owe ]; then
    if [ "$key" = "?" ]; then
      printf '\nPassword of wifi "%s" (the one on your router; nothing shows while you type; Enter alone: it has none): ' "$name"
    else
      printf '\nPassword of wifi "%s" (the one on your router; nothing shows while you type): ' "$name"
    fi
    IFS= read -rs pw || return
    printf '\n'
    if [ -z "$pw" ]; then
      [ "$key" = "?" ] || return   # Enter alone: back to the list
      key=""
    elif [ "$key" = "?" ]; then key=wpa-psk
    fi
    if [ "$key" = wpa-psk ] && { [ "${#pw}" -lt 8 ] || [ "${#pw}" -gt 64 ] || { [ "${#pw}" = 64 ] && [[ $pw = *[!0-9a-fA-F]* ]]; }; }; then
      MSG="${R}That password has ${#pw} characters; a wifi password has 8 to 63.${O} Try again, or pick another number."
      return
    fi
  fi
  printf '\nJoining "%s" ... (this can take a minute)\n' "$name"
  log "joining the wifi \"$name\", picked on the screen"
  # autoconnect off until it has joined: NetworkManager would otherwise try it at once, without its password
  local args=(connection add type wifi con-name "$name" ssid "$name" connection.autoconnect no)
  [ "$sec" != "?" ] || args+=(802-11-wireless.hidden yes)
  [ -z "$key" ] || args+=(wifi-sec.key-mgmt "$key")
  out=$(nmcli "${args[@]}" 2>&1)
  uuid=$(grep -o '([0-9a-f-]\{36\})' <<<"$out" | tr -d '()' | head -1)
  if [ -z "$uuid" ]; then
    MSG="${R}Could not save the wifi \"$name\":${O} $out"; log "could not save \"$name\": $out"; return
  fi
  if [ -n "$pw" ]; then
    f=$(nmcli --escape no -t -f UUID,FILENAME connection show 2>/dev/null | sed -n "s|^$uuid:||p" | head -1)
    rc=1
    if [ -f "$f" ] && grep -qx '\[wifi-security\]' "$f"; then
      esc=$(kf_escape "$pw")
      tmp=$(mktemp "$f.XXXXXX") \
        && while IFS= read -r l; do printf '%s\n' "$l"; [ "$l" != "[wifi-security]" ] || printf 'psk=%s\n' "$esc"; done < "$f" > "$tmp" \
        && sync "$tmp" && mv -f "$tmp" "$f" && nmcli connection load "$f" >/dev/null 2>&1 && rc=0
      [ -z "${tmp:-}" ] || rm -f "$tmp"
    fi
    pw="" esc=""
    if [ "$rc" != 0 ]; then
      nmcli connection delete uuid "$uuid" >/dev/null 2>&1
      MSG="${R}Could not save the password of \"$name\".${O} Try again, or pick another number."; log "could not write the password into ${f:-(no file)}"
      return
    fi
  fi
  out=$(nmcli --wait 60 connection up uuid "$uuid" 2>&1); rc=$?
  if [ "$rc" != 0 ]; then
    nmcli connection delete uuid "$uuid" >/dev/null 2>&1
    log "could not join \"$name\": $(tr '\n' ' ' <<<"$out")"
    case $out in
      *"Timeout"*)
        MSG="${R}\"$name\" did not let this server in within a minute${O} (a wrong password, or too far away?). Try again, or pick another number." ;;
      *"Secrets were required"* | *"supplicant"* | *"802.1X"* | *"secrets"*)
        MSG="${R}That password did not work for \"$name\".${O} Try again, or pick another number. (This screen reads the keyboard as a US one.)" ;;
      *"could not be found"* | *"No network with SSID"*)
        MSG="${R}\"$name\" is out of reach now.${O} Pick another number, or press Enter to look again." ;;
      *) MSG="${R}Could not join \"$name\":${O} $(sed -n 's/^Error: //p' <<<"$out" | head -1)" ;;
    esac
    return
  fi
  nmcli connection modify uuid "$uuid" connection.autoconnect yes >/dev/null 2>&1
  # joined: the wifi's other saved connections (an old password) go, so the one that works is the one it uses
  while IFS="$TAB" read -r u k; do
    [ "$u" != "$uuid" ] && [ "$k" = "$name" ] && nmcli connection delete uuid "$u" >/dev/null 2>&1
  done < <(saved_wifis)
  log "joined \"$name\"; saved"
  printf '%sConnected to "%s".%s It is saved: this server joins it by itself after every start.\nIs the internet there? ' "$G" "$name" "$O"
  for _ in 1 2 3 4 5 6; do
    if online; then finish "Online by wifi \"$name\"."; return; fi
    printf '.'; sleep 5
  done
  MSG="${Y}Connected to \"$name\", but no internet through it yet.${O} Still trying every minute; or pick another wifi, or plug in a cable."
}

prompt(){
  local ans n line rc sec
  trap '' INT QUIT TSTP   # Ctrl-C does not end it: it ends when the server is online
  chvt 1 2>/dev/null || true
  if online; then log "online already: no wifi prompt"; return 0; fi
  log "no internet: the wifi prompt is on the screen (tty1)"
  while [ "$DONE" = 0 ]; do
    draw
    while :; do
      IFS= read -r -t 5 ans && break
      rc=$?
      [ "$rc" -gt 128 ] || sleep 5   # nothing to read from (no keyboard): just keep waiting for the internet
      if online; then finish "Online $(how)."; return 0; fi
    done
    ans=${ans//[[:space:]]/}
    case $ans in
      "") ;;
      0)
        printf '\nName of the wifi, exactly as your router shows it (Enter alone: back to the list): '
        IFS= read -r line || continue
        [ -z "$line" ] || join_wifi "$line" "?" ;;
      *[!0-9]*) MSG="${R}\"$ans\" is not a number from the list.${O} Type one of the numbers, then Enter." ;;
      *)
        n=$((10#$ans))
        if [ "$n" -ge 1 ] && [ "$n" -le "${#LIST[@]}" ]; then
          line=${LIST[n - 1]}
          sec=${line#*"$TAB"}; sec=${sec%%"$TAB"*}
          join_wifi "${line#*"$TAB"*"$TAB"}" "$sec"
        else
          MSG="${R}There is no number $ans in the list.${O} Type one of the numbers, then Enter."
        fi ;;
    esac
  done
}

case "${1:-}" in
  watch) watch ;;
  prompt) prompt ;;
  online) if online; then echo "online $(how)"; else echo "not online"; exit 1; fi ;;
  *) echo "usage: $0 watch | prompt | online" >&2; exit 2 ;;
esac
