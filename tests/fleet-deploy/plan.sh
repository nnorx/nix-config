# run.sh's cases for the plan and what runs at once, sourced after its helpers.

# One line answers for every host and every reboot: a later question would
# find stdin ended, and skip.
t_all_answers_up_front() {
  brief "be there" core5 reboot
  touch "$c/core5/kernel"
  run <<<'y core5 reboot'
  expect_status 0
  expect_upgrades lifeline core4 core5
  grep -q 'deploy@core5 reboot' "$c/log" || fail "core5 not rebooted"
  for h in "${pis[@]}"; do [[ $(<"$c/$h/revision") == "$main" ]] || fail "$h not on main"; done
  grep -qE '^ +core5 +[0-9a-f]{12} +upgrade +be there +needed$' "$c/out" || fail "no reboot needed in the plan"
  [[ $(grep -n 'Add reboot' "$c/out" | cut -d: -f1) -lt $(grep -n 'upgrading' "$c/out" | head -1 | cut -d: -f1) ]] ||
    fail "asked after a host started"
  [[ $(tail -c 1 "$c/out") == $'\a' ]] || fail "no bell at the end"
}

# The canary alone, then the rest at once, each line its host's.
t_canary_then_the_rest() {
  run <<<y
  expect_status 0
  expect_out "lifeline, the canary"
  expect_out "==> core4 core5"
  grep -qE '^core4 +upgrading' "$c/out" || fail "core4's lines not its own"
}

# A typo deploys nothing rather than the hosts it did not misspell.
t_unknown_word_deploys_nothing() {
  brief "be there" core4
  run <<<'y core'
  expect_status 0
  expect_upgrades
}

# core5 is upgrading when core4 fails: its upgrade is waited for, and its
# reboot not asked for.
t_other_fails_while_one_runs() {
  touch "$c/core4/upgrade-fails" "$c/core5/kernel"
  echo "core5 is upgrading" >"$c/core5/upgrade-waits"
  run <<<'y reboot'
  expect_status 1
  expect_upgrades lifeline core4 core5
  expect_out "core4 failed, so no host"
  expect_out "left staged, since core4 failed"
  grep -q 'deploy@core5 reboot' "$c/log" && fail "core5 rebooted after core4 failed"
  grep -qE '^ +core4 +failed' "$c/out" || fail "core4 not failed in the table"
}

# A kernel the upgrade stages is rebooted for only as the plan's answer said.
t_staged_reboot_decided_at_plan() {
  touch "$c/lifeline/kernel"
  run <<<$'y\ny'
  expect_status 0
  expect_upgrades lifeline core4 core5
  grep -q 'deploy@lifeline reboot' "$c/log" && fail "rebooted without reboot in the answer"
  expect_out "left staged"
}

t_staged_reboot() {
  touch "$c/lifeline/kernel"
  run lifeline <<<'y reboot'
  expect_status 0
  expect_upgrades lifeline
  grep -q 'deploy@lifeline reboot' "$c/log" || fail "no reboot"
  [[ $(<"$c/lifeline/revision") == "$main" ]] || fail "lifeline did not boot main"
  expect_out "down; waiting"
}

# Inside the window the upgrade's own reboot needs no answer.
t_window_reboot_in_plan() {
  echo 03:15 >"$c/now"
  brief review lifeline reboot
  run lifeline </dev/null
  grep -qE '^ +lifeline +[0-9a-f]{12} +upgrade +review +by itself$' "$c/out" || fail "no reboot by itself in the plan"
}

# main staged already: deploying it is the reboot, which takes reboot in the
# answer, and the brief still decides whether its name is needed.
t_staged_only() {
  echo "$main" >"$c/lifeline/next-boot"
  echo yes >"$c/lifeline/staged"
  run lifeline <<<'y reboot'
  expect_status 0
  expect_upgrades
  grep -q 'deploy@lifeline reboot' "$c/log" || fail "no reboot"
}

t_staged_only_without_reboot() {
  echo "$main" >"$c/lifeline/next-boot"
  echo yes >"$c/lifeline/staged"
  run lifeline <<<y
  expect_status 0
  grep -q 'deploy@lifeline reboot' "$c/log" && fail "rebooted without reboot in the answer"
  expect_out "left staged"
}

t_staged_only_needs_brief() {
  brief "be there"
  echo "$main" >"$c/lifeline/next-boot"
  echo yes >"$c/lifeline/staged"
  run lifeline <<<'y reboot'
  expect_status 0
  grep -q 'deploy@lifeline reboot' "$c/log" && fail "rebooted on a y"
  [[ $(evals) == 2 ]] || fail "no brief"
  true
}
