# The NAS: a Ryzen desktop tower with no integrated graphics, the system on a
# SATA SSD, and two data drives in a btrfs raid1 array (array.nix). Deployed
# with `fleet-deploy vault`, as gate is.
{
  lib,
  pkgs,
  hostname,
  net,
  ...
}:
{
  imports = [
    ./hardware-configuration.nix
    ./disko.nix
    ./unlock.nix
    ./array.nix
    (import ./offsite.nix { })
    ./immich.nix
    ./navidrome.nix
    ./opencloud.nix
    ./library-journal.nix
    ../../modules/proxy.nix
    ../../modules/deploy-guard.nix
    # The system SSD and the data drives, by kernel names, which can swap
    # between boots: the Drive rules read every drive a host has. A new drive
    # is listed and deployed before its burn-in; one listed but absent fires
    # DriveUnread.
    (import ../../modules/smartctl.nix {
      devices = [
        "/dev/sda"
        "/dev/sdb"
        "/dev/sdc"
      ];
    })
  ];

  # The Python openexr binding, which Immich's machine learning reaches
  # through the JPEG XL plugin, pins its build tools exactly, and nixos-26.11
  # relaxes the pin too little to build. This is the fix nixpkgs' master
  # branch carries, until the release does; evaluation stops once it does.
  # Here rather than in immich.nix, which the VM tests import with a
  # read-only package set.
  nixpkgs.overlays = [
    (_: prev: {
      pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
        (_: py: {
          openexr =
            assert lib.assertMsg (!lib.hasInfix "sed -i" (py.openexr.postPatch or "")) ''
              nixpkgs builds the Python openexr binding itself now: remove this
              overlay from hosts/vault/default.nix.
            '';
            py.openexr.overridePythonAttrs {
              postPatch = ''
                sed -i 's/==[^"]*"/"/g' pyproject.toml
              '';
            };
        })
      ];
    })
  ];

  # The fleet's resolvers, as every client uses. Unlocking needs no DNS:
  # Tang's URLs are addresses.
  networking.nameservers = map (h: net.hosts.${h}.ip) net.resolvers;

  # The nightly snapshots, which the offsite drives copy.
  fleetAlerts.failure = [ "btrbk" ];

  system.stateVersion = "26.05";
  home-manager.users.${hostname}.home.stateVersion = "26.05";

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.systemd-boot.configurationLimit = 10;

  hardware.cpu.amd.updateMicrocode = true;

  # A console card needs no driver: the firmware's framebuffer shows the
  # prompt, and the open driver cannot lower its clocks.
  boot.blacklistedKernelModules = [ "nouveau" ];

  zramSwap.enable = true;

  environment.systemPackages = with pkgs; [
    clevis # binding the system disk to Tang, and renewing it
    smartmontools
    e2fsprogs # badblocks, for a new drive's write-and-read pass
    pciutils
  ];
}
