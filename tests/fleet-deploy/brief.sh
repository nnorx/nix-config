# run.sh's cases for the brief, sourced after its helpers.

t_be_there_needs_name() {
  brief "be there"
  run <<<$'y\ny\ny'
  expect_status 0
  expect_upgrades core4 core5
  expect_out "skipped."
}

t_be_there_typed() {
  brief "be there"
  run lifeline <<<"lifeline"
  expect_status 0
  expect_upgrades lifeline
}

t_review_takes_y() {
  brief review
  run lifeline <<<"y"
  expect_status 0
  expect_upgrades lifeline
}

t_off_main_needs_name() {
  echo "$other" >"$c/lifeline/revision"
  run lifeline <<<"y"
  expect_upgrades
  expect_out "not a commit on main"
  [[ $(evals) == 1 && $(main_evals) == 1 ]] || fail "briefed a revision not on main"
}

# A failed brief wants the name typed, and is made again for the next host.
t_failed_brief_not_reused() {
  touch "$c/eval-fails"
  run lifeline core4 <<<$'y\ny'
  expect_status 0
  expect_upgrades
  expect_out "stand-in evaluation failed"
  expect_out "the brief failed above"
  [[ $(main_evals) == 2 ]] || fail "main not evaluated again for core4"
}

# The base not evaluating makes the brief unknown, as in preflight.
t_base_fails_is_be_there() {
  touch "$c/base-fails"
  run lifeline <<<"y"
  expect_upgrades
  expect_out "the brief for lifeline: be there"
}

# Only the hosts deployed are evaluated, so no home configs either.
t_briefs_only_deploying() {
  run core4 <<<"y"
  [[ $(evals) == 2 && $(grep -c 'eval.nix.* hosts = \[ "core4" \]; }' "$c/log") == 2 ]] || fail "evaluated more than core4"
}

# preflight weighs a change to lib/net.nix against gate, so all hosts are.
t_net_change_briefs_every_host() {
  echo "$older" >"$c/lifeline/revision"
  run lifeline <<<"y"
  grep -q "rev=$older\").nixosConfigurations; }" "$c/log" && grep -q "rev=$main\").nixosConfigurations; }" "$c/log" || fail "not every host by name"
}

t_unreadable_brief_is_be_there() {
  echo 'not json' >"$c/brief.json"
  run lifeline <<<"y"
  expect_upgrades
  expect_out "the brief for lifeline: be there"
}
