# The diag login, from a client over ssh as fleet-ssh reaches it:
# host-status in full, no sudo, the journal group and not wheel, no pty, keys
# only from the declared lists, and the host's own user still let in beside it.
# Then what diag reaches, in both firewalls' forms: services on loopback, but
# not the alerting, probe and store ports there, and not another host, while the
# host's own user reaches all of it.
#
# `nix build .#checks.x86_64-linux.diag-login`. It needs KVM, which forge's
# daemon has; CI's vm-tests job runs it on pull requests.
#
# The servers take modules/ssh.nix and modules/diag-login.nix as every fleet
# host does, with stand-in keys, so AllowUsers is the merged list the hosts
# get. `server` has the Pis' iptables firewall and `router` gate's nftables.
# nixos-upgrade.service is a stand-in, as in tests/deploy-agent.nix, run once
# so host-status has an upgrade in the journal to report. Stand-in HTTP
# listeners sit on each server's loopback, at VictoriaMetrics' port (vmauth's
# on core5), the three alerting ports, the blackbox exporter's and the metrics
# and log stores' own, and on the client at VictoriaMetrics' port, so a
# connection the rule did not refuse would succeed.
{ net }:
let
  user = "server";

  # What the stand-ins listen on: one port diag may query, and some it may
  # not, from the list modules/diag-login.nix refuses, OpenCloud's range
  # by its ends, and the proxies' 443.
  queryPort = net.ports.victoriaMetrics;
  refusedPorts = [
    net.ports.alertmanager
    net.ports.vmalert
    net.ports.vmalertLogs
    net.ports.blackboxExporter
    net.ports.victoriaMetricsStore
    net.ports.victoriaLogs
    net.ports.opencloudInternal
    (net.ports.opencloudInternal + 99)
    443
  ];

  # An HTTP server on every address, IPv4 and IPv6, at `port`.
  listener = pkgs: port: {
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 -m http.server --bind :: ${toString port}";
      WorkingDirectory = "/var/empty";
      DynamicUser = true;
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
    };
  };

  fleetServer =
    hostname: nftables:
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
    in
    {
      _module.args = {
        inherit net hostname;
        sshPubKeys = [ keys.snakeOilPublicKey ];
        diagPubKeys = [ keys.snakeOilEd25519PublicKey ];
      };

      imports = [
        ../modules/ssh.nix
        ../modules/diag-login.nix
        ../modules/host-status.nix
        ../modules/kernel-hardening.nix
      ];

      networking.nftables.enable = nftables;

      # A host with no `ip` in lib/net.nix binds its own address, as gate
      # does, and opens the port itself, as modules/firewall.nix would.
      services.openssh.listenAddresses = [ { addr = config.networking.primaryIPAddress; } ];
      networking.firewall.allowedTCPPorts = config.services.openssh.ports;

      # As on the servers: the host's own user in wheel, accounts with no
      # password locked, and sudo for wheel alone (modules/baseline.nix).
      users.mutableUsers = false;
      users.users.${hostname} = {
        isNormalUser = true;
        extraGroups = [ "wheel" ];
      };
      security.sudo.execWheelOnly = true;

      # The refused logins below are the client's own, on purpose. Without
      # this, sshd's penalty for them can refuse the next login, depending on
      # how fast the VM runs them.
      services.openssh.settings.PerSourcePenalties = "no";

      system.autoUpgrade = {
        enable = true;
        dates = "2099-01-01";
      };
      systemd.services = {
        nixos-upgrade.script = lib.mkForce ''
          echo "stand-in upgrade"
        '';
      }
      // lib.listToAttrs (
        map (port: lib.nameValuePair "listener-${toString port}" (listener pkgs port)) (
          [ queryPort ] ++ refusedPorts
        )
      );

      environment.systemPackages = [ pkgs.curl ];
    };
in
{
  name = "diag-login";

  nodes.server = fleetServer user false;
  nodes.router = fleetServer "router" true;

  nodes.client =
    { pkgs, ... }:
    let
      keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
    in
    {
      environment.etc."diag-key" = {
        source = keys.snakeOilEd25519PrivateKey;
        mode = "0600";
      };
      environment.etc."admin-key" = {
        source = keys.snakeOilPrivateKey;
        mode = "0600";
      };

      # Another host on the servers' network, which diag must not reach.
      systemd.services.listener = listener pkgs queryPort;
      networking.firewall.allowedTCPPorts = [ queryPort ];
    };

  testScript =
    { nodes, ... }:
    let
      # sshd binds this address alone, as on the fleet, and the name `server`
      # resolves to its IPv6 address first.
      address = nodes.server.networking.primaryIPAddress;
      routerAddress = nodes.router.networking.primaryIPAddress;
      client4 = nodes.client.networking.primaryIPAddress;
      client6 = nodes.client.networking.primaryIPv6Address;
      refusedList = builtins.concatStringsSep ", " (map toString refusedPorts);
    in
    ''
      import shlex

      def ssh(key, login, command, code=0, flags="", host="${address}"):
          """Runs `command` on `host` as `login` with `key`, and returns its
          output. `code=None` wants any failure."""
          cmd = (
              f"ssh {flags} -i {key} -o IdentitiesOnly=yes -o IdentityAgent=none "
              "-o StrictHostKeyChecking=no -o BatchMode=yes "
              f"{login}@{host} {shlex.quote(command)} </dev/null 2>&1"
          )
          status, out = client.execute(cmd)
          if code is None:
              assert status != 0, f"{login} {command!r}: succeeded, wanted a failure:\n{out}"
              return out
          assert status == code, f"{login} {command!r}: exit {status}, wanted {code}:\n{out}"
          return out

      def diag(command, code=0, flags="", host="${address}"):
          return ssh("/etc/diag-key", "diag", command, code, flags, host)

      start_all()
      for machine in (server, router):
          machine.wait_for_unit("sshd.service")
          for port in [${toString queryPort}, ${refusedList}]:
              machine.wait_for_open_port(port, "127.0.0.1")
      client.wait_for_unit("network.target")
      client.wait_for_open_port(${toString queryPort})
      for host in ("${address}", "${routerAddress}"):
          client.wait_until_succeeds(f"ssh-keyscan {host} | grep -q ssh-ed25519", timeout=60)

      server.succeed("systemctl start nixos-upgrade.service")

      with subtest("host-status as diag prints every field"):
          out = diag("host-status")
          for key in ["revision", "root", "failed"]:
              assert f"\n{key}\t" in f"\n{out}", f"no {key} line in:\n{out}"
          # From the journal, which diag reads through systemd-journal.
          assert "\nupgrade\tsuccess " in out, f"no successful upgrade in:\n{out}"

      with subtest("diag is in systemd-journal and not in wheel"):
          groups = diag("id -nG").split()
          assert "systemd-journal" in groups, groups
          assert "wheel" not in groups, groups

      with subtest("diag has no sudo"):
          # execWheelOnly: diag cannot even execute the binary.
          diag("test -x /run/wrappers/bin/sudo", code=1)
          diag("sudo -n true", code=None)

      with subtest("restrict: every key, and no forwarding"):
          keys = server.succeed("grep . /etc/ssh/authorized_keys.d/diag").splitlines()
          assert keys and all(k.startswith("restrict ") for k in keys), keys
          # sshd allows forwarding by default, so this refusal is restrict's.
          out = diag("true", code=255, flags="-o ExitOnForwardFailure=yes -R 0:localhost:1")
          assert "forwarding failed" in out, out

      with subtest("sshd reads keys only from the declared lists"):
          files = server.succeed("sshd -T -f /etc/ssh/sshd_config | grep -i '^authorizedkeysfile'")
          assert files.split()[1:] == ["/etc/ssh/authorized_keys.d/%u"], files

      with subtest("a key in diag's own authorized_keys is refused"):
          client.succeed("ssh-keygen -q -t ed25519 -N ''' -f /root/planted")
          planted = client.succeed("cat /root/planted.pub").strip()
          server.succeed(
              "install -d -m 700 -o diag -g users /home/diag/.ssh"
              f" && echo {shlex.quote(planted)} > /home/diag/.ssh/authorized_keys"
              " && chown diag:users /home/diag/.ssh/authorized_keys"
              " && chmod 600 /home/diag/.ssh/authorized_keys"
          )
          out = ssh("/root/planted", "diag", "true", code=255)
          assert "Permission denied" in out, out

      with subtest("the host's own user still logs in with its key"):
          assert ssh("/etc/admin-key", "${user}", "id -un").strip() == "${user}"

      with subtest("each key opens only its own login"):
          ssh("/etc/diag-key", "${user}", "true", code=255)
          ssh("/etc/admin-key", "diag", "true", code=255)

      with subtest("diag's processes end with its login, the host user's do not"):
          background = "nohup sleep 600 >/dev/null 2>&1 </dev/null &"
          diag(background)
          ssh("/etc/admin-key", "${user}", background)
          server.wait_until_fails("pgrep -u diag -x sleep", timeout=30)
          server.succeed("pgrep -u ${user} -x sleep")

      with subtest("only wheel uses the nix daemon"):
          query = "nix-store --query --hash /run/current-system"
          diag(query, code=None)
          # The client sees only a reset connection; the daemon says why.
          server.succeed("journalctl -u nix-daemon --no-pager | grep -q \"user 'diag' is not allowed\"")
          ssh("/etc/admin-key", "${user}", query)

      # What diag reaches, on each firewall. Refused means refused at once:
      # a reset, which curl -v reports as "Connection refused", where a drop
      # would leave it waiting out --max-time.
      curl = "curl -sSv --max-time 10 -o /dev/null "
      loopback = ["http://127.0.0.1:{}/", "http://[::1]:{}/"]
      remote = ["http://${client4}:${toString queryPort}/", "http://[${client6}]:${toString queryPort}/"]
      refused = [u.format(p) for u in loopback for p in [${refusedList}]]

      for name, host, login in (("server", "${address}", "${user}"), ("router", "${routerAddress}", "router")):
          def own(command, code=0):
              return ssh("/etc/admin-key", login, command, code, host=host)

          with subtest(f"{name}: diag queries a service on loopback"):
              for url in loopback:
                  diag(curl + url.format(${toString queryPort}), host=host)

          with subtest(f"{name}: diag is refused the alerting, probe and store ports on loopback"):
              # The host's own address is on loopback too, where its proxy listens.
              for url in refused + [f"http://{host}:443/"]:
                  out = diag(curl + url, code=7, host=host)
                  assert "Connection refused" in out, out

          with subtest(f"{name}: diag is refused another host"):
              for url in remote:
                  out = diag(curl + url, code=7, host=host)
                  assert "Connection refused" in out, out
              for address in ("${client4}", "${client6}"):
                  diag(f"ping -c 1 -W 5 {address}", code=None, host=host)

          with subtest(f"{name}: the host's own user reaches all of it"):
              for url in [u.format(${toString queryPort}) for u in loopback] + refused + remote:
                  own(curl + url)
              for address in ("${client4}", "${client6}"):
                  own(f"ping -c 1 -W 5 {address}")
    '';
}
