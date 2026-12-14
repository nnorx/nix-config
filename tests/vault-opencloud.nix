# vault's OpenCloud (hosts/vault/opencloud.nix) behind its proxy, with sops
# stand-ins for the domain and the admin's password. With the array missing
# it waits, writing nothing beneath. Mounting the array starts it: its folder
# is its own, every listener is on loopback at the numbers net.ports gives,
# the proxy serves the probe to the collector and the site to trusted and the
# tunnel peer granted it, a file uploaded as the admin lands as a plain file
# under the posix root, and one written there from outside shows in
# OpenCloud. From vault itself its discovery and keys answer through the
# proxy, which diag is refused, and an OIDC login as the web page makes it
# gets a token that opens the files. Neither stand-in is in any journal line,
# and the domain is in none of the store paths the host's closure holds.
# Restored from its two folders alone, it serves the same files to the same
# login, and its search index rebuilds as docs/vault.md has it.
#
# The array's drive subvolume is an ext4 disk that appears once formatted.
# Basic auth is on for this node alone, so the upload needs no browser login.
{ net, sops-nix }:
{ hostPkgs, ... }:
let
  domain = "stand-in-7c1e.example";
  password = "stand-in-admin-5d0b";
  site = "drive.${domain}";
  vault = net.hosts.vault;
  vpn = net.segments.vpn;
  trusted = net.segments.trusted.pool.first;
  collector = net.hosts.${net.metricsCollector}.ip;
  other = net.hosts.core4.ip;
  sources = [
    trusted
    collector
    other
    vpn.peers.forge
    vpn.peers.phone
  ];

  # The secrets, encrypted to a stand-in key at build time, and a root and a
  # certificate for the domain's wildcard, which OpenCloud checks when it
  # calls its own name.
  fixtures =
    hostPkgs.runCommand "vault-opencloud-fixtures"
      {
        nativeBuildInputs = [
          hostPkgs.age
          hostPkgs.sops
          hostPkgs.openssl
        ];
      }
      ''
        mkdir -p $out && cd $out
        age-keygen -o host.key 2>/dev/null
        printf 'services-domain: ${domain}\nservices-dns-token: stand-in\nopencloud-admin-password: ${password}\n' >secrets.yaml
        sops --encrypt --age "$(age-keygen -y host.key)" --in-place secrets.yaml
        ec="-newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes"
        openssl req -x509 $ec -keyout ca.key -out ca.pem -subj /CN=stand-in -days 3650 \
          -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign 2>/dev/null
        printf 'subjectAltName=DNS:*.${domain}\nextendedKeyUsage=serverAuth\n' >ext
        openssl req $ec -keyout key.pem -out leaf.csr -subj '/CN=*.${domain}' 2>/dev/null
        openssl x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -set_serial 1 -days 3650 -extfile ext -out cert.pem 2>/dev/null
        rm ca.key leaf.csr ext
      '';
in
{
  name = "vault-opencloud";

  node.specialArgs = {
    inherit net;
    hostname = "vault";
    diagPubKeys = [ ];
  };

  nodes.vault =
    { lib, ... }:
    {
      imports = [
        sops-nix.nixosModules.sops
        ../modules/proxy.nix
        ../modules/diag-login.nix
        ../hosts/vault/opencloud.nix
        ../hosts/vault/library-journal.nix
      ];
      options.fleetAlerts = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = { };
      };
      config = {
        system.activationScripts.standInKey.text = ''
          install -D -m 600 ${fixtures}/host.key /var/lib/sops-nix/key.txt
        '';
        system.activationScripts.setupSecrets.deps = [ "standInKey" ];
        sops = {
          defaultSopsFile = "${fixtures}/secrets.yaml";
          age.keyFile = "/var/lib/sops-nix/key.txt";
          age.sshKeyPaths = [ ];
          gnupg.sshKeyPaths = [ ];
        };

        services.opencloud.environment.PROXY_ENABLE_BASIC_AUTH = lib.mkForce "true";
        systemd.services.opencloud.environment.SSL_CERT_FILE = "${fixtures}/ca.pem";

        # The array is btrbk's; lego reaches no CA here.
        environment.etc."btrbk/array.conf".text = "";
        systemd.services.services-certificate.wantedBy = lib.mkForce [ ];
        systemd.timers.services-certificate.wantedBy = lib.mkForce [ ];

        virtualisation = {
          cores = 2;
          memorySize = 3072;
          diskSize = 4096;
          emptyDiskImages = [ 1024 ];
          fileSystems."/srv/drive" = {
            device = "/dev/disk/by-label/drive";
            fsType = "ext4";
            options = [
              "nofail"
              "x-systemd.device-timeout=5s"
            ];
          };
          interfaces.lan.vlan = 1;
        };
        networking = {
          useDHCP = false;
          interfaces.lan.ipv4.addresses = map (address: {
            inherit address;
            prefixLength = 24;
          }) ([ vault.ip ] ++ sources);
        };
      };
    };

  testScript =
    { nodes, ... }:
    let
      toplevel = nodes.vault.system.build.toplevel;
      # Outside the closure it searches, so the stand-ins in its own script
      # are not found.
      unleaked =
        hostPkgs.runCommand "vault-opencloud-unleaked"
          { closure = hostPkgs.closureInfo { rootPaths = [ toplevel ]; }; }
          ''
            found=$(xargs grep -rlF -e '${domain}' -e '${password}' <$closure/store-paths || true)
            if [ -n "$found" ]; then
              echo "a stand-in is in the closure:" >&2
              echo "$found" >&2
              exit 1
            fi
            touch $out
          '';
      ports = net.ports;
      search = nodes.vault.systemd.services.opencloud.environment.SEARCH_GRPC_ADDR;
    in
    ''
      # ${unleaked}
      import base64
      import hashlib
      import json
      import secrets
      import shlex
      from urllib.parse import parse_qs, urlencode, urlparse

      internal = range(${toString ports.opencloudInternal}, ${toString ports.opencloudInternalLast} + 1)
      allowed = {${toString ports.opencloud}, ${toString ports.opencloudLdap}} | set(internal)
      base = "https://${site}"

      def curl(source, path, *args):
          return vault.succeed(
              f"curl -s --interface {source} --resolve ${site}:443:${vault.ip}"
              f" --cacert ${fixtures}/ca.pem {' '.join(args)} {shlex.quote(base + path)}"
          )

      def status(source, path, *args):
          return curl(source, path, "-o /dev/null -w '%{http_code}'", *args)

      vault.wait_for_unit("multi-user.target")
      # vault's resolvers answer the site's name; here a hosts line, written at
      # run time, so the domain stays out of the store.
      vault.succeed(
          "cp --remove-destination $(readlink -f /etc/hosts) /etc/hosts",
          "echo '${vault.ip} ${site}' >>/etc/hosts",
      )

      with subtest("no array: OpenCloud waits, and nothing is written beneath"):
          vault.wait_until_fails("systemctl list-jobs | grep -q drive", timeout=60)
          vault.fail("systemctl is-active opencloud")
          vault.succeed("test -z \"$(ls -A /srv/drive)\"")

      with subtest("the array: OpenCloud owns its folder, its files and state beneath"):
          vault.succeed("mkfs.ext4 -q -L drive /dev/vdb", "udevadm settle")
          vault.succeed("systemctl start srv-drive.mount")
          vault.wait_for_unit("opencloud.service")
          vault.wait_for_open_port(${toString ports.opencloud}, "127.0.0.1", timeout=120)
          vault.wait_until_succeeds("curl -sf http://127.0.0.1:${toString ports.opencloud}/status.php", timeout=120)
          assert vault.succeed("stat -c '%U %a' /srv/drive").strip() == "opencloud 700"
          assert vault.succeed("stat -c '%U %a' /srv/drive/state/config/opencloud.yaml").strip() == "opencloud 600"
          vault.succeed("test -d /srv/drive/files", "test -d /srv/drive/state/idm")
          vault.succeed("test -d /var/cache/opencloud")

      with subtest("every listener is on loopback, at the proxy's port, LDAP's or the block"):
          # Each service binds in its own time: read until two readings, 10 s
          # apart, agree.
          def listening():
              lines = vault.succeed("ss -Htlnp | grep '\"opencloud\"'").strip().split("\n")
              return {line.split()[3] for line in lines}
          locals_ = listening()
          for _ in range(12):
              vault.sleep(10)
              again = listening()
              if again == locals_:
                  break
              locals_ = again
          else:
              raise AssertionError(f"listeners still changing after 120 s: {sorted(locals_)}")
          seen = set()
          for local in locals_:
              host, port = local.rsplit(":", 1)
              assert host == "127.0.0.1", local
              assert int(port) in allowed, local
              seen.add(int(port))
          assert ${toString ports.opencloud} in seen, seen
          print(f"{len(seen)} listeners: {sorted(seen)}")
          vault.fail("ss -Hulnp | grep -q '\"opencloud\"'")

      vault.succeed(
          "mkdir -p /var/lib/caddy-certificate/stand-in",
          "install -m 0640 -g caddy ${fixtures}/cert.pem ${fixtures}/key.pem /var/lib/caddy-certificate/stand-in/",
          "ln -sfn stand-in /var/lib/caddy-certificate/live",
          "systemctl start caddy.service",
      )
      vault.wait_for_open_port(443, "${vault.ip}")

      with subtest("the collector reaches the probe alone, trusted and the granted peer the site"):
          assert status("${collector}", "${net.services.drive.probe}") == "200"
          assert status("${collector}", "/") == "403"
          for source in ("${trusted}", "${vpn.peers.forge}"):
              assert status(source, "/") == "200", source
          for source in ("${other}", "${vpn.peers.phone}"):
              assert status(source, "/") == "403", source

      with subtest("the admin's password is the sops one, and an upload lands as a plain file"):
          assert status("${trusted}", "/remote.php/webdav/", "-u admin:wrong", "-X PROPFIND") == "401"
          vault.succeed("echo witness-upload >/tmp/upload.txt")
          code = status("${trusted}", "/remote.php/webdav/upload.txt", "-u admin:${password}", "-T /tmp/upload.txt")
          assert code in ("201", "204"), code
          vault.wait_until_succeeds("test -f /srv/drive/files/users/admin/upload.txt", timeout=30)
          assert vault.succeed("cat /srv/drive/files/users/admin/upload.txt").strip() == "witness-upload"

      with subtest("a file written into a user's folder from outside shows in OpenCloud"):
          vault.succeed("echo witness-import | runuser -u opencloud -- tee /srv/drive/files/users/admin/imported.txt")
          vault.wait_until_succeeds(
              "curl -sf --interface ${trusted} --resolve ${site}:443:${vault.ip} --cacert ${fixtures}/ca.pem"
              " -u admin:${password} https://${site}/remote.php/webdav/imported.txt | grep -qx witness-import",
              timeout=60,
          )

      with subtest("from vault itself, its discovery and keys answer through the proxy, and diag is refused"):
          discovery = json.loads(curl("${vault.ip}", "/.well-known/openid-configuration", "-f"))
          assert discovery["issuer"] == base, discovery["issuer"]
          keys = json.loads(curl("${vault.ip}", urlparse(discovery["jwks_uri"]).path, "-f"))
          assert keys["keys"], keys
          code, out = vault.execute(
              "runuser -u diag -- curl -sSv --max-time 10 -o /dev/null --resolve ${site}:443:${vault.ip}"
              " --cacert ${fixtures}/ca.pem https://${site}/status.php 2>&1"
          )
          assert code == 7 and "Connection refused" in out, out

      with subtest("an OIDC login as the web page makes it, and its token opens the files"):
          redirect = base + "/oidc-callback.html"
          scope = "openid profile email"
          verifier = secrets.token_urlsafe(48)
          challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
          hello = {"scope": scope, "client_id": "web", "redirect_uri": redirect, "flow": "oidc"}
          body = json.dumps({"params": ["admin", "${password}", "1"], "hello": hello})
          vault.succeed(f"echo {shlex.quote(body)} >/tmp/logon.json")
          logon = curl(
              "${trusted}", "/signin/v1/identifier/_/logon", "-f -c /tmp/jar",
              "-H 'Kopano-Konnect-XSRF: 1'", f"-H 'Origin: {base}'",
              "-H 'Content-Type: application/json'", "--data-binary @/tmp/logon.json",
          )
          assert json.loads(logon)["success"], logon
          query = urlencode({
              "client_id": "web", "response_type": "code", "redirect_uri": redirect, "scope": scope,
              "state": "witness", "code_challenge": challenge, "code_challenge_method": "S256", "prompt": "none",
          })
          path = urlparse(discovery["authorization_endpoint"]).path
          location = curl("${trusted}", f"{path}?{query}", "-b /tmp/jar -o /dev/null -w '%{redirect_url}'")
          code = parse_qs(urlparse(location).query).get("code")
          assert code, location
          form = urlencode({
              "grant_type": "authorization_code", "code": code[0], "redirect_uri": redirect,
              "client_id": "web", "code_verifier": verifier,
          })
          path = urlparse(discovery["token_endpoint"]).path
          token = json.loads(curl("${trusted}", path, "-f", f"--data {shlex.quote(form)}"))["access_token"]
          bearer = f"-H 'Authorization: Bearer {token}'"
          me = json.loads(curl("${trusted}", "/graph/v1.0/me", "-f", bearer))
          assert me["onPremisesSamAccountName"] == "admin", me
          assert curl("${trusted}", "/remote.php/webdav/upload.txt", "-f", bearer).strip() == "witness-upload"

      with subtest("restored from its two folders alone, it serves the same files to the same login"):
          vault.succeed(
              "systemctl stop opencloud",
              "cp -a /srv/drive/files /srv/drive/state /root/",
              "rm -r /srv/drive/files /srv/drive/state /var/cache/opencloud",
              "cp -a /root/files /root/state /srv/drive/",
              "systemctl start opencloud",
          )
          vault.wait_until_succeeds(
              "curl -sf --interface ${trusted} --resolve ${site}:443:${vault.ip} --cacert ${fixtures}/ca.pem"
              " -u admin:${password} https://${site}/remote.php/webdav/upload.txt | grep -qx witness-upload",
              timeout=120,
          )
          vault.succeed(
              "runuser -u opencloud -- env OC_CONFIG_DIR=/srv/drive/state/config"
              " opencloud search index --all-spaces --insecure --endpoint ${search}"
          )

      with subtest("no journal line holds the password, and OpenCloud's stay in the library namespace"):
          for namespace in ("", "--namespace=library"):
              journal = vault.succeed(f"journalctl -b {namespace} -o cat --no-pager")
              assert "${password}" not in journal, namespace
          assert vault.succeed("systemctl show -P LogNamespace opencloud").strip() == "library"
          vault.fail("grep -rqF '${password}' /srv/drive/state/config")
    '';
}
