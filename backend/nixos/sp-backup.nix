# Backups to Backblaze B2 (dev-dashboard requirements.md req 205): what the API's own backup code needs on the server.
#
# SelfPrivacy's API backs up with restic, through rclone to Backblaze B2 (selfprivacy_api/backup/backuppers/restic_backupper.py:
# `restic -o rclone.args=serve restic --stdio --b2-account … --b2-key … -r rclone::b2:<bucket>`). Upstream's server configuration
# puts both programs on the API's PATH; ours did not, so a backup could not even start. No credential is in this configuration
# or the nix store: dev-dashboard (`--backup backblaze`, tools/add_backup.py) hands the server a key limited to its own bucket
# through the API (initializeRepository), and the API keeps it in its redis database with the backups' encryption key.
#
# The API's backup of itself (service `selfprivacy-api`, "General server settings") copies /etc/nixos/userdata.json,
# /etc/selfprivacy/secrets.json and /var/dkim before it runs restic, and puts them back on a restore. A server without a mail
# server has no /var/dkim, and the copy failed there: the directory is made, empty, for root only.
{ pkgs, ... }:
let
  tools = [ pkgs.restic pkgs.rclone ];
in
{
  systemd.services.selfprivacy-api.path = tools;          # initializeRepository (restic init), the snapshot list, a restore
  systemd.services.selfprivacy-api-worker.path = tools;   # the backups themselves: huey's tasks, the daily automatic backup
  environment.systemPackages = tools;                     # the same, pinned versions by hand on the server (restic snapshots …)

  systemd.tmpfiles.rules = [ "d /var/dkim 0700 root root - -" ];
}
