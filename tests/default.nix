# The flake's checks.x86_64-linux. Preflight's flake check only evaluates
# these. check.yml's `vm-tests` job builds, and so runs, every attribute here
# on pull requests, so a new test needs no workflow edit.
# `nix run .#merge-gate` builds them on forge before `pr-handoff merge` merges.
# cache-vm-tests.yml builds them on main and pushes them to Cachix, so a pull
# request copies each test whose inputs it leaves alone instead of running it.
# To run one locally, on a machine with KVM:
# `nix build --no-link .#checks.x86_64-linux.<name>`.
{
  pkgs,
  unstable,
  net,
  sops-nix,
}:
pkgs.lib.genAttrs
  [
    "gate-dns"
    "gate-dhcp"
    "gate-metrics"
    "gate-iot-egress"
    "gate-govee"
    "gate-servers-egress"
    "gate-trusted-admin"
    "gate-tunnel"
    "gate-exit"
    "deploy-agent"
    "deploy-guard"
    "diag-login"
    "dns-metrics"
    "forge-dns"
    "core5-dns"
    "unbound-root-zone"
    "tang"
    "vault-unlock"
    "vault-array"
    "vault-offsite"
    "vault-immich"
    "vault-navidrome"
    "vault-opencloud"
    "vault-proxy"
    "alerting"
    "grafana"
    "home-assistant"
    "journal-upload"
    "log-alerts"
    "sops-pq"
    "unifi-podman"
  ]
  (
    name:
    let
      test = import ./${name}.nix;
    in
    # Each test gets the arguments it names: most take `net`, grafana takes
    # `unstable` too, sops-pq and vault-opencloud take `sops-nix`, gate-tunnel
    # takes `lib`, and deploy-agent takes none.
    pkgs.testers.runNixOSTest (
      test (
        builtins.intersectAttrs (builtins.functionArgs test) {
          inherit net unstable sops-nix;
          inherit (pkgs) lib;
        }
      )
    )
  )
// {
  # Not a VM: vmalert-tool, in the build.
  alert-rules = import ./alert-rules.nix { inherit pkgs net; };
}
