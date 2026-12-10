# The stick installs by itself (dev-dashboard req 193). dev-dashboard's USB chain puts what the install needs on the stick:
# /sp/domain, /sp/authorized_keys, /sp/disk, /sp/never-erase, /sp/secrets and one block after the image (all described in
# ../installer/sp-install.sh). With `domain` there, the live installer starts that script at boot: nothing is typed on this
# computer — it asks for the disk to erase only when it cannot tell by itself — and it installs upstream SelfPrivacy's server
# configuration with nixos/sp-server.nix (server/ → /etc/nixos, nixosConfigurations.default) for that domain and restarts into it.
# Without /sp/domain nothing here runs: the plain image stays the installer it was (the VM flows use it that way).
{ config, lib, pkgs, ... }:
let
  cfg = config.spAutoInstall;
  sp-install = pkgs.writeShellScriptBin "sp-install" (builtins.readFile ../installer/sp-install.sh);
in {
  options.spAutoInstall.enable = lib.mkEnableOption "install SelfPrivacy by itself when the stick carries /sp/domain";

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ sp-install ];

    systemd.services.sp-autoinstall = {
      description = "SelfPrivacy: install on this computer, for the domain on the stick";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" "sp-install-key.service" ];
      unitConfig.ConditionPathExists = "/iso/sp/domain";
      # everything the live installer has: nixos-install, nixos-generate-config, parted, mkfs.*, curl, git
      path = [ "/run/current-system/sw" ];
      environment.HOME = "/root";
      serviceConfig = {
        Type = "simple";
        Restart = "no";
        ExecStart = "${sp-install}/bin/sp-install run";
      };
    };

    # The screen (tty1, where the installer logs its user in): the disks, the one question, then the progress.
    environment.loginShellInit = ''
      if [ -e /iso/sp/domain ] && [ "$(tty 2>/dev/null)" = /dev/tty1 ]; then
        sudo ${sp-install}/bin/sp-install console || true
      fi
    '';
  };
}
