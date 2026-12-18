# pr-handoff, TypeScript run on Node, which strips the types. preflight
# type-checks it and runs tests/pr-handoff/ against it. home/pr-handoff.nix
# says what it is for.
{
  lib,
  writeShellApplication,
  gh,
  git,
  gnugrep,
  less,
  nodejs_24,
  # Repositories whose merges need their merge-gate app to pass first, as
  # "<host>/<owner>/<name>" (src/gate.ts).
  gated ? [ ],
  # The main checkouts it runs in, and in their worktrees (src/main.ts, pinHere).
  repos ? [ ],
}:
let
  # Rooted at pkgs/, for what it shares with night-shift: color and framing,
  # and what a sandbox placeholder is.
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ./package.json
      ./src
      ../night-shift/package.json
      ../night-shift/src/style.ts
      ../night-shift/src/placeholder.ts
      ../night-shift/src/pin.ts
    ];
  };
in
writeShellApplication {
  name = "pr-handoff";
  runtimeInputs = [
    gh
    git
    gnugrep
    less # the `d` answer pages the diff
    nodejs_24
  ];
  runtimeEnv.PR_HANDOFF_GATED = lib.concatStringsSep " " gated;
  runtimeEnv.PR_HANDOFF_REPOS = lib.concatStringsSep ":" repos;
  text = ''exec node ${src}/pr-handoff/src/main.ts "$@"'';
  meta.platforms = lib.platforms.unix;
}
