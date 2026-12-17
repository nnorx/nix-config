# `nix run .#preflight`: every check a change needs, and what CI runs. See
# scripts/preflight.sh.
{
  stdenv,
  callPackage,
  writeShellApplication,
  importNpmLock,
  git,
  jq,
  coreutils,
  gnused,
  findutils,
  diffutils,
  bash,
  time,
  gawk,
  gnugrep,
  util-linux,
  flock,
  nodejs_24,
  typescript,
  zsh,
}:
let
  # @types/node for the night shift's TypeScript, from its package-lock.json.
  nightShiftModules = importNpmLock.buildNodeModules {
    npmRoot = ../night-shift;
    nodejs = nodejs_24;
  };
in
writeShellApplication {
  name = "preflight";
  meta.description = "Format, flake check, evaluate every config, and report what a change touches";
  runtimeInputs = [
    git
    jq
    coreutils
    gnused
    # xargs, for flake check's processes.
    findutils
    # GNU time, for each evaluation's peak memory.
    time
    # The rest for the night-shift dispatcher's tests
    # (tests/night-shift/), which run it as forge does,
    # and fleet-deploy's (tests/fleet-deploy/run.sh).
    gawk
    gnugrep
    # flock, and script for the case that needs a terminal. On
    # macOS, the portable flock instead, since util-linux is
    # built for Linux first; the terminal case skips there.
    (if stdenv.hostPlatform.isLinux then util-linux else flock)
    nodejs_24
    typescript
    # cmp, for pr-handoff's tests.
    diffutils
    # pr-handoff's tests source ph and phm in zsh as well as bash.
    bash
    zsh
  ];
  runtimeEnv = {
    PREFLIGHT_EVAL = "${../../scripts/preflight-eval.nix}";
    PREFLIGHT_OUTPUTS = "${../../scripts/preflight-outputs.nix}";
    PREFLIGHT_BRIEF = "${../../scripts/preflight-brief.jq}";
    NIGHT_SHIFT_TYPES = "${nightShiftModules}/node_modules/@types";
    NIGHT_SHIFT_READ_AT = "${callPackage ../night-shift/read-at.nix { }}/bin/night-shift-read-at";
  };
  text = builtins.readFile ../../scripts/preflight.sh;
}
