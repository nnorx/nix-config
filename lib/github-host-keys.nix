# GitHub's published SSH host key, from https://api.github.com/meta, as a
# known_hosts line. Pinned rather than accepted on first use: a fetch or push
# that trusts whatever answers on port 22 can be pointed elsewhere. Used by
# the off-box pushes (modules/offbox-push.nix) and root's fetch of this flake
# (modules/nix-config-key.nix), which both pin ssh-ed25519.
''
  github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
''
