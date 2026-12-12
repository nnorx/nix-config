# Journals into VictoriaLogs on the collector (modules/logs.nix,
# modules/journal-upload.nix): a `logger` line on core4, on gate's servers
# address and on core5 itself is found in the store; a line written before an
# upload's first start is not sent; a unit in gate's Kea namespace, or in
# vault's library one, stays on its host, out of diag's reach. And a client
# reaches the upload path alone: vmauth refuses select, delete, other
# ingestion and admin paths, and the store's port is closed to it. On
# loopback, delete is off and the admin endpoints take the key, and the query
# vmauth passes reads alone.
#
# `nix build .#checks.x86_64-linux.journal-upload`. It needs KVM, which
# forge's daemon has; CI's vm-tests job runs it on pull requests.
{ net, unstable }:
let
  collector = net.metricsCollector;
  seg = net.segments.servers;
  store = "http://127.0.0.1:${toString net.ports.victoriaLogs}";
  insert = "http://${net.hosts.${collector}.ip}:${toString net.ports.victoriaLogsInsert}";
  query = "http://127.0.0.1:${toString net.ports.victoriaLogsQuery}";

  library = [
    "navidrome"
    "immich-server"
  ];

  # What vmauth answers a path that matches no route.
  refusedStatus = 400;

  node =
    hostname: ip: extra:
    { pkgs, ... }:
    {
      _module.args.hostname = hostname;
      imports = [ ../modules/journal-upload.nix ] ++ extra;
      virtualisation.interfaces.end0.vlan = 1;
      environment.systemPackages = [ pkgs.curl ];
      networking = {
        useDHCP = false;
        interfaces.end0.ipv4.addresses = [
          {
            address = ip;
            inherit (seg) prefixLength;
          }
        ];
      };
    };
in
{
  name = "journal-upload";

  node.specialArgs = { inherit net unstable; };

  nodes = {
    ${collector} = {
      imports = [
        (node collector net.hosts.${collector}.ip [ ../modules/logs.nix ])
      ];
      # The store stops taking lines below `-storage.minFreeDiskSpaceBytes`.
      # The image is sparse, so this costs no space.
      virtualisation.diskSize = 60 * 1024;
    };
    core4 = node "core4" net.hosts.core4.ip [ ];
    gate = {
      imports = [
        (node "gate" seg.gateway [
          ../hosts/gate/kea-journal.nix
          ../modules/diag-login.nix
        ])
      ];
      # diag is read through runuser, so it needs no key.
      _module.args.diagPubKeys = [ ];
      # A stand-in for Kea, in the unit kea-journal.nix gives its namespace.
      systemd.services.kea-dhcp4-server.serviceConfig = {
        Type = "oneshot";
        ExecStart = "/run/current-system/sw/bin/echo journal-upload-test-kea";
      };
    };
    vault = {
      imports = [
        (node "vault" net.hosts.vault.ip [
          ../hosts/vault/library-journal.nix
          ../modules/diag-login.nix
        ])
      ];
      _module.args.diagPubKeys = [ ];
      # Stand-ins for the library's services, in units library-journal.nix
      # gives its namespace.
      systemd.services = builtins.listToAttrs (
        map (unit: {
          name = unit;
          value.serviceConfig = {
            Type = "oneshot";
            ExecStart = "/run/current-system/sw/bin/echo journal-upload-test-${unit}";
          };
        }) library
      );
    };
  };

  testScript = ''
    import shlex

    def select(phrase, base="${store}"):
        query = shlex.quote('query="' + phrase + '"')
        return f"curl -sf {base}/select/logsql/query --data-urlencode {query}"

    def found(phrase):
        """The store's lines holding `phrase`, as JSON lines."""
        return ${collector}.succeed(select(phrase))

    def wait_found(phrase, host):
        hostname = shlex.quote('"_HOSTNAME":"' + host + '"')
        ${collector}.wait_until_succeeds(f"{select(phrase)} | grep -F {hostname}", timeout=120)

    def status(machine, url, method="POST"):
        return int(machine.succeed(
            f"curl -s --path-as-is -o /dev/null -w '%{{http_code}}' -X {method} {shlex.quote(url)}"
        ))

    library = ${builtins.toJSON library}

    def closed_to_others(machine, directory):
        assert machine.succeed(f"stat -c %a {directory}").strip() == "700"
        # Every entry but the owner's, as the mask leaves it.
        for line in machine.succeed(f"getfacl -pc {directory}").splitlines():
            entry, _, effective = line.partition("#effective:")
            entry = entry.strip()
            perms = effective.strip() or entry.split(":")[-1]
            if entry and not entry.startswith(("user::", "mask::", "default:")):
                assert perms == "---", f"{line} reaches the directory"

    start_all()
    ${collector}.wait_for_unit("victorialogs.service")
    ${collector}.wait_for_unit("vmauth-logs.service")
    ${collector}.wait_for_unit("vmauth-logs-query.service")
    ${collector}.wait_for_open_port(${toString net.ports.victoriaLogsQuery}, "127.0.0.1")
    # From a source: vmauth-logs refuses core5's own address.
    core4.wait_until_succeeds("curl -s -o /dev/null --max-time 2 ${insert}/", timeout=60)

    with subtest("each host's logger line is found on the collector"):
        for name, machine in [("${collector}", ${collector}), ("core4", core4), ("gate", gate), ("vault", vault)]:
            machine.wait_for_unit("systemd-journal-upload.service", timeout=300)
            machine.succeed(f"logger journal-upload-test-{name}")
            wait_found(f"journal-upload-test-{name}", name)

    with subtest("a unit in gate's Kea namespace stays on gate"):
        gate.succeed("systemctl start kea-dhcp4-server")
        gate.wait_until_succeeds("journalctl --namespace=kea -u kea-dhcp4-server | grep -q journal-upload-test-kea", timeout=30)
        gate.succeed("logger journal-upload-test-after-kea")
        wait_found("journal-upload-test-after-kea", "gate")
        assert "journal-upload-test-kea" not in found("journal-upload-test-kea"), "Kea's namespace was uploaded"

    with subtest("Kea's namespace is root's alone"):
        kea = "journalctl --namespace=kea -u kea-dhcp4-server -o cat"
        directory = "/var/log/journal/$(cat /etc/machine-id).kea"

        def closed(lines):
            gate.wait_until_succeeds(f"[ $({kea} | grep -c journal-upload-test-kea) -ge {lines} ]", timeout=30)
            out = gate.succeed(f"runuser -u diag -- {kea} 2>&1 || true")
            assert "journal-upload-test-kea" not in out, f"diag read Kea's namespace: {out}"
            gate.succeed("runuser -u diag -- journalctl -n 1 -q -o cat | grep -q .")
            closed_to_others(gate, directory)

        # The first boot's directory, which the namespace's journald made.
        closed(1)
        # A directory left open by anything else.
        gate.succeed(f"chmod 2755 {directory}")
        gate.succeed("journalctl --namespace=kea --rotate")
        gate.succeed("systemctl restart systemd-journald@kea")
        gate.succeed("systemctl start kea-dhcp4-server")
        closed(2)

    with subtest("a unit in vault's library namespace stays on vault"):
        for unit in library:
            vault.succeed(f"systemctl start {unit}")
            vault.wait_until_succeeds(f"journalctl --namespace=library -u {unit} | grep -q journal-upload-test-{unit}", timeout=30)
        vault.succeed("logger journal-upload-test-after-library")
        wait_found("journal-upload-test-after-library", "vault")
        for unit in library:
            assert f"journal-upload-test-{unit}" not in found(f"journal-upload-test-{unit}"), f"{unit}'s lines were uploaded"

    with subtest("the library namespace is root's alone"):
        directory = "/var/log/journal/$(cat /etc/machine-id).library"

        def library_closed(lines):
            for unit in library:
                read = f"journalctl --namespace=library -u {unit} -o cat"
                vault.wait_until_succeeds(f"[ $({read} | grep -c journal-upload-test-{unit}) -ge {lines} ]", timeout=30)
                out = vault.succeed(f"runuser -u diag -- {read} 2>&1 || true")
                assert f"journal-upload-test-{unit}" not in out, f"diag read {unit}'s lines: {out}"
                # Nor in the main journal, which diag reads.
                out = vault.succeed(f"runuser -u diag -- journalctl -u {unit} -o cat")
                assert f"journal-upload-test-{unit}" not in out, f"{unit}'s lines in the main journal"
            vault.succeed("runuser -u diag -- journalctl -n 1 -q -o cat | grep -q .")
            closed_to_others(vault, directory)

        library_closed(1)
        vault.succeed(f"chmod 2755 {directory}")
        vault.succeed("journalctl --namespace=library --rotate")
        vault.succeed("systemctl restart systemd-journald@library")
        for unit in library:
            vault.succeed(f"systemctl start {unit}")
        library_closed(2)

    with subtest("an upload's first start sends nothing older than itself"):
        core4.succeed("systemctl stop systemd-journal-upload")
        core4.succeed("rm /var/lib/systemd/journal-upload/state")
        core4.succeed("logger journal-upload-test-history")
        core4.succeed("systemctl start systemd-journal-upload")
        core4.succeed("logger journal-upload-test-fresh")
        wait_found("journal-upload-test-fresh", "core4")
        assert "journal-upload-test-history" not in found("journal-upload-test-history"), "history was uploaded"

    with subtest("core4's upload retries without a link and never enters failed"):
        unit = "systemd-journal-upload"
        # The failed state is momentary even without RestartMode=direct, and
        # `Failed with result` is logged either way, so read the transition.
        core4.succeed("systemd-analyze log-level debug")
        core4.succeed(f"systemctl stop {unit}")
        since = core4.succeed("date +%s").strip()
        core4.send_monitor_command("set_link vlan1 off")
        core4.wait_until_succeeds("grep -qx 0 /sys/class/net/end0/carrier", timeout=10)
        core4.succeed(f"systemctl start --no-block {unit}")
        restarts = int(core4.succeed(f"systemctl show -P NRestarts {unit}"))
        core4.sleep(5)
        core4.send_monitor_command("set_link vlan1 on")
        core4.wait_until_succeeds(f"[ $(systemctl show -P NRestarts {unit}) -gt {restarts} ]", timeout=30)
        core4.wait_for_unit(f"{unit}.service", timeout=60)
        core4.succeed("logger journal-upload-test-relinked")
        wait_found("journal-upload-test-relinked", "core4")
        core4.succeed("systemd-analyze log-level info")
        changes = core4.succeed(f"journalctl -u {unit} --since @{since} -o cat | grep -F 'Changed ' || true")
        assert " -> auto-restart" in changes, changes
        assert " -> failed" not in changes, changes

    with subtest("a client reaches the upload path alone"):
        for path in [
            "/select/logsql/query?query=*",
            "/select/logsql/hits?query=*",
            "/select/vmui/",
            "/delete/run_task?filter=*",
            "/insert/jsonline",
            "/insert/loki/api/v1/push",
            "/insert/elasticsearch/_bulk",
            "/internal/insert",
            "/internal/force_merge",
            "/internal/partition/list",
            "/flags",
            "/metrics",
            # vmauth cleans the path before it matches a route.
            "/insert/journald/upload/../../../select/logsql/query?query=*",
            "/insert/journald/upload/%2e%2e/%2e%2e/%2e%2e/select/logsql/query?query=*",
        ]:
            code = status(core4, f"${insert}{path}")
            assert code == ${toString refusedStatus}, f"{path} through vmauth: {code}"
        core4.fail("curl -s --max-time 5 http://${net.hosts.${collector}.ip}:${toString net.ports.victoriaLogs}/")

    with subtest("on loopback, delete is off and admin endpoints take the key"):
        code = status(${collector}, "${store}/delete/run_task?filter=*")
        assert not 200 <= code < 300, f"delete: {code}"
        assert "journal-upload-test-core4" in found("journal-upload-test-core4")
        key = ${collector}.succeed("cat /run/victorialogs-admin-key").strip()
        for path in ["/internal/force_flush", "/internal/force_merge", "/flags", "/debug/pprof/cmdline"]:
            assert status(${collector}, f"${store}{path}") == 401, f"{path} without the key"
            code = status(${collector}, f"${store}{path}?authKey={key}")
            assert 200 <= code < 300, f"{path} with the key: {code}"

    with subtest("the query vmauth passes reads alone"):
        out = ${collector}.succeed(select("journal-upload-test-core4", "${query}"))
        assert "journal-upload-test-core4" in out, out
        assert status(${collector}, "${query}/select/vmui/", "GET") == 200
        for method, path in [
            ("POST", "/insert/jsonline"),
            ("POST", "/insert/journald/upload"),
            ("GET", "/delete/run_task?filter=*"),
            ("GET", "/internal/force_merge"),
            ("GET", "/flags"),
            ("POST", "/select/logsql/../../insert/jsonline"),
        ]:
            code = status(${collector}, f"${query}{path}", method)
            assert code == ${toString refusedStatus}, f"{method} {path} through the query vmauth: {code}"
  '';
}
