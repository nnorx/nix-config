# What btrbk snapshots nightly into `snapshots` (array.nix), and so what the
# offsite drives copy (offsite.nix). `backups` is restic's, whose packs never
# change.
{
  top = "/srv/top";
  snapshotted = [
    "photos"
    "drive"
    "music"
    "phones"
  ];
}
