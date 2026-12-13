# sops and sops-nix with age's hybrid post-quantum recipients (ML-KEM-768 +
# X25519). sops encrypts to `age1pq1...` recipients from .sops.yaml, and a
# host whose only identity is a hybrid one in sops.age.keyFile, with no SSH
# host key, decrypts at activation and with the sops CLI.
#
# sops wraps the data key once per recipient, so a sops file is post-quantum
# only if every `sops.age[].enc` is. age-inspect shows that per stanza: all
# `mlkem768x25519` in pq.yaml, an `X25519` beside it in mixed.yaml.
#
# `nix build .#checks.x86_64-linux.sops-pq`. It needs KVM, which forge's
# daemon has; CI's vm-tests job runs it on pull requests.
{ sops-nix }:
{
  name = "sops-pq";

  nodes.machine =
    { pkgs, ... }:
    let
      # Stand-in keys, made at build time. The identity reaches the store,
      # which a real host key never does.
      fixtures =
        pkgs.runCommand "sops-pq-fixtures"
          {
            nativeBuildInputs = [
              pkgs.age
              pkgs.sops
            ];
          }
          ''
            mkdir -p $out/etc && cd $out/etc
            age-keygen -pq -o ../host.key
            age-keygen -y ../host.key > pq.pub
            age-keygen -pq=false -o ../classical.key
            age-keygen -y ../classical.key > classical.pub
            cat > .sops.yaml <<EOF
            creation_rules:
              - path_regex: pq\.yaml$
                age: $(cat pq.pub)
              - path_regex: mixed\.yaml$
                age: $(cat pq.pub),$(cat classical.pub)
            EOF
            for f in pq mixed; do
              echo 'token: stand-in' > $f.yaml
              sops --encrypt --in-place $f.yaml
            done
            rm ../classical.key
          '';
    in
    {
      imports = [ sops-nix.nixosModules.sops ];

      environment.systemPackages = [
        pkgs.age
        pkgs.sops
        pkgs.yq-go
      ];
      environment.etc.sops-pq.source = "${fixtures}/etc";

      system.activationScripts.hybridKey.text = ''
        install -D -m 600 ${fixtures}/host.key /var/lib/sops-nix/key.txt
      '';
      system.activationScripts.setupSecrets.deps = [ "hybridKey" ];

      sops = {
        defaultSopsFile = "${fixtures}/etc/pq.yaml";
        age.keyFile = "/var/lib/sops-nix/key.txt";
        age.sshKeyPaths = [ ];
        gnupg.sshKeyPaths = [ ];
        secrets.token = { };
      };
    };

  testScript = ''
    import json

    machine.wait_for_unit("multi-user.target")
    machine.succeed("grep -q '^AGE-SECRET-KEY-PQ-1' /var/lib/sops-nix/key.txt")
    machine.succeed("test ! -e /etc/ssh/ssh_host_ed25519_key")

    with subtest("sops-nix decrypts at activation with the hybrid identity"):
        assert machine.succeed("cat /run/secrets/token").strip() == "stand-in"

    with subtest("the sops CLI decrypts with it"):
        out = machine.succeed(
            "SOPS_AGE_KEY_FILE=/var/lib/sops-nix/key.txt"
            " sops --decrypt --extract '[\"token\"]' /etc/sops-pq/pq.yaml"
        )
        assert out.strip() == "stand-in", out

    def stanzas(f):
        n = int(machine.succeed(f"yq '.sops.age | length' {f}"))
        return sorted(
            (r["stanza_types"][0], r["postquantum"])
            for r in (
                json.loads(machine.succeed(f"yq '.sops.age[{i}].enc' {f} | age-inspect --json"))
                for i in range(n)
            )
        )

    with subtest("age-inspect: hybrid recipients alone are post-quantum"):
        got = stanzas("/etc/sops-pq/pq.yaml")
        assert got == [("mlkem768x25519", "yes")], got

    with subtest("age-inspect: a classical recipient beside them is not"):
        got = stanzas("/etc/sops-pq/mixed.yaml")
        assert got == [("X25519", "no"), ("mlkem768x25519", "yes")], got

    with subtest("plain age refuses to mix the two in one file"):
        machine.fail(
            "echo x | age -R /etc/sops-pq/pq.pub -R /etc/sops-pq/classical.pub"
        )
  '';
}
