# Runs the nightly upgrade again if it failed, for a fault that passes: the
# network gone when the caches were asked, or cache.yml not finished yet.
#
# A timer of its own rather than Restart= on nixos-upgrade.service, which
# fleet-deploy starts by day too: that has to fail at once, not go on
# restarting behind its back. hosts/common/pi.nix sets when. A held upgrade
# (modules/deploy-agent.nix) stays held, since the retry starts the same unit,
# and stopping nixos-upgrade.timer stops the retry too, as the runbooks that
# roll a Pi back rely on.
#
# Each failed run still notifies. host-status has how the night ended.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  systemctl = "${pkgs.systemd}/bin/systemctl";
in
{
  systemd.services.nixos-upgrade-retry = lib.mkIf config.system.autoUpgrade.enable {
    description = "Run the nightly upgrade again if it failed";
    serviceConfig = {
      Type = "oneshot";
      # Any other state skips this unit without failing it.
      ExecCondition = [
        "${systemctl} is-active --quiet nixos-upgrade.timer"
        "${systemctl} is-failed --quiet nixos-upgrade.service"
      ];
      ExecStart = "${systemctl} start --no-block nixos-upgrade.service";
    };
  };
}
