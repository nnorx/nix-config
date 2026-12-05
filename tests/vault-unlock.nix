# vault's system disk unlocking in the initrd (hosts/vault/unlock.nix)
# through Tang on core5 and lifeline (modules/tang.nix), with a binding of
# threshold one: either server unlocks it; with neither, the console prompt
# waits, and a server arriving later still unlocks it; the passphrase works
# throughout. A daily check says per server whether the binding still matches.
#
# The disk is a second image, formatted and bound in a first boot, then made
# the root of a specialisation that every later boot starts.
{ net }:
let
  seg = net.segments;
  port = toString net.ports.tang;
  url = h: "http://${net.hosts.${h}.ip}:${port}";
  binding = builtins.toFile "binding.json" (
    builtins.toJSON {
      t = 1;
      pins.tang = map (h: { url = url h; }) [
        "core5"
        "lifeline"
      ];
    }
  );

  wire = 1;
  onServers = iface: ip: {
    virtualisation.interfaces.${iface}.vlan = wire;
    networking = {
      useDHCP = false;
      interfaces.${iface}.ipv4.addresses = [
        {
          address = ip;
          inherit (seg.servers) prefixLength;
        }
      ];
    };
  };

  tang = hostname: {
    _module.args.hostname = hostname;
    imports = [
      (onServers "end0" net.hosts.${hostname}.ip)
      ../modules/tang.nix
    ];
  };
in
{
  name = "vault-unlock";

  node.specialArgs = { inherit net; };

  nodes = {
    core5 = tang "core5";
    lifeline = tang "lifeline";

    vault =
      { lib, pkgs, ... }:
      {
        _module.args.hostname = "vault";
        imports = [
          (onServers net.hosts.vault.iface net.hosts.vault.ip)
          ../hosts/vault/unlock.nix
        ];

        virtualisation = {
          emptyDiskImages = [ 512 ];
          useBootLoader = true;
          useEFIBoot = true;
          # The init on the encrypted root comes from the host's store.
          mountHostNixStore = true;
        };
        boot.loader.systemd-boot.enable = true;
        environment.systemPackages = [
          pkgs.clevis
          pkgs.cryptsetup
        ];

        specialisation.boot-luks.configuration = {
          boot.initrd.luks.devices = lib.mkVMOverride { cryptroot.device = "/dev/vdb"; };
          virtualisation.rootDevice = "/dev/mapper/cryptroot";
        };
      };
  };

  testScript =
    { nodes, ... }:
    let
      boot-luks = nodes.vault.specialisation.boot-luks.configuration.system.build.toplevel;
    in
    ''
      prompt = "Please enter passphrase for disk cryptroot"

      def boot():
          vault.start()
          vault.wait_for_console_text(prompt)

      def unlocked():
          vault.wait_for_unit("multi-user.target")
          assert "/dev/mapper/cryptroot on / " in vault.succeed("mount")
          vault.crash()

      def tang(machine, up):
          machine.succeed(f"systemctl {'start' if up else 'stop'} tangd.socket")

      start_all()
      for machine in (core5, lifeline):
          machine.wait_for_unit("tangd.socket")
      vault.wait_for_unit("multi-user.target")

      with subtest("format the disk and bind it to both servers"):
          vault.succeed(
              "echo -n supersecret | cryptsetup luksFormat -q --iter-time=1 /dev/vdb -",
              "echo -n supersecret | cryptsetup luksOpen /dev/vdb cryptroot -",
              "mkfs.ext4 -q /dev/mapper/cryptroot",
              "cryptsetup close cryptroot",
              # -y trusts the servers' keys unseen, which only a test may do.
              "echo -n supersecret | clevis luks bind -y -k - -d /dev/vdb sss \"$(cat ${binding})\"",
              "${boot-luks}/bin/switch-to-configuration boot",
              # The builder defaults to the generation, not its specialisation.
              "sed -i \"s/^default .*/default $(basename /boot/loader/entries/*-specialisation-boot-luks.conf)/\" /boot/loader/loader.conf",
              "sync",
          )
          vault.crash()

      for name, down in (("both answer", []), ("core5 alone", [lifeline]), ("lifeline alone", [core5])):
          with subtest(f"{name}: unlocks"):
              for machine in down:
                  tang(machine, False)
              boot()
              unlocked()
              for machine in down:
                  tang(machine, True)

      with subtest("neither answers: the prompt waits, and core5 arriving unlocks"):
          tang(core5, False)
          tang(lifeline, False)
          boot()
          tang(core5, True)
          unlocked()

      with subtest("neither answers: the passphrase unlocks"):
          tang(core5, False)
          boot()
          vault.send_console("supersecret\n")
          unlocked()

      def binding():
          vault.succeed("systemctl start fleet-tang-binding.service")
          return vault.succeed("cat /run/fleet-metrics/tang.prom")

      with subtest("the binding, per server: current, stale after new keys, unanswered"):
          tang(core5, True)
          tang(lifeline, True)
          boot()
          vault.wait_for_unit("multi-user.target")
          s = binding()
          for server in ("core5", "lifeline"):
              assert f'fleet_tang_binding_current{{server="{server}"}} 1' in s, s
          # As a reinstall would: tangd makes new keys at the next request.
          lifeline.succeed("rm /var/lib/private/tang/*.jwk")
          s = binding()
          assert 'fleet_tang_binding_current{server="lifeline"} 0' in s, s
          assert 'fleet_tang_binding_current{server="core5"} 1' in s, s
          tang(core5, False)
          s = binding()
          assert 'fleet_tang_binding_answered{server="core5"} 0' in s, s
          assert 'fleet_tang_binding_current{server="core5"}' not in s, s
    '';
}
