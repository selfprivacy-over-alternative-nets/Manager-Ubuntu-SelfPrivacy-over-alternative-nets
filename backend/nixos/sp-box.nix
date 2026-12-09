# A REAL computer installed from the stick, for YOUR domain (dev-dashboard req 193): what `nixosConfigurations.selfprivacy-https`
# adds to the HTTPS core. dev-dashboard's USB chain boots the target from the stick, finds it by this install's key and installs
# over SSH: it copies this flake to /mnt/etc/nixos and writes four files next to flake.nix — none of them is ever in git:
#
#   domain                      the server's public name (flake.nix reads it; without it this configuration refuses to build —
#                               there is no built-in name to fall back on)
#   authorized_keys             this install's public key (nixos/sp-install-key.nix: SSH by that key only)
#   hardware-configuration.nix  what `nixos-generate-config` found on the target: its file systems and kernel modules
#   boot-device                 only on a BIOS computer: the disk GRUB goes on. No such file = UEFI (systemd-boot on /boot)
#
# Nothing here names a machine: any x86-64 computer, on a cable or on wifi (NetworkManager).
# Credentials never enter this configuration or the nix store (which every user can read). The stick carries them and the
# installer writes them onto the server's disk for root only:
#   /etc/NetworkManager/system-connections/selfprivacy-wifi.nmconnection   the wifi and its password → the server joins it
#   /etc/selfprivacy/cloudflared.env   TUNNEL_TOKEN=… → the Cloudflare tunnel below starts with the server
# (The Tailscale route's service is in nixos/sp-tailscale.nix: it starts with the server once that route wrote /etc/selfprivacy/tailscale.)
# The API's token is made on the server at its first start, for the same reason.
{ config, lib, pkgs, selfprivacy-domain, ... }:
let
  domain = selfprivacy-domain;
  hardware = ../hardware-configuration.nix;
  bootDevice = ../boot-device;
  bios = builtins.pathExists bootDevice;

  # What the API reads at /etc/nixos/userdata.json (a real, writable file) — the same shape as the test VM's
  # (flake.nix, selfprivacy-init-userdata). `hostname` must be there: the API's system.domainInfo reads it, and without
  # it the app's Domain & DNS screen never loads.
  userdata = builtins.toJSON {
    username = "admin";
    hashedPassword = "";
    sshKeys = [ ];
    dns = { provider = "NONE"; };
    server = { provider = "NONE"; };
    inherit domain;
    hostname = lib.head (lib.splitString "." domain);
    autoUpgrade = { enable = false; };
    timezone = "UTC";
    modules = {
      nextcloud = { enable = true; };
      gitea = { enable = true; };
      jitsi-meet = { enable = true; };
      monitoring = { enable = true; };
      matrix = { enable = true; };
    };
  };
in
{
  imports = lib.optional (builtins.pathExists hardware) hardware;

  assertions = [
    {
      assertion = builtins.pathExists hardware;
      message = "SelfPrivacy: no hardware-configuration.nix next to flake.nix. On the target, with its new root at /mnt: "
        + "nixos-generate-config --root /mnt --show-hardware-config > /mnt/etc/nixos/hardware-configuration.nix";
    }
    {
      assertion = builtins.pathExists ../authorized_keys;
      message = "SelfPrivacy: no authorized_keys next to flake.nix. This server takes no password over SSH, so without the "
        + "install's public key nobody could log in: cp /iso/sp/authorized_keys /mnt/etc/nixos/authorized_keys";
    }
  ];

  system.stateVersion = "25.11";
  networking.hostName = "selfprivacy";

  # ── Boot: UEFI (systemd-boot) unless the install wrote `boot-device` (BIOS: GRUB on that disk) ──────────────────────────
  boot.loader.systemd-boot.enable = !bios;
  boot.loader.systemd-boot.graceful = true;         # a firmware that refuses a boot entry: it still starts from the disk's default loader
  boot.loader.systemd-boot.configurationLimit = 10; # the EFI partition (512 MiB) holds the kernels of the last ten system versions
  boot.loader.efi.canTouchEfiVariables = !bios;
  boot.loader.grub = lib.mkIf bios {
    enable = true;
    device = lib.removeSuffix "\n" (builtins.readFile bootDevice);
  };

  # ── Network: DHCP on whatever is there — the cable, or the wifi whose connection file the install wrote ────────────────
  networking.networkmanager.enable = true;
  hardware.enableRedistributableFirmware = true;   # wifi chips and CPU microcode need it

  # ── SSH: this install's key and nothing else (sp-install-key.nix); no password works, on the network or the screen ─────
  spInstallKey.installed = true;
  services.openssh.enable = true;

  # ── What the API needs before its first start ──────────────────────────────────────────────────────────────────────────
  systemd.tmpfiles.rules = [
    "d /var/lib/selfprivacy 0755 root root - -"
    "d /etc/selfprivacy 0700 root root - -"
    "d /etc/sp-modules 0755 root root - -"
  ];

  systemd.services.selfprivacy-make-api-token = {
    description = "SelfPrivacy: make this server's own API token (first start only)";
    wantedBy = [ "multi-user.target" ];
    before = [ "selfprivacy-api.service" "selfprivacy-api-worker.service" ];
    requiredBy = [ "selfprivacy-api.service" "selfprivacy-api-worker.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    path = [ pkgs.coreutils pkgs.openssl ];
    script = ''
      umask 077
      mkdir -p /etc/selfprivacy
      if [ ! -s /etc/selfprivacy/secrets.json ]; then
        printf '{"api":{"token":"%s"}}\n' "$(openssl rand -hex 32)" > /etc/selfprivacy/secrets.json
        echo "made a new API token (in /etc/selfprivacy/secrets.json)"
      fi
    '';
  };

  systemd.services.selfprivacy-init-userdata = {
    description = "SelfPrivacy: write /etc/nixos/userdata.json for ${domain} (first start only)";
    wantedBy = [ "multi-user.target" ];
    before = [ "selfprivacy-api.service" "selfprivacy-api-worker.service" ];
    requiredBy = [ "selfprivacy-api.service" "selfprivacy-api-worker.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    path = [ pkgs.coreutils ];
    script = ''
      mkdir -p /etc/nixos
      if [ ! -s /etc/nixos/userdata.json ]; then
        cp ${pkgs.writeText "userdata.json" userdata} /etc/nixos/userdata.json
        chmod 600 /etc/nixos/userdata.json
        echo "wrote /etc/nixos/userdata.json (domain ${domain})"
      fi
    '';
  };

  # ── The way in from the internet: a Cloudflare tunnel, when the install was given its token ────────────────────────────
  # (dev-dashboard: `--reach cloudflare --name buy`). The tunnel's public names — api, cloud, git, matrix, meet, each to
  # https://localhost:443 with No TLS Verify — are set in Cloudflare's dashboard; the server needs the token only.
  # Without the token file the service does not start and nothing else changes.
  systemd.services.selfprivacy-cloudflared = {
    description = "SelfPrivacy: the Cloudflare tunnel to this server";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.ConditionPathExists = "/etc/selfprivacy/cloudflared.env";
    serviceConfig = {
      EnvironmentFile = "/etc/selfprivacy/cloudflared.env";   # read by systemd as root; the tunnel itself runs without rights
      ExecStart = "${pkgs.cloudflared}/bin/cloudflared tunnel --no-autoupdate run";
      Restart = "always";
      RestartSec = 5;
      DynamicUser = true;
    };
  };

  # The app's job and log tabs are GraphQL subscriptions over a websocket: without the upgrade headers they wait forever.
  services.nginx.virtualHosts."api.${domain}".locations."/graphql".proxyWebsockets = true;

  environment.systemPackages = [ pkgs.git ];   # `nixos-rebuild --flake /etc/nixos#selfprivacy-https` fetches the API with it

  services.getty.helpLine = lib.mkForce ''

    =====================================================
    SelfPrivacy for ${domain}

    API:  https://api.${domain}/api/version
    Certificate: /etc/ssl/selfprivacy-https/ (self-signed)

    No password works here: log in over SSH with the key
    of the install (on the computer that wrote the stick).
    =====================================================
  '';
}
