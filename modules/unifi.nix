# UniFi Network Application, containerised, for adopting and managing the
# Flex switch and the U7 Pro.
#
# Containers rather than `services.unifi`, and the reason is not preference.
# Both `unifi` and `mongodb` are unfree (Ubiquiti's EULA and SSPL), so Hydra
# does not build them and cache.nixos.org does not carry them. The module path
# would mean a Pi compiling MongoDB from source, CI attempting the same build
# inside its timeout, and the result being pushed to a *public* Cachix,
# which is redistribution of both. Pinned images avoid all three.
#
# It also decouples controller upgrades from `nix flake update`. UniFi's
# database migrations are one-way: a lock bump that moved the controller would
# leave a generation rollback facing a newer schema with an older binary, which
# does not start. Here the version moves only when the digest below changes.
#
# Rootless Podman, as the system user `unifi`, which owns the controller's
# data and nothing else. tests/unifi-podman.nix checks the ownership, the
# ports and their sources.
#
# What is NOT declarative either way: adoption state, SSIDs, VLAN assignments.
# Those live in MongoDB under both approaches. See the backup section in
# docs/unifi.md, which is the part that actually protects them.
{
  config,
  pkgs,
  lib,
  hostname,
  net,
  ...
}:
let
  stateDir = "/var/lib/unifi";
  ip = net.hosts.${hostname}.ip;

  # `unifi` on the host is uid 999 in the containers, mongo's `mongodb`, so
  # what they write is its. Pinned, because oci-containers writes the uid into
  # the units, and below 1000, so their logs stay in the system journal where
  # `diag` reads them.
  id = 900;
  inner = toString 999;

  # The controller's database, as its environment and system.properties both
  # name it.
  mongo = {
    user = "unifi";
    db = "unifi";
    host = "127.0.0.1";
    port = "27017";
  };
  dbEnv = config.sops.templates."unifi-db.env";

  # The address devices are told to report to.
  #
  # Without this the controller advertises an address it picks in its own
  # namespace, which a device need not reach. The symptom is not an error:
  # adoption appears to start and then loops forever, because the device is
  # adopted, cannot inform, and retries.
  #
  # It lives in system.properties inside the config volume, so it is state
  # rather than configuration, and clearing that volume silently reintroduces
  # the bug. Seeding it before every start makes it survive a wipe. The address
  # comes from lib/net.nix, so it follows the host when the Pis renumber.
  #
  # The image writes its database settings only when the file is missing,
  # which this makes it never be, so they are written here too. Without them
  # the controller looks for a MongoDB of its own, which the image lacks.
  seedProperties = pkgs.writeShellApplication {
    name = "unifi-seed-properties";
    runtimeInputs = with pkgs; [
      coreutils
      gnugrep
      gnused
    ];
    text = ''
      props=${stateDir}/config/data/system.properties
      want="system_ip=${ip}"

      mkdir -p "$(dirname "$props")"
      touch "$props"

      if ! grep -q '^db\.mongo\.uri=' "$props"; then
        pass=$(sed -n 's/^MONGO_PASS=//p' ${dbEnv.path})
        at="${mongo.user}:$pass@${mongo.host}:${mongo.port}"
        opts="tls=false&authSource=${mongo.db}"
        printf '%s\n' \
          "db.mongo.local=false" \
          "db.mongo.uri=mongodb://$at/${mongo.db}?$opts" \
          "statdb.mongo.uri=mongodb://$at/${mongo.db}_stat?$opts" \
          "unifi.db.name=${mongo.db}" >>"$props"
      fi

      if grep -q "^system_ip=" "$props"; then
        sed -i "s|^system_ip=.*|$want|" "$props"
      else
        printf '%s\n' "$want" >> "$props"
      fi
    '';
  };

  # Runs on first database init only, from the mongo image's
  # /docker-entrypoint-initdb.d hook. Shell rather than the .js the upstream
  # docs suggest, because .sh hooks get the container environment: the password
  # arrives as $MONGO_PASS from the sops-rendered env file and never appears in
  # a store path. JS string concatenation builds the _stat database name so
  # this file needs no `${}` at all.
  mongoInit = pkgs.writeShellScript "unifi-mongo-init" ''
    mongosh --quiet --eval "
      db.getSiblingDB('$MONGO_DBNAME').createUser({
        user: '$MONGO_USER', pwd: '$MONGO_PASS',
        roles: [{ role: 'dbOwner', db: '$MONGO_DBNAME' }]
      });
      db.getSiblingDB('$MONGO_DBNAME' + '_stat').createUser({
        user: '$MONGO_USER', pwd: '$MONGO_PASS',
        roles: [{ role: 'dbOwner', db: '$MONGO_DBNAME' + '_stat' }]
      });
    "
  '';
in
{

  # One env file for both containers: the application authenticates with the
  # same credential the database is initialised with, so splitting them is a
  # way to have them drift.
  # Declared here, with no `sopsFile`; see the note in modules/adguardhome.nix.
  sops.secrets.unifi-mongo-password = { };

  # Podman reads it as `unifi`.
  sops.templates."unifi-db.env" = {
    owner = "unifi";
    content = ''
      MONGO_USER=${mongo.user}
      MONGO_PASS=${config.sops.placeholder.unifi-mongo-password}
      MONGO_DBNAME=${mongo.db}
    '';
  };

  users.users.unifi = {
    isSystemUser = true;
    uid = id;
    group = "unifi";
    # Image storage, outside the data and the backup's path.
    home = "/var/lib/unifi-podman";
    createHome = true;
    linger = true;
    # Above the band NixOS allocates itself, so no user's range meets it.
    subUidRanges = [
      {
        startUid = 2000000000;
        count = 65536;
      }
    ];
    subGidRanges = [
      {
        startGid = 2000000000;
        count = 65536;
      }
    ];
  };
  users.groups.unifi.gid = id;

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0755 root root -"
    "d ${stateDir}/db 0700 unifi unifi -"
    "d ${stateDir}/config 0750 unifi unifi -"
  ];

  # Port 53 on Podman's bridges, for a DNS server only its root-run networks
  # have. pasta needs neither.
  virtualisation.podman.dns.openFirewall = false;

  virtualisation.oci-containers = {
    backend = "podman";
    containers = {
      unifi-db = {
        # mongo:8.0, pinned by manifest-list digest so the tag cannot move
        # under us. Multi-arch: resolves to linux/arm64 here.
        #
        # MongoDB 5+ requires ARMv8.2-A. The Pi 5's Cortex-A76 has it; the
        # Pi 4's Cortex-A72 does not, so this cannot be moved to core4 or
        # lifeline without changing database.
        image = "docker.io/library/mongo:8.0@sha256:b9924c330a8bbc5800fe9c69f04a84e221eca7b28fd049a0354147d9908fa142";
        podman.user = "unifi";
        environmentFiles = [ config.sops.templates."unifi-db.env".path ];
        volumes = [
          "${stateDir}/db:/data/db"
          "${mongoInit}:/docker-entrypoint-initdb.d/init.sh:ro"
        ];
        # The controller's ports, here because this container owns the
        # namespaces both share. pasta binds each on the host as an ordinary
        # socket and keeps the sender's address, so core5's INPUT rules
        # (hosts/core5) are what admit them. It forwards only what is listed,
        # so MongoDB's port is the controller's alone.
        #
        # The UI is on loopback, behind core5's proxy (modules/proxy.nix).
        # Inform and STUN are on core5's own address, the system_ip devices
        # are handed, so STUN replies leave from the address asked.
        #
        # Discovery is on the wildcard. A device waiting for adoption beacons
        # to UDP 10001 by broadcast (docs/unifi.md), and Linux delivers a
        # broadcast only to sockets bound to the wildcard address. 0.0.0.0
        # still leaves out [::].
        ports = [
          "127.0.0.1:${toString net.ports.unifiUi}:8443"
          "${ip}:${toString net.ports.unifiInform}:8080"
          "${ip}:${toString net.ports.unifiStun}:3478/udp"
          "0.0.0.0:${toString net.ports.unifiDiscovery}:10001/udp"
        ];
        # `--map-guest-addr none`, beside the `--no-map-gw` Podman passes,
        # leaves no address in the namespace that reaches the host, whose
        # loopback would pass every interface rule.
        #
        # pasta's DNS forwarder alone, which hands lookups to core5's resolver
        # (hosts/core5/dns.nix). Podman would list the resolver's upstreams
        # after it, which a failed lookup reaches in plaintext.
        extraOptions = [
          "--userns=keep-id:uid=${inner},gid=${inner}"
          "--network=pasta:--map-guest-addr,none"
          "--dns=169.254.1.1"
        ];
      };

      unifi = {
        image = "lscr.io/linuxserver/unifi-network-application:10.6.109@sha256:8389f585c6443af7051b4696a09e4bb5408636da7f99c5a0e5a883595c1d434c";
        podman.user = "unifi";
        # keep-id starts the entrypoint as 999, and linuxserver's init must
        # start as root to drop to PUID. Root here is a subordinate uid.
        user = "0:0";
        # Its Requires= also restarts the controller when the database
        # restarts and takes the namespaces with it.
        dependsOn = [ "unifi-db" ];
        environment = {
          PUID = inner;
          PGID = inner;
          TZ = config.time.timeZone;
          MONGO_HOST = mongo.host;
          MONGO_PORT = mongo.port;
          # The database the credential was created in, which is the
          # application's own rather than `admin`.
          MONGO_AUTHSOURCE = mongo.db;
        };
        environmentFiles = [ config.sops.templates."unifi-db.env".path ];
        volumes = [ "${stateDir}/config:/config" ];
        extraOptions = [
          "--network=container:unifi-db"
          "--userns=container:unifi-db"
        ];
      };
    };
  };

  # On every start, so it also repairs what a rollback to root-run containers
  # wrote.
  systemd.services.podman-unifi-db.serviceConfig.ExecStartPre = [
    "+${pkgs.coreutils}/bin/chown -R unifi:unifi ${stateDir}/db ${stateDir}/config"
  ];

  # As `unifi`, so the file stays the controller's: one owned by host root
  # shows as `nobody` inside, and container root cannot chown it.
  systemd.services.podman-unifi.serviceConfig.ExecStartPre = [ (lib.getExe seedProperties) ];
}
