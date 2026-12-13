# vault's proxy (modules/proxy.nix) in front of Immich, with stand-ins for the
# domain, the token and the certificate, since no VM reaches the CA.
#
# lego runs as the unit runs it, against a stand-in CA, pebble: it registers,
# reads the domain and the token, and fails where it would first ask the DNS
# provider, which no VM reaches, so Caddy stays down without a certificate.
# Then lego's files are a stand-in signed by a test root, and the unit runs
# with lego swapped out, so its copy and reload run as they would on vault:
# Caddy starts, a trusted source reaches Immich, uploads and opens its
# websocket through it, the collector reaches its probe alone, another source
# on servers gets a 403, a tunnel peer reaches the site it is granted alone,
# an `admin` site answers the admin machines alone, as does one whose service
# serves TLS itself under the site's name, core5's HTTPS probes pass from the
# collector, and a renewed certificate is served after a reload.
# A failed reload fails the unit and is tried again, a symlink to a root-only
# file goes no further than lego's user could read, and a 502 logs no client.
{ net }:
let
  domain = "services.example";
  vault = net.hosts.vault;
  name = "photos.${domain}";
  trusted = net.segments.trusted.pool.first;
  collector = net.hosts.${net.metricsCollector}.ip;
  other = net.hosts.core4.ip;
  admin =
    (builtins.head (
      builtins.filter (d: d.admin or false && d.segment == "trusted") (builtins.attrValues net.devices)
    )).ip;

  # A second site, `admin`, in front of a stand-in UI, and its twin serving
  # TLS itself, as the UniFi controller does.
  console = "console.${domain}";
  consolePort = 8099;
  tlsConsole = "tls-console.${domain}";
  tlsConsolePort = 8098;
  # The console again, not admin: a site on vault the peer is not granted,
  # refused by the grant rather than the admin rule.
  openConsole = "open-console.${domain}";
  # A peer granted photos alone, and one granted nothing.
  vpn = net.segments.vpn;
  granted = vpn.peers.forge;
  ungranted = vpn.peers.phone;
  testNet = net // {
    segments = net.segments // {
      vpn = vpn // {
        grants = {
          forge = [ "photos" ];
          phone = [ ];
        };
      };
    };
    ports = net.ports // {
      console = consolePort;
      tlsConsole = tlsConsolePort;
    };
    services = net.services // rec {
      console = {
        host = "vault";
        port = "console";
        segments = [ "trusted" ];
        probe = "/";
        backup = null;
        admin = true;
      };
      tls-console = console // {
        port = "tlsConsole";
        upstream = "https";
      };
      open-console = console // {
        admin = false;
      };
    };
  };
  state = "/var/lib/services-certificate";
  issued = "${state}/certificates";
  live = "/var/lib/caddy-certificate/live";

  # A root, two leaves for *.<domain> told apart by serial, pebble's own, and
  # a self-signed one for the TLS console.
  standIn =
    pkgs:
    pkgs.runCommand "stand-in-certificates" { nativeBuildInputs = [ pkgs.openssl ]; } ''
      mkdir $out && cd $out
      ec="-newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes"
      openssl req -x509 $ec -keyout ca.key -out ca.pem -subj /CN=stand-in -days 3650 \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign
      printf 'subjectAltName=DNS:*.${domain}\nextendedKeyUsage=serverAuth\n' >ext
      for n in 1 2; do
        openssl req $ec -keyout $n.key -out $n.csr -subj '/CN=*.${domain}'
        openssl x509 -req -in $n.csr -CA ca.pem -CAkey ca.key -set_serial $n -days 3650 -extfile ext -out $n.crt
      done
      printf 'subjectAltName=DNS:localhost\n' >ext
      openssl req $ec -keyout pebble.key -out pebble.csr -subj /CN=localhost
      openssl x509 -req -in pebble.csr -CA ca.pem -CAkey ca.key -set_serial 3 -days 3650 -extfile ext -out pebble.crt
      openssl req -x509 $ec -keyout self.key -out self.pem -subj /CN=localhost -days 3650
    '';

  # trusted and servers on one wire, where gate would route between them.
  onWire = addresses: routes: {
    virtualisation.interfaces.lan.vlan = 1;
    networking = {
      useDHCP = false;
      interfaces.lan = {
        ipv4.addresses = map (address: {
          inherit address;
          prefixLength = 24;
        }) addresses;
        ipv4.routes = map (address: {
          inherit address;
          prefixLength = 24;
        }) routes;
      };
    };
  };

  # sops-nix, as far as the proxy and the probes use it.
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
          type = lib.types.attrsOf (
            lib.types.submodule (
              { name, config, ... }:
              {
                options.content = lib.mkOption { type = lib.types.str; };
                options.restartUnits = lib.mkOption { type = lib.types.listOf lib.types.str; };
                options.file = lib.mkOption {
                  type = lib.types.path;
                  default = pkgs.writeText name config.content;
                };
                options.path = lib.mkOption {
                  type = lib.types.str;
                  default = toString config.file;
                };
              }
            )
          );
        };
      };
      config.sops.placeholder.services-domain = domain;
    };
in
{
  name = "vault-proxy";

  node.specialArgs = {
    net = testNet;
    hostname = "vault";
  };

  nodes.vault =
    { lib, pkgs, ... }:
    {
      imports = [
        sopsStub
        ../modules/proxy.nix
        ../hosts/vault/immich.nix
        (onWire [ vault.ip ] (
          map (s: lib.head (lib.splitString "/" s.subnet)) [
            net.segments.trusted
            vpn
          ]
        ))
      ];
      options.fleetAlerts = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = { };
      };
      config = {
        sops.secrets.services-dns-token.path = toString (pkgs.writeText "token" "stand-in");
        # Immich's state is the array's; btrbk is not what this tests.
        environment.etc."btrbk/array.conf".text = "";
        environment.etc.stand-in.source = standIn pkgs;

        systemd.services.pebble = {
          wantedBy = [ "multi-user.target" ];
          environment.PEBBLE_WFE_NONCEREJECT = "0";
          serviceConfig = {
            DynamicUser = true;
            ExecStart = "${lib.getExe pkgs.pebble} -config ${
              pkgs.writeText "pebble.json" (
                builtins.toJSON {
                  pebble = {
                    listenAddress = "127.0.0.1:14000";
                    managementListenAddress = "127.0.0.1:15000";
                    certificate = "/etc/stand-in/pebble.crt";
                    privateKey = "/etc/stand-in/pebble.key";
                    httpPort = 5002;
                    tlsPort = 5001;
                  };
                }
              )
            }";
          };
        };
        systemd.services.services-certificate = {
          after = [ "pebble.service" ];
          environment = {
            LEGO_SERVER = "https://localhost:14000/dir";
            LEGO_CA_CERTIFICATES = "/etc/stand-in/ca.pem";
          };
        };

        systemd.services.console = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${toString consolePort} --bind 127.0.0.1 --directory ${pkgs.writeTextDir "index.html" "console"}";
        };
        # Answers its own name alone, as the UniFi controller refuses a login
        # whose Origin is not the Host it was sent.
        systemd.services.tls-console = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            ExecStart = "${pkgs.python3}/bin/python3 ${pkgs.writeText "tls-console.py" ''
              import http.server, ssl

              class Handler(http.server.BaseHTTPRequestHandler):
                  def do_GET(self):
                      ok = self.headers.get("Host") == "${tlsConsole}"
                      body = b"console" if ok else b"wrong host"
                      self.send_response(200 if ok else 403)
                      self.send_header("Content-Length", str(len(body)))
                      self.end_headers()
                      self.wfile.write(body)

              server = http.server.HTTPServer(("127.0.0.1", ${toString tlsConsolePort}), Handler)
              context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
              context.load_cert_chain("/etc/stand-in/self.pem", "/etc/stand-in/self.key")
              server.socket = context.wrap_socket(server.socket, server_side=True)
              server.serve_forever()
            ''}";
            DynamicUser = true;
          };
        };

        services.immich.machine-learning.enable = false;
        virtualisation = {
          cores = 2;
          memorySize = 2048;
          diskSize = 4096;
          emptyDiskImages = [ 1024 ];
          fileSystems."/srv/photos" = {
            device = "/dev/vdb";
            fsType = "ext4";
            autoFormat = true;
          };
        };
      };
    };

  # trusted, the admin machine, another host on servers, and the collector,
  # which runs core5's probes. Its first address on servers is the
  # collector's, so the probes come from there.
  nodes.client =
    { pkgs, ... }:
    {
      imports = [
        sopsStub
        ../modules/blackbox.nix
        (onWire
          [
            trusted
            collector
            other
            admin
            granted
            ungranted
          ]
          [ ]
        )
      ];
      networking.hosts.${vault.ip} = [
        name
        console
        tlsConsole
        openConsole
      ];
      environment.systemPackages = [ pkgs.openssl ];
      security.pki.certificateFiles = [ "${standIn pkgs}/ca.pem" ];
    };

  testScript = ''
    import json

    url = "https://${name}"

    def get(source, path, *args):
        return client.succeed(f"curl -s --interface {source} {' '.join(args)} {url}{path}")

    def status(source, path):
        return get(source, path, "-o /dev/null -w '%{http_code}'")

    start_all()
    vault.wait_for_unit("immich-server.service")
    vault.wait_for_open_port(${toString net.ports.immich}, "localhost")

    with subtest("lego registers, reads the domain and token, and fails at the DNS provider"):
        vault.wait_until_succeeds("systemctl is-failed services-certificate.service", timeout=180)
        journal = vault.succeed("journalctl -b -u services-certificate.service")
        # The zone is looked up only once lego holds the token and an order
        # for the domain, and through the public resolvers.
        for seen in ["error presenting token (*.${domain})", "ns=${builtins.head net.publicResolvers}:53"]:
            assert seen in journal, journal
        vault.fail("systemctl is-active caddy.service")
        vault.succeed("test ! -e ${live}")

    def drop_in(unit, text):
        vault.succeed(
            f"mkdir -p /run/systemd/system/{unit}.service.d",
            f"printf '[Service]\\n{text}\\n' >/run/systemd/system/{unit}.service.d/stand-in.conf",
            "systemctl daemon-reload",
        )

    # lego's files, as lego would leave them, then the unit's own steps after it.
    drop_in("services-certificate", "ExecStart=\\nExecStart=/run/current-system/sw/bin/true")
    vault.succeed("systemctl reset-failed services-certificate.service")

    def place(n):
        vault.succeed(
            "mkdir -p ${issued}",
            f"cp /etc/stand-in/{n}.crt ${issued}/services.crt",
            f"cp /etc/stand-in/{n}.key ${issued}/services.key",
            "chown -R --reference=${state} ${issued}",
        )

    def issue(n):
        place(n)
        vault.succeed("systemctl start services-certificate.service")

    serial = "openssl s_client -connect ${vault.ip}:443 -servername ${name} </dev/null 2>/dev/null | openssl x509 -noout -serial"

    with subtest("a certificate starts Caddy, on the LAN address's 443 alone"):
        issue(1)
        vault.wait_for_unit("caddy.service")
        vault.wait_for_open_port(443, "${vault.ip}")
        listening = vault.succeed("ss -Htln").split("\n")
        assert not [l for l in listening if ":443 " in l and "${vault.ip}:443 " not in l], listening
        for port in (80, 2019):
            assert not [l for l in listening if f":{port} " in l], listening
        vault.succeed("test -z \"$(ss -Hunl 'sport = :443')\"")
        owner, group, mode = vault.succeed("stat -L -c '%U %G %a' ${live}/key.pem").split()
        assert (owner, group, mode) == ("services-certificate", "caddy", "640"), (owner, group, mode)

    with subtest("Immich's own port is on loopback alone"):
        for line in vault.succeed("ss -Htln 'sport = :${toString net.ports.immich}'").strip().split("\n"):
            assert "127.0.0.1:" in line or "[::1]:" in line, line
        client.fail("curl -s --connect-timeout 3 http://${vault.ip}:${toString net.ports.immich}")

    with subtest("trusted reaches Immich, the collector its probe alone, another source gets a 403"):
        assert json.loads(get("${trusted}", "/api/server/ping", "-f")) == {"res": "pong"}
        assert json.loads(get("${collector}", "/api/server/ping", "-f")) == {"res": "pong"}
        for path in ("/", "/api/server/ping/", "/api/auth/login"):
            assert status("${collector}", path) == "403", path
        assert get("${collector}", "/api/server/ping", "-X POST -o /dev/null -w '%{http_code}'") == "403"
        assert status("${other}", "/api/server/ping") == "403"
        assert status("${other}", "/") == "403"

    with subtest("a tunnel peer reaches the site it is granted, and no other"):
        assert json.loads(get("${granted}", "/api/server/ping", "-f")) == {"res": "pong"}
        assert status("${ungranted}", "/api/server/ping") == "403"
        vault.wait_for_open_port(${toString consolePort}, "localhost")
        assert client.succeed("curl -sf --interface ${trusted} https://${openConsole}/") == "console"
        for site in ("${openConsole}", "${console}"):
            code = client.succeed(f"curl -s --interface ${granted} -o /dev/null -w '%{{http_code}}' https://{site}/")
            assert code == "403", (site, code)

    with subtest("an admin site serves the admin machines alone"):
        site = "https://${console}/"
        assert client.succeed("curl -sf --interface ${admin} " + site) == "console"
        for source in ("${trusted}", "${other}"):
            code = client.succeed(f"curl -s --interface {source} -o /dev/null -w '%{{http_code}}' " + site)
            assert code == "403", (source, code)

    with subtest("an https upstream, self-signed, serves the admin machines and the collector's probe alone"):
        vault.wait_for_open_port(${toString tlsConsolePort}, "localhost")
        vault.fail("curl -sf http://127.0.0.1:${toString tlsConsolePort}/")
        site = "https://${tlsConsole}"
        def code(source, path, *args):
            return client.succeed(f"curl -s --interface {source} {' '.join(args)} -o /dev/null -w '%{{http_code}}' {site}{path}")
        assert client.succeed(f"curl -sf --interface ${admin} {site}/") == "console"
        assert client.succeed(f"curl -sf --interface ${collector} {site}/") == "console"
        assert code("${collector}", "/index.html") == "403"
        assert code("${collector}", "/", "-X POST") == "403"
        for source in ("${trusted}", "${other}"):
            assert code(source, "/") == "403", source

    with subtest("core5's probes pass by the name, at the address, and verify the certificate"):
        client.wait_for_unit("prometheus-blackbox-exporter.service")
        def probe(service, path):
            url = f"http://127.0.0.1:${toString net.ports.blackboxExporter}/probe?module=https-{service}&target=https://${vault.ip}{path}"
            text = client.succeed(f"curl -sf '{url}'")
            return text, client.succeed(f"curl -sf '{url}&debug=true'")
        for service, path in (("photos", "/api/server/ping"), ("console", "/"), ("tls-console", "/")):
            text, debug = probe(service, path)
            assert "\nprobe_success 1\n" in text, debug
            assert "\nprobe_ssl_last_chain_expiry_timestamp_seconds " in text, text
        # Any path but the entry's is the proxy's 403.
        text, debug = probe("photos", "/")
        assert "\nprobe_success 0\n" in text and "\nprobe_http_status_code 403\n" in text, debug

    with subtest("a large upload and a websocket pass through"):
        api = "/api"
        get("${trusted}", f"{api}/auth/admin-sign-up", "-f", "--json '{\"email\": \"a@example.com\", \"name\": \"A\", \"password\": \"p\"}'")
        token = json.loads(get("${trusted}", f"{api}/auth/login", "-f", "--json '{\"email\": \"a@example.com\", \"password\": \"p\"}'"))["accessToken"]
        auth = f"-H 'Cookie: immich_access_token={token}'"
        client.succeed("head -c 300M /dev/urandom > /tmp/large.mp4")
        made = json.loads(get(
            "${trusted}", f"{api}/assets", "-f", auth,
            "-F assetData=@/tmp/large.mp4 -F deviceAssetId=large -F deviceId=test",
            "-F fileCreatedAt=2024-05-06T12:00:00Z -F fileModifiedAt=2024-05-06T12:00:00Z",
        ))
        assert made["status"] == "created", made
        vault.wait_until_succeeds("find /srv/photos -name '*.mp4' -size 300M | grep -q .", timeout=60)
        # curl gives up after the handshake, at --max-time.
        upgrade = client.succeed(
            f"curl -s --interface ${trusted} {auth} -i -N --http1.1 --max-time 5"
            " -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13'"
            " -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='"
            f" '{url}{api}/socket.io/?EIO=4&transport=websocket' || true"
        )
        assert "101 Switching Protocols" in upgrade, upgrade

    with subtest("a renewed certificate is served after the reload"):
        assert client.succeed(serial).strip() == "serial=01"
        issue(2)
        assert client.succeed(serial).strip() == "serial=02"

    with subtest("a failed reload fails the unit, and the next run reloads"):
        drop_in("caddy", "ExecReload=\\nExecReload=/run/current-system/sw/bin/false")
        place(1)
        vault.fail("systemctl start services-certificate.service")
        assert client.succeed(serial).strip() == "serial=02"
        vault.succeed("rm -r /run/systemd/system/caddy.service.d", "systemctl daemon-reload")
        vault.succeed("systemctl start services-certificate.service")
        assert client.succeed(serial).strip() == "serial=01"

    with subtest("a symlink in lego's files reaches nothing lego's user cannot read"):
        vault.succeed(
            "install -m 0600 /dev/null /var/lib/witness",
            "echo root-only-witness >/var/lib/witness",
            "ln -sf /var/lib/witness ${issued}/services.key",
        )
        vault.fail("systemctl start services-certificate.service")
        vault.fail("grep -rq root-only-witness /var/lib/caddy-certificate")
        assert client.succeed(serial).strip() == "serial=01"

    with subtest("a 502 logs the error, but no client and no address"):
        vault.succeed("systemctl stop immich-server.service")
        assert status("${trusted}", "/share/witness-link?key=witness-key") == "502"
        journal = vault.succeed("journalctl -b -u caddy.service -o cat")
        assert "http.log.error" in journal, journal
        for seen in ["${trusted}", "witness", "remote_ip", "User-Agent"]:
            assert seen not in journal, seen
  '';
}
