# Zsh shell configuration.
#
# The login shell everywhere, not just on macOS: hosts/common sets it for every
# host user in the fleet.

{
  config,
  lib,
  pkgs,
  ...
}:
{
  programs.zsh = {
    enable = true;

    profileExtra = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin ''
      eval "$(/opt/homebrew/bin/brew shellenv)"
    '';

    # Pasted runbook lines carry inline comments; read them as bash does.
    setOptions = [ "INTERACTIVE_COMMENTS" ];

    shellAliases = config.shell-common.aliases;

    # Zsh-specific history settings
    history = {
      size = 10000;
      save = 10000;
      ignoreDups = true;
      ignoreSpace = true;
      extended = true;
      share = true;
      # Kept out so they do not bury the rest in a history search.
      ignorePatterns = [
        "c"
        "clear"
        "ls"
      ];
    };

    # Zsh-specific features
    autosuggestion.enable = true;
    syntaxHighlighting.enable = true;

    # Zsh-specific configuration
    initContent = ''
      ${config.shell-common.pathSetup}
      ${config.shell-common.humanAliases}

      # Better history search with up/down arrows (zsh syntax)
      bindkey "^[[A" history-search-backward
      bindkey "^[[B" history-search-forward

      # Case-insensitive tab completion
      zstyle ':completion:*' matcher-list 'm:{a-zA-Z}={A-Za-z}'
    '';
  };

  # Enable starship zsh integration
  programs.starship.enableZshIntegration = true;
}
