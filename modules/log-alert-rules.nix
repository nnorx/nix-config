# The alerts over the fleet's journals in VictoriaLogs: the rules
# vmalert-logs evaluates on the collector (modules/alerting.nix), as vmalert's
# rule file. tests/log-alerts.nix runs each against real journal lines.
#
# Each security query counts the matching lines by host over its window, which is also
# how long the alert holds after the last of them, so a burst is one push. A
# line uploaded later than its window, after core5 or the link was down, is in
# the store but raises nothing.
#
# `instance` is the line's `_HOSTNAME`, the name the sending host gives itself,
# and only a name in `metricsTargets` becomes one: any other raises
# JournalUnknownHost, which names nothing. The address, user and key a line
# names stay in the store, where `fleet-ssh core5` queries them
# (docs/observability.md), and leave the house in neither a label nor an
# annotation.
{ net }:
let
  list = xs: builtins.concatStringsSep ", " (map builtins.toJSON xs);
  known = "_HOSTNAME:in(${list net.metricsTargets})";

  byHost = name: ''
    | filter ${known}
    | stats by (_HOSTNAME) count() as ${name}
    | rename _HOSTNAME as instance
  '';

  # Where the admin machines log in from: their address on trusted, and on the
  # tunnel when away.
  admins = builtins.filter (n: net.devices.${n}.admin or false) (builtins.attrNames net.devices);
  adminAddresses =
    map (n: net.devices.${n}.ip) admins
    ++ builtins.concatMap (
      n: if net.segments.vpn.peers ? ${n} then [ net.segments.vpn.peers.${n} ] else [ ]
    ) admins;

  # A login as the user named for the host (modules/ssh.nix), and not diag's
  # or deploy's, which are fleet-ssh and fleet-deploy. OpenSSH logs it from
  # sshd-session; sshd is its older name.
  logins = window: negate: ''
    _time:${window} SYSLOG_IDENTIFIER:in(sshd, sshd-session) "Accepted"
    | extract "Accepted <_> for <user> from <source> port "
    | filter user:eq_field(_HOSTNAME) ${negate}source:in(${list adminAddresses})
    ${byHost "logins"}
  '';
in
{
  groups = [
    {
      name = "security";
      type = "vlogs";
      interval = "1m";
      rules = [
        {
          # pam_unix's line for each wrong password, whoever typed it.
          alert = "SudoFailed";
          expr = ''
            _time:15m SYSLOG_IDENTIFIER:=sudo "authentication failure"
            ${byHost "failures"}
          '';
          labels.severity = "critical";
          annotations.summary = "sudo refused a password on {{ $labels.instance }}.";
        }
        {
          # Not "Restore Ban", which fail2ban logs for each ban still running
          # when it starts.
          alert = "Fail2banBan";
          expr = ''
            _time:15m _SYSTEMD_UNIT:=fail2ban.service "] Ban " -"Restore Ban"
            ${byHost "bans"}
          '';
          labels.severity = "warning";
          annotations.summary = "fail2ban banned an address on {{ $labels.instance }}.";
        }
        {
          # From an admin machine. The window is an hour, and
          # modules/alerting.nix batches these into one push an hour at most.
          alert = "HostUserLogin";
          expr = logins "1h" "";
          labels.severity = "info";
          annotations.summary = "Someone logged in to {{ $labels.instance }} as its own user over SSH.";
        }
        {
          # From anywhere else, pushed at once.
          alert = "HostUserLoginUnknownSource";
          expr = logins "15m" "-";
          labels.severity = "critical";
          annotations.summary = "Someone logged in to {{ $labels.instance }} as its own user over SSH, not from an admin machine.";
        }
      ];
    }
    {
      name = "journals";
      type = "vlogs";
      interval = "1m";
      rules = [
        {
          # A host up with its upload stopped, or a store taking nothing. A
          # host silent for a whole day drops out, so a retired one stops.
          alert = "JournalSilent";
          expr = ''
            _time:1d ${known}
            | stats by (_HOSTNAME) count() if (_time:30m) as recent
            | filter recent:=0
            | rename _HOSTNAME as instance
          '';
          labels.severity = "warning";
          annotations.summary = "No journal lines from {{ $labels.instance }} for 30 minutes.";
        }
        {
          # Lines under a name the fleet does not have, which stays in the
          # store. The window is how long the alert holds after the last.
          alert = "JournalUnknownHost";
          expr = ''
            _time:1h -${known}
            | stats count() as lines
            | filter lines:>0
          '';
          labels.severity = "warning";
          annotations.summary = "Journal lines arrived from a host the fleet does not have.";
        }
      ];
    }
  ];
}
