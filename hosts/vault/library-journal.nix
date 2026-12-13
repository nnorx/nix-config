# The photo, music and drive services' lines can name the libraries' files, so they
# stay on vault, in a journal of their own that modules/journal-upload.nix
# does not read: `sudo journalctl --namespace=library -u <unit>`.
# tests/journal-upload.nix runs this file.
{ lib, ... }:
let
  units = [
    "navidrome"
    "immich-server"
    "immich-machine-learning"
    "opencloud"
  ];
in
{
  systemd.services =
    lib.genAttrs units (_: {
      serviceConfig.LogNamespace = "library";
    })
    // {
      # Root's alone, as Kea's on gate (hosts/gate/kea-journal.nix): the
      # instance sets its directory's mode at each start.
      "systemd-journald@library" = {
        overrideStrategy = "asDropin";
        serviceConfig.LogsDirectoryMode = "0700";
      };
    };
  environment.etc."systemd/journald@library.conf".text = ''
    [Journal]
    Storage=persistent
    SystemMaxUse=200M
    MaxRetentionSec=3month
  '';
}
