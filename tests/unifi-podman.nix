# core5's UniFi controller and database (modules/unifi.nix) under rootless
# Podman, in VMs: what the containers write is `unifi`'s, the Docker layout's
# files included, and no container process runs as root; the device reaches
# inform, STUN and a discovery broadcast with its own source, and not the UI
# or MongoDB, and a stranger outside servers reaches none of them; the
# containers reach nothing on core5 and ask only its resolver; and the backup
# (modules/unifi-backup.nix) stages the newest file and fails only at the
# clone, with no GitHub here.
#
# The images are stand-ins, socat behind the containers' ports, so the test
# is public like every check. The real ones are the drill's
# (lib/unifi-drill.nix).
#
# `nix build .#checks.x86_64-linux.unifi-podman`. It needs KVM, which forge's
# daemon has; CI's vm-tests job runs it on pull requests.
{ net }:
let
  seg = net.segments;
  core5 = net.hosts.core5;
  inherit (core5) iface;
  p = net.ports;

  # The first address on a segment that lib/net.nix leaves alone, as
  # tests/gate-servers-egress.nix's stranger.
  unused =
    segment:
    let
      octets = builtins.filter builtins.isString (builtins.split "\\." segment.gateway);
    in
    builtins.concatStringsSep "." (builtins.genList (builtins.elemAt octets) 3 ++ [ "241" ]);
  # A switch or AP.
  device = unused seg.servers;
  # A trusted machine, routed to core5 on the wire rather than through gate,
  # so that only core5's rules stand between them.
  stranger = unused seg.trusted;
  onLink = address: {
    networking.interfaces.${iface}.ipv4.routes = [
      {
        inherit address;
        prefixLength = 32;
      }
    ];
  };

  # Listens on core5's address and loopback, for the containers to miss.
  hostPort = 4999;

  # sops-nix, as far as the two modules use it.
  sopsStub =
    { lib, pkgs, ... }:
    let
      inherit (lib) mkOption types;
      file =
        name:
        types.submodule (
          { name, config, ... }:
          {
            freeformType = types.attrsOf types.anything;
            options.content = mkOption {
              type = types.str;
              default = "stand-in";
            };
            options.path = mkOption { default = toString (pkgs.writeText name config.content); };
          }
        );
    in
    {
      options.sops = {
        placeholder = mkOption { type = types.attrsOf types.str; };
        secrets = mkOption {
          type = types.attrsOf (file "secret");
          default = { };
        };
        templates = mkOption {
          type = types.attrsOf (file "template");
          default = { };
        };
      };
      config.sops.placeholder.unifi-mongo-password = "stand-in";
    };

  # Each answers with the sender's address, as the container sees it.
  standIns =
    pkgs:
    let
      echo = "SYSTEM:'echo $SOCAT_PEERADDR'";
      image =
        name: script:
        pkgs.dockerTools.buildImage {
          inherit name;
          tag = "test";
          copyToRoot = [
            pkgs.busybox
            pkgs.socat
            pkgs.su-exec
            (pkgs.writeScriptBin name "#!/bin/sh\nset -e\n${script}")
          ];
          config.Cmd = [ "/bin/${name}" ];
        };
    in
    {
      # Started as 999 by keep-id, as mongo is.
      unifi-db = image "unifi-db" ''
        touch /data/db/written
        exec socat TCP-LISTEN:27017,fork,reuseaddr SYSTEM:'echo mongo'
      '';
      # Started as root, dropping to PUID as linuxserver's init does.
      unifi = image "unifi" ''
        if [ "$(id -u)" = 0 ]; then exec su-exec "$PUID:$PGID" "$0"; fi
        touch /config/written
        mkdir -p /config/data/backup/autobackup
        echo backup > /config/data/backup/autobackup/autobackup_test.unf
        socat TCP-LISTEN:8443,fork,reuseaddr ${echo} &
        socat TCP-LISTEN:8080,fork,reuseaddr ${echo} &
        socat UDP-RECVFROM:3478,fork ${echo} &
        socat UDP-RECVFROM:10001,fork SYSTEM:'echo $SOCAT_PEERADDR | tee -a /config/discovery' &
        wait
      '';
    };

  # Sends a line and prints the answer, or how it failed.
  ask =
    pkgs:
    pkgs.writers.writePython3Bin "ask" { } ''
      import socket
      import sys

      proto, host, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
      try:
          if proto == "tcp":
              s = socket.create_connection((host, port), timeout=5)
              s.sendall(b"hi\n")
              print(s.recv(256).decode().strip())
          else:
              s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
              s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
              s.settimeout(5)
              s.sendto(b"hi\n", (host, port))
              print(s.recvfrom(256)[0].decode().strip())
      except ConnectionRefusedError:
          print("refused")
      except TimeoutError:
          print("timeout")
    '';

  onWire = segment: address: {
    virtualisation.interfaces.${iface}.vlan = 1;
    networking = {
      useDHCP = false;
      interfaces.${iface}.ipv4.addresses = [
        {
          inherit address;
          inherit (segment) prefixLength;
        }
      ];
      defaultGateway = {
        address = segment.gateway;
        interface = iface;
      };
    };
  };
  onServers = onWire seg.servers;

  # A client of core5's ports, which answer with the sender's address.
  client =
    segment: address:
    { pkgs, ... }:
    {
      imports = [ (onWire segment address) ];
      # A reply to a broadcast comes from an address it never sent to.
      networking.firewall.enable = false;
      environment.systemPackages = [ (ask pkgs) ];
    };
in
{
  name = "unifi-podman";

  node.specialArgs = {
    inherit net;
    hostname = "core5";
  };

  nodes.core5 =
    { lib, pkgs, ... }:
    {
      imports = [
        ../modules/unifi.nix
        ../modules/unifi-backup.nix
        ../hosts/core5/dns.nix
        sopsStub
        (onServers core5.ip)
        (onLink stranger)
      ];
      # modules/alerts.nix, which needs the hosts' secrets, as far as the
      # backup sets it.
      options.fleetAlerts = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = { };
      };
      config = {
        # core5's own rules for these ports (hosts/core5/default.nix).
        networking.firewall.extraCommands =
          lib.concatMapStrings
            (port: ''
              iptables -A nixos-fw -i ${iface} -p ${port} -s ${seg.servers.subnet} -j nixos-fw-accept
            '')
            [
              "tcp --dport ${toString p.unifiInform}"
              "udp --dport ${toString p.unifiStun}"
              "udp --dport ${toString p.unifiDiscovery}"
            ];
        time.timeZone = "UTC";
        users.users.core5.isNormalUser = true;
        environment.systemPackages = [ (ask pkgs) ];

        virtualisation.oci-containers.containers = lib.mapAttrs (_: imageFile: {
          image = lib.mkForce "localhost/${imageFile.imageName}:test";
          inherit imageFile;
          pull = "never";
        }) (standIns pkgs);
        # Loaded from the store, so nothing orders it after the address pasta
        # binds, as network-online.target does on core5.
        systemd.services.podman-unifi-db = {
          after = [ "network-addresses-${iface}.service" ];
          requires = [ "network-addresses-${iface}.service" ];
        };

        # What the Docker layout left: the database as mongo's 999, the
        # controller's files as the host user's.
        systemd.tmpfiles.rules = [
          "f /var/lib/unifi/db/from-docker 0600 999 999 -"
          "f /var/lib/unifi/config/from-docker 0640 1000 100 -"
        ];

        systemd.services.host-listener = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.socat}/bin/socat TCP-LISTEN:${toString hostPort},fork,reuseaddr SYSTEM:'echo host'";
        };
      };
    };

  nodes.device = client seg.servers device;

  nodes.stranger = {
    imports = [
      (client seg.trusted stranger)
      (onLink core5.ip)
    ];
  };

  testScript = ''
    start_all()

    ip = "${core5.ip}"
    device_ip = "${device}"

    def ask(machine, proto, host, port):
        return machine.succeed(f"ask {proto} {host} {port}").strip()

    def as_unifi(cmd):
        return (
            "cd / && runuser -u unifi -- env XDG_RUNTIME_DIR=/run/user/900 "
            + f"HOME=/var/lib/unifi-podman podman {cmd}"
        )

    def podman(cmd):
        return core5.succeed(as_unifi(cmd))

    core5.wait_for_unit("podman-unifi.service")
    core5.wait_for_unit("host-listener.service")
    device.wait_for_unit("network.target")
    stranger.wait_for_unit("network.target")
    # The stand-in's listeners, inside the namespace.
    core5.wait_until_succeeds(
        as_unifi("exec unifi sh -c 'netstat -ltnu | grep -c -E \":(8443|8080|3478|10001) \" | grep -qx 4'"),
        timeout=120,
    )

    with subtest("what the containers write is unifi's, and none of them runs as root"):
        out = core5.succeed("find /var/lib/unifi/db /var/lib/unifi/config -printf '%u:%g %p\\n'")
        print(out)
        for path in [
            "db/written",
            "db/from-docker",
            "config/written",
            "config/from-docker",
            "config/data/system.properties",
            "config/data/backup/autobackup/autobackup_test.unf",
        ]:
            assert f"unifi:unifi /var/lib/unifi/{path}\n" in out, path
        assert core5.succeed("find /var/lib/unifi/db /var/lib/unifi/config ! -user unifi") == ""

        for name in ["unifi-db", "unifi"]:
            pids = podman(f"top {name} hpid").split()[1:]
            assert pids, name
            out = core5.succeed(f"ps -o user=,args= -p {','.join(pids)}")
            print(out)
            users = {line.split()[0] for line in out.splitlines()}
            assert users == {"unifi"}, (name, users)
        procs = core5.succeed("ps -eo user=,comm=")
        # pasta runs as passt's binary.
        for comm in ["conmon", "passt"]:
            owners = {l.split()[0] for l in procs.splitlines() if l.split()[1].startswith(comm)}
            assert owners == {"unifi"}, (comm, owners)

    with subtest("a fresh volume's system.properties names the database, once across restarts"):
        at = "unifi:stand-in@127.0.0.1:27017"
        opts = "tls=false&authSource=unifi"
        props = (
            "db.mongo.local=false\n"
            f"db.mongo.uri=mongodb://{at}/unifi?{opts}\n"
            f"statdb.mongo.uri=mongodb://{at}/unifi_stat?{opts}\n"
            "unifi.db.name=unifi\n"
            f"system_ip={ip}\n"
        )
        cat = "cat /var/lib/unifi/config/data/system.properties"
        assert core5.succeed(cat) == props
        core5.succeed("systemctl restart podman-unifi")
        core5.wait_for_unit("podman-unifi.service")
        assert core5.succeed(cat) == props

    with subtest("the device reaches inform and STUN with its own source, and not the UI"):
        assert ask(device, "tcp", ip, ${toString p.unifiInform}) == device_ip
        assert ask(device, "udp", ip, ${toString p.unifiStun}) == device_ip
        assert ask(device, "tcp", ip, ${toString p.unifiUi}) in ("timeout", "refused")
        assert ask(core5, "tcp", "127.0.0.1", ${toString p.unifiUi}) not in ("timeout", "refused")

    with subtest("a discovery broadcast from the device reaches the controller"):
        assert ask(device, "udp", "255.255.255.255", ${toString p.unifiDiscovery}) == device_ip
        assert core5.succeed("cat /var/lib/unifi/config/discovery") == f"{device_ip}\n"

    with subtest("a stranger outside servers reaches none of the three, and the device still does"):
        # On the wire, core5 answers it, so a drop is the rules'.
        stranger.succeed(f"ping -c1 -W5 {ip}")
        for proto, host, port in [
            ("tcp", ip, ${toString p.unifiInform}),
            ("udp", ip, ${toString p.unifiStun}),
            ("udp", ip, ${toString p.unifiDiscovery}),
            ("udp", "255.255.255.255", ${toString p.unifiDiscovery}),
        ]:
            assert ask(stranger, proto, host, port) == "timeout", (proto, host, port)
            assert ask(device, proto, host, port) == device_ip, (proto, host, port)
        assert core5.succeed("sort -u /var/lib/unifi/config/discovery") == f"{device_ip}\n"

    with subtest("MongoDB is the controller's alone, and the containers reach nothing on core5"):
        assert podman("exec unifi socat - TCP:127.0.0.1:27017").strip() == "mongo"
        assert ask(device, "tcp", ip, 27017) in ("timeout", "refused")
        for host in ["127.0.0.1", ip]:
            assert ask(core5, "tcp", host, 27017) == "refused"
            assert ask(core5, "tcp", host, ${toString hostPort}) == "host"
        # The address Podman maps to the host by default, and the gateway.
        for host in ["127.0.0.1", ip, "169.254.1.2", "${seg.servers.gateway}"]:
            podman(f"exec unifi sh -c '! socat -T3 - TCP:{host}:${toString hostPort},connect-timeout=3 </dev/null'")

    with subtest("the containers look names up through core5's resolver, and nothing else"):
        for name in ["unifi-db", "unifi"]:
            servers = podman(f"exec {name} grep ^nameserver /etc/resolv.conf")
            assert servers == "nameserver 169.254.1.1\n", (name, servers)
        # resolved names the default gateway itself, so the answer is its.
        out = podman("exec unifi nslookup _gateway")
        print(out)
        assert "Address: ${seg.servers.gateway}" in out, out

    with subtest("the backup stages the newest file and fails only at the clone"):
        core5.succeed("touch -d '-10 min' /var/lib/unifi/config/data/backup/autobackup/autobackup_test.unf")
        core5.fail("systemctl start unifi-backup.service")
        out = core5.succeed("journalctl -u unifi-backup -o cat --no-pager")
        print(out)
        assert "Cloning into 'repo'" in out, out
        for bad in ["cannot list", "nothing staged", "no *.unf"]:
            assert bad not in out, bad
  '';
}
