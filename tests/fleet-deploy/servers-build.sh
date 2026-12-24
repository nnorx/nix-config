# servers.sh's cases for the build, in a session of its own before anything
# changes, and the flake it builds. run.sh sources this after servers.sh.

# expect_untouched <host>: it still runs, and would boot, what it did, and was
# only ever asked to build.
expect_untouched() {
  [[ $(sessions) == 1 ]] || fail "not one session"
  grep -q 'nixos-rebuild\|deploy-guard arm\|systemctl reboot' "$c/log" && fail "sent a step that changes $1"
  [[ $(<"$c/$1/revision") == "$old" && $(<"$c/$1/staged") == "$old" ]] || fail "$1 changed"
  expect_unarmed "$1"
}

t_server_built_otherwise() {
  servers
  brief review gate firewall
  echo /nix/store/other >"$c/gate/built"
  run gate <<<gate
  expect_status 1
  expect_out "another system than main's as evaluated here"
  expect_untouched gate
}

t_server_build_fails() {
  servers
  brief review vault boot
  touch "$c/vault/build-fails"
  run vault <<<vault
  expect_status 1
  expect_out "the build there failed"
  expect_untouched vault
}

# Not taken for a reboot under way, whether or not the server answers after.
t_server_build_drops() {
  local down
  for down in 0 999; do
    servers
    rm -f "$c/log" "$c/vault/down"
    brief review vault boot
    echo "$down" >"$c/vault/build-drops"
    run vault <<<vault
    expect_status 1
    expect_out "dropped before its build was done; nothing was changed"
    grep -q "waiting for it to come back\|rolls vault back" "$c/out" && fail "took it for a reboot"
    expect_untouched vault
  done
}

# The flake goes into the servers' command lines.
t_server_flake_refused() {
  local f
  for f in "github:nnorx/nix-config" "$flake'; id; '"; do
    servers
    jq --arg f "$f" '.gate.flake = $f' "$c/servers.json" >"$c/s.json"
    mv "$c/s.json" "$c/servers.json"
    run gate <<<y
    expect_status 1
    expect_out "not a git+ssh flake on a branch"
    ! grep -q '^ssh ' "$c/log" || fail "logged in with $f"
  done
}
