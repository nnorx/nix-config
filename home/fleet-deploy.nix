# fleet-deploy deploys main by day. To the Pis it goes through each Pi's
# deploy login (modules/deploy-agent.nix): preflight's brief against what each
# host runs, one confirmation for all of them, a wait for cache.yml, the
# upgrade, and the reboot a staged kernel needs. To gate and vault it goes
# through your own login to each, the fleet entries ./ssh.nix writes, and
# their sudo, behind deploy-guard as the brief asks. pkgs/fleet-deploy/ has
# the steps.
#
# Linux only, like ./ssh.nix, since the admin machines are. It needs the
# network to the fleet, so in Claude Code's sandbox it reaches nothing, and
# deploying stays Nick's.
{
  config,
  lib,
  pkgs,
  ...
}:
{
  home.packages = lib.optionals pkgs.stdenv.hostPlatform.isLinux [
    (pkgs.callPackage ../pkgs/fleet-deploy {
      deployKey = "${config.home.homeDirectory}/.ssh/id_ed25519_deploy";
      serverKey = "${config.home.homeDirectory}/.ssh/id_ed25519_pis";
      repo = "${config.home.homeDirectory}/projects/nix-config";
    })
  ];
}
