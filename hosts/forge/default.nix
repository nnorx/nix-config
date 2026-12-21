# Framework Laptop 16 (Ryzen AI 9 HX 370, RTX 5070 module). Nick's laptop.
#
# The one host that is not a server, so it does not import hosts/common: that
# file names the user after the host, pins a static address from lib/net.nix,
# and makes SSH the only way in. None of that fits a machine with a keyboard
# that roams between networks. What the fleet genuinely shares, nix settings,
# caches, gc, sysctl and sudo, is modules/baseline.nix, imported below.
#
# Hardware support comes from nixos-hardware's
# framework-16-amd-ai-300-series-nvidia, added in flake.nix. See
# docs/laptop.md for the install and the Secure Boot bootstrap.
{
  config,
  pkgs,
  lib,
  ...
}:
{
  imports = [
    ./hardware-configuration.nix
    ./disko.nix
    ./boot.nix
    ./graphics.nix
    ./desktop.nix
    ./dev.nix
    ./vpn.nix
    ./dns.nix
    ./network-identity.nix
    ./claude.nix
    ./night-shift.nix
    ./cve-scan.nix
    ./weekly.nix
    ./hardware-keys.nix
    ../../modules/baseline.nix
    ../../modules/docker.nix
  ];

  # NVIDIA's driver and Steam.
  nixpkgs.config.allowUnfree = true;

  # Installed from 26.05, like gate.
  system.stateVersion = "26.05";
  home-manager.users.nick.home.stateVersion = "26.05";

  # The fleet pins America/New_York. A laptop that travels needs the zone to be
  # settable at runtime, and a declared one makes /etc/localtime read-only, so
  # this leaves it to `timedatectl` or Plasma's settings.
  time.timeZone = null;
  i18n.defaultLocale = "en_US.UTF-8";

  # NetworkManager rather than the fleet's static addressing: this host joins
  # whatever network it is on. No sshd, so the firewall opens nothing. After
  # the install nothing deploys to this box from elsewhere; it rebuilds itself.
  networking = {
    hostName = "forge";
    networkmanager.enable = true;
    firewall.enable = true;
  };

  # sops, as on the fleet: the age key is derived from the SSH host key. There
  # is no sshd here to generate one, so the key is created before the install
  # and placed by nixos-anywhere's --extra-files. That is what lets the
  # recipient be in .sops.yaml before first activation, which docs/recovery.md
  # explains is required. With no sshd, nothing ever regenerates it either.
  sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
  sops.defaultSopsFile = ../../secrets/forge.yaml;
  sops.secrets.user-password-hash.neededForUsers = true;

  # Declarative users, for the same reasons as hosts/common, where the costs
  # are spelled out. The password is also the sudo password and the one SDDM
  # asks for (see fprintAuth below); the disk passphrase is separate.
  users.mutableUsers = false;
  users.users.nick = {
    isNormalUser = true;
    hashedPasswordFile = config.sops.secrets.user-password-hash.path;
    # Not in `docker`, which is root-equivalent. Claude Code's sandbox opens
    # every Unix socket on Linux so that nix can reach its daemon
    # (home/claude.nix), and group membership is what decides which sockets
    # that exposes. `sudo docker` for the occasional use; rootless Docker is
    # the alternative if that gets old.
    extraGroups = [
      "wheel"
      "networkmanager"
    ];
    shell = pkgs.zsh;
  };
  programs.zsh.enable = true;

  # nixos-hardware enables fprintd, and NixOS then puts pam_fprintd ahead of
  # the password in every PAM service. At the SDDM greeter that stalls a typed
  # password until the fingerprint prompt times out, and a fingerprint login
  # skips pam_kwallet5, so KWallet stays locked. SDDM's PAM service is only
  # `auth substack login`, so the fingerprint comes off `login` (console logins
  # too); sudo and the lock screen keep it once one is enrolled.
  security.pam.services.login.fprintAuth = false;

  # Both are already defaults from nixos-hardware. Stated so the choice is
  # visible here: power-profiles-daemon is Framework's recommendation on AMD,
  # and enabling it is what keeps nixos-hardware from turning TLP on.
  services.power-profiles-daemon.enable = true;
  services.fwupd.enable = true;

  # `hms` on the other dev machines runs standalone Home Manager
  # (home/dev-tools.nix), which here would find the WSL
  # `homeConfigurations.nick` by username and fight the embedded copy over the
  # same files. On this host Home Manager is part of the system, so `hms`
  # rebuilds the system from the local checkout instead: the way to try a
  # branch before it reaches main.
  #
  # `--sudo` rather than `sudo nixos-rebuild`: evaluation and the build run as
  # nick, and only activation is elevated. Run as root, Nix opens the checkout
  # through libgit2, which refuses a repository owned by another user ("not
  # owned by current user"). nrs has no such problem because it reads GitHub.
  home-manager.users.nick.shell-common.aliases.hms =
    lib.mkForce "nixos-rebuild switch --sudo --flake ~/projects/nix-config";

  # The admin machine with the age key, so the only one that edits secrets.
  home-manager.users.nick.imports = [ ../../home/secret.nix ];

  environment.systemPackages = with pkgs; [
    git
    sbctl # Secure Boot keys; see boot.nix
    pciutils # lspci, for the PRIME bus IDs in graphics.nix
    efibootmgr # the boot order beside Windows; see docs/laptop.md
  ];
}
