# The weekly flake bump, image check and ratchet cuts, by
# scripts/forge-weekly.sh. User timers, as cve-scan.nix's is: git fetches with
# Nick's credential, outside the sandbox, and the results wait for him in the
# checkout. ntfy-url is night-shift.nix's secret.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = "nick";
  weekly = pkgs.writeShellApplication {
    name = "forge-weekly";
    runtimeInputs = [
      config.nix.package
      pkgs.coreutils
      pkgs.curl
      pkgs.gawk
      pkgs.git
      pkgs.gnugrep
      pkgs.gnused
      pkgs.jq
      pkgs.skopeo
    ];
    runtimeEnv.FORGE_WEEKLY_NTFY_FILE = config.sops.secrets.ntfy-url.path;
    # Markdown's backticks, in single quotes.
    excludeShellChecks = [ "SC2016" ];
    text = builtins.readFile ../../scripts/forge-weekly.sh;
  };
  # From each job's weekday to Sunday, and the script stops once it has
  # finished this week. Each evaluates every host, so when several are due at
  # once they run in this order, and before cve-scan.
  jobs = {
    flake = {
      on = "Mon..Sun 12:00";
      what = "Update flake.lock on a branch, with preflight's verdict";
    };
    images = {
      on = "Tue..Sun 12:00";
      what = "Draft an issue while a pinned container image is behind";
      after = [ "forge-weekly-flake.service" ];
      before = [ "cve-scan.service" ];
    };
    ratchets = {
      on = "Wed..Sun 12:00";
      what = "Lower the ratchets' caps to main's measure on a branch";
      after = [ "forge-weekly-images.service" ];
    };
  };
in
{
  systemd.user.services = lib.mapAttrs' (
    job: j:
    lib.nameValuePair "forge-weekly-${job}" {
      description = j.what;
      unitConfig.ConditionUser = user;
      after = j.after or [ ];
      before = j.before or [ ];
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe weekly} ${job}";
        ExecStopPost = "${lib.getExe weekly} _after ${job}";
        TimeoutStartSec = "2h";
        Nice = 19;
        IOSchedulingClass = "idle";
      };
    }
  ) jobs;

  systemd.user.timers = lib.mapAttrs' (
    job: j:
    lib.nameValuePair "forge-weekly-${job}" {
      wantedBy = [ "timers.target" ];
      unitConfig.ConditionUser = user;
      timerConfig = {
        OnCalendar = j.on;
        Persistent = true;
      };
    }
  ) jobs;
}
