# Probes from the collector, for what no exporter on the probed host can say
# about itself: whether each resolver answers a client on port 53, whether
# the public resolvers answer a ping, which is traffic leaving the house
# through gate, whether each of net.services answers over HTTPS, and whether
# public DNS answers any of their names. Imported by modules/metrics.nix,
# whose store scrapes the jobs below. docs/observability.md is the runbook.
#
# The exporter listens on loopback alone: only VictoriaMetrics, on the same
# host, asks it to probe anything, so nothing on the LAN can point it
# elsewhere.
{
  config,
  lib,
  pkgs,
  net,
  ...
}:
let
  address = "127.0.0.1:${toString net.ports.blackboxExporter}";
  unit = "prometheus-blackbox-exporter";

  # The services' names carry the domain, which is in sops, so the
  # configuration is a template rendered at activation.
  domain = config.sops.placeholder.services-domain;
  fqdn = name: "${name}.${domain}";
  recordTypes = [
    "A"
    "AAAA"
  ];
  publicName =
    name: type: server:
    "public-name-${name}-${lib.toLower type}-${server}";
  tlsNames = lib.unique (map (r: r.name) net.encryptedResolvers);

  # JSON is YAML, which is what the exporter reads.
  settings.modules = {
    # The name in lib/net.nix, which Unbound answers NXDOMAIN from its own
    # `lan` zone. Anything else is a failure: SERVFAIL, a refusal, an
    # answer, or nothing within the timeout. AdGuard's fallback answers it
    # too, NXDOMAIN, when Unbound is down, and that counts as answering,
    # since clients are answered the same way; unbound_up and the fallback's
    # share say which path did it. Over UDP, as clients mostly ask.
    resolver = {
      prober = "dns";
      timeout = "5s";
      dns = {
        transport_protocol = "udp";
        preferred_ip_protocol = "ip4";
        ip_protocol_fallback = false;
        query_name = net.resolverProbe;
        query_type = "A";
        valid_rcodes = [ "NXDOMAIN" ];
      };
    };

    # An echo request. The exporter tries an unprivileged ICMP socket first,
    # which NixOS's default net.ipv4.ping_group_range allows, so it needs
    # no capability, which nixpkgs' sandbox for it would drop anyway.
    ping = {
      prober = "icmp";
      timeout = "5s";
      icmp = {
        preferred_ip_protocol = "ip4";
        ip_protocol_fallback = false;
      };
    };
  }
  # Each service as a browser asks for it, at its host's address, since
  # core5 resolves through public DNS, which has no record of the name. The
  # proxy lets the collector through to this GET of this path alone. The
  # certificate is checked against the system's CAs.
  // lib.mapAttrs' (
    name: s:
    lib.nameValuePair "https-${name}" {
      prober = "http";
      timeout = "5s";
      http = {
        method = "GET";
        valid_status_codes = [ 200 ];
        follow_redirects = false;
        preferred_ip_protocol = "ip4";
        ip_protocol_fallback = false;
        headers.Host = fqdn name;
        tls_config.server_name = fqdn name;
      };
    }
  ) net.services
  # Each name asked of a public resolver, which must have no record for it,
  # over TLS to the one core5 already uses, so the names never cross the wire
  # readable. PublicNameAnswered reads the answer's records rather than
  # probe_success, which a timeout fails too.
  // lib.listToAttrs (
    lib.concatMap (
      name:
      lib.concatMap (
        type:
        map (
          server:
          lib.nameValuePair (publicName name type server) {
            prober = "dns";
            timeout = "5s";
            dns = {
              transport_protocol = "tcp";
              dns_over_tls = true;
              tls_config.server_name = server;
              preferred_ip_protocol = "ip4";
              ip_protocol_fallback = false;
              query_name = fqdn name;
              query_type = type;
              valid_rcodes = [
                "NOERROR"
                "NXDOMAIN"
              ];
              validate_answer_rrs.fail_if_matches_regexp = [ ".*" ];
            };
          }
        ) tlsNames
      ) recordTypes
    ) (lib.attrNames net.services)
  );

  template = config.sops.templates."blackbox.yml";

  # nixpkgs' check reads the configuration at evaluation, which a rendered
  # path is not. This checks the template, where the domain is a placeholder.
  checked = pkgs.runCommand "blackbox-config-check" {
    nativeBuildInputs = [ pkgs.buildPackages.prometheus-blackbox-exporter ];
  } "blackbox_exporter --config.check --config.file ${template.file} && touch $out";

  # The exporter's /probe, with each target's module as a parameter. Each
  # keeps the labels it is given, `instance` among them, rather than the
  # exporter's own. None carries the domain or a fleet address.
  probes = job: targets: {
    job_name = "probe-${job}";
    metrics_path = "/probe";
    static_configs = map (t: {
      targets = [ t.target ];
      labels = t.labels // {
        __param_module = t.module;
      };
    }) targets;
    relabel_configs = [
      {
        source_labels = [ "__address__" ];
        target_label = "__param_target";
      }
      {
        target_label = "__address__";
        replacement = address;
      }
    ];
  };
in
{
  sops.secrets.services-domain = { };
  sops.templates."blackbox.yml" = {
    content = builtins.toJSON settings;
    restartUnits = [ "${unit}.service" ];
  };

  services.prometheus.exporters.blackbox = {
    enable = true;
    listenAddress = "127.0.0.1";
    port = net.ports.blackboxExporter;
    enableConfigCheck = false;
    configFile = "/run/credentials/${unit}.service/blackbox.yml";
  };

  # The rendered path never changes, so a changed template restarts the
  # exporter through these, as it does at activation through restartUnits.
  systemd.services.${unit} = {
    restartTriggers = [
      template.file
      checked
    ];
    serviceConfig.LoadCredential = "blackbox.yml:${template.path}";
  };

  services.victoriametrics.prometheusConfig.scrape_configs = [
    # Each resolver through AdGuard, at its address on port 53, as a client
    # on servers asks it. The resolvers open 53 on their LAN interface to
    # everyone, so this needs no rule of its own.
    (probes "resolver" (
      map (name: {
        target = net.hosts.${name}.ip;
        module = "resolver";
        labels.instance = name;
      }) net.resolvers
    ))
    # The two public resolvers, by address, which needs no lookup. What
    # leaves the house is an echo request to each every 30 seconds, from the
    # WAN address, as any ping would.
    (probes "ping" (
      map (ip: {
        target = ip;
        module = "ping";
        labels.instance = ip;
      }) net.publicResolvers
    ))
    # `instance` is the service's host, so HostDown holds its probes back.
    (probes "https" (
      lib.mapAttrsToList (name: s: {
        target = "https://${net.hosts.${s.host}.ip}${s.probe}";
        module = "https-${name}";
        labels = {
          instance = s.host;
          service = name;
        };
      }) net.services
    ))
    # Every 5 minutes: a resolver caches a name's absence for minutes at a
    # time, so asking more often mostly reads its cache.
    (
      probes "public-name" (
        lib.concatMap (
          r:
          lib.concatMap (
            name:
            map (type: {
              target = r.ip;
              module = publicName name type r.name;
              labels = {
                instance = r.ip;
                service = name;
                inherit type;
              };
            }) recordTypes
          ) (lib.attrNames net.services)
        ) net.encryptedResolvers
      )
      // {
        scrape_interval = "5m";
      }
    )
  ];
}
