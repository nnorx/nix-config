# The security alerts in modules/log-alert-rules.nix, end to end in VMs: core4
# writes each event's journal line itself, a refused sudo password, a fail2ban
# ban and SSH logins as its own user, its upload carries the line to
# VictoriaLogs on core5, and vmalert-logs raises the alert in Alertmanager,
# routed to the receiver of its priority. A login from an admin machine, on
# trusted or the tunnel, is HostUserLogin and waits its batch; one from
# elsewhere is HostUserLoginUnknownSource and pushes at once. A login as diag
# raises nothing, nor does fail2ban restoring a ban at start. A line under a
# name the fleet lacks is JournalUnknownHost alone, and nothing pushed carries
# that name or an address. JournalSilent's query names core4 while its upload
# is stopped, and no host while both upload.
#
# `nix build .#checks.x86_64-linux.log-alerts`. It needs KVM, which forge's
# daemon has; CI's vm-tests job runs it on pull requests.
#
# core4 takes modules/ssh.nix, modules/diag-login.nix and modules/fail2ban.nix
# as every server does, with nixpkgs' stand-in keys. Alertmanager is the real
# one, asked through its API, and pushes to a stub on core5 that writes down
# each request; tests/alerting.nix follows a push out of the house. sops-nix is
# a stand-in, as there. core5 also holds the login sources' addresses, which
# core4 reaches on its link.
{ net, unstable }:
let
  collector = net.metricsCollector;
  seg = net.segments.servers;
  core4Ip = net.hosts.core4.ip;
  store = "http://127.0.0.1:${toString net.ports.victoriaLogs}";
  alertmanager = "http://127.0.0.1:${toString net.ports.alertmanager}";
  pushLog = "/var/lib/ntfy-stub/requests.jsonl";

  # forge's addresses, at home and away, and another device's on trusted.
  adminIp = net.devices.forge.ip;
  adminVpnIp = net.segments.vpn.peers.forge;
  otherIp = net.segments.trusted.pool.first;
  sources =
    map
      (address: {
        inherit address;
        prefixLength = 32;
      })
      [
        adminIp
        adminVpnIp
        otherIp
      ];

  # A name no host has.
  stranger = "stranger";

  # Each rule's query, to run against the store directly.
  exprs = builtins.listToAttrs (
    map (r: {
      name = r.alert;
      value = r.expr;
    }) (builtins.concatMap (g: g.rules) (import ../modules/log-alert-rules.nix { inherit net; }).groups)
  );

  # JournalSilent's query over a minute, as 30 is too long to wait here.
  silent = builtins.replaceStrings [ "_time:30m" ] [ "_time:1m" ] exprs.JournalSilent;

  # A banned address from TEST-NET-1, which no test machine holds.
  banned = "192.0.2.10";

  sopsStub =
    { lib, pkgs, ... }:
    {
      options.sops = {
        secrets = lib.mkOption {
          type = lib.types.attrsOf lib.types.attrs;
          default = { };
        };
        placeholder = lib.mkOption { type = lib.types.attrsOf lib.types.str; };
        templates = lib.mkOption {
          default = { };
          type = lib.types.attrsOf (
            lib.types.submodule (
              { name, config, ... }:
              {
                options.content = lib.mkOption { type = lib.types.str; };
                options.restartUnits = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                };
                options.path = lib.mkOption {
                  type = lib.types.str;
                  default = toString (pkgs.writeText name config.content);
                };
              }
            )
          );
        };
      };
      config.sops.placeholder = {
        ntfy-url = "http://127.0.0.1/test-topic";
        healthchecks-ping-key = "test-ping-key";
      };
    };

  onServers = ip: {
    virtualisation.interfaces.end0.vlan = 1;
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
  name = "log-alerts";

  node.specialArgs = { inherit net unstable; };

  nodes = {
    ${collector} =
      { lib, pkgs, ... }:
      let
        keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
      in
      {
        _module.args.hostname = collector;
        imports = [
          sopsStub
          (onServers net.hosts.${collector}.ip)
          ../modules/alerting.nix
          ../modules/logs.nix
          ../modules/journal-upload.nix
        ];
        networking.interfaces.end0.ipv4.addresses = sources;

        # ntfy.sh, as a stub that writes down each push.
        systemd.services.ntfy-stub = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            StateDirectory = "ntfy-stub";
            ExecStart = pkgs.writeScript "ntfy-stub" ''
              #!${pkgs.python3.interpreter}
              import json
              from http.server import BaseHTTPRequestHandler, HTTPServer
              from urllib.parse import parse_qs, urlsplit


              class Handler(BaseHTTPRequestHandler):
                  def do_POST(self):
                      body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                      record = {"query": parse_qs(urlsplit(self.path).query), "body": json.loads(body)}
                      with open("${pushLog}", "a") as log:
                          log.write(json.dumps(record) + "\n")
                      self.send_response(200)
                      self.end_headers()


              HTTPServer(("127.0.0.1", 80), Handler).serve_forever()
            '';
          };
        };

        services.victoriametrics = {
          enable = true;
          listenAddress = "127.0.0.1:${toString net.ports.victoriaMetricsStore}";
        };
        # As tests/alerting.nix: nothing upgrades here, nor asks GitHub.
        system.autoUpgrade.flake = "github:nnorx/nix-config";
        systemd.timers.fleet-main-revision.wantedBy = lib.mkForce [ ];

        # The store stops taking lines below `-storage.minFreeDiskSpaceBytes`.
        # The image is sparse, so this costs no space.
        virtualisation.diskSize = 60 * 1024;

        environment.systemPackages = [ pkgs.curl ];
        environment.etc."admin-key" = {
          source = keys.snakeOilPrivateKey;
          mode = "0600";
        };
        environment.etc."diag-key" = {
          source = keys.snakeOilEd25519PrivateKey;
          mode = "0600";
        };
      };

    core4 =
      { pkgs, ... }:
      let
        keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
      in
      {
        _module.args = {
          hostname = "core4";
          sshPubKeys = [ keys.snakeOilPublicKey ];
          diagPubKeys = [ keys.snakeOilEd25519PublicKey ];
        };
        imports = [
          (onServers core4Ip)
          ../modules/ssh.nix
          ../modules/diag-login.nix
          ../modules/fail2ban.nix
          ../modules/journal-upload.nix
        ];
        # modules/firewall.nix's, for this one interface.
        networking.firewall.interfaces.end0.allowedTCPPorts = [ 22 ];
        networking.interfaces.end0.ipv4.routes = sources;

        # As on the servers (modules/baseline.nix, hosts/common), with a
        # stand-in password.
        users.mutableUsers = false;
        users.users.core4 = {
          isNormalUser = true;
          extraGroups = [ "wheel" ];
          password = "stand-in";
        };
        security.sudo = {
          execWheelOnly = true;
          wheelNeedsPassword = true;
        };
      };
  };

  testScript = ''
    import json
    import shlex
    import time

    collector = ${collector}

    def curl(*args):
        return collector.succeed("curl -sf " + " ".join(shlex.quote(a) for a in args))

    def run(expr):
        out = curl("${store}/select/logsql/stats_query", "--data-urlencode", "query=" + expr)
        return json.loads(out)["data"]["result"]

    def stats(alert):
        """The rule's own query, run against the store now."""
        return run(EXPRS[alert])

    def silent():
        rows = run(SILENT)
        print(rows)
        return rows

    def wait_stored(phrase, host="core4"):
        query = shlex.quote(f'query=_HOSTNAME:={host} "{phrase}"')
        collector.wait_until_succeeds(
            f"curl -sf ${store}/select/logsql/query --data-urlencode {query} | grep -q .", timeout=120
        )

    def alerts(name):
        out = curl("-G", "${alertmanager}/api/v2/alerts", "--data-urlencode", f'filter=alertname="{name}"')
        return json.loads(out)

    def wait_alert(name, severity, receiver, summary, instance="core4"):
        collector.wait_until_succeeds(
            f"curl -sfG ${alertmanager}/api/v2/alerts --data-urlencode 'filter=alertname=\"{name}\"' | grep -q {name}",
            timeout=300,
        )
        [a] = alerts(name)
        print(json.dumps(a, indent=2))
        labels = a["labels"]
        assert labels.get("instance") == instance, labels
        assert labels["severity"] == severity, labels
        assert set(labels) <= {"alertname", "alertgroup", "instance", "severity", "stats_result"}, labels
        assert a["annotations"]["summary"] == summary, a["annotations"]
        assert [r["name"] for r in a["receivers"]] == [receiver], a["receivers"]
        unnamed(json.dumps({"labels": labels, "annotations": a["annotations"]}))

    def unnamed(text):
        for word in ADDRESSES + ["${stranger}"]:
            assert word not in text, f"{word} in {text}"

    def pushes(name):
        """Each push Alertmanager made with the alert in it."""
        out = collector.succeed("cat ${pushLog} 2>/dev/null || true")
        records = [json.loads(line) for line in out.splitlines()]
        return [r for r in records if name in [a["labels"]["alertname"] for a in r["body"]["alerts"]]]

    def ssh(key, login, source=None):
        bind = f"-b {source} " if source else ""
        collector.succeed(
            f"ssh -i {key} {bind}-o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o BatchMode=yes "
            f"{login}@${core4Ip} true </dev/null"
        )

    def fresh(machine, phrase):
        """A line from the machine, once it is in the store."""
        machine.succeed(f"logger -t journal-silent '{phrase}'")
        wait_stored(phrase, machine.name)

    EXPRS = json.loads(${builtins.toJSON (builtins.toJSON exprs)})
    SILENT = ${builtins.toJSON silent}
    assert SILENT != EXPRS["JournalSilent"]
    ADDRESSES = ["${core4Ip}", "${net.hosts.${collector}.ip}", "${banned}", "${adminIp}", "${adminVpnIp}", "${otherIp}"]
    LOGIN_SUMMARY = "Someone logged in to core4 as its own user over SSH"

    start_all()
    for unit in ("victorialogs", "vmauth-logs", "victoriametrics", "alertmanager", "vmalert-logs", "ntfy-stub"):
        collector.wait_for_unit(f"{unit}.service")
    for unit in ("sshd", "fail2ban", "systemd-journal-upload"):
        core4.wait_for_unit(f"{unit}.service")
    core4.wait_until_succeeds("fail2ban-client status sshd", timeout=60)
    collector.wait_until_succeeds("ssh-keyscan ${core4Ip} | grep -q ssh-ed25519", timeout=60)

    with subtest("a login as diag is stored and raises nothing"):
        ssh("/etc/diag-key", "diag")
        wait_stored("Accepted publickey for diag")
        assert stats("HostUserLogin") == [], stats("HostUserLogin")
        assert stats("HostUserLoginUnknownSource") == [], stats("HostUserLoginUnknownSource")

    with subtest("a refused sudo password is SudoFailed, at high priority"):
        core4.fail("su core4 -c 'echo wrong | sudo -S -k true'")
        print(core4.succeed("journalctl -t sudo --no-pager"))
        wait_alert("SudoFailed", "critical", "critical", "sudo refused a password on core4.")
        # The same evaluation saw diag's login.
        assert alerts("HostUserLogin") == [], alerts("HostUserLogin")
        assert alerts("HostUserLoginUnknownSource") == [], alerts("HostUserLoginUnknownSource")

    with subtest("a fail2ban ban is Fail2banBan, at default priority"):
        core4.succeed("fail2ban-client set sshd banip ${banned}")
        print(core4.succeed("journalctl -u fail2ban --no-pager | grep -i ban"))
        wait_alert("Fail2banBan", "warning", "warning", "fail2ban banned an address on core4.")

    with subtest("fail2ban restoring a ban at start is not a new one"):
        core4.succeed("systemctl restart fail2ban")
        wait_stored("Restore Ban")
        [r] = stats("Fail2banBan")
        assert r["value"][1] == "1", r

    with subtest("a login from an admin machine is HostUserLogin alone, at low priority"):
        ssh("/etc/admin-key", "core4", "${adminIp}")
        print(core4.succeed("journalctl -u sshd --no-pager | grep Accepted"))
        wait_alert("HostUserLogin", "info", "info", LOGIN_SUMMARY + ".")
        assert stats("HostUserLoginUnknownSource") == [], stats("HostUserLoginUnknownSource")

    with subtest("so is one from its tunnel address"):
        ssh("/etc/admin-key", "core4", "${adminVpnIp}")
        wait_stored("Accepted publickey for core4 from ${adminVpnIp}")
        [r] = stats("HostUserLogin")
        assert r["value"][1] == "2", r
        assert stats("HostUserLoginUnknownSource") == [], stats("HostUserLoginUnknownSource")

    with subtest("a login from elsewhere on trusted is HostUserLoginUnknownSource, pushed at once"):
        ssh("/etc/admin-key", "core4", "${otherIp}")
        wait_alert(
            "HostUserLoginUnknownSource", "critical", "critical", LOGIN_SUMMARY + ", not from an admin machine."
        )
        [r] = stats("HostUserLogin")
        assert r["value"][1] == "2", r
        collector.wait_until_succeeds("grep -q HostUserLoginUnknownSource ${pushLog}", timeout=120)
        [push] = pushes("HostUserLoginUnknownSource")
        assert push["query"]["priority"] == ["high"], push["query"]
        # Raised minutes earlier, HostUserLogin still waits for its batch.
        assert pushes("HostUserLogin") == [], pushes("HostUserLogin")

    with subtest("a line under a name the fleet lacks is JournalUnknownHost alone"):
        core4.succeed("echo ${stranger} > /proc/sys/kernel/hostname")
        core4.succeed("logger -t sudo 'pam_unix(sudo:auth): authentication failure; stand-in'")
        wait_stored("authentication failure", "${stranger}")
        core4.succeed("echo core4 > /proc/sys/kernel/hostname")
        fresh(core4, "named again")
        wait_alert(
            "JournalUnknownHost", "warning", "warning",
            "Journal lines arrived from a host the fleet does not have.", instance=None,
        )
        # SudoFailed's query would have named it.
        assert [r for r in stats("SudoFailed") if r["metric"].get("instance") != "core4"] == []
        unnamed(curl("${alertmanager}/api/v2/alerts"))

    with subtest("nothing pushed carries an address or that name"):
        collector.wait_until_succeeds("grep -q JournalUnknownHost ${pushLog}", timeout=120)
        sent = collector.succeed("cat ${pushLog}")
        print(sent)
        unnamed(sent)

    with subtest("a host uploading is not JournalSilent"):
        fresh(core4, "uploading")
        fresh(collector, "uploading")
        assert [r for r in silent() if r["metric"]["instance"] == "core4"] == []

    with subtest("a host whose upload stops is JournalSilent, and a name the fleet lacks is not"):
        core4.succeed("systemctl stop systemd-journal-upload")
        time.sleep(70)
        fresh(collector, "after the stop")
        [r] = silent()
        assert r["metric"]["instance"] == "core4", r
        assert r["value"][1] == "0", r

    with subtest("its upload back, it is not"):
        core4.succeed("systemctl start systemd-journal-upload")
        fresh(core4, "after the start")
        fresh(collector, "after the start")
        assert silent() == []
  '';
}
