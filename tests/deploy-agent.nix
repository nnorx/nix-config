# The Pis' deploy login, end to end: the forced command over ssh, each verb's
# request reaching root through its path unit, and the refusals. And the
# upgrade's fetch of the flake, with the host's own key
# (modules/nix-config-key.nix).
#
# `nix build .#checks.x86_64-linux.deploy-agent`. It needs KVM, which forge's
# daemon has; CI's vm-tests job runs it on pull requests.
#
# `github` stands in for GitHub: an sshd answering for github.com, with
# git-shell and the repo, and a host key the machine pins in place of
# GitHub's. nixos-upgrade.service is a stand-in too: it fetches the flake as
# root in the real unit's environment, as nixos-rebuild would, and builds
# nothing. Files under /run/test steer it: `fail` makes it fail, `slow` keeps
# it running until `slow` is removed. The reboot itself is not exercised, since
# the driver would see the VM go; its refusal during an upgrade is.
{ }:
let
  sshKeys = pkgs: import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
in
{
  name = "deploy-agent";

  nodes.github =
    { pkgs, ... }:
    {
      services.openssh.enable = true;
      environment.etc."ssh/ssh_host_ed25519_key" = {
        source = (sshKeys pkgs).snakeOilEd25519PrivateKey;
        mode = "0600";
      };
      users.users.git = {
        isNormalUser = true;
        shell = "${pkgs.git}/bin/git-shell";
      };
      environment.systemPackages = [ pkgs.git ];
    };

  nodes.machine =
    {
      lib,
      pkgs,
      config,
      nodes,
      ...
    }:
    let
      keys = sshKeys pkgs;
    in
    {
      _module.args.deployPubKeys = [ keys.snakeOilPublicKey ];

      imports = [
        ../modules/deploy-agent.nix
        ../modules/host-status.nix
        ../modules/nix-config-key.nix
      ];

      networking.hosts.${nodes.github.networking.primaryIPAddress} = [ "github.com" ];
      nixConfigKey.knownHosts = "github.com ${keys.snakeOilEd25519PublicKey}";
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

  testScript = ''
    import json
    import shlex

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

    def as_git(cmd):
        """Runs `cmd` on the stand-in GitHub as its git user, from its home."""
        return github.succeed("cd /home/git && runuser -u git -- env HOME=/home/git sh -ec " + shlex.quote(cmd))

    def commit(message):
        """Commits to main on the stand-in and returns the commit's id."""
        as_git(
            f"cd work && echo {shlex.quote(message)} >>notes && git add -A"
            f" && git -c user.name=test -c user.email=test@example.invalid commit -qm {shlex.quote(message)}"
            " && git push -q origin main"
        )
        return as_git("git -C work rev-parse HEAD").strip()

    def fetched():
        """The revision the last upgrade fetched."""
        return json.loads(machine.succeed("cat /run/test/fetched"))["locked"]["rev"]

    start_all()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("sshd.service")
    github.wait_for_unit("sshd.service")

    # Where the URL's path points: an ssh:// URL names it from the root.
    github.succeed("install -d -o git /nnorx")
    as_git(
        "git init -q --bare -b main /nnorx/nix-config.git"
        " && git init -q -b main work"
        " && git -C work remote add origin /nnorx/nix-config.git"
        " && echo '{ outputs = _: { }; }' >work/flake.nix"
        " && mkdir -m 0700 .ssh"
    )
    first = commit("first")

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

    # Nick's part: the public half goes on the repo as a deploy key.
    as_git(f"echo {shlex.quote(pub)} >.ssh/authorized_keys")

    with subtest("with the key on the repo, the upgrade fetches main over ssh"):
        agent("upgrade")
        assert fetched() == first

    with subtest("each upgrade fetches main's head, however recent"):
        second = commit("second")
        agent("upgrade")
        assert fetched() == second

    with subtest("a server with another host key is refused"):
        github.succeed(
            "mv /etc/ssh/ssh_host_ed25519_key /root/pinned"
            " && ssh-keygen -q -t ed25519 -N ''' -f /etc/ssh/ssh_host_ed25519_key"
            " && systemctl restart sshd"
        )
        out = agent("upgrade", code=1)
        assert "Host key verification failed" in out, out
        # Not a nixos-rebuild of the clone nix already has.
        assert "stand-in upgrade running" not in out, out
        github.succeed("mv /root/pinned /etc/ssh/ssh_host_ed25519_key && systemctl restart sshd")

    with subtest("a key taken off the repo fails the upgrade, clone or not"):
        as_git("mv .ssh/authorized_keys .ssh/withdrawn")
        out = agent("upgrade", code=1)
        assert "Permission denied (publickey" in out, out
        assert "stand-in upgrade running" not in out, out
        as_git("mv .ssh/withdrawn .ssh/authorized_keys")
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
