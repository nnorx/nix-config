# The system disk unlocks in the initrd through Tang on core5 or lifeline,
# from a clevis binding in the LUKS header made on the host after install, or
# by the passphrase at the console, whichever comes first. Shared with
# tests/vault-unlock.nix, whose VM names its NIC by MAC instead.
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
  luks = config.boot.initrd.luks.devices;
  textfileDir = "/run/fleet-metrics";

  # Servers by host name, never by the address in their URL.
  servers = lib.concatStrings (
    lib.mapAttrsToList (
      name: h:
      lib.optionalString (h ? ip) "'http://${h.ip}:${toString net.ports.tang}') echo ${name} ;;\n"
    ) net.hosts
  );

  # Whether the binding still matches each server's keys, as `clevis luks
  # report` judges it: every key the binding holds for that server is in the
  # server's signed advertisement. report reads the binding as a whole and
  # names no server, so this makes the same comparison per server. A server
  # that does not answer is written apart, for HostDown to explain.
  binding = pkgs.writeShellApplication {
    name = "fleet-tang-binding";
    runtimeInputs = with pkgs; [
      cryptsetup
      jose
      jq
      curl
      coreutils
    ];
    text = ''
      name() {
        case $1 in
        ${servers}
        *) echo other ;;
        esac
      }
      # Each Tang pin's URL and keys, from a JWE's protected header. Under
      # sss, each share is a JWE of its own.
      pins() {
        local header
        header=$(jose b64 dec -i- <<<"''${1%%.*}")
        case $(jq -r .clevis.pin <<<"$header") in
        tang) jq -c .clevis.tang <<<"$header" ;;
        sss) jq -r '.clevis.sss.jwe[]' <<<"$header" | while read -r jwe; do pins "$jwe"; done ;;
        esac
      }
      # The server's keys, once its signature over them checks.
      advertised() {
        local jws keys
        jws=$(curl -sfg --max-time 10 "$1/adv") || return 1
        keys=$(jose fmt --json="$jws" --object --get payload --string --b64load --object --get keys --array --unwind --output=-) || return 1
        printf '%s' "$keys" | jose jwk use --input=- --required --use=verify --output=- |
          jose jws ver --input="$jws" --key=- --all || return 1
        printf '%s' "$keys"
      }
      current() {
        local thp
        for thp in $(printf '%s' "$1" | jose jwk thp --input=-); do
          printf '%s' "$2" | jose jwk thp --input=- --find "$thp" >/dev/null || return 1
        done
      }

      tmp=$(mktemp -p ${textfileDir})
      {
        echo '# HELP fleet_tang_binding_answered Whether a Tang server the disk is bound to answered with signed keys.'
        echo '# TYPE fleet_tang_binding_answered gauge'
        echo '# HELP fleet_tang_binding_current Whether the binding holds keys the server still advertises.'
        echo '# TYPE fleet_tang_binding_current gauge'
        cryptsetup luksDump --dump-json-metadata ${luks.cryptroot.device or ""} |
          jq -r '.tokens[] | select(.type == "clevis") | .jwe.protected' |
          while read -r protected; do pins "$protected"; done |
          while read -r pin; do
            url=$(jq -r .url <<<"$pin")
            server=$(name "$url")
            if keys=$(advertised "$url"); then
              echo "fleet_tang_binding_answered{server=\"$server\"} 1"
              current=0
              if current "$(jq -c .adv <<<"$pin")" "$keys"; then current=1; fi
              echo "fleet_tang_binding_current{server=\"$server\"} $current"
            else
              echo "fleet_tang_binding_answered{server=\"$server\"} 0"
            fi
          done
      } >"$tmp"
      chmod 0644 "$tmp"
      mv "$tmp" ${textfileDir}/tang.prom
    '';
  };
in
{
  # The one wired port takes its role name by driver, not PCI path: it is the
  # only igb device, and a graphics card fitted or pulled renumbers the buses.
  # The initrd gets this file too.
  systemd.network.links."10-${host.iface}" = {
    matchConfig.Driver = "igb";
    linkConfig.Name = host.iface;
  };

  boot.initrd = {
    systemd.enable = true;
    availableKernelModules = [ "igb" ];
    systemd.network = {
      enable = true;
      networks."10-${host.iface}" = {
        matchConfig.Name = host.iface;
        address = [ "${host.ip}/${toString net.segments.${host.segment}.prefixLength}" ];
      };
    };
    # Answers the passphrase request from the binding, retrying until a Tang
    # server answers, while the console prompt stays open. With no binding it
    # does nothing, and the prompt is the way in.
    clevisLuksAskpass = {
      enable = true;
      useTang = true;
    };
  };

  # Daily, and after each boot. Root's, to read the LUKS header. A renewed
  # binding reads stale until the next run: start it by hand.
  systemd.tmpfiles.settings.fleet-metrics.${textfileDir}.d.mode = "0755";
  systemd.services.fleet-tang-binding = lib.mkIf (luks ? cryptroot) {
    description = "Check the system disk's Tang binding for node_exporter";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = import ../../lib/hardening.nix // {
      Type = "oneshot";
      ExecStart = lib.getExe binding;
      ReadWritePaths = [ textfileDir ];
    };
  };
  systemd.timers.fleet-tang-binding = lib.mkIf (luks ? cryptroot) {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "1d";
    };
  };
}
