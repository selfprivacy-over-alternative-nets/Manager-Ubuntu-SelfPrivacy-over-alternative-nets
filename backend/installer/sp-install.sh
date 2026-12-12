#!/usr/bin/env bash
# sp-install — the stick installs SelfPrivacy on the computer it started, by itself (dev-dashboard req 193).
#
# Nothing is typed on this computer. dev-dashboard's USB chain writes everything the install needs onto the stick, before it
# is ever plugged in here:
#   /sp/domain            the server's public name. With it there, the live installer starts `sp-install run` at boot
#                         (nixos/sp-autoinstall.nix).
#   /sp/authorized_keys   this install's public key: SSH into the installer and into the installed server by that key only
#   /sp/disk              `only` — this computer's ONE internal disk is erased, no question (shown for 30 s first: switching
#                         the computer off stops it); a disk's serial number — that disk, the same way (a serial number
#                         stays the same; a name like sda can be another disk at the next start); `ask`, or whenever the
#                         stick cannot tell by itself (several disks, no disk with that number) — it waits for the disk's
#                         name or serial number: from dash on your own computer, or typed on this computer's screen
#   /sp/never-erase       the serial numbers of the disks of the computer that WROTE the stick: never offered, never erased —
#                         a stick left in that computer cannot wipe it
#   /sp/secrets           the names of the credentials the stick carries (CF_TUNNEL_TOKEN, WIFI_SSID, WIFI_PSK)
#   /sp/tor               `on` — the server is an onion service too (the API and Nextcloud each at an onion address of its own);
#                         `off` — https only (the install line's --no-tor). No file: on, as every stick before req 214 did.
#                         It becomes userdata.json's "tor" (the app's Server ▸ Settings switch changes it later)
#   … and one block AFTER the image on the stick (not a file of it), with the credentials themselves: read here and written
#   onto the server's disk for root only. Once the install is done that block is overwritten with a mark: the stick then
#   holds no secret any more, and it NEVER ERASES A DISK AGAIN — a used stick that starts another computer does nothing
#   (to install again, write the stick again). A stick without that block was not written completely: it does nothing.
#
# The install: partition the disk (UEFI: GPT with an EFI partition; BIOS: MBR), copy the configuration from the stick, add
# the domain, the key and this machine's hardware, nixos-install /etc/nixos#default (upstream's config + nixos/sp-server.nix), put the
# credentials in place (the Cloudflare tunnel then starts with the server; the wifi is joined), restart into the server.
#
#   sp-install run             the install itself (the systemd service; root, and only in the live installer)
#   sp-install console         what the screen shows: the disks, the countdown or the question, then the progress
#   sp-install status          state=… detail=… domain=… firmware=… choice=…   (for dash, over SSH)
#   sp-install disks           the disks, as the screen shows them
#   sp-install answer <disk>   choose the disk to erase (its name or its serial number), when it asks — checked: a wrong one
#                              says why (exit 1)
#   sp-install follow [line]   the install's output from that line on, until it ends: "[sp-install] state=<state> line=<next>"
#                              (+ " stick=used" or " stick=kept" once the install has tried to wipe the stick's credentials)
#
# Which disk is never erased: the stick; a disk of the computer that wrote the stick; a USB or removable drive; a memory
# card; a read-only or small one. The disks are looked at until two looks agree, again after the countdown, and once more
# right before the erase: the chosen disk must still be there under its name, with its size and serial number.
#
# States (/run/sp-install/state): starting → countdown | choose → installing (→ wifi → installing: no internet after 3 minutes,
# a wifi menu on this computer's screen) → remove-stick (the stick is to come out: it restarts as soon as it is out, or after 10
# minutes) → installed (it restarts) | failed. And pull-stick: the stick started again on the computer it has installed (its
# firmware prefers the stick) — it restarts by itself, from its own disk, as soon as the stick is pulled out.
#
# The log (/run/sp-install/log, what `follow` gives; dev-dashboard req 216): a line "~ …" is a detail — dash keeps it in its run
# log, the screens show it dim or not at all (nixos-install's own lines are such details) —, "## …" a heading, "== <state>: …" a
# state, "-- n/6 …" a step, "[sp-progress] <percent> <done> <total> <what>" a count that is redrawn in place (the wait for the wifi).
set -euo pipefail

SP=${SP_STICK_DIR:-/iso/sp}                          # what the stick was given
RUN=${SP_RUN_DIR:-/run/sp-install}                   # the state, for the screen and for dash
CONFIG_SRC=${SP_CONFIG_SRC:-/iso/selfprivacy-config}   # the backend flake, as the image carries it
ATTR=${SP_CONFIG_ATTR:-default}   # backend/server/flake.nix: upstream's template names its one system `default` (req 207)
SERVER_MODULES="sp-server.nix sp-install-key.nix sp-cloudflared.nix sp-tailscale.nix sp-backup.nix sp-wifi-prompt.nix sp-wifi-prompt.sh"   # → /etc/nixos/altnet/ (Tor: our selfprivacy-nixos-config fork's tor/tor.nix, req 214)
STATE_VERSION=26.05
MNT=${SP_MNT:-/mnt}
MIN_BYTES=$((16 * 1000 * 1000 * 1000))               # a "16 GB" disk: the system, room to build it, room to grow
MAX_BIOS_BYTES=$((2 * 1024 * 1024 * 1024 * 1024))    # an MBR partition table ends at 2 TiB
SECRETS_MAGIC="SP-SECRETS-V1"                        # the first line of the stick's block after the image: a fresh stick, with its credentials
DONE_MAGIC="SP-DONE-V1"                              # … or: this stick has done its install
BLOCK_BYTES=$((1024 * 1024))                         # that block: one MiB, on a MiB boundary
COUNTDOWN=${SP_COUNTDOWN:-30}                        # seconds the disk to erase is shown before the stick erases it by itself
SYS=${SP_SYS:-/sys}
LIST_PAUSE=${SP_LIST_PAUSE:-3}                       # seconds between two looks at the disks

state(){ local s=""; [ ! -f "$RUN/state" ] || read -r s < "$RUN/state" || true; printf '%s\n' "${s:-starting}"; }   # (bash alone: see nap)
log(){ printf '%s\n' "$*" >> "$RUN/log"; printf '%s\n' "$*"; }
note(){ log "~ $*"; }   # a detail: kept in the log, not on dash's screen
set_state(){   # <state> <what it means, for a person> [quiet: its line in the log is a detail]
  printf '%s\n' "$2" > "$RUN/detail.tmp"; mv "$RUN/detail.tmp" "$RUN/detail"
  printf '%s\n' "$1" > "$RUN/state.tmp"; mv "$RUN/state.tmp" "$RUN/state"
  if [ "${3:-}" = quiet ]; then note "== $1: $2"; else log "== $1: $2"; fi
}
# Once the stick is out, no program can be started any more (they are all on it): what runs then — the wait for the stick to come
# out, the restart, follow and the screen at that moment — uses only what bash does by itself. nap is its sleep: a read that waits
# on a pipe nobody writes to (nap_open makes it while the stick is still in; without it nap falls back to sleep).
nap_open(){ local f; f="$RUN/nap.$$.$RANDOM"; mkfifo -m 600 "$f" 2>/dev/null && exec 7<>"$f"; rm -f "$f"; }
nap(){ read -r -t "$1" -u 7 _ 2>/dev/null || { [ "$?" -gt 128 ] || sleep "$1"; }; }
fail(){ set_state failed "$*"; exit 1; }
human(){ awk -v n="$1" 'BEGIN{ split("B KB MB GB TB", u, " "); i = 1; while (n >= 1024 && i < 5) { n /= 1024; i++ }; if (i == 1) printf "%d %s", n, u[i]; else printf "%.1f %s", n, u[i] }'; }
firmware(){ if [ -d /sys/firmware/efi/efivars ]; then echo uefi; else echo bios; fi; }
field(){ lsblk -dn -o "$1" "$2" 2>/dev/null | head -1 | sed 's/^ *//; s/ *$//' | tr -d '|'; }   # one value of one device

read_domain(){
  local d
  d=$(tr -d ' \t\r\n' < "$SP/domain" 2>/dev/null | tr '[:upper:]' '[:lower:]') || return 1
  [[ "$d" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] || return 1
  printf '%s\n' "$d"
}

boot_disk(){   # the disk this installer runs from (the stick), by name; empty when it cannot be told
  local src pk
  src=$(findmnt -n -o SOURCE /iso 2>/dev/null || true)
  [ -n "$src" ] || return 0
  pk=$(lsblk -no PKNAME "$src" 2>/dev/null | head -1 | tr -d ' ' || true)
  printf '%s\n' "${pk:-$(basename "$src")}"
}

never_erase(){ [ -n "${1:-}" ] && [ -f "$SP/never-erase" ] && grep -qxF -- "$1" "$SP/never-erase"; }   # <serial or WWN>

disk_rows(){   # one line per disk: name|bytes|make and model|what is on it now|why it is NOT offered (empty = offered)|serial number|WWN
  local boot d p size what holds why fs label serial wwn
  boot=$(boot_disk)
  for d in $(lsblk -dn -o NAME 2>/dev/null); do
    [ "$(field TYPE "/dev/$d")" = disk ] || continue
    case "$d" in zram*|ram*|nbd*|fd*|loop*) continue ;; esac
    size=$(lsblk -dbn -o SIZE "/dev/$d" 2>/dev/null | head -1 | tr -d ' ')
    what=$(printf '%s %s' "$(field VENDOR "/dev/$d")" "$(field MODEL "/dev/$d")" | sed 's/^ *//; s/ *$//')
    serial=$(field SERIAL "/dev/$d"); wwn=$(field WWN "/dev/$d")
    holds=""
    for p in $(lsblk -ln -o PATH "/dev/$d" 2>/dev/null); do
      fs=$(field FSTYPE "$p"); label=$(field LABEL "$p")
      [ -n "$fs" ] && holds="${holds:+$holds, }$fs${label:+ \"$label\"}"
    done
    why=""
    if [ "$d" = "$boot" ] || lsblk -ln -o FSTYPE "/dev/$d" 2>/dev/null | grep -qx 'iso9660 *'; then
      why="the stick this installer started from: never erased"
    elif never_erase "$serial" || never_erase "$wwn"; then
      why="a disk of the computer that wrote this stick: never erased"
    elif [ "$(field TRAN "/dev/$d")" = usb ] || [ "$(field RM "/dev/$d")" = 1 ]; then
      why="a USB or removable drive: not offered (a backup drive? unplug it during the install)"
    elif [[ "$d" == mmcblk* ]] && [ "$(cat "$SYS/block/$d/device/type" 2>/dev/null || true)" != MMC ]; then
      why="a memory card: not offered"          # (a card reader inside the computer does not say "removable"; built-in eMMC storage says MMC)
    elif [ "$(field RO "/dev/$d")" = 1 ]; then
      why="read-only"
    elif [ "${size:-0}" -lt "$MIN_BYTES" ]; then
      why="too small (SelfPrivacy needs 16 GB or more)"
    fi
    printf '%s|%s|%s|%s|%s|%s|%s\n' "$d" "${size:-0}" "${what:-disk}" "$holds" "$why" "$serial" "$wwn"
  done
}

list_disks(){   # the disks, looked at until two looks agree (a controller that starts slowly shows its disks late) → $RUN/rows, $RUN/disks
  local cur="" prev="-" i
  for i in 1 2 3 4 5 6 7 8; do
    udevadm settle --timeout=20 >/dev/null 2>&1 || true
    cur=$(disk_rows)
    [ "$cur" != "$prev" ] || break
    prev=$cur; sleep "$LIST_PAUSE"
  done
  if [ -n "$cur" ]; then printf '%s\n' "$cur"; fi > "$RUN/rows.tmp"; mv "$RUN/rows.tmp" "$RUN/rows"
  overview < "$RUN/rows" > "$RUN/disks.tmp"; mv "$RUN/disks.tmp" "$RUN/disks"
}

overview(){   # (stdin: disk_rows) the disks as a person reads them — what may be chosen first
  local rows name size what holds why serial wwn any="" id
  rows=$(cat)
  echo "Disks in this computer — the one you choose is ERASED, all of it:"
  while IFS='|' read -r name size what holds why serial wwn; do
    [ -n "$name" ] && [ -z "$why" ] || continue
    any=1
    if [ -n "$holds" ]; then holds="holds now: $holds"; else holds="empty (no file system on it)"; fi
    if [ -n "$serial" ]; then id="serial number $serial"; elif [ -n "$wwn" ]; then id="serial number (WWN) $wwn"; else id="(no serial number)"; fi
    printf '  > %-10s %-30s %10s   %s   %s\n' "$name" "$what" "$(human "$size")" "$id" "$holds"
  done <<< "$rows"
  while IFS='|' read -r name size what holds why serial wwn; do
    [ -n "$name" ] && [ -n "$why" ] || continue
    printf '  - %-10s %-30s %10s   %s\n' "$name" "$what" "$(human "$size")" "$why"
  done <<< "$rows"
  [ -n "$any" ] || echo "  (no disk in this computer that SelfPrivacy can go on)"
}

offered(){ awk -F'|' '$1 != "" && $5 == "" { printf "%s%s", s, $1; s = " | " }' "$RUN/rows"; }
offered_n(){ awk -F'|' '$1 != "" && $5 == ""' "$RUN/rows" | wc -l; }
row_of(){   # <a disk's name, serial number or WWN> [ids: by serial number or WWN only] → its row; exit 1 when that means no disk, or more than one
  awk -F'|' -v a="$1" -v ids="${2:-}" '$1 != "" && a != "" && ((ids == "" && $1 == a) || $6 == a || $7 == a) { n++; r = $0 }
    END { if (n == 1) print r; exit (n == 1 ? 0 : 1) }' "$RUN/rows"
}
ident(){ awk -F'|' '{ print $2 "|" $6 "|" $7 }' <<< "$1"; }   # <row> → what stays the same of a disk when its name changes: size, serial number, WWN

cmd_answer(){   # <disk>: the disk to erase — its name or its serial number. Only a disk that is offered, only while the installer asks.
  local a=${1:-} row name size what holds why serial wwn
  a=${a#/dev/}
  if [ "$(state)" != choose ]; then
    echo "no disk is being asked for now (state: $(state)$( [ -s "$RUN/choice" ] && printf ', chosen: %s' "$(cat "$RUN/choice")" ))"
    return 2
  fi
  [ -n "$a" ] || { echo "no disk named — one of: $(offered)"; return 1; }
  row=$(row_of "$a") || { echo "'$a' is not a disk of this computer — one of: $(offered)"; return 1; }
  IFS='|' read -r name size what holds why serial wwn <<< "$row"
  [ -z "$why" ] || { echo "$name is $why"; return 1; }
  printf '%s\n' "$row" > "$RUN/choice-row.tmp"; mv "$RUN/choice-row.tmp" "$RUN/choice-row"   # the disk as it was when it was chosen
  printf '%s\n' "$name" > "$RUN/choice.tmp"; mv "$RUN/choice.tmp" "$RUN/choice"
  echo "chosen: $name"
}

cmd_status(){
  printf 'state=%s\n' "$(state)"
  printf 'detail=%s\n' "$(cat "$RUN/detail" 2>/dev/null || true)"
  printf 'domain=%s\n' "$(read_domain 2>/dev/null || true)"
  printf 'firmware=%s\n' "$(firmware)"
  printf 'choice=%s\n' "$(cat "$RUN/choice" 2>/dev/null || true)"
}

cmd_follow(){   # [first line] [console]: the log from there on, until the install has ended; then one line that says how.
  # console (the screen's own follow): it returns at wifi and at remove-stick too — the screen shows those itself — and leaves the
  # next line's number in $RUN/console-line. Bash alone from the start (nap): it goes on after the stick is out.
  local n=${1:-1} mode=${2:-} i=1 l part="" s stick=""
  nap_open
  while [ ! -f "$RUN/log" ]; do nap 1; done
  exec 8< "$RUN/log"
  drain(){   # every whole line the log has now; those before line n are skipped (i: the number of the next line)
    while :; do
      if IFS= read -r l <&8; then l=$part$l; part=""; [ "$i" -lt "$n" ] || printf '%s\n' "$l"; i=$((i + 1)); else part+=$l; return 0; fi
    done
  }
  while :; do
    s=$(state)   # read BEFORE the log: what is printed below is then at least everything up to that state
    drain
    case "$s" in
      starting|countdown|choose|installing) nap 2 ;;
      wifi|remove-stick)
        if [ "$mode" = console ]; then nap 1; drain; printf '%s\n' "$(( i > n ? i : n ))" > "$RUN/console-line"; return 0; fi
        nap 1 ;;
      *) [ ! -s "$RUN/stick" ] || read -r stick < "$RUN/stick" || true
         printf '[sp-install] state=%s line=%s%s\n' "$s" "$(( i > n ? i : n ))" "${stick:+ stick=$stick}"
         [ "$s" != failed ] || return 1; return 0 ;;
    esac
  done
}

image_bytes(){   # <device>: how long the installer image on it is — from the image's own header (ISO 9660: blocks × block size)
  local n b
  n=$(od -An -tu4 -j 32848 -N4 "$1" 2>/dev/null | tr -d ' \n') || return 1
  b=$(od -An -tu2 -j 32896 -N2 "$1" 2>/dev/null | tr -d ' \n') || return 1
  [[ "$n" =~ ^[0-9]+$ ]] && [[ "$b" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ] && [ "$b" -gt 0 ] || return 1
  echo $(( n * b ))
}

block_find(){   # → "<device> <MiB offset> <fresh|done>": the stick's block — the first MiB boundary after the image that starts with a mark
  local d dev iso start off head
  if [ -n "${SP_BOOT_DEV:-}" ]; then dev=$SP_BOOT_DEV   # (the test: an image file stands in for the stick)
  else d=$(boot_disk); [ -n "$d" ] || return 1; dev=/dev/$d; [ -b "$dev" ] || return 1; fi
  iso=$(image_bytes "$dev") || return 1
  start=$(( (iso + BLOCK_BYTES - 1) / BLOCK_BYTES ))
  for off in $(seq "$start" $((start + 64))); do
    head=$(dd if="$dev" bs=1M skip="$off" count=1 status=none 2>/dev/null | head -c 16 | tr -d '\000' | head -1 || true)
    case "$head" in
      "$SECRETS_MAGIC") printf '%s %s fresh\n' "$dev" "$off"; return 0 ;;
      "$DONE_MAGIC") printf '%s %s done\n' "$dev" "$off"; return 0 ;;
    esac
  done
  return 1
}

secrets_load(){   # the stick's block → SECRET_<name>: it must be THIS stick's (its key), and hold every name in /sp/secrets
  local want text line k v fp for="" n
  BLOCK_DEV=${BLOCK%% *}; BLOCK_OFF=${BLOCK#* }; BLOCK_OFF=${BLOCK_OFF%% *}
  text=$(dd if="$BLOCK_DEV" bs=1M skip="$BLOCK_OFF" count=1 status=none | tr -d '\000')
  fp=$(sha256sum < "$SP/authorized_keys" | cut -d' ' -f1)
  while IFS= read -r line; do
    k=${line%%=*}; v=${line#*=}
    case "$k" in
      FOR) for=$v ;;
      CF_TUNNEL_TOKEN|WIFI_SSID|WIFI_PSK) printf -v "SECRET_$k" '%s' "$v" ;;
    esac
  done <<< "$text"
  [ "$for" = "$fp" ] || fail "what is written after the stick's image belongs to another install (not to this stick's key) — write the stick again"
  want=$(tr '\n' ' ' < "$SP/secrets" 2>/dev/null || true)
  for k in $want; do
    n="SECRET_$k"; [ -n "${!n:-}" ] || fail "the stick does not hold $k — write the stick again"
  done
  [ -z "${want// /}" ] || note "the stick carries: ${want% } (kept in memory; written to the server's disk at the end, then wiped off the stick)"
}

wifi_file(){   # <file>: the NetworkManager connection of the stick's wifi (its password inside: root only)
  local ssid=${SECRET_WIFI_SSID//\\/\\\\} psk=${SECRET_WIFI_PSK:-}
  psk=${psk//\\/\\\\}
  install -d -m 700 "$(dirname "$1")"
  ( umask 077
    printf '[connection]\nid=selfprivacy-wifi\ntype=wifi\nautoconnect=true\n[wifi]\nmode=infrastructure\nssid=%s\n[wifi-security]\nkey-mgmt=wpa-psk\npsk=%s\n[ipv4]\nmethod=auto\n[ipv6]\nmethod=auto\n' \
      "$ssid" "$psk" > "$1" )
}

NM_CONNS=${SP_NM_CONNS:-/etc/NetworkManager/system-connections}   # the live installer's own wifis (the stick's, one picked on its screen)

starts_with_server(){   # <unit>: the installed system starts it at every start (its multi-user target wants it) — looked at in that system
  chroot "$MNT" /nix/var/nix/profiles/system/sw/bin/test -e "/nix/var/nix/profiles/system/etc/systemd/system/multi-user.target.wants/$1" 2>/dev/null
}

picked_wifis(){   # the wifis picked on this computer's screen while it waited for the internet: "<file>|<name>" each
  local f
  for f in "$NM_CONNS"/*.nmconnection; do
    [ -f "$f" ] && [ "${f##*/}" != selfprivacy-wifi.nmconnection ] && grep -qx 'type=wifi' "$f" 2>/dev/null || continue
    printf '%s|%s\n' "$f" "$(sed -n 's/^ssid=//p' "$f" | head -1)"
  done
}

secrets_apply(){   # onto the server's disk, for root only — and each said only once it is looked at
  local f name picked
  install -d -m 700 "$MNT/etc/selfprivacy"
  if [ -n "${SECRET_CF_TUNNEL_TOKEN:-}" ]; then
    ( umask 077; printf 'TUNNEL_TOKEN=%s\n' "$SECRET_CF_TUNNEL_TOKEN" > "$MNT/etc/selfprivacy/cloudflared.env" )
    log "   ✓ the Cloudflare tunnel's token is on the server's disk (only root reads it)"
    if starts_with_server selfprivacy-cloudflared.service; then log "   ✓ the Cloudflare tunnel starts with the server"
    else log "   (that the Cloudflare tunnel starts with the server could not be looked at in the installed system)"; fi
  fi
  picked=$(picked_wifis)
  if [ -n "${SECRET_WIFI_SSID:-}" ] && ! cut -d'|' -f2- <<< "$picked" | grep -qxF -- "$SECRET_WIFI_SSID"; then
    wifi_file "$MNT/etc/NetworkManager/system-connections/selfprivacy-wifi.nmconnection"
    log "   ✓ the wifi '$SECRET_WIFI_SSID' is on the server's disk (only root reads its password)"
  fi
  while IFS='|' read -r f name; do   # (the same wifi picked again on the screen: its password there is the one that worked)
    [ -n "$f" ] || continue
    install -D -m 600 "$f" "$MNT/etc/NetworkManager/system-connections/${f##*/}"
    log "   ✓ the wifi '$name', picked on this computer's screen, is on the server's disk (only root reads its password)"
  done <<< "$picked"
  if [ -n "${SECRET_WIFI_SSID:-}$picked" ]; then
    if starts_with_server NetworkManager.service; then log "   ✓ the server joins it when it starts"
    else log "   (that the server joins it when it starts could not be looked at in the installed system)"; fi
  fi
}

stick_done(){   # the stick has done its install: its credentials are wiped off it, and it is marked so that it never erases a disk again
  local fp
  fp=$(sha256sum < "$SP/authorized_keys" | cut -d' ' -f1)
  if printf '%s\nFOR=%s\n' "$DONE_MAGIC" "$fp" | dd of="$BLOCK_DEV" bs=1M seek="$BLOCK_OFF" count=1 iflag=fullblock conv=notrunc,sync,fsync status=none 2>/dev/null \
     && { blockdev --flushbufs "$BLOCK_DEV" 2>/dev/null || true; [ "$(block_find)" = "$BLOCK_DEV $BLOCK_OFF done" ]; }; then
    echo used > "$RUN/stick"
    log "   ✓ the stick is marked as used"
    log "   ✓ the stick's credentials are erased"
    log "   ✓ the stick never erases a disk again (to install again, write it again)"
  else
    echo kept > "$RUN/stick"
    log "   WARNING: the stick could not be written ($BLOCK_DEV): it still holds its credentials and would install again — erase it yourself before it lies around"
  fi
}

installed_here(){   # has THIS stick (its key, its domain) already installed this computer?
  local p chk="$RUN/chk" rc=1
  mkdir -p "$chk"
  for p in $(blkid -t LABEL=selfprivacy -o device 2>/dev/null || true); do
    mount -o ro,noload "$p" "$chk" 2>/dev/null || continue
    if [ -e "$chk/etc/sp-installed" ] && cmp -s "$chk/etc/nixos/authorized_keys" "$SP/authorized_keys" \
       && [ "$(cat "$chk/etc/nixos/domain" 2>/dev/null)" = "$DOMAIN" ]; then rc=0; fi
    umount "$chk" 2>/dev/null || true
    [ "$rc" != 0 ] || break
  done
  return "$rc"
}

wait_stick_out(){   # the stick started again on the computer it has installed: restart from the disk once the stick is gone
  local d
  d=$(boot_disk)
  if [ -n "$d" ] && [ "$(field TYPE "/dev/$d")" = disk ] && [ -e "/sys/block/$d" ]; then
    set_state pull-stick "SelfPrivacy for $DOMAIN is already on this computer's disk, but it started from the stick again: PULL THE STICK OUT — it then restarts by itself, from its own disk"
    rm -f "$RUN/tick"; mkfifo "$RUN/tick"; exec 9<>"$RUN/tick"
    # from here on only what bash does by itself: once the stick is out, nothing can be read from it any more
    while [ -e "/sys/block/$d" ]; do read -r -t 1 -u 9 _ || true; done
    echo b > /proc/sysrq-trigger
  fi
  set_state pull-stick "SelfPrivacy for $DOMAIN is already on this computer's disk, but it started from the installer again: take the installer out and restart the computer"
  while :; do sleep 3600; done
}

online(){ curl -sfI --max-time 8 https://cache.nixos.org/nix-cache-info >/dev/null 2>&1; }   # the install downloads from there

has_wifi(){ local w; for w in "$SYS"/class/net/*/wireless; do [ ! -e "$w" ] || return 0; done; return 1; }   # a wifi device with a driver

online_how(){   # how this computer is online now, in words
  local t n
  command -v nmcli >/dev/null 2>&1 || { echo "online"; return 0; }
  while IFS=: read -r t n; do [ "$t" != 802-3-ethernet ] || { echo "online by cable"; return 0; }; done < <(nmcli -t -f TYPE,NAME connection show --active 2>/dev/null)
  while IFS=: read -r t n; do
    [ "$t" = 802-11-wireless ] || continue
    [ "$n" != selfprivacy-wifi ] || n=${SECRET_WIFI_SSID:-$n}
    printf "joined '%s'\n" "${n//\\:/:}"; return 0
  done < <(nmcli -t -f TYPE,NAME connection show --active 2>/dev/null)
  echo "online"
}

WIFI_PID=""
wifi_try(){   # the stick's wifi, tried again and again in the background until it is joined (NetworkManager stops after a few tries)
  local f="$NM_CONNS/selfprivacy-wifi.nmconnection"
  wifi_file "$f"
  nmcli connection load "$f" >/dev/null 2>&1 || nmcli connection reload >/dev/null 2>&1 || true
  ( while [ -e "/proc/$$" ]; do nmcli --wait 30 connection up selfprivacy-wifi >/dev/null 2>&1 && exit 0; sleep 10; done ) &
  WIFI_PID=$!
}
wifi_stop(){ [ -z "$WIFI_PID" ] || kill "$WIFI_PID" 2>/dev/null || true; WIFI_PID=""; }

# The install downloads the system: first the internet. A cable answers at once; else the stick's wifi is joined (tried for
# SP_WIFI_WAIT seconds, counted down); after that, on a computer with wifi, its screen shows a menu of the wifis in range (the
# installed server's own, nixos/sp-wifi-prompt.sh) — a wifi picked there goes onto the server's disk too (secrets_apply).
wait_online(){
  local t0=$SECONDS el wait=${SP_WIFI_WAIT:-180} limit=600 asked="" tried="" what
  log "## Getting internet access"
  if online; then log "   ✓ $(online_how)"; return 0; fi
  if [ -n "${SECRET_WIFI_SSID:-}" ] && has_wifi; then log "   waiting for the internet — a network cable, or the wifi '$SECRET_WIFI_SSID'"
  else log "   waiting for the internet — through this computer's network cable into your router"; fi
  [ -z "${SECRET_WIFI_SSID:-}" ] || has_wifi || log "   (this computer shows no wifi device, or the installer has no driver for it: the wifi '$SECRET_WIFI_SSID' cannot be joined)"
  ! has_wifi || limit=3600
  while :; do
    el=$((SECONDS - t0))
    if online; then
      wifi_stop; log "   ✓ $(online_how)"
      [ -z "$asked" ] || set_state installing "erasing $DISK and installing SelfPrivacy for $DOMAIN on it" quiet
      return 0
    fi
    if [ -z "$tried$asked" ] && [ "$el" -ge $(( wait < 30 ? wait / 2 : 15 )) ] && [ -n "${SECRET_WIFI_SSID:-}" ] && has_wifi; then   # (a cable first)
      tried=1; log "   no internet over a cable — joining the wifi '$SECRET_WIFI_SSID' (then a wifi menu on this computer's screen)"; wifi_try
    fi
    if [ -z "$asked" ]; then
      if [ "$el" -ge "$wait" ] && has_wifi; then
        asked=1; wifi_stop
        set_state wifi "no internet: pick a wifi on this computer's screen, or plug in a network cable"
      else
        # (the user, 2026-12-12: "Connecting through a network cable or wifi (whichever is quicker) (170s remaining)" — one line
        # for the whole wait, the cable and the stick's wifi alike; without a wifi to join, the cable alone)
        if [ -n "${SECRET_WIFI_SSID:-}" ] && has_wifi; then what="Connecting through a network cable or wifi (whichever is quicker)"
        else what="Connecting through a network cable"; fi
        if has_wifi; then log "[sp-progress] $(( el * 100 / wait )) $el $wait $what ($(( wait - el ))s remaining)"
        else log "[sp-progress] $(( el * 100 / limit )) $el $limit $what ($(( limit - el ))s remaining)"; fi
      fi
    fi
    [ "$el" -lt "$limit" ] || { wifi_stop; fail "no internet after $((limit / 60)) minutes — the install downloads the system: plug this computer's network cable into your router$( ! has_wifi || echo ", or pick a wifi on its screen")"; }
    sleep 5
  done
}

same_disk(){   # right before the erase the chosen disk is looked at once more: still offered, and still THAT disk under its name
  local now name size what holds why serial wwn
  list_disks
  now=$(row_of "${CHOSEN%%|*}") || fail "the chosen disk ${CHOSEN%%|*} is not there any more — nothing erased. Start this computer from the stick again"
  IFS='|' read -r name size what holds why serial wwn <<< "$now"
  [ "$name" = "${CHOSEN%%|*}" ] || fail "the chosen disk ${CHOSEN%%|*} is not there any more — nothing erased. Start this computer from the stick again"
  [ -z "$why" ] || fail "$name is $why — nothing erased"
  [ "$(ident "$now")" = "$(ident "$CHOSEN")" ] \
    || fail "the name $name now belongs to another disk than the one that was chosen (disks were added or taken out since) — nothing erased. Start this computer from the stick again"
}

must(){   # <what it is, for a person> <command…>: a step of the erase that has to work. When it does not, what the command
  local what=$1 out   # said goes into the log (the screen and dash show it), and the install stops there, saying which step
  shift
  out=$("$@" 2>&1) || { [ -z "$out" ] || log "$out"; fail "$what did not work — the lines above say why"; }
}

part_devs(){   # <disk>: one line per partition of it, "<number> <device>" — from the kernel's own record of each ($SYS/block)
  local d=${1##*/} f n name
  for f in "$SYS/block/$d"/*/partition; do
    [ -r "$f" ] || continue
    n=$(tr -d ' \n' < "$f"); name=${f%/partition}; name=${name##*/}
    printf '%s /dev/%s\n' "$n" "${name//!//}"
  done
}

# The partitions just made, by their NUMBER — never by their place in a list. lsblk lists by device number, and the kernel
# hands those out as they are free: on an NVMe disk that held partitions before, partition 2 can come before partition 1
# (2026-12-08, on a real computer: the system went onto the 512 MiB EFI partition and nixos-install ran out of room at once).
take_parts(){   # sets ESP (UEFI; else empty) and ROOT; exit 1 while $DISK does not show exactly the partitions of its layout
  local rows
  rows=$(part_devs "$DISK"); ESP=""; ROOT=""
  if [ "$FW" = uefi ]; then
    [ "$(grep -c . <<< "$rows")" = 2 ] || return 1
    ESP=$(awk '$1 == 1 { print $2 }' <<< "$rows"); ROOT=$(awk '$1 == 2 { print $2 }' <<< "$rows")
    [ -n "$ESP" ] && [ -n "$ROOT" ] || return 1
  else
    [ "$(grep -c . <<< "$rows")" = 1 ] || return 1
    ROOT=$(awk '$1 == 1 { print $2 }' <<< "$rows")
    [ -n "$ROOT" ] || return 1
  fi
}

bytes_of(){ lsblk -dbn -o SIZE "$1" 2>/dev/null | head -1 | tr -d ' '; }   # <device>

check_parts(){   # <the disk's bytes>: before a file system is made — the system's partition is the big one, the EFI one the small one
  local r e
  r=$(bytes_of "$ROOT"); [[ "$r" =~ ^[0-9]+$ ]] || fail "cannot read the size of $ROOT, the partition just made for the system"
  [ "$r" -ge $(( $1 / 10 * 9 )) ] || fail "the partition for the system, $ROOT, is $(human "$r") on a disk of $(human "$1"): the partitions are not as they were made — stopped before anything is installed"
  [ -n "$ESP" ] || return 0
  e=$(bytes_of "$ESP"); [[ "$e" =~ ^[0-9]+$ ]] || fail "cannot read the size of $ESP, the EFI partition just made"
  [ "$e" -le $((1024 * 1024 * 1024)) ] || fail "the EFI partition, $ESP, is $(human "$e"), not 512 MB: the partitions are not as they were made — stopped before anything is installed"
}

check_target(){   # <the disk's bytes>: before anything is downloaded — $MNT is the system's partition, with the room of the disk
  local src room
  src=$(findmnt -n -o SOURCE "$MNT" 2>/dev/null | head -1 || true)
  [ "$src" = "$ROOT" ] || fail "$MNT holds ${src:-nothing} instead of $ROOT, the partition just made for the system — stopped before anything is installed"
  room=$(df -B1 --output=avail "$MNT" 2>/dev/null | tail -1 | tr -d ' ' || true)
  [[ "$room" =~ ^[0-9]+$ ]] || fail "cannot read how much room the new system partition ($ROOT at $MNT) has"
  [ "$room" -ge $(( $1 / 4 * 3 )) ] || fail "the new system partition ($ROOT) has $(human "$room") of room on a disk of $(human "$1") — stopped before anything is installed"
}

# The ID of the file system that is on a partition NOW — read from the partition itself. Never from /dev/disk/by-uuid: that list
# is kept by the running system, and on a disk that held an install before it can still name the file system that was on the
# same partition until a minute ago (2026-12-08, a real computer: nixos-generate-config took such a left-over name for /boot,
# and the installed server waited at its start for a partition that was nowhere — "Timed out waiting for device", no way in).
fs_id(){   # <partition>: nothing when there is no file system to read (blkid then ends with an error — the caller says so)
  { blkid -p -s UUID -o value "$1" 2>/dev/null || true; } | head -1 | tr -d ' \n'
}

# $MNT/etc/nixos in upstream SelfPrivacy's layout (req 207): its flake template with our pins (the stick's server/), deployment.nix,
# our modules in altnet/, this install's key, userdata.json. $1: the disk GRUB goes on (BIOS only). (Backend tests/server_layout.sh
# lays it out with this function too, for a made-up domain, and evaluates it.)
lay_out_config(){
  local l
  mkdir -p "$MNT/etc/nixos/altnet"
  must "copying the server's configuration from the stick onto the new disk" cp -r "$CONFIG_SRC/server/." "$MNT/etc/nixos/"
  for l in $SERVER_MODULES; do
    must "copying $l from the stick onto the new disk" cp "$CONFIG_SRC/nixos/$l" "$MNT/etc/nixos/altnet/$l"
  done
  chmod -R u+w "$MNT/etc/nixos"
  install -m 644 "$SP/authorized_keys" "$MNT/etc/nixos/authorized_keys"
  printf '%s\n' "$DOMAIN" > "$MNT/etc/nixos/domain"      # what installed_here compares; the system reads userdata.json
  userdata_file "$1"
}

# $MNT/etc/nixos/userdata.json: the settings upstream's configuration reads and the app changes later (req 207) — this server's
# domain, its boot loader, Nextcloud on, Tor as the stick says (req 214: "tor" and Nextcloud's "onion" — settings of our
# selfprivacy-nixos-config fork; upstream's configuration leaves out what it does not declare). (dns.provider: one upstream knows;
# without its API token in secrets.json no certificate is ordered, nixos/sp-server.nix.) $1: the disk GRUB goes on (BIOS only).
# hostname stays `selfprivacy`: the Tailscale machine's name.
# Monitoring on from the start (dev-dashboard req 218): Prometheus, node-exporter and cAdvisor, which the app's Server ▸ Resource
# usage reads. Without it here the API's first start turned it on in this file only (upstream's migration add_monitoring) and
# nothing ran until the server's next rebuild — the app said "Could not load resource usage data." Its location is the one that
# migration writes: the system's partition (the root device's own name, as Nextcloud's).
userdata_file(){
  local f="$MNT/etc/nixos/userdata.json" boot loc tor
  if [ "$FW" = bios ]; then
    [[ "$1" =~ ^/dev/[A-Za-z0-9/_.:+-]+$ ]] || fail "the boot disk's name ($1) is not one this installer can write into userdata.json"
    boot=$(printf '{ "type": "grub-mbr", "device": "%s" }' "$1")
  else
    boot='{ "type": "systemd-boot-efi" }'
  fi
  loc=$(basename "$ROOT")
  [[ "$DOMAIN" =~ ^[a-z0-9.-]+$ && "$loc" =~ ^[A-Za-z0-9_.-]+$ ]] || fail "the domain ($DOMAIN) or the partition ($loc) cannot go into userdata.json"
  tor=$(tor_setting) || exit 1
  ( umask 077; cat > "$f" <<EOJSON
{
  "domain": "$DOMAIN",
  "hostname": "selfprivacy",
  "timezone": "Etc/UTC",
  "stateVersion": "$STATE_VERSION",
  "dns": { "provider": "CLOUDFLARE", "useStagingACME": false },
  "server": { "provider": "OTHER", "bootloader": $boot },
  "ssh": { "enable": true, "rootKeys": [] },
  "sshKeys": [],
  "users": [],
  "useBinds": false,
  "autoUpgrade": { "enable": false, "allowReboot": false },
  "tor": { "enable": $tor },
  "modules": {
    "nextcloud": { "enable": true, "location": "$loc", "onion": $tor },
    "monitoring": { "enable": true, "location": "$loc" }
  }
}
EOJSON
  )
  log "   userdata.json: $DOMAIN, ${boot//\"/}, Nextcloud on (its data on $loc), monitoring on, Tor $( [ "$tor" = true ] && echo on || echo off )"
}

# The stick's /sp/tor as JSON: true (`on`, or no file — every stick before req 214 made an onion service) or false (`off`).
tor_setting(){
  local v=on
  [ ! -e "$SP/tor" ] || v=$(tr -d ' \t\r\n' < "$SP/tor")
  case "$v" in
    on) echo true ;;
    off) echo false ;;
    *) fail "the stick's /sp/tor says '$v': only on or off — write the stick again" ;;
  esac
}

# $MNT/etc/nixos/hardware-configuration.nix: this computer's hardware as nixos-generate-config finds it — but NOT its guess at
# the file systems. This installer made them, so it writes them itself, by the IDs it reads on the partitions.
hardware_file(){
  local f="$MNT/etc/nixos/hardware-configuration.nix" rid eid=""
  rid=$(fs_id "$ROOT"); [ -n "$rid" ] || fail "cannot read the ID of the file system just made on $ROOT, the system's partition"
  if [ -n "$ESP" ]; then eid=$(fs_id "$ESP"); [ -n "$eid" ] || fail "cannot read the ID of the file system just made on $ESP, the EFI partition"; fi
  nixos-generate-config --root "$MNT" --no-filesystems --show-hardware-config > "$f.part" 2>> "$RUN/log" \
    || fail "reading this computer's hardware (nixos-generate-config) did not work — the lines above say why"
  # the file is one set, closed by its last line: the file systems go in before that line
  [ "$(grep -v '^[[:space:]]*$' "$f.part" | tail -n 1 | tr -d ' \t')" = "}" ] && ! grep -q 'fileSystems\.' "$f.part" \
    || fail "nixos-generate-config wrote a hardware file this installer cannot put the file systems into"
  {
    awk '{ l[NR] = $0 } /^[[:space:]]*}[[:space:]]*$/ { last = NR } END { for (i = 1; i < last; i++) print l[i] }' "$f.part"
    printf '\n  # written by the installer (sp-install.sh): the file systems it made, by the IDs it read on the partitions themselves\n'
    printf '  fileSystems."/" =\n    { device = "/dev/disk/by-uuid/%s";\n      fsType = "ext4";\n    };\n\n' "$rid"
    [ -z "$ESP" ] || printf '  fileSystems."/boot" =\n    { device = "/dev/disk/by-uuid/%s";\n      fsType = "vfat";\n      options = [ "fmask=0077" "dmask=0077" ];\n    };\n\n' "$eid"
    printf '  swapDevices = [ ];\n}\n'
  } > "$f"
  rm -f "$f.part"
  log "   / is the file system $rid on $ROOT${ESP:+, /boot is $eid on $ESP} (IDs read on the partitions)"
}

# Before the restart: what the system just installed will wait for when it starts (its own /etc/fstab) is what is on this disk.
# A system that waits for a partition that is not there stops at its start with no way in — so this stops BEFORE the restart,
# with the stick still good for another try.
check_start(){
  local tab mp id dev
  tab=$(chroot "$MNT" /nix/var/nix/profiles/system/sw/bin/cat /etc/fstab 2>/dev/null) || tab=""
  grep -q '[^[:space:]]' <<< "$tab" || tab=$(nixos-enter --root "$MNT" -c 'cat /etc/fstab' 2>/dev/null) || tab=""
  if ! grep -q '[^[:space:]]' <<< "$tab"; then
    log "   (the installed system's list of file systems could not be read back — not checked against the disk)"; return 0
  fi
  tab=$(grep -v '^[[:space:]]*#' <<< "$tab" || true)
  for mp in / /boot; do
    case "$mp" in /) id=$(fs_id "$ROOT") ;; *) [ -n "$ESP" ] || continue; id=$(fs_id "$ESP") ;; esac
    dev=$(awk -v m="$mp" '$2 == m { print $1; exit }' <<< "$tab")
    [ -n "$id" ] && [ "$dev" = "/dev/disk/by-uuid/$id" ] \
      || fail "the system just installed would look for $mp on ${dev:-nothing} when it starts, but the file system made for it has the ID ${id:-(unreadable)}: it would not start — stopped before the restart (a fault of this installer, not of your computer; the stick can be used again)"
  done
  while read -r dev mp _; do
    case "$dev" in /dev/disk/by-uuid/*|UUID=*) ;; *) continue ;; esac
    case "$mp" in /) continue ;; /boot) [ -z "$ESP" ] || continue ;; esac
    fail "the system just installed would wait for $dev ($mp) when it starts, which this installer did not make: it would not start — stopped before the restart (a fault of this installer, not of your computer; the stick can be used again)"
  done <<< "$tab"
  log "   ✓ checked: what the server waits for at its start (/${ESP:+ and /boot}) is on this disk, under those IDs"
}

do_install(){
  local size want i p byid="" l mem_kb ESP="" ROOT=""
  [ -b "$DISK" ] && [ "$(field TYPE "$DISK")" = disk ] || fail "$DISK is not a disk of this computer"
  [ "/dev/$(boot_disk)" != "$DISK" ] || fail "$DISK is the stick this installer runs from"
  size=$(lsblk -dbn -o SIZE "$DISK" | head -1 | tr -d ' ')
  if [ "$FW" = bios ] && [ "$size" -gt "$MAX_BIOS_BYTES" ]; then
    fail "this is a BIOS computer and $DISK is over 2 TB: not supported yet (switch the computer to UEFI in its setup, or use a smaller disk)"
  fi
  wait_online
  same_disk
  log "## Installing SelfPrivacy for $DOMAIN on $DISK"

  log "-- 1/6  erasing $DISK ($(human "$size")) — $FW layout"
  swapoff -a 2>/dev/null || true
  umount -R "$MNT" 2>/dev/null || true
  vgchange -an >/dev/null 2>&1 || true      # an old LVM or RAID on it would keep the disk busy
  mdadm --stop --scan >/dev/null 2>&1 || true
  for p in $(lsblk -ln -o PATH "$DISK" | tac); do
    umount "$p" 2>/dev/null || true
    wipefs -af "$p" >/dev/null 2>&1 || true
  done
  if [ "$FW" = uefi ]; then
    must "partitioning $DISK" parted -s "$DISK" -- mklabel gpt mkpart ESP fat32 1MiB 513MiB set 1 esp on mkpart selfprivacy ext4 513MiB 100%
    want=2
  else
    must "partitioning $DISK" parted -s "$DISK" -- mklabel msdos mkpart primary ext4 1MiB 100% set 1 boot on
    want=1
  fi
  for i in $(seq 1 20); do
    partprobe "$DISK" 2>/dev/null || true
    udevadm settle 2>/dev/null || true
    if take_parts && [ -b "$ROOT" ] && { [ -z "$ESP" ] || [ -b "$ESP" ]; }; then break; fi
    ROOT=""; sleep 1
  done
  [ -n "$ROOT" ] || fail "$DISK does not show the $want partition(s) just made on it — it shows: $(part_devs "$DISK" | tr '\n' ' ')"
  check_parts "$size"

  log "-- 2/6  file systems"
  [ -z "$ESP" ] || must "making the file system of the EFI partition ($ESP)" mkfs.vfat -F 32 -n SPBOOT "$ESP"
  must "making the file system of the system's partition ($ROOT)" mkfs.ext4 -q -F -L selfprivacy "$ROOT"
  udevadm settle 2>/dev/null || true
  mkdir -p "$MNT"
  must "opening the new system partition ($ROOT)" mount "$ROOT" "$MNT"
  if [ -n "$ESP" ]; then mkdir -p "$MNT/boot"; must "opening the new EFI partition ($ESP)" mount -o umask=0077 "$ESP" "$MNT/boot"; fi
  check_target "$size"

  log "-- 3/6  the configuration from the stick, for $DOMAIN, with this install's key and this computer's hardware"
  if [ "$FW" = bios ]; then   # GRUB goes on the disk itself; a by-id name stays the same when disk letters change
    for l in /dev/disk/by-id/*; do
      case "$l" in *-part*) continue ;; esac
      if [ "$(readlink -f "$l")" = "$DISK" ]; then byid=$l; break; fi
    done
  fi
  lay_out_config "${byid:-$DISK}"
  hardware_file

  mem_kb=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)
  if [ "$mem_kb" -lt $((6 * 1024 * 1024)) ]; then   # the build needs more memory than a small computer has: borrow disk
    note "-- ($(human $((mem_kb * 1024))) of memory: 4 GB of the new disk as swap while it installs)"
    must "making 4 GB of swap on the new disk" dd if=/dev/zero of="$MNT/.sp-install-swap" bs=1M count=4096 status=none
    chmod 600 "$MNT/.sp-install-swap"
    must "making 4 GB of swap on the new disk" mkswap -q "$MNT/.sp-install-swap"
    must "switching on the swap on the new disk" swapon "$MNT/.sp-install-swap"
  fi

  log "-- 4/6  nixos-install: downloads and builds the system (10 to 40 minutes)"
  nixos-install --flake "$MNT/etc/nixos#$ATTR" --no-root-passwd --no-channel-copy 2>&1 | sed -u 's/^/~ /' | tee -a "$RUN/log"
  [ -L "$MNT/nix/var/nix/profiles/system" ] || fail "nixos-install ended without an installed system"
  log "   ✓ installation finished"

  log "-- 5/6  verification"
  check_start
  swapoff "$MNT/.sp-install-swap" 2>/dev/null || true; rm -f "$MNT/.sp-install-swap"
  secrets_apply
  printf 'domain=%s\nfirmware=%s\ndisk=%s\ninstalled=%s\n' "$DOMAIN" "$FW" "$DISK" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$MNT/etc/sp-installed"
  sync
  stick_done      # now, before anything else can go wrong: from here on the stick holds no credential and never installs again
  umount -R "$MNT" 2>/dev/null || note "   ($MNT is still in use: the restart lets go of it)"
}

rule_row(){   # the row of the disk the stick's rule (/sp/disk) names by itself; exit 1 when it cannot tell — then it asks
  local row
  case "$RULE" in
    ask|"") return 1 ;;
    only) [ "$(offered_n)" = 1 ] || return 1; awk -F'|' '$1 != "" && $5 == ""' "$RUN/rows" ;;
    *) row=$(row_of "$RULE" ids) || return 1; [ -z "$(cut -d'|' -f5 <<< "$row")" ] || return 1; printf '%s\n' "$row" ;;
  esac
}

cmd_run(){
  [ "$(id -u)" = 0 ] || { echo "sp-install run: root only" >&2; exit 1; }
  # Only ever in the live installer the stick started (its root is in memory) — never on an installed computer.
  if [ ! -d /iso ] || [ "$(findmnt -n -o FSTYPE / 2>/dev/null)" != tmpfs ]; then
    echo "sp-install run: this is not the live installer from the stick — nothing done" >&2; exit 1
  fi
  mkdir -p "$RUN"; chmod 700 "$RUN"
  rm -f "$RUN/choice" "$RUN/choice-row" "$RUN/stick" "$RUN/state" "$RUN/detail"; : > "$RUN/log"
  trap 'rc=$?; trap - EXIT; if [ "$rc" != 0 ] && [ "$(state)" != failed ]; then set_state failed "the install stopped (exit $rc) — the lines above say why"; fi; swapoff -a 2>/dev/null || true; exit "$rc"' EXIT
  set_state starting "reading what the stick was given" quiet
  DOMAIN=$(read_domain) || fail "the stick's domain file ($SP/domain) holds no domain name"
  [ -s "$SP/authorized_keys" ] || fail "the stick holds no install key ($SP/authorized_keys)"
  [ -f "$CONFIG_SRC/server/flake.nix" ] && [ -f "$CONFIG_SRC/nixos/sp-server.nix" ] || fail "the stick's image has no configuration for a real computer ($CONFIG_SRC/server/flake.nix, $CONFIG_SRC/nixos/sp-server.nix)"
  FW=$(firmware)
  note "SelfPrivacy installer — for $DOMAIN, on a $FW computer"
  list_disks      # (first: it waits until this computer's disks are all there)
  if installed_here; then wait_stick_out; fi

  BLOCK=$(block_find) || BLOCK=""
  case "${BLOCK##* }" in
    fresh) ;;
    done) fail "this stick has done its install (on another computer — or this computer's disk was changed since): it erases nothing any more. To install again, write the stick again" ;;
    *) fail "this stick was not written completely (what dev-dashboard writes after the image is missing): nothing is erased. Write the stick again" ;;
  esac
  secrets_load

  sed 's/^/~ /' "$RUN/disks" >> "$RUN/log"
  [ -n "$(offered)" ] || fail "this computer has no disk SelfPrivacy can go on (sp-install disks shows why)"
  RULE=$(tr -d ' \t\r\n' < "$SP/disk" 2>/dev/null || true)
  CHOSEN=""
  if row=$(rule_row); then
    # the stick was written to take this disk without a question; it is shown first
    IFS='|' read -r name size what _ _ serial wwn <<< "$row"
    case "$RULE" in only) which="this computer's only internal disk" ;; *) which="the disk this stick was written for, serial number $RULE" ;; esac
    set_state countdown "ERASING $name ($what, $(human "$size")) — $which — in $COUNTDOWN seconds, to install SelfPrivacy for $DOMAIN. SWITCH THIS COMPUTER OFF NOW to stop."
    for i in $(seq "$COUNTDOWN" -10 1); do log "   ✓ erasing $name in $i s (switch the computer off to stop)"; sleep "$(( i < 10 ? i : 10 ))"; done
    list_disks    # looked at again: a disk that showed up meanwhile changes what the stick may decide by itself
    if again=$(rule_row) && [ "${again%%|*}" = "$name" ] && [ "$(ident "$again")" = "$(ident "$row")" ]; then CHOSEN=$again; printf '%s\n' "$name" > "$RUN/choice"
      log "   ✓ countdown over — $name is erased once the internet is there"
    else log "this computer's disks changed while the stick waited: it does not choose by itself any more"; sed 's/^/~ /' "$RUN/disks" >> "$RUN/log"; fi
  else
    case "$RULE" in
      only) log "this computer has more than one internal disk: the stick cannot choose by itself" ;;
      ask|"") ;;
      *) log "this stick was written for the disk with the serial number $RULE: this computer shows no such disk that SelfPrivacy can go on" ;;
    esac
  fi
  if [ -z "$CHOSEN" ]; then
    set_state choose "waiting for the disk to erase — its name or its serial number: answer dash on your own computer, or type it on this computer's screen"
    i=0
    while [ ! -s "$RUN/choice" ]; do
      sleep 1; i=$((i + 1))
      [ $((i % 20)) != 0 ] || list_disks     # a disk put in or taken out while it waits
    done
    CHOSEN=$(cat "$RUN/choice-row")
  fi
  DISK=/dev/${CHOSEN%%|*}
  set_state installing "erasing $DISK and installing SelfPrivacy for $DOMAIN on it" quiet
  do_install
  log "✓ installed: SelfPrivacy for $DOMAIN is on $DISK"
  log "## 6/6  restarting"
  remove_stick
}

# The install is done: the stick comes out, and the computer restarts from its own disk as soon as it is out — not before, so that
# its firmware cannot start the stick again (which would only say "pull the stick out"). Not out within SP_STICK_OUT_WAIT seconds
# (600): it restarts anyway. A stick it cannot tell (no disk under /iso): it restarts after a few seconds, as before req 216.
remove_stick(){
  local d left
  d=$(boot_disk)
  if [ -z "$d" ] || [ "$(field TYPE "/dev/$d")" != disk ] || [ ! -e "$SYS/block/$d" ]; then
    set_state installed "SelfPrivacy for $DOMAIN is on $DISK — restarting from it (the stick can come out)"
    sleep 8; systemctl reboot; return 0   # (8 s: time for the screen and dash to read the last lines)
  fi
  nap_open
  set_state remove-stick "TAKE THE STICK OUT NOW — this computer then restarts by itself, from its own disk"
  left=${SP_STICK_OUT_WAIT:-600}
  while [ -e "$SYS/block/$d" ] && [ "$left" -gt 0 ]; do nap 1; left=$((left - 1)); done   # (bash alone from here on: see nap)
  if [ -e "$SYS/block/$d" ]; then
    set_state installed "SelfPrivacy for $DOMAIN is on $DISK — the stick was not taken out within $(( ${SP_STICK_OUT_WAIT:-600} / 60 )) minutes: restarting anyway (if it starts from the stick again, take the stick out then)"
    sleep 8; systemctl reboot; return 0
  fi
  log ">>> Great — the stick is out. Restarting now."
  printf '%s\n' "SelfPrivacy for $DOMAIN is on $DISK — the stick is out: restarting from the disk" > "$RUN/detail"
  printf 'installed\n' > "$RUN/state"
  nap 3     # the words stay on the screens a moment: pulling the stick out at that point broke nothing
  echo b > "${SP_SYSRQ:-/proc/sysrq-trigger}"
}

scr(){   # for the screen: the console's font has no long dash (it shows a block), so a short one stands in; a disk that is
  local l     # never erased grey
  while IFS= read -r l; do
    [ -z "$K_0" ] || l=${l//—/-}
    case "$l" in "  - "*) printf '%s%s%s\n' "$K_DIM" "$l" "${K_DIM:+$K_0}" ;; *) printf '%s\n' "$l" ;; esac
  done
}

paint(){   # the installer's own lines in colour — on the screen only: the log stays plain (dash reads it, and colours it itself).
  local l c bar=""   # Bash alone (it shows the last lines after the stick is out). The console's font has no ✓ and no long dash.
  if [ -z "$K_0" ]; then while IFS= read -r l; do printf '%s\n' "$l"; done; return 0; fi
  while IFS= read -r l; do
    case "$l" in "[sp-install] "*) continue ;; esac
    l=${l//—/-}; l=${l//✓/ok}
    case "$l" in
      "[sp-progress] "*)   # <percent> <done> <total> <what>: one line, redrawn — <what> says the time left itself (no percent)
        l=${l#"[sp-progress] "}; l=${l#* }; l=${l#* }; l=${l#* }
        printf '\r\033[K   %s%s%s' "$K_B" "$l" "$K_0"; bar=1; continue ;;
    esac
    [ -z "$bar" ] || { printf '\n'; bar=""; }
    c=""
    case "$l" in
      "~ "*|"~") c=$K_DIM; l=${l#"~"}; l=${l#" "} ;;
      "## "*) printf '\n%s== %s ==%s\n' "$K_B" "${l#"## "}" "$K_0"; continue ;;
      "== countdown:"*"SWITCH THIS COMPUTER OFF NOW"*)
        printf '%s%s%s%s%s\n' "$K_WARN" "${l%%SWITCH THIS COMPUTER OFF NOW*}" "$K_BAD" "SWITCH THIS COMPUTER OFF NOW${l#*SWITCH THIS COMPUTER OFF NOW}" "$K_0"; continue ;;
      "== installed:"*|">>> "*|"ok "*) c=$K_OK ;;
      "== remove-stick:"*|"== wifi:"*) continue ;;   # (the screen shows those itself: the stick, the wifi menu)
      "== failed:"*) c=$K_BAD ;;
      "== countdown:"*|"== choose:"*|"== pull-stick:"*) c=$K_WARN ;;
      "== "*) c=$K_B ;;
      "-- "*) c=$K_STEP ;;
      *" ok "*) l=${l/ ok / ${K_OK}ok${K_0} } ;;
    esac
    printf '%s%s%s\n' "$c" "$l" "${c:+$K_0}"
  done
  [ -z "$bar" ] || printf '\n'
}

wifi_menu(){   # the state is wifi: the installed server's own wifi menu, on this screen, until the installer is online again
  local wp menu="$CONFIG_SRC/nixos/sp-wifi-prompt.sh"
  if [ ! -f "$menu" ]; then
    echo; printf '%s%s%s\n' "$K_BAD" "$(scr < "$RUN/detail")" "$K_0"
    while [ "$(state)" = wifi ]; do nap 2; done; return 0
  fi
  bash "$menu" prompt 2>/dev/null <&0 & wp=$!
  while kill -0 "$wp" 2>/dev/null; do
    [ "$(state)" = wifi ] || { nap 12; kill "$wp" 2>/dev/null || true; break; }   # (online: the menu says so for 10 s, then ends)
    nap 2
  done
  wait "$wp" 2>/dev/null || true
  printf '\033[H\033[2J\n%s===================== SelfPrivacy installer =====================%s\n' "$K_STEP" "$K_0"
}

cmd_console(){   # the screen of the computer being installed
  local s shown="" ans line=1 l
  K_STEP=""; K_OK=""; K_WARN=""; K_BAD=""; K_B=""; K_DIM=""; K_0=""
  if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then   # steps cyan, good news green, what erases or asks yellow, a failure red
    K_STEP=$'\033[1;36m'; K_OK=$'\033[1;32m'; K_WARN=$'\033[1;33m'; K_BAD=$'\033[1;31m'; K_B=$'\033[1m'; K_DIM=$'\033[2m'; K_0=$'\033[0m'
  fi
  mkdir -p "$RUN"; chmod 700 "$RUN"; nap_open
  echo
  echo "${K_STEP}===================== SelfPrivacy installer =====================${K_0}"
  while :; do
    s=$(state)
    case "$s" in
      starting) nap 1 ;;
      choose)
        if [ "$shown" != choose ]; then
          shown=choose
          echo; scr < "$RUN/disks"; echo
          echo "${K_WARN}Type the name (or the serial number) of the disk to ERASE and put SelfPrivacy for $(read_domain 2>/dev/null || echo '?') on, then Enter.${K_0}"
          echo "(Or answer on your own computer: dash asks the same there. Nothing is erased before an answer.)"
          printf '> '
        fi
        if read -r -t 3 ans; then
          if [ -n "$ans" ] && cmd_answer "$ans"; then :; else [ "$(state)" != choose ] || printf '> '; fi
        fi
        ;;
      countdown)
        if [ "$shown" != countdown ]; then shown=countdown; echo; scr < "$RUN/disks"; echo; printf '%s%s%s\n' "$K_WARN" "$(scr < "$RUN/detail")" "$K_0"; fi
        nap 1 ;;
      installing)
        echo; { cmd_follow "$line" console || true; } | paint
        [ ! -s "$RUN/console-line" ] || read -r line < "$RUN/console-line" || true ;;
      wifi) wifi_menu; shown=wifi ;;
      remove-stick)   # (bash alone: the stick may be out any moment)
        if [ "$shown" != out ]; then shown=out; l=""; read -r l < "$RUN/detail" || true; [ -z "$K_0" ] || l=${l//—/-}; echo; printf '%s>>> %s%s\n' "$K_BAD" "$l" "$K_0"; fi
        nap 1 ;;
      installed)
        if [ "$shown" = out ]; then printf '%s>>> Great - the stick is out. Restarting now.%s\n' "$K_OK" "$K_0"
        elif [ "$shown" != installed ]; then echo; echo "${K_OK}Installed. This computer restarts from its own disk now.${K_0}"; fi
        shown=installed; nap 60 ;;
      pull-stick)
        if [ "$shown" != pull ]; then shown=pull; echo; printf '%s%s%s\n' "$K_WARN" "$(scr < "$RUN/detail")" "$K_0"; fi
        nap 2 ;;
      failed)
        echo; echo "${K_BAD}The install did NOT finish: $(scr < "$RUN/detail" 2>/dev/null || true)${K_0}"
        echo "To try again: switch this computer off and start it from the stick again."
        echo "(Everything it printed: sp-install follow)"
        return 1 ;;
      *) nap 2 ;;
    esac
  done
}

case "${1:-}" in
  run) cmd_run ;;
  console) cmd_console ;;
  status) cmd_status ;;
  disks) if [ -f "$RUN/disks" ]; then cat "$RUN/disks"; else disk_rows | overview; fi ;;
  answer) cmd_answer "${2:-}" ;;
  follow) cmd_follow "${2:-1}" "${3:-}" ;;
  *) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
esac
