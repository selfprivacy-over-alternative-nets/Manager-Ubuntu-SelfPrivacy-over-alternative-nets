# What the stick adds to upstream SelfPrivacy's server configuration (dev-dashboard req 207): altnet/ is the Manager backend's
# nixos/ folder (sp-server.nix and the modules it imports), copied here by the installer.
{
  imports = [ ./altnet/sp-server.nix ];
}
