# The night shift: Nick queues issues in Linear, and background Claude Code
# agents on forge work them into PR handoffs while he is away from the desk.
# pkgs/night-shift/ is the dispatcher, shared with the Mac's
# work mode (home/night-shift.nix); docs/night-shift.md is how to set it up
# and use it.
#
# A user timer, so it runs only while forge is awake and Nick is logged in,
# with Persistent catching up after sleep. Each run takes finished work back to
# Linear and starts what is queued, at most `max` agents at a time, and keeps
# forge from idle sleep while any agent works on AC (night-shift-awake below).
#
# The agents are the same as any `claude --bg` session: Nick's settings, his
# sandbox, his auto mode, and `claude agents` or `claude attach` to look in on
# them. What is new is a credential, the Linear key. The dispatcher runs
# outside the sandbox and is the only thing that reads it; hosts/forge/claude.nix
# keeps /run/secrets.d, where sops-nix puts it, out of every sandboxed command
# and Claude's own Read. A key that leaks costs Linear issues, not code: it
# cannot push, merge or deploy, which is why one is acceptable here where a
# GitHub token is not (CLAUDE.md, "Deploying and merging"). Whether a PR has
# merged, the dispatcher asks gh, with Nick's own login, which every sandbox
# hides (credentialPaths in lib/claude-sandbox.nix).
#
# Secrets, in secrets/forge.yaml, both owned by nick since the timer is his:
#
#   linear-api-key  A personal API key. It acts as Nick, so Linear does not
#                   notify him of what the night shift writes; ntfy does.
#   ntfy-url        The fleet's topic (modules/alerts.nix), for a push when an
#                   issue is ready or needs him, and when runs keep failing.
#
# Evaluation fails until both exist (modules/sops-assertions.nix), rather than
# sops-nix failing the build after merge.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = "nick";
  # Minutes between runs: the timer's, and the dispatcher's measure of how
  # much work one run can count (quiet in src/run.ts). A divisor of 60.
  interval = 10;
  home = config.users.users.${user}.home;
  secrets = [
    "linear-api-key"
    "ntfy-url"
  ];

  # Hidden from preflight on an agent's branch, which evaluates code the agent
  # wrote. What every session's sandbox denies, taken from the same file so
  # the two cannot drift: the shared policy, forge's sops secrets (claude.nix)
  # and Nick's credentials. Evaluation runs with the network on, so nothing it
  # could read and send may be readable.
  policy = import ../../lib/claude-sandbox.nix {
    inherit lib;
    isDarwin = false;
  };
  hidden =
    policy.strict.filesystem.denyRead
    ++ map (c: c.path) policy.strict.credentials.files
    ++ [ "/run/secrets.d" ]
    ++ policy.credentialPaths
    ++ policy.personalPaths;

  night-shift = pkgs.callPackage ../../pkgs/night-shift {
    extraRuntimeInputs = [
      config.nix.package
      pkgs.bubblewrap # preflight on an agent's branch, confined
      config.systemd.package # systemd-run, to start claude outside the unit
      config.home-manager.users.${user}.programs.gh.package # whether a PR merged
    ];
    runtimeEnv = {
      NIGHT_SHIFT_HIDE = lib.concatLines hidden;
      NIGHT_SHIFT_KEY_FILE = config.sops.secrets.linear-api-key.path;
      NIGHT_SHIFT_NTFY_FILE = config.sops.secrets.ntfy-url.path;
      NIGHT_SHIFT_PROJECTS = "${home}/projects";
      NIGHT_SHIFT_INTERVAL = toString (interval * 60);
      NIGHT_SHIFT_MAX = "2";
      NIGHT_SHIFT_STALL_HOURS = "4";
      NIGHT_SHIFT_FAILED_RUNS = "3";
    };
  };
in
{
  sops.secrets = lib.genAttrs secrets (_: {
    owner = user;
  });

  # `night-shift check` and `night-shift status` from a shell, too.
  environment.systemPackages = [ night-shift ];

  # System aliases, like nrs and nrb in modules/baseline.nix, since the command
  # exists only on forge.
  environment.shellAliases = {
    ns = "night-shift";
    nsr = "night-shift run";
    nss = "night-shift status";
    nsf = "night-shift file";
  };

  systemd.user.services.night-shift = {
    description = "Take finished night-shift work back to Linear and start what is queued";
    unitConfig.ConditionUser = user;
    # The agents inherit this PATH, and a unit's `path` replaces the user
    # manager's, so it carries what a login shell has: setuid wrappers, the
    # user and system profiles, and ~/.local/bin, where Claude Code's own
    # installer puts it. Each entry gains /bin.
    path = [
      "/run/wrappers"
      "${home}/.local"
      "/etc/profiles/per-user/${user}"
      "/run/current-system/sw"
    ];
    # A rebuild would otherwise stop a run mid-preflight and start a new one,
    # and hold the switch until it finished. The timer's next run picks up the
    # new version.
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe night-shift} run";
      # A run that finishes agents waits on preflight, minutes per issue.
      TimeoutStartSec = "1h";
      # KillMode stays the default, so a run ends whole, its children with it.
      # The agents outlive it because the dispatcher starts claude in a scope
      # of its own (`cl` in src/claude.ts), outside this unit's cgroup.
      # Counts runs that failed, however they ended, and pushes when they
      # keep failing (afterRun in src/machine.ts).
      ExecStopPost = "${lib.getExe night-shift} _after";
    };
  };

  systemd.user.timers.night-shift = {
    wantedBy = [ "timers.target" ];
    unitConfig.ConditionUser = user;
    timerConfig = {
      OnCalendar = "*:0/${toString interval}";
      Persistent = true;
    };
  };

  # Plasma's power inhibition, the one a video player takes, held while an
  # agent works on AC: each run starts or stops this (awake in src/machine.ts),
  # and nothing else does. It blocks idle sleep only, so the screen still locks
  # and turns off, and a closed lid still suspends. Holding it is a D-Bus
  # connection to PowerDevil, released when kde-inhibit exits.
  systemd.user.services.night-shift-awake = {
    description = "Keep forge from idle sleep while night-shift agents work";
    unitConfig.ConditionUser = user;
    serviceConfig.ExecStart = "${pkgs.kdePackages.kde-cli-tools}/bin/kde-inhibit --power ${pkgs.coreutils}/bin/sleep infinity";
  };
}
