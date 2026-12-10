# The second way in: Tor (dev-dashboard req 209). Every server installed from the stick is ALSO an onion service, next to its first way in (the
# Cloudflare tunnel or Tailscale Funnel; or as its only way in, dev-dashboard `--reach onion`). All ways in are open at the same
# time: the server does not choose, the client does — by the address it was given (the SelfPrivacy app talks to an address that
# ends in .onion through Tor: a Tor daemon on the computer, Orbot on a phone; to any other one over https). If the first way goes
# away (a Cloudflare account closed, a domain not renewed, a tailnet gone), the server can still be reached and managed over Tor.
#
#   - Tor runs as an onion service only: no SOCKS port (the server is no Tor client) and no relay. It only calls OUT, like the
#     tunnel: nothing to open on the router, and a move to another house or a new public IP changes nothing.
#   - The onion's key is made on the server itself when Tor first starts (like the API's token) and kept in
#     /var/lib/tor/hidden_service — the same folder as the Tor VM's (selfprivacy-tor-core.nix), so one path serves every tool. The
#     address stays the same across restarts; a NEW install makes a new one. dev-dashboard's install line reads it over SSH at the
#     end of its run, proves it answers through Tor, and names it in the app's commands.
#   - Tor hands the onion's port 443 to a web server of its own on 127.0.0.1:7443 — loopback only, not in the firewall —, so the
#     onion never shares a door with the public names (api.<domain> …) and needs no rule about which name is asked for. It serves
#     what the app uses over Tor (the app's onion paths: /graphql with its websocket, /api — the same as api.<domain>), and a page
#     at / that says what this is (Tor Browser). The services (Nextcloud …) get their onion paths once they run on this server.
#   - Its certificate is self-signed for the onion address (an onion has no certificate authority: the address is the key, and
#     the app accepts it). Made after Tor has written the address; made again when the address changed, or within 30 days of
#     running out, or found damaged (a power cut during the first start) — checked at every start and once a day.
#   - Tor can never take the first way in down: without an address (Tor not starting) the certificate is made for *.onion after a
#     minute, and the web server starts anyway.
{ config, lib, pkgs, ... }:
let
  hsDir = "/var/lib/tor/hidden_service";
  certDir = "/etc/ssl/selfprivacy-onion";
  port = 7443;   # (not 8443 — upstream SelfPrivacy's OpenConnect VPN, ocserv, takes it on every address — nor 4443, its Jitsi's)

  # Makes the onion's certificate when it has none, a damaged one (a file cut short by a power cut, a key that is not the
  # certificate's), one for another address, or one that runs out within 30 days; written through to the disk before it is used.
  # With --reload (the daily look): a new certificate is handed to the running web server.
  makeCert = pkgs.writeShellScript "selfprivacy-onion-cert" ''
    set -eu
    export PATH=${lib.makeBinPath [ pkgs.openssl pkgs.coreutils pkgs.gnugrep pkgs.systemd ]}
    mkdir -p ${certDir}
    for _ in $(seq 1 60); do [ -s ${hsDir}/hostname ] && break; sleep 1; done
    onion=""
    [ -s ${hsDir}/hostname ] && onion=$(tr -d '[:space:]' < ${hsDir}/hostname)
    why=""
    if [ ! -s ${certDir}/cert.pem ] || [ ! -s ${certDir}/key.pem ]; then why="there was none"
    elif ! openssl pkey -in ${certDir}/key.pem -noout 2>/dev/null \
      || [ "$(openssl x509 -in ${certDir}/cert.pem -noout -pubkey 2>/dev/null)" != "$(openssl pkey -in ${certDir}/key.pem -pubout 2>/dev/null)" ]; then
      why="the one there was damaged (its key unreadable, or not the certificate's)"
    elif [ -n "$onion" ] && ! openssl x509 -in ${certDir}/cert.pem -noout -ext subjectAltName 2>/dev/null | grep -qF "DNS:$onion"; then why="the one there was made for another address"
    elif ! openssl x509 -in ${certDir}/cert.pem -noout -checkend 2592000 >/dev/null 2>&1; then why="the one there runs out within 30 days"
    fi
    if [ -z "$why" ]; then echo "the onion's certificate is in place (${certDir})"; exit 0; fi
    san="DNS:*.onion"; [ -z "$onion" ] || san="DNS:$onion"
    rm -rf ${certDir}/new.*           # (what a cut-off earlier run left)
    t=$(mktemp -d ${certDir}/new.XXXXXX)
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 397 -nodes \
      -keyout "$t/key.pem" -out "$t/cert.pem" -subj "/CN=''${onion:-selfprivacy-onion}" \
      -addext "subjectAltName=$san" -addext "basicConstraints=critical,CA:TRUE" 2>/dev/null
    chown root:nginx "$t/key.pem"; chmod 640 "$t/key.pem"; chmod 644 "$t/cert.pem"
    sync "$t/key.pem" "$t/cert.pem"   # on the disk before they take the old ones' place (a power cut between the two moves leaves a
                                      # key that is not the certificate's: the next start finds it and makes a new pair)
    mv -f "$t/key.pem" ${certDir}/key.pem; mv -f "$t/cert.pem" ${certDir}/cert.pem; rmdir "$t"
    sync ${certDir}
    echo "made the onion's certificate for ''${onion:-*.onion (Tor has written no address yet)}: $why"
    if [ "''${1:-}" = --reload ] && systemctl is-active --quiet nginx; then systemctl reload nginx; fi
  '';
in
{
  services.tor = {
    enable = true;
    package = pkgs.tor;          # nixpkgs' own (0.4.9.x on nixos-26.05: the Tor network's consensus needs 0.4.9), from the binary cache
    client.enable = false;       # no SOCKS port: this server reaches nothing through Tor, it only answers on its onion
    settings = {
      HiddenServiceDir = hsDir;
      HiddenServicePort = [ "443 127.0.0.1:${toString port}" ];
    };
  };

  systemd.services.selfprivacy-onion-cert = {
    description = "SelfPrivacy: the certificate of this server's onion address";
    wantedBy = [ "multi-user.target" ];
    wants = [ "tor.service" ];
    after = [ "tor.service" ];
    before = [ "nginx.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = makeCert; };
  };
  systemd.services.selfprivacy-onion-cert-renew = {
    description = "SelfPrivacy: a new certificate for the onion address when it runs out within 30 days";
    after = [ "selfprivacy-onion-cert.service" ];
    serviceConfig = { Type = "oneshot"; ExecStart = "${makeCert} --reload"; };
    startAt = "daily";
  };
  # nginx starts after the certificate is there; it does not need Tor (wants, not requires: the first way in never waits on Tor)
  systemd.services.nginx.after = [ "selfprivacy-onion-cert.service" ];
  systemd.services.nginx.wants = [ "selfprivacy-onion-cert.service" ];

  services.nginx.enable = true;  # (the HTTPS core turns it on too; here so that this module stands on its own)
  services.nginx.virtualHosts."selfprivacy-onion" = {
    listen = [ { addr = "127.0.0.1"; inherit port; ssl = true; } ];
    default = true;              # the only server on 127.0.0.1:7443: whatever onion name is asked for
    onlySSL = true;
    sslCertificate = "${certDir}/cert.pem";
    sslCertificateKey = "${certDir}/key.pem";
    locations."/graphql" = {
      proxyPass = "http://127.0.0.1:5050";
      proxyWebsockets = true;    # the app's job and log tabs are GraphQL subscriptions over a websocket
      # nixpkgs' own headers (Host, X-Real-IP, X-Forwarded-*), here whatever the rest of nginx says: upstream SelfPrivacy's
      # server configuration turns them on everywhere, so headers written by hand would reach the API twice there
      recommendedProxySettings = true;
    };
    locations."/api" = {
      proxyPass = "http://127.0.0.1:5050";
      recommendedProxySettings = true;
    };
    locations."= /" = {
      root = pkgs.writeTextDir "index.html" ''
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"><title>SelfPrivacy over Tor</title></head>
        <body><h1>SelfPrivacy</h1>
        <p>This server, reached over Tor. The SelfPrivacy app connects to this address (the app talks to an address that ends in
        <code>.onion</code> through Tor). The API's version: <a href="/api/version">/api/version</a>.</p></body></html>
      '';
      tryFiles = "/index.html =404";
    };
  };
}
