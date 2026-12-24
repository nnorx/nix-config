# The Pis' deploy login, end to end: the forced command over ssh, each verb's
# request reaching root through its path unit, and the refusals. And the
# upgrade's fetch of the flake, with the host's own key
# (modules/nix-config-key.nix).
#
# `nix build .#checks.x86_64-linux.deploy-agent`. It needs KVM, which forge's
# daemon has; CI's vm-tests job runs it on pull requests.
#
# `github` stands in for GitHub (./lib/github-stand-in.nix).
# nixos-upgrade.service is a stand-in too: it fetches the flake as root in the
# real unit's environment, as nixos-rebuild would, and builds nothing. Files
# under /run/test steer it: `fail` makes it fail, `slow` keeps it running until
# `slow` is removed. The reboot itself is not exercised, since the driver would
# see the VM go; its refusal during an upgrade is.
{ }:
let
  github = import ./lib/github-stand-in.nix;
in
{
  name = "deploy-agent";

  nodes.github = github.node;

  nodes.machine =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    let
      keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
    in
    {
      _module.args.deployPubKeys = [ keys.snakeOilPublicKey ];

      imports = [
        ../modules/deploy-agent.nix
        ../modules/upgrade-retry.nix
        ../modules/host-status.nix
        github.client
      ];

      nix.settings.experimental-features = [
        "nix-command"
        "flakes"
      ];

      # As on the Pis, where an account nothing gives a password is locked.
      users.mutableUsers = false;

      services.openssh.enable = true;
      security.sudo.execWheelOnly = true;

      # The real unit's settings, the timer and the module's hold condition
      # among them, with a stand-in script. The timer never fires.
      system.autoUpgrade = {
        enable = true;
        dates = "2099-01-01";
      };
      systemd.services.nixos-upgrade.script = lib.mkForce ''
        echo "stand-in upgrade running"
        nix flake metadata --refresh --json ${lib.escapeShellArg config.system.autoUpgrade.flake} >/run/test/fetched
        while [ -e /run/test/slow ]; do sleep 1; done
        if [ -e /run/test/fail ]; then
          echo "stand-in upgrade failed on purpose"
          exit 1
        fi
        date +%s%N >> /run/test/upgrades
      '';
      systemd.tmpfiles.rules = [ "d /run/test 0755 root root -" ];

      environment.etc."deploy-key" = {
        source = keys.snakeOilPrivateKey;
        mode = "0600";
      };
    };

  testScript = { nodes, ... }: ''
    import json

    ${github.script}

    def agent(verb, code=0):
        """Runs `verb` on the deploy login and returns its output."""
        cmd = (
            "ssh -T -i /etc/deploy-key -o StrictHostKeyChecking=no "
            f"-o BatchMode=yes deploy@localhost {shlex.quote(verb)} </dev/null 2>&1"
        )
        status, out = machine.execute(cmd)
        assert status == code, f"{verb!r}: exit {status}, wanted {code}:\n{out}"
        return out

    def upgrades():
        status, out = machine.execute("wc -l < /run/test/upgrades")
        return int(out) if status == 0 else 0

    def fetched():
        """The revision the last upgrade fetched."""
        return json.loads(machine.succeed("cat /run/test/fetched"))["locked"]["rev"]

    start_all()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("sshd.service")

    first = start_github()

    # A test VM boots its system without a profile. Give it one that matches,
    # so `staged` has the two sides the Pis do.
    machine.succeed("mkdir -p /nix/var/nix/profiles && ln -sfn \"$(readlink -f /run/booted-system)\" /nix/var/nix/profiles/system")

    with subtest("the login runs deploy-agent and nothing else"):
        assert "usage:" in agent("id", code=64)
        assert "usage:" in agent("bash -c id", code=64)
        assert "usage:" in agent("", code=64)

    with subtest("status"):
        out = agent("status")
        for line in ["staged\tno", "hold\tno", "upgrade\t"]:
            assert line in out, f"no {line!r} in:\n{out}"

    with subtest("a new kernel in the profile reads as staged"):
        machine.succeed(
            "mkdir /tmp/next && cp -a /run/booted-system/. /tmp/next/"
            " && ln -sfn /dev/null /tmp/next/kernel"
            " && ln -sfn /tmp/next /nix/var/nix/profiles/system"
        )
        assert "staged\tyes" in agent("status")
        machine.succeed("ln -sfn \"$(readlink -f /run/booted-system)\" /nix/var/nix/profiles/system")

    key = "/var/lib/nix-config-key/id_ed25519"

    with subtest("activation made the fetch key, root's alone, its public half anyone's"):
        assert machine.succeed(f"stat -c %U:%a {key}").strip() == "root:600"
        machine.fail(f"su -s /bin/sh deploy -c 'cat {key}'")
        pub = machine.succeed(f"su -s /bin/sh deploy -c 'cat {key}.pub'").strip()
        assert pub.startswith("ssh-ed25519 "), pub
        out = agent("status")
        assert f"flake-key\t{pub}\n" in out, f"no flake-key line in:\n{out}"

    with subtest("activation keeps the key it made"):
        machine.succeed("/run/current-system/activate")
        assert machine.succeed(f"cat {key}.pub").strip() == pub

    with subtest("with the key withheld, the upgrade cannot fetch"):
        out = agent("upgrade", code=1)
        assert "Permission denied (publickey" in out, out

    add_deploy_key(pub)

    with subtest("with the key on the repo, the upgrade fetches main over ssh"):
        agent("upgrade")
        assert fetched() == first

    with subtest("each upgrade fetches main's head, however recent"):
        second = commit("second")
        agent("upgrade")
        assert fetched() == second

    with subtest("root fetches an earlier commit of main by its id, as fleet-deploy has a server do"):
        flake = "${nodes.machine.system.autoUpgrade.flake}"
        out = machine.succeed(f"nix flake metadata --refresh --json '{flake}&rev={first}'")
        assert json.loads(out)["locked"]["rev"] == first, out

    with subtest("a server with another host key is refused"):
        with another_host_key():
            out = agent("upgrade", code=1)
        assert "Host key verification failed" in out, out
        # Not a nixos-rebuild of the clone nix already has.
        assert "stand-in upgrade running" not in out, out

    with subtest("a key taken off the repo fails the upgrade, clone or not"):
        with key_withdrawn():
            out = agent("upgrade", code=1)
        assert "Permission denied (publickey" in out, out
        assert "stand-in upgrade running" not in out, out
        agent("upgrade")

    with subtest("upgrade starts the unit and waits for it"):
        before = upgrades()
        agent("upgrade")
        assert upgrades() == before + 1

    with subtest("a failed upgrade fails, with its journal"):
        machine.succeed("touch /run/test/fail")
        out = agent("upgrade", code=1)
        assert "stand-in upgrade failed on purpose" in out, out
        machine.succeed("rm /run/test/fail")

    with subtest("the retry runs a failed upgrade again, and only a failed one"):
        machine.succeed("systemctl is-failed --quiet nixos-upgrade.service")
        before = upgrades()

        # Not with the upgrade's timer stopped, which is how a rolled-back Pi
        # is kept off main.
        machine.succeed("systemctl stop nixos-upgrade.timer")
        machine.succeed("systemctl start nixos-upgrade-retry.service")
        machine.succeed("systemctl is-failed --quiet nixos-upgrade.service")
        machine.succeed("systemctl start nixos-upgrade.timer")

        machine.succeed("systemctl start nixos-upgrade-retry.service")
        machine.wait_until_succeeds("systemctl show nixos-upgrade.service -p ActiveState --value | grep -qx inactive")
        assert upgrades() == before + 1
        machine.succeed("systemctl start nixos-upgrade-retry.service")
        machine.fail("systemctl is-failed --quiet nixos-upgrade-retry.service")
        machine.succeed("systemctl show nixos-upgrade.service -p ActiveState --value | grep -qx inactive")
        assert upgrades() == before + 1

    with subtest("an upgrade already running is not waited on"):
        machine.succeed("touch /run/test/slow")
        machine.succeed("systemctl start --no-block nixos-upgrade.service")
        machine.wait_until_succeeds("systemctl show nixos-upgrade.service -p ActiveState --value | grep -qx activating")
        agent("upgrade", code=75)

        # Nor is a reboot taken while it runs. The root side refuses, the
        # agent says so, and the refusal is not left as a failed unit.
        assert "not rebooting" in agent("reboot", code=75)
        machine.fail("systemctl is-failed --quiet deploy-agent-reboot.service")

        machine.succeed("rm /run/test/slow")
        machine.wait_until_succeeds("systemctl show nixos-upgrade.service -p ActiveState --value | grep -qx inactive")

    with subtest("a hold stops the upgrade until released"):
        assert "hold\tyes" in agent("hold")
        assert "hold\tyes" in agent("status")
        before = upgrades()

        # The timer's way in is skipped, not failed, and a switch cannot undo
        # it, since it is a file and not a stopped timer.
        machine.succeed("systemctl restart timers.target")
        machine.succeed("systemctl start nixos-upgrade.service")
        machine.fail("systemctl is-failed --quiet nixos-upgrade.service")
        assert upgrades() == before

        # The deploy login's way in refuses, rather than waiting on a run
        # that will not happen.
        assert "held" in agent("upgrade", code=69)
        assert upgrades() == before

        assert "hold\tno" in agent("release")
        agent("upgrade")
        assert upgrades() == before + 1

    with subtest("the deploy user cannot run sudo"):
        # execWheelOnly, not the lack of a sudoers rule: deploy cannot even
        # execute the binary.
        machine.fail("su -s /bin/sh deploy -c 'test -x /run/wrappers/bin/sudo'")
  '';
}
