# The way in through Tailscale Funnel, when the install takes that route (dev-dashboard `--reach tailscale`, its
# requirements.md req 203): Tailscale's daemon as a service of THIS system — like the Cloudflare tunnel (sp-cloudflared.nix) — so
# it starts whenever the server starts. Before, the route wrote its own unit into /run, which every start empties: after a
# restart the server was gone from the internet.
#
# The daemon runs in userspace networking (Funnel needs no kernel tunnel). The server's identity in the tailnet and its
# Funnel setting are kept in /var/lib/tailscale. No credential is in this configuration: the server joins once, after the
# install, with a one-time auth key that dev-dashboard hands it over SSH (tools/add-cloudflare.sh --method tailscale) —
# which also writes /etc/selfprivacy/tailscale. Without that file the service does not start: a server on another route
# runs no Tailscale.
{ pkgs, ... }:
{
  environment.systemPackages = [ pkgs.tailscale ];   # the `tailscale` command the route's step uses: the same, pinned version

  systemd.services.selfprivacy-tailscaled = {
    description = "SelfPrivacy: Tailscale, this server's way in through its Funnel";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.ConditionPathExists = "/etc/selfprivacy/tailscale";
    serviceConfig = {
      ExecStart = "${pkgs.tailscale}/bin/tailscaled --tun=userspace-networking --state=/var/lib/tailscale/tailscaled.state --socket=/run/tailscale/tailscaled.sock";
      RuntimeDirectory = "tailscale";    # /run/tailscale: its socket, and the auth key's file for the moment the server joins
      StateDirectory = "tailscale";      # /var/lib/tailscale: who the server is in the tailnet, and its Funnel setting
      Restart = "always";
      RestartSec = 5;
    };
  };
}
