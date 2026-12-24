# pr-handoff publishes a PR that Claude Code prepared. Commands in its sandbox
# have no GitHub login (CLAUDE.md, "Deploying and merging"), so Claude writes
# the title and body to .git/pr-handoff/<branch>.md and Nick runs this. It
# shows what it is about to publish and asks first, because the text goes out
# public and under Nick's name. The core plugin's pr-handoff skill is the
# other half: how Claude writes those files.
{
  config,
  lib,
  pkgs,
  ...
}:
{
  home.packages = [
    (pkgs.callPackage ../pkgs/pr-handoff {
      gh = config.programs.gh.package;
      # Where merge-gate runs: its VM tests are x86_64-linux's.
      gated = lib.optional (
        pkgs.stdenv.hostPlatform.system == "x86_64-linux"
      ) "github.com/nnorx/nix-config";
      # Named here, not found on disk: a session can create a repository
      # under ~/projects, and a worktree's own files are its agent's to write.
      repos = map (name: "${config.home.homeDirectory}/projects/${name}") [
        "nix-config"
        "claude-plugins"
      ];
    })
  ];

  # ph and phm (pr-handoff.sh): functions, not aliases, so a merge that
  # removes the worktree the shell is in leaves it in the main checkout.
  programs.zsh.initContent = lib.mkAfter "source ${./pr-handoff.sh}";
  programs.bash.initExtra = lib.mkAfter "source ${./pr-handoff.sh}";

  shell-common.aliases = {
    # What this branch adds since it left the default branch, which is what
    # its PR shows. Three dots: from where they diverged, so commits merged to
    # main since then do not show up reversed. origin/HEAD rather than main,
    # since not every repo's default branch is main.
    phd = "git diff origin/HEAD...";
    phds = "git diff --stat origin/HEAD...";
    # The same, opened in GitLens in the VS Code window already open.
    phg = "pr-handoff gitlens";
  };
}
