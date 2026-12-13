# WSL only, through homeConfigurations.nick in flake.nix.
{
  # WSL's own Unix sockets, which every sandboxed command can reach because
  # the sandbox opens them all on Linux (home/claude.nix). Each runs commands
  # outside the sandbox:
  #
  #   /run/WSL    Windows interop. `cmd.exe` from a command is a Windows
  #               process, which reads the distro through \\wsl.localhost,
  #               and `wsl.exe` starts a Linux process outside the sandbox.
  #   /run/docker.sock
  #               Docker Desktop's, which its WSL integration puts in the
  #               distro (/var/run links to /run). A container can mount the
  #               home directory, key included. forge leaves the docker group
  #               for the same reason.
  #   /mnt/wsl    shared between distros, Docker Desktop's sockets included.
  #   /mnt/wslg   WSLg's Wayland, X11 and audio. /tmp/.X11-unix, hidden in
  #               lib/claude-sandbox.nix, only links here.
  #
  # Hidden from commands only. The terminal, VS Code and Claude Code itself
  # keep interop, Docker and WSLg. Of the Windows drive, the users' folders
  # are hidden too: their files, browser profiles and app data.
  claude-sandbox.extraDenyRead = [
    "/run/WSL"
    "/run/docker.sock"
    "/mnt/wsl"
    "/mnt/wslg"
    "/mnt/c/Users"
  ];
}
