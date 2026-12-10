# The wifi in a new house (dev-dashboard req 213): the ONE thing that may be typed on the server itself, and only when it cannot get
# online by itself. The server first tries what it knows — the cable, and every wifi it has saved (the stick's, and any picked here
# before): NetworkManager joins those by itself. When it has had no internet for 2 minutes, its screen (tty1) shows the wifis in
# range; pick one by its number and type its password. It is saved for root only and joined by itself after every later start.
# Behind the prompt the server keeps trying every minute: when a cable or a known wifi works, the prompt closes by itself.
#
#   selfprivacy-online-watch   runs all the time: is this server online? Without internet, it looks for wifis every minute (so a
#                              known one is found and joined) and after `spWifiPrompt.offlineSeconds` it starts the prompt.
#   selfprivacy-wifi-prompt    the prompt, on tty1 in place of the login text (getty@tty1 comes back when it ends).
#
# "Online" is more than an address: a default route AND the place this server takes its software from (cache.nixos.org, port 443)
# answers a connection — a cable into a router without internet is not online. That look sends nothing else: no request, no
# third party the server does not use already. Online, it looks at the routes every 30 seconds, and connects again when they
# changed (a wifi gone) or after 10 minutes.
#
# Nothing of SelfPrivacy's changes: this is our server configuration only (sp-server.nix imports it). The script is
# sp-wifi-prompt.sh next to this file; the installer copies both into /etc/nixos/altnet/.
{ config, lib, pkgs, ... }:
let
  cfg = config.spWifiPrompt;
  script = ./sp-wifi-prompt.sh;
  path = with pkgs; [ bash coreutils gawk getent gnugrep gnused iproute2 kbd networkmanager systemd ];
  environment = {
    SP_WIFI_AFTER = toString cfg.offlineSeconds;
    SP_WIFI_CHECK = cfg.checkAddress;
  };
in
{
  options.spWifiPrompt = {
    offlineSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 120;
      description = "Seconds without internet before the screen asks for a wifi.";
    };
    checkAddress = lib.mkOption {
      type = lib.types.str;
      default = "cache.nixos.org:443";
      description = "host:port that must answer a connection for the server to count as online (the VM test points it elsewhere).";
    };
  };

  config = {
    systemd.services.selfprivacy-online-watch = {
      description = "SelfPrivacy: is this server online? Without internet for a while, its screen asks for a wifi";
      wantedBy = [ "multi-user.target" ];
      wants = [ "NetworkManager.service" ];
      after = [ "NetworkManager.service" ];
      inherit path environment;
      serviceConfig = {
        ExecStart = "${pkgs.bash}/bin/bash ${script} watch";
        Restart = "always";
        RestartSec = 10;
      };
    };

    systemd.services.selfprivacy-wifi-prompt = {
      description = "SelfPrivacy: no internet — pick a wifi on this screen";
      # it takes tty1 from the login text, and gives it back when it ends (also when it is stopped)
      conflicts = [ "getty@tty1.service" ];
      after = [ "getty@tty1.service" "systemd-user-sessions.service" "plymouth-quit-wait.service" "NetworkManager.service" ];
      inherit path;
      environment = environment // { TERM = "linux"; };
      serviceConfig = {
        ExecStart = "${pkgs.bash}/bin/bash ${script} prompt";
        ExecStopPost = "${pkgs.systemd}/bin/systemctl --no-block start getty@tty1.service";
        StandardInput = "tty-force";
        StandardOutput = "tty";
        StandardError = "journal";   # what it does (never a password) goes to the journal, not onto the screen
        TTYPath = "/dev/tty1";
        TTYReset = true;
        TTYVHangup = true;
        TTYVTDisallocate = true;
      };
    };
  };
}
