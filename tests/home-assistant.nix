# Home Assistant on core5 loads the integrations modules/home-assistant.nix
# lists, and neither `cloud` nor `homeassistant_alerts`, the two of
# `default_config`'s that call Home Assistant's servers. Every one of them
# sets up from an empty YAML key, so a name that needs more fails here, and
# so does a Home Assistant upgrade that moves one.
#
# It also checks Home Assistant's side of the proxy's contract, under the HTTP
# settings docs/home-assistant.md has entered in the UI, which are seeded
# into its store here. The proxy itself is tests/vault-proxy.nix's.
#
# `nix build .#checks.x86_64-linux.home-assistant`. It needs KVM, which
# forge's daemon has; CI's vm-tests job runs it on pull requests.
{ net, unstable }:
let
  port = toString net.ports.homeAssistant;
in
{
  name = "home-assistant";

  node.specialArgs = { inherit net unstable; };

  nodes.core5 =
    { lib, pkgs, ... }:
    let
      # .storage/http as Home Assistant 2026.12 writes it once the settings
      # are confirmed in the UI. A new store version is migrated on load.
      seed = pkgs.writeText "http" (
        builtins.toJSON {
          version = 3;
          minor_version = 2;
          key = "http";
          data = {
            stable = {
              server_host = [
                "127.0.0.1"
                "::1"
              ];
              server_port = net.ports.homeAssistant;
              ssl_peer_certificate_remote = false;
              cors_allowed_origins = [ "https://cast.home-assistant.io" ];
              use_x_forwarded_for = true;
              trusted_proxies = [
                "127.0.0.1/32"
                "::1/128"
              ];
              login_attempts_threshold = 5;
              ip_ban_enabled = true;
              ssl_profile = "intermediate_v6";
              use_x_frame_options = true;
              created_at = "2026-01-01T00:00:00+00:00";
              error = null;
              error_message = null;
            };
            pending = null;
            yaml_migration_done = true;
          };
        }
      );
    in
    {
      imports = [ ../modules/home-assistant.nix ];
      virtualisation.memorySize = 2048;
      environment.systemPackages = [ pkgs.curl ];
      systemd.services.home-assistant.preStart = lib.mkBefore ''
        [ -e /var/lib/hass/.storage/http ] || install -D -m 0600 ${seed} /var/lib/hass/.storage/http
      '';
      # Setup and its end are logged at info, under these loggers alone.
      services.home-assistant.config.logger = {
        default = "warning";
        logs."homeassistant.setup" = "info";
        logs."homeassistant.bootstrap" = "info";
        logs."homeassistant.components.http" = "info";
      };
    };

  testScript = ''
    import json

    core5.wait_for_unit("home-assistant.service")
    core5.wait_for_open_port(${port}, timeout=300)
    core5.wait_until_succeeds(
        "journalctl -u home-assistant -o cat | grep -q 'Home Assistant initialized'", timeout=300
    )

    out = core5.succeed("journalctl -u home-assistant -o cat --no-pager")
    core5.log(out)

    for name in ["mobile_app", "webhook", "zeroconf", "usage_prediction"]:
        assert f"Setting up {name}" in out, f"{name} did not set up"

    for name in ["cloud", "homeassistant_alerts"]:
        assert f"Setting up {name}\n" not in out, f"{name} set up"

    for bad in ["Setup failed", "does not support YAML", "Invalid config"]:
        assert bad not in out, bad

    # The stable slot, so no trial is running that would revert it.
    assert "Using stable HTTP config" in out, "HTTP settings not from the stable slot"

    def status(path, client=None, token=None, host="127.0.0.1"):
        headers = ""
        if client:
            headers += f" -H 'X-Forwarded-For: {client}' -H 'X-Forwarded-Proto: https'"
        if token:
            headers += f" -H 'Authorization: Bearer {token}'"
        return core5.succeed(
            f"curl -s -o /dev/null -w '%{{http_code}}'{headers} http://{host}:${port}{path}"
        )

    with subtest("it listens on loopback alone"):
        listeners = core5.succeed("ss -Htln 'sport = :${port}'").splitlines()
        bound = sorted(line.split()[3] for line in listeners)
        assert bound == ["127.0.0.1:${port}", "[::1]:${port}"], bound
        lan = core5.succeed("ip -4 -o addr show dev eth1 | awk '{print $4}' | cut -d/ -f1").strip()
        core5.fail(f"curl -sS --max-time 5 http://{lan}:${port}/manifest.json")

    with subtest("a forwarded request answers, without a login, on either loopback address"):
        for host in ["127.0.0.1", "[::1]"]:
            code = status("/manifest.json", client="192.0.2.20", host=host)
            assert code == "200", f"{host}: {code}"

    with subtest("a ban falls on the forwarded client, never on the proxy"):
        for _ in range(5):
            code = status("/api/", client="192.0.2.10", token="bogus")
            assert code == "401", code
        assert status("/manifest.json", client="192.0.2.10") == "403"
        assert status("/manifest.json", client="192.0.2.11") == "200"
        assert status("/manifest.json") == "200"
        bans = core5.succeed("cat /var/lib/hass/ip_bans.yaml")
        core5.log(bans)
        assert "192.0.2.10" in bans
        for other in ["192.0.2.11", "127.0.0.1", "::1"]:
            assert other not in bans, other

    with subtest("no HTTP repair issue, and the store as seeded"):
        # Stopping flushes the registries' delayed saves.
        core5.succeed("systemctl stop home-assistant")
        store = json.loads(core5.succeed("cat /var/lib/hass/.storage/http"))["data"]
        assert store["pending"] is None and store["yaml_migration_done"], store
        assert store["stable"]["login_attempts_threshold"] == 5, store
        issues = json.loads(
            core5.succeed("cat /var/lib/hass/.storage/repairs.issue_registry || echo '{\"data\": {\"issues\": []}}'")
        )["data"]["issues"]
        http = [i for i in issues if i["domain"] == "http"]
        assert not http, http
  '';
}
