# A stand-in for GitHub, for the VM tests that fetch this repository over SSH.
# Not a test itself, so not in tests/default.nix. An sshd that answers for
# github.com, with git-shell and the repo, and a host key the client pins in
# place of GitHub's.
#
# A test takes `node` as its `github` node, imports `client` on the machine
# that fetches, and puts `script` ahead of its own test script.
let
  sshKeys = pkgs: import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
in
{
  node =
    { pkgs, ... }:
    {
      services.openssh.enable = true;
      environment.etc."ssh/ssh_host_ed25519_key" = {
        source = (sshKeys pkgs).snakeOilEd25519PrivateKey;
        mode = "0600";
      };
      users.users.git = {
        isNormalUser = true;
        shell = "${pkgs.git}/bin/git-shell";
      };
      environment.systemPackages = [ pkgs.git ];
    };

  client =
    { nodes, pkgs, ... }:
    {
      imports = [ ../../modules/nix-config-key.nix ];
      networking.hosts.${nodes.github.networking.primaryIPAddress} = [ "github.com" ];
      nixConfigKey.knownHosts = "github.com ${(sshKeys pkgs).snakeOilEd25519PublicKey}";
    };

  script = ''
    import contextlib
    import shlex

    def as_git(cmd):
        """Runs `cmd` on the stand-in GitHub as its git user, from its home."""
        return github.succeed("cd /home/git && runuser -u git -- env HOME=/home/git sh -ec " + shlex.quote(cmd))

    def commit(message):
        """Commits to main on the stand-in and returns the commit's id."""
        as_git(
            f"cd work && echo {shlex.quote(message)} >>notes && git add -A"
            f" && git -c user.name=test -c user.email=test@example.invalid commit -qm {shlex.quote(message)}"
            " && git push -q origin main"
        )
        return as_git("git -C work rev-parse HEAD").strip()

    def start_github():
        """Waits for the stand-in, makes its repo, and returns main's first commit."""
        github.wait_for_unit("sshd.service")
        # Where the URL's path points: an ssh:// URL names it from the root.
        github.succeed("install -d -o git /nnorx")
        as_git(
            "git init -q --bare -b main /nnorx/nix-config.git"
            " && git init -q -b main work"
            " && git -C work remote add origin /nnorx/nix-config.git"
            " && echo '{ outputs = _: { }; }' >work/flake.nix"
            " && mkdir -m 0700 .ssh"
        )
        return commit("first")

    def add_deploy_key(pub):
        """Nick's part: a host's public half goes on the repo as a deploy key."""
        as_git(f"echo {shlex.quote(pub)} >.ssh/authorized_keys")

    @contextlib.contextmanager
    def key_withdrawn():
        """The deploy key off the repo, then back."""
        as_git("mv .ssh/authorized_keys .ssh/withdrawn")
        yield
        as_git("mv .ssh/withdrawn .ssh/authorized_keys")

    @contextlib.contextmanager
    def another_host_key():
        """A server with a host key other than the pinned one, then the pinned one again."""
        github.succeed(
            "mv /etc/ssh/ssh_host_ed25519_key /root/pinned"
            " && ssh-keygen -q -t ed25519 -N ''' -f /etc/ssh/ssh_host_ed25519_key"
            " && systemctl restart sshd"
        )
        yield
        github.succeed("mv /root/pinned /etc/ssh/ssh_host_ed25519_key && systemctl restart sshd")
  '';
}
