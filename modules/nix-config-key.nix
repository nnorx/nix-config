# Where every host fetches this flake from, and with what: GitHub over SSH, as
# root, with a key of the host's own. nrs, nrb and the Pis' upgrade all fetch
# system.autoUpgrade.flake as root, and a deploy key reads this repository
# alone.
#
# The key is made on the host at activation, if it is missing, and never
# leaves it. Its public half is world-readable, for `fleet-ssh <host>
# host-status`, and goes on the repo as a read-only deploy key, one per host
# (docs/keys.md). A host whose key GitHub does not know fails its fetch, and
# with it the upgrade, which then alerts as any failed upgrade does.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  dir = "/var/lib/nix-config-key";
  key = "${dir}/id_ed25519";
  remote = "ssh://git@github.com/nnorx/nix-config";
  branch = "main";
in
{
  options.nixConfigKey = {
    path = lib.mkOption {
      type = lib.types.str;
      default = key;
      readOnly = true;
      description = "The host's private key for fetching this flake.";
    };
    knownHosts = lib.mkOption {
      type = lib.types.lines;
      default = import ../lib/github-host-keys.nix;
      internal = true;
      description = "github.com's host keys, as known_hosts lines. A test's stand-in server replaces them.";
    };
  };

  config = {
    # `?ref=` names the branch rather than trusting the remote's HEAD.
    system.autoUpgrade.flake = "git+${remote}?ref=${branch}";

    # Nix meets a failed fetch with a warning and the clone it already has, so
    # a refused key or a changed host key would pass as an upgrade with
    # nothing new. Asking for the branch's head first fails the upgrade. Only
    # where the upgrade exists, or this would define a unit with nothing to run.
    systemd.services.nixos-upgrade = lib.mkIf config.system.autoUpgrade.enable {
      preStart = ''
        git ls-remote --exit-code ${remote} refs/heads/${branch} >/dev/null
      '';
    };

    # A key cut off mid-write would be a private half with no public one, so
    # each half is checked apart.
    system.activationScripts.nix-config-key = ''
      if [ ! -s ${key} ]; then
        mkdir -p -m 0755 ${dir}
        rm -f ${key} ${key}.pub
        ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 -N "" -C "${config.networking.hostName} nix-config" -f ${key}
      fi
      if [ ! -s ${key}.pub ]; then
        ${pkgs.openssh}/bin/ssh-keygen -y -f ${key} >${key}.pub
      fi
      chmod 0600 ${key}
      chmod 0644 ${key}.pub
    '';

    # Root's connections to github.com alone: anyone else's SSH, the off-box
    # pushes' included, is untouched. extraConfig comes first in ssh_config,
    # and ssh keeps the first value it reads, so these win over the global
    # known_hosts. Batch mode, so a refused key fails rather than asking for a
    # password; keepalives, so a stalled fetch fails rather than hangs.
    programs.ssh.extraConfig = ''
      Match host github.com localuser root
        IdentityFile ${key}
        IdentitiesOnly yes
        BatchMode yes
        UserKnownHostsFile ${pkgs.writeText "github-known-hosts" config.nixConfigKey.knownHosts}
        GlobalKnownHostsFile /dev/null
        StrictHostKeyChecking yes
        HostKeyAlgorithms ssh-ed25519
        ConnectTimeout 30
        ServerAliveInterval 15
        ServerAliveCountMax 4
    '';
  };
}
