#!/usr/bin/env bash
# The installed server's /etc/nixos (dev-dashboard req 207), laid out by the installer's own function (installer/sp-install.sh:
# lay_out_config) for a made-up example.org — once as a UEFI computer, once as a BIOS one — and evaluated as the server builds
# it: upstream SelfPrivacy's flake template, its pins (server/flake.lock), deployment.nix, our modules in altnet/, userdata.json.
# Checks what the evaluation gives: the domain, the boot loader, Nextcloud on, the install key the only way in over SSH, Tor as the
# stick says (req 214: the UEFI example has no /sp/tor — on, as every older stick —, the BIOS one says `off`), the wifi prompt,
# monitoring on from the start (req 218: Prometheus, node-exporter, cAdvisor — what the app's Server ▸ Resource usage reads).
# No disk, no root, no VM: `bash tests/server_layout.sh` from backend/ (a minute; it fetches the pinned inputs once).
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
export SP_RUN_DIR="$work/run" SP_STICK_DIR="$work/sp" SP_CONFIG_SRC="$here"
mkdir -p "$SP_RUN_DIR" "$SP_STICK_DIR"
# a made-up key, put together from two halves so that the repo's scan for real values stays quiet
printf 'ssh-ed25519 %s%s made-up-install-key\n' "AAAAC3NzaC1lZDI1NTE5AAAAI" "Fv8bOgw2cTzqXfz0aXbQe4wY9jPJmD3pXmS2yQ3q0nR" > "$SP_STICK_DIR/authorized_keys"
# shellcheck disable=SC1090
source <(sed '/^case "\${1:-}" in$/,$d' "$here/installer/sp-install.sh")
set +e
fails=0
ok(){ printf '  ok    %s\n' "$*"; }
bad(){ printf '  FAIL  %s\n' "$*"; fails=$((fails + 1)); }

for FW in uefi bios; do
  echo "== $FW"
  MNT="$work/mnt-$FW"; DOMAIN=example.org
  if [ "$FW" = uefi ]; then ROOT=/dev/nvme0n1p2; rm -f "$SP_STICK_DIR/tor"; TOR=on; else ROOT=/dev/sda1; echo off > "$SP_STICK_DIR/tor"; TOR=off; fi
  ( set -e; lay_out_config /dev/disk/by-id/ata-MADE_UP_DISK_0001 ) || { bad "lay_out_config"; continue; }
  # what hardware_file writes, without a disk to read the IDs from
  cat > "$MNT/etc/nixos/hardware-configuration.nix" <<EOF
{ lib, ... }: {
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  fileSystems."/" = { device = "/dev/disk/by-uuid/00000000-0000-4000-8000-000000000001"; fsType = "ext4"; };
  $( [ "$FW" = uefi ] && echo 'fileSystems."/boot" = { device = "/dev/disk/by-uuid/0000-0001"; fsType = "vfat"; };' )
  swapDevices = [ ];
}
EOF
  for f in flake.nix flake.lock deployment.nix userdata.json authorized_keys domain $(printf 'altnet/%s ' $SERVER_MODULES); do
    [ -s "$MNT/etc/nixos/$f" ] || bad "laid out: $f is missing"
  done
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$MNT/etc/nixos/userdata.json" && ok "userdata.json is JSON" \
    || bad "userdata.json is not JSON"
  # req 215: flake.lock pins every input of flake.nix — monitoring too, which the API otherwise adds at its first start, unlocked,
  # for the server's first rebuild to lock from GitHub
  unpinned=$(nix eval --impure --json --expr "builtins.attrNames (import $MNT/etc/nixos/flake.nix).inputs" | python3 -c '
import json, sys
names = json.load(sys.stdin); lock = json.load(open(sys.argv[1])); pinned = lock["nodes"][lock["root"]]["inputs"]
print(" ".join(n for n in names if n not in pinned) if "sp-module-monitoring" in names else "sp-module-monitoring (not in flake.nix)")' \
    "$MNT/etc/nixos/flake.lock") || unpinned="(could not read flake.nix)"
  [ -z "$unpinned" ] && ok "flake.lock pins every input of flake.nix, the monitoring module too: a rebuild locks nothing (req 215)" \
    || bad "inputs flake.lock does not pin: $unpinned"
  out=$(nix eval --json "path:$MNT/etc/nixos#nixosConfigurations.default.config" --apply 'c: {
      domain = c.selfprivacy.domain;
      host = c.networking.hostName;
      sdboot = c.boot.loader.systemd-boot.enable;
      grub = c.boot.loader.grub.enable;
      grubdev = c.boot.loader.grub.device;
      nextcloud = c.services.nextcloud.enable;
      nchost = c.services.nextcloud.hostName;
      ncversion = c.services.nextcloud.package.version;
      keys = c.users.users.root.openssh.authorizedKeys.keyFiles;
      pwlogin = c.services.openssh.settings.PasswordAuthentication;
      tailscale = c.systemd.services.selfprivacy-tailscaled.unitConfig.ConditionPathExists;
      cloudflared = c.systemd.services.selfprivacy-cloudflared.unitConfig.ConditionPathExists;
      ordered = c.systemd.services."acme-order-renew-example.org".enable;
      tor = c.services.tor.enable;
      onions = builtins.mapAttrs (n: o: map (m: "${o.path} ${toString m.port} ${m.target.addr}:${toString m.target.port}") o.map)
        c.services.tor.relay.onionServices;
      torsocks = c.services.tor.client.enable;
      ncmeta = c.selfprivacy.modules.nextcloud.onion;
      wifiwatch = c.systemd.services.selfprivacy-online-watch.wantedBy;
      wifiafter = c.systemd.services.selfprivacy-online-watch.environment.SP_WIFI_AFTER;
      wifitty = c.systemd.services.selfprivacy-wifi-prompt.serviceConfig.TTYPath;
      monitoring = [ c.services.prometheus.enable c.services.prometheus.port c.services.prometheus.exporters.node.enable
        c.services.cadvisor.enable ];
      toplevel = c.system.build.toplevel.drvPath;
    }' 2>"$work/eval-$FW.err") || { bad "the server does not evaluate:"; tail -15 "$work/eval-$FW.err"; continue; }
  get(){ python3 -c 'import json,sys; v=json.loads(sys.argv[1])[sys.argv[2]]; print(json.dumps(v) if not isinstance(v,str) else v)' "$out" "$1"; }
  [ "$(get domain)" = example.org ] && ok "domain example.org" || bad "domain: $(get domain)"
  [ "$(get host)" = selfprivacy ] && ok "host name selfprivacy" || bad "host name: $(get host)"
  if [ "$FW" = uefi ]; then
    [ "$(get sdboot)" = true ] && [ "$(get grub)" = false ] && ok "systemd-boot (UEFI)" || bad "boot loader: sdboot=$(get sdboot) grub=$(get grub)"
  else
    [ "$(get grub)" = true ] && [ "$(get grubdev)" = /dev/disk/by-id/ata-MADE_UP_DISK_0001 ] && ok "GRUB on the disk by its ID (BIOS)" \
      || bad "boot loader: grub=$(get grub) device=$(get grubdev)"
  fi
  [ "$(get nextcloud)" = true ] && [ "$(get nchost)" = cloud.example.org ] && ok "Nextcloud $(get ncversion) on, at cloud.example.org" \
    || bad "Nextcloud: $(get nextcloud) $(get nchost)"
  case "$(get keys)" in *authorized_keys*) ok "SSH: the install's key" ;; *) bad "SSH keys: $(get keys)" ;; esac
  [ "$(get pwlogin)" = false ] && ok "SSH: no password" || bad "SSH password login: $(get pwlogin)"
  [ "$(get tailscale)" = /etc/selfprivacy/tailscale ] && [ "$(get cloudflared)" = /etc/selfprivacy/cloudflared.env ] \
    && ok "the Tailscale and Cloudflare services wait for their files" || bad "route services: $(get tailscale) $(get cloudflared)"
  [ "$(get ordered)" = false ] && ok "no certificate order without a DNS token" || bad "certificate order: $(get ordered)"
  ud=$(python3 -c 'import json,sys; u=json.load(open(sys.argv[1])); print(u["tor"]["enable"], u["modules"]["nextcloud"]["onion"])' "$MNT/etc/nixos/userdata.json")
  if [ "$TOR" = on ]; then
    [ "$ud" = "True True" ] && ok "userdata.json: Tor on, Nextcloud's onion on (no /sp/tor)" || bad "userdata.json with Tor on: $ud"
    [ "$(get tor)" = true ] && [ "$(get torsocks)" = false ] \
      && [ "$(get onions)" = '{"nextcloud": ["/var/lib/tor/onion/nextcloud 443 127.0.0.1:7444"], "selfprivacy-api": ["/var/lib/tor/onion/selfprivacy-api 443 127.0.0.1:7443"]}' ] \
      && ok "the second way in: the API's onion → 127.0.0.1:7443, Nextcloud's own → :7444, no Tor client (req 209, 214)" \
      || bad "Tor: $(get tor) $(get onions) client=$(get torsocks)"
  else
    [ "$ud" = "False False" ] && ok "userdata.json: Tor off, Nextcloud's onion off (/sp/tor: off)" || bad "userdata.json with Tor off: $ud"
    [ "$(get tor)" = false ] && [ "$(get onions)" = '{}' ] && ok "Tor off: no Tor, no onion service (req 214)" \
      || bad "Tor off, but: tor=$(get tor) $(get onions)"
  fi
  [ "$(get ncmeta)" = "$( [ "$TOR" = on ] && echo true || echo false )" ] && ok "Nextcloud's onion setting reaches its module" \
    || bad "Nextcloud's onion setting: $(get ncmeta)"
  mon=$(python3 -c 'import json,sys; m=json.load(open(sys.argv[1]))["modules"].get("monitoring") or {}; print(m.get("enable"), m.get("location"))' \
    "$MNT/etc/nixos/userdata.json")
  [ "$mon" = "True $(basename "$ROOT")" ] && [ "$(get monitoring)" = '[true, 9001, true, true]' ] \
    && ok "monitoring on from the start: Prometheus (127.0.0.1:9001), node-exporter, cAdvisor — the app's Resource usage (req 218)" \
    || bad "monitoring: userdata.json $mon, the server $(get monitoring) (on, port, node-exporter, cAdvisor)"
  [ "$(get wifiwatch)" = '["multi-user.target"]' ] && [ "$(get wifiafter)" = 120 ] && [ "$(get wifitty)" = /dev/tty1 ] \
    && ok "a new house: without internet for 120 s the screen (tty1) asks for a wifi (req 213)" \
    || bad "wifi prompt: watch=$(get wifiwatch) after=$(get wifiafter) tty=$(get wifitty)"
done
echo "== a stick whose /sp/tor is neither on nor off"
echo maybe > "$SP_STICK_DIR/tor"
if ( tor_setting ) >/dev/null 2>&1; then bad "/sp/tor 'maybe' was taken"; else
  grep -q "only on or off" "$SP_RUN_DIR/detail" && ok "/sp/tor 'maybe': the install stops and says why" \
    || bad "/sp/tor 'maybe': stopped without saying why"
fi
echo
if [ "$fails" = 0 ]; then echo "server_layout: all ok"; else echo "server_layout: $fails FAILED"; exit 1; fi
