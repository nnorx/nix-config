# Kea's lines name each client's MAC and lease, the unlogged segments'
# among them, so they stay on gate, in a journal of their own that
# modules/journal-upload.nix does not read, kept as gate's main one is:
# `sudo journalctl --namespace=kea -u kea-dhcp4-server`.
# tests/journal-upload.nix runs this file.
{
  systemd.services.kea-dhcp4-server.serviceConfig.LogNamespace = "kea";
  environment.etc."systemd/journald@kea.conf".text = ''
    [Journal]
    Storage=persistent
    SystemMaxUse=1G
    MaxRetentionSec=3month
  '';

  # Root's alone, not systemd-journal's as the main journal is, so diag
  # (modules/diag-login.nix) reads no MAC. The instance sets its directory's
  # mode at each start, which would undo a tmpfiles rule.
  systemd.services."systemd-journald@kea" = {
    overrideStrategy = "asDropin";
    serviceConfig.LogsDirectoryMode = "0700";
  };
}
