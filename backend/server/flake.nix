{
  description = "SelfPrivacy NixOS configuration local flake";

  # The installed server's /etc/nixos/flake.nix (dev-dashboard req 207): upstream SelfPrivacy's template — the text the API writes
  # whenever the app installs a service, which keeps these inputs — with our forks in it: of upstream's configuration
  # (req 214: Tor, `selfprivacy.tor.enable`; Nextcloud's `onion` setting — its FORK.md), and inside it of the API (the onion
  # addresses), with the nixpkgs of backend/flake.lock (the stick then carries the API ready-built). A service the app installs
  # comes from the same fork (the API builds its URL from this one).
  inputs = {
    selfprivacy-nixos-config = {
      url = "git+https://github.com/selfprivacy-over-alternative-nets/selfprivacy-nixos-config.git?ref=flakes";
      inputs.selfprivacy-api.url = "git+https://github.com/selfprivacy-over-alternative-nets/selfprivacy-api.git?ref=tor-support";
    };
    sp-module-nextcloud = {
      url = "git+https://github.com/selfprivacy-over-alternative-nets/selfprivacy-nixos-config.git?ref=flakes&dir=sp-modules/nextcloud";
    };
  };

  outputs =
    inputs@{ self, selfprivacy-nixos-config, ... }:
    let
      lib = selfprivacy-nixos-config.inputs.nixpkgs.lib;
    in
    {
      nixosConfigurations = selfprivacy-nixos-config.outputs.nixosConfigurations-fun {
        hardware-configuration = ./hardware-configuration.nix;
        deployment = ./deployment.nix;
        userdata = builtins.fromJSON (builtins.readFile ./userdata.json);
        top-level-flake = self;
        sp-modules = lib.mapAttrs' (service: value: {
          name = lib.removePrefix "sp-module-" service;
          inherit value;
        }) (lib.filterAttrs (k: _: lib.hasPrefix "sp-module-" k) inputs);
      };
    };
}
