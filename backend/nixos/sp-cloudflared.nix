# The way in from the internet over Cloudflare, when the install was given a tunnel token (dev-dashboard:
# `--reach cloudflare --name buy`). The tunnel's public names — api, auth, cloud, git, matrix, meet, each to https://localhost:443
# with No TLS Verify — are set in Cloudflare's dashboard; the server needs the token only, which the installer wrote for root
# into /etc/selfprivacy/cloudflared.env (TUNNEL_TOKEN=…). Without that file the service does not start and nothing else changes.
{ pkgs, ... }:
{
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
}
