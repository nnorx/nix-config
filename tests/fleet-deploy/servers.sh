# run.sh's cases for gate and vault (pkgs/fleet-deploy/src/servers.ts),
# sourced after its helpers. Each case begins with `servers`, which gives it
# the two, running the commit before main. ./stub-servers.sh stands in for
# them.

# Each server's system.autoUpgrade.flake.
flake="git+ssh://git@github.com/nnorx/nix-config?ref=main"

servers() {
  jq -n --arg g "$(toplevel gate)" --arg v "$(toplevel vault)" --arg f "$flake" \
    '{gate: {toplevel: $g, tang: false, flake: $f}, vault: {toplevel: $v, tang: true, flake: $f}}' >"$c/servers.json"
  for h in gate vault; do
    mkdir -p "$c/$h"
    echo "$old" >"$c/$h/revision"
    echo "$old" >"$c/$h/staged"
    echo none >"$c/$h/failed"
  done
}

sessions() { grep -c '^ssh -t ' "$c/log" || true; }
session_of() { grep -- "^ssh -t .* -- $1 sudo -v" "$c/log" || true; }
confirmed() { grep -q -- "^ssh -t .* -- $1 sudo deploy-guard confirm" "$c/log"; }
expect_main() { [[ $(<"$c/$1/revision") == "$main" ]] || fail "$1 not on main"; }
expect_unarmed() { [[ ! -e $c/$1/armed && ! -e $c/$1/countdown ]] || fail "$1 left armed"; }

# expect_steps <target> <step>...: its deploy session has these steps, in order.
expect_steps() {
  local rest
  rest=$(session_of "$1")
  shift
  [[ -n $rest ]] || fail "no deploy session"
  for s in "$@"; do
    [[ $rest == *"$s"* ]] || fail "no '$s' in the session, or out of order"
    rest=${rest#*"$s"}
  done
}

t_server_switch() {
  servers
  run gate <<<y
  expect_status 0
  expect_steps gate "sudo -v" \
    "sudo nix build --no-link --print-out-paths --accept-flake-config '$flake&rev=$main#nixosConfigurations.gate.config.system.build.toplevel'" \
    "= '$(toplevel gate)' ]" "nixos-rebuild switch --flake '$flake&rev=$main#gate'"
  grep -q 'deploy-guard arm' "$c/log" && fail "armed a plain switch"
  confirmed gate && fail "confirmed what was not armed"
  # Here, main evaluates as fetched, and nothing reads GitHub without a key.
  grep -q 'github:' "$c/log" && fail "something read github:"
  expect_main gate
}

t_server_firewall_arms_and_switches() {
  servers
  brief review gate firewall
  run gate <<<gate
  expect_status 0
  expect_steps gate "nix build" "deploy-guard arm 15" "nixos-rebuild switch"
  confirmed gate || fail "not confirmed"
  expect_main gate
  expect_unarmed gate
}

# Arming is never taken by y.
t_server_armed_needs_name() {
  servers
  brief review gate access
  run gate <<<y
  expect_status 0
  [[ $(sessions) == 0 ]] || fail "deployed on y"
  grep -q '^ssh .*nix build' "$c/log" && fail "built on y"
  true
}

t_server_boot_reboots_and_confirms() {
  servers
  brief review vault boot
  run vault <<<vault
  expect_status 0
  expect_steps vault "nix build" "systemctl start fleet-tang-binding" "tang.prom" "nixos-rebuild boot" "deploy-guard arm 15" "systemctl reboot"
  expect_out "down; waiting"
  confirmed vault || fail "not confirmed"
  expect_main vault
  expect_unarmed vault
}

# Only a host bound to Tang checks it.
t_server_network_reboots_gate() {
  servers
  brief review gate network
  run gate <<<gate
  expect_status 0
  expect_steps gate "nixos-rebuild boot" "deploy-guard arm" "systemctl reboot"
  grep -q '^ssh .*fleet-tang-binding' "$c/log" && fail "gate checked Tang"
  confirmed gate || fail "not confirmed"
}

# The plan's addressing finding asks that gate be deployed, not rebooted.
t_server_addressing_plan_switches() {
  servers
  brief "be there" gate stub
  jq '.plan = [{level: "be there", area: "addressing"}]' "$c/brief.json" >"$c/plan.json"
  mv "$c/plan.json" "$c/brief.json"
  run gate <<<y
  expect_status 0
  expect_steps gate "sudo -v" "nixos-rebuild switch"
  grep -q 'deploy-guard arm\|systemctl reboot' "$c/log" && fail "armed or rebooted for the plan's addressing"
  expect_main gate
}

t_server_no_brief_reboots() {
  servers
  echo "$other" >"$c/gate/revision"
  run gate <<<gate
  expect_status 0
  expect_out "no brief"
  expect_steps gate "nixos-rebuild boot" "deploy-guard arm" "systemctl reboot"
}

t_server_new_failure_not_confirmed() {
  servers
  brief review gate boot
  echo unbound.service >"$c/gate/fails-during"
  run gate <<<gate
  expect_status 1
  expect_out "failed during the deploy: unbound.service"
  expect_out "deploy-guard rolls gate back"
  confirmed gate && fail "confirmed"
  true
}

t_server_back_on_another_revision() {
  servers
  brief review gate boot
  echo "$old" >"$c/gate/comes-back-on"
  run gate <<<gate
  expect_status 1
  expect_out "not main"
  confirmed gate && fail "confirmed"
  true
}

t_server_never_back() {
  servers
  brief review vault reboot
  touch "$c/vault/never-back"
  run vault <<<vault
  expect_status 1
  expect_out "has not answered at vault for 10 minutes"
  expect_out "Unlocking"
  confirmed vault && fail "confirmed"
  [[ -e $c/vault/armed ]] || fail "the arm did not stay"
}

t_server_tang_unanswered() {
  servers
  brief review vault boot
  touch "$c/vault/tang-fails"
  run vault <<<vault
  expect_status 1
  expect_out "no Tang server answered"
  grep -q 'nixos-rebuild boot' "$c/log" || fail "no session"
  [[ $(<"$c/vault/staged") == "$old" ]] || fail "staged main"
  expect_unarmed vault
}

t_server_armed_already() {
  servers
  touch "$c/gate/armed"
  run gate <<<y
  expect_status 1
  expect_out "armed from a deploy not yet confirmed"
  grep -q 'nix build' "$c/log" && fail "went on"
  true
}

t_servers_gate_first() {
  servers
  run vault gate <<<y
  expect_status 0
  [[ $(grep -om1 -- '-- [a-z]* sudo -v' "$c/log") == "-- gate sudo -v" ]] || fail "gate not first"
  expect_main gate
  expect_main vault
}

t_server_failure_starts_no_other() {
  servers
  touch "$c/gate/switch-fails"
  run gate vault <<<y
  expect_status 1
  expect_out "the switch on gate failed"
  [[ -z $(session_of vault) ]] || fail "vault started"
}

t_server_lockout_not_confirmed() {
  servers
  brief review gate access
  touch "$c/gate/lockout"
  run gate <<<gate
  expect_status 1
  expect_out "power-cycling gate"
  confirmed gate && fail "confirmed"
  [[ -e $c/gate/armed ]] || fail "the arm did not stay"
}

t_server_sudo_refused() {
  servers
  touch "$c/gate/sudo-fails"
  run gate <<<y
  expect_status 1
  expect_out "sudo did not take the password"
}

# Away, gate is gate-vpn, and takes a switch alone.
t_server_away_switches_gate() {
  servers
  touch "$c/away"
  run gate <<<y
  expect_status 0
  expect_steps gate-vpn "nixos-rebuild switch"
  grep -q -- '-- gate host-status' "$c/log" && fail "reached gate at home"
  true
}

t_server_away_refuses_gate_arm() {
  servers
  touch "$c/away"
  brief review gate firewall
  run gate <<<gate
  expect_status 0
  expect_out "deploy it from home"
  [[ $(sessions) == 0 ]] || fail "deployed gate from away"
}

t_server_away_reboots_vault() {
  servers
  touch "$c/away"
  brief review vault boot
  run vault <<<vault
  expect_status 0
  expect_out "cannot be fixed until you are home"
  confirmed vault || fail "not confirmed"
}

# The commit is origin's main, not a local one past it.
t_server_main_from_origin() {
  servers
  git -C "$c/checkout" commit --quiet --allow-empty -m local
  run gate <<<y
  expect_status 0
  expect_steps gate "&rev=$main#gate"
}

t_servers_and_pis_apart() {
  servers
  run gate core4 </dev/null
  expect_status 1
  expect_out "deploy in separate runs"
  grep -q '^ssh ' "$c/log" && fail "logged in somewhere"
  true
}

t_server_has_no_hold() {
  servers
  run hold gate </dev/null
  expect_status 1
  expect_out "only the Pis have a deploy login"
}

t_server_unknown() {
  servers
  run nas </dev/null
  expect_status 1
  expect_out "nas is neither a Pi nor a server"
}

# The login can answer before the countdown starts: waited for, a while.
t_server_countdown_late() {
  servers
  brief review gate boot
  echo 3 >"$c/gate/countdown-late"
  run gate <<<gate
  expect_status 0
  confirmed gate || fail "not confirmed"
}

t_server_countdown_never() {
  servers
  brief review gate boot
  echo 99 >"$c/gate/countdown-late"
  run gate <<<gate
  expect_status 1
  expect_out "not as this deploy left it"
  confirmed gate && fail "confirmed"
  true
}
