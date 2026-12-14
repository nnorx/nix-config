# The house's web services on this host, each `net.services` entry naming it,
# at https://<name>.<domain> through Caddy, with one wildcard certificate that
# lego keeps (docs/network.md, "Web services"). The domain is in sops, so
# whatever names it is rendered at activation and never reaches the store.
{
  config,
  lib,
  pkgs,
  hostname,
  net,
  ...
}:
let
  host = net.hosts.${hostname};
  here = lib.filterAttrs (_: s: s.host == hostname) net.services;
  collector = net.hosts.${net.metricsCollector}.ip;

  # lego's own state, its account and the certificate's key among them, and
  # the copy Caddy reads, since lego keeps its files to itself. `live` names
  # the folder holding the pair Caddy serves, so one rename swaps both.
  issued = "/var/lib/services-certificate/certificates/services";
  certDir = "/var/lib/caddy-certificate";
  live = "${certDir}/live";
  # The folder Caddy last loaded, written by root alone.
  loaded = "/run/caddy-certificate-loaded";

  # After lego, whether or not it renewed, as lego's own user in Caddy's
  # group: a certificate Caddy's folder does not have yet goes into a new
  # folder of its own, which then becomes `live`. Running as lego, it reads
  # nothing lego could not.
  copy = pkgs.writeShellApplication {
    name = "services-certificate-copy";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.diffutils
      pkgs.findutils
    ];
    text = ''
      if cmp -s ${issued}.crt ${live}/cert.pem && cmp -s ${issued}.key ${live}/key.pem; then
        exit 0
      fi
      next=$(date +%s%N)
      mkdir -m 0750 ${certDir}/"$next"
      chgrp caddy ${certDir}/"$next"
      install -m 0640 -g caddy ${issued}.crt ${certDir}/"$next"/cert.pem
      install -m 0640 -g caddy ${issued}.key ${certDir}/"$next"/key.pem
      ln -sfn "$next" ${certDir}/.live
      mv -T ${certDir}/.live ${live}
      find ${certDir} -mindepth 1 -maxdepth 1 -type d ! -name "$next" -exec rm -r {} +
    '';
  };

  # Then as root: Caddy reloads, or starts if it never had a certificate,
  # whenever `live` names a folder it has not loaded. The name is all root
  # reads there. A reload that fails fails the unit, and the next run tries
  # again.
  reload = pkgs.writeShellApplication {
    name = "services-certificate-reload";
    runtimeInputs = [
      pkgs.coreutils
      config.systemd.package
    ];
    text = ''
      served=$(readlink ${live})
      if [ -e ${loaded} ] && [ "$served" = "$(cat ${loaded})" ]; then
        exit 0
      fi
      systemctl reload-or-restart caddy.service
      printf '%s\n' "$served" >${loaded}
    '';
  };

  # The entry's segments, or an `admin` entry's admin devices on them, the
  # tunnel peers granted it by name, and the host itself, since a service may
  # call its own name, as OpenCloud checks its logins. Every upstream is on
  # the host's loopback already; diag is refused 443 (modules/diag-login.nix).
  vpn = net.segments.vpn;
  allowed =
    name: s:
    (
      if s.admin or false then
        map (d: d.ip) (
          lib.filter (d: (d.admin or false) && lib.elem d.segment s.segments) (lib.attrValues net.devices)
        )
      else
        map (seg: net.segments.${seg}.subnet) s.segments
    )
    ++ lib.mapAttrsToList (peer: _: vpn.peers.${peer}) (
      lib.filterAttrs (_: held: lib.elem name held) vpn.grants
    )
    ++ [ host.ip ];

  # The service on loopback, over TLS to one that serves it itself. There its
  # certificate is self-signed, and proves nothing a check could rely on.
  # Caddy would send it its own address as Host; the site's name goes instead,
  # which the UniFi controller compares to a login's Origin.
  upstream =
    s:
    let
      port = toString net.ports.${s.port};
    in
    if (s.upstream or "http") == "https" then
      ''
        reverse_proxy https://localhost:${port} {
          header_up Host {host}
          transport http {
            tls_insecure_skip_verify
          }
        }
      ''
    else
      "reverse_proxy localhost:${port}";

  # Those, and the collector's GET of its probe alone. Anyone else the
  # firewall lets through gets a 403 before the request reaches the service.
  site = name: s: {
    name = "https://${name}.{$SERVICES_DOMAIN}";
    # No access log, which NixOS writes per site by default: a record of
    # which device opened what, kept nowhere else.
    value.logFormat = null;
    value.extraConfig = ''
      tls ${live}/cert.pem ${live}/key.pem
      @allowed remote_ip ${toString (allowed name s)}
      @probe {
        remote_ip ${collector}
        method GET
        path ${s.probe}
      }
      handle @allowed {
        ${upstream s}
      }
      handle @probe {
        ${upstream s}
      }
      handle {
        respond 403
      }
    '';
  };

  # Whether the firewall's port options open a TCP port, on any interface.
  # extraInputRules are nft text, read at review.
  fw = config.networking.firewall;
  opensTCP =
    port:
    lib.any (
      rules:
      lib.elem port rules.allowedTCPPorts
      || lib.any (r: r.from <= port && port <= r.to) rules.allowedTCPPortRanges
    ) ([ fw ] ++ lib.attrValues fw.interfaces);
in
{
  assertions = [
    {
      assertion = here != { };
      message = "${hostname} imports modules/proxy.nix, but no entry in net.services names it.";
    }
  ]
  ++ lib.concatLists (
    lib.mapAttrsToList (name: s: [
      {
        assertion = !(opensTCP net.ports.${s.port});
        message = ''
          ${hostname}'s firewall opens ${toString net.ports.${s.port}}, the port of
          net.services.${name}, whose only way in is the proxy. Close it.
        '';
      }
      {
        assertion =
          s.backup == null
          # hosts/vault/array.nix's btrbk, which snapshots the array.
          || (s.backup == "array" && config.environment.etc ? "btrbk/array.conf")
          || (config ? offboxPush && config.offboxPush ? ${s.backup});
        message = ''
          net.services.${name}.backup is "${s.backup}", which is neither an offboxPush
          entry on ${hostname} nor "array" on a host whose btrbk snapshots its array.
        '';
      }
    ]) here
  );

  # A well-known port, written where it is used as SSH's 22 and DNS's 53 are:
  # net.ports holds the ports that are contracts between the fleet's hosts.
  networking.firewall.interfaces.${host.iface}.allowedTCPPorts = [ 443 ];

  # The Caddy module raises UDP buffers for HTTP/3, which is off here.
  boot.kernel.sysctl = lib.genAttrs [ "net.core.rmem_max" "net.core.wmem_max" ] (
    _: lib.mkOverride 900 null
  );

  sops.secrets.services-domain = { };
  sops.secrets.services-dns-token = { };
  sops.templates."services.env" = {
    content = ''
      SERVICES_DOMAIN=${config.sops.placeholder.services-domain}
      LEGO_DOMAINS=*.${config.sops.placeholder.services-domain}
    '';
    # A new domain needs its own certificate at once, not at the next run.
    restartUnits = [
      "caddy.service"
      "services-certificate.service"
    ];
  };

  services.caddy = {
    enable = true;
    environmentFile = config.sops.templates."services.env".path;
    # No ACME and no port 80: the certificate is lego's, and a browser tries
    # HTTPS first. No HTTP/3, which would need UDP 443 open too. The admin
    # API, which `caddy reload` uses, is a socket only Caddy's user opens.
    globalConfig = ''
      admin unix//run/caddy/admin.sock
      auto_https off
      default_bind ${host.ip}
      servers {
        protocols h1 h2
      }
    '';
    # Errors alone, as the module sets, but without the request a handler's
    # error carries: a 502 while the service is down would otherwise log
    # the device, the address it opened and its headers.
    logFormat = ''
      level ERROR
      format filter {
        wrap json
        fields {
          request delete
        }
      }
    '';
    virtualHosts = lib.mapAttrs' site here;
  };

  # Written by lego's copy, read by Caddy's group.
  systemd.tmpfiles.settings.caddy-certificate.${certDir}.d = {
    user = "root";
    group = "caddy";
    mode = "0770";
  };

  systemd.services.caddy = {
    # Until lego's first certificate, Caddy is skipped rather than failed;
    # lego's failure is what pushes.
    unitConfig.ConditionPathExists = "${live}/cert.pem";
    serviceConfig = import ../lib/hardening.nix // {
      RuntimeDirectory = "caddy";
      # The package's unit also grants CAP_NET_ADMIN, for HTTP/3's buffers.
      AmbientCapabilities = [
        ""
        "CAP_NET_BIND_SERVICE"
      ];
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      PrivateDevices = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectClock = true;
      ProtectHostname = true;
      ProtectProc = "invisible";
      ProcSubset = "pid";
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      RestrictRealtime = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [
        "@system-service"
        "~@privileged"
      ];
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      UMask = "0077";
    };
  };

  # The certificate for *.<domain>, from Let's Encrypt over DNS-01 through the
  # DNS provider's API. lego renews when a third of its life is left, or when
  # the CA's renewal information says so, and otherwise asks for nothing. The
  # house's resolvers answer the challenge's name empty, so the challenge is
  # checked through public ones. The domain comes from the environment file,
  # the token as a credential, so neither is in the command or the store.
  # A user of its own rather than a dynamic one, since the copy it writes
  # lives outside its state, where a dynamic user's number could be reused.
  users.users.services-certificate = {
    isSystemUser = true;
    group = "services-certificate";
  };
  users.groups.services-certificate = { };
  systemd.services.services-certificate = {
    description = "Obtain or renew the services' certificate";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    environment.CLOUDFLARE_DNS_API_TOKEN_FILE = "%d/token";
    serviceConfig = import ../lib/hardening.nix // {
      Type = "oneshot";
      User = "services-certificate";
      Group = "services-certificate";
      RemoveIPC = true;
      StateDirectory = "services-certificate";
      StateDirectoryMode = "0700";
      EnvironmentFile = config.sops.templates."services.env".path;
      LoadCredential = "token:${config.sops.secrets.services-dns-token.path}";
      SupplementaryGroups = [ "caddy" ];
      ReadWritePaths = [ certDir ];
      ExecStart = lib.concatStringsSep " " [
        (lib.getExe pkgs.lego)
        "run"
        "--accept-tos"
        "--path %S/services-certificate"
        "--cert.name services"
        # The domains asked for alone, so a new domain does not keep the old.
        "--force-cert-domains"
        "--dns cloudflare"
        "--dns.resolvers ${lib.concatMapStringsSep "," (ip: "${ip}:53") net.publicResolvers}"
        # The timer spreads the runs instead.
        "--no-random-sleep"
      ];
      ExecStartPost = [
        (lib.getExe copy)
        "+${lib.getExe reload}"
      ];
    };
  };
  systemd.timers.services-certificate = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "1h";
      Persistent = true;
    };
  };

  fleetAlerts.failure = [
    "caddy"
    "services-certificate"
  ];
}
