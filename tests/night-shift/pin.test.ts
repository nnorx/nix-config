// pin.ts and gitAt: git in an agent's worktree reads the repository's own
// .git, whatever the worktree's .git file or its admin directory's commondir
// say. A copy of .git whose config runs a command stands in for what an agent
// could plant; tests/pr-handoff/pin.sh and tests/fleet-deploy have the same
// for those tools.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, cpSync, existsSync, mkdtempSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { pin } from "../../pkgs/night-shift/src/pin.ts";
import { discardStart, onBranch } from "../../pkgs/night-shift/src/repo.ts";
import { git, gitAt } from "../../pkgs/night-shift/src/util.ts";

const env = { ...process.env, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1" };
const sh = (dir: string, ...args: string[]) => {
  const r = spawnSync("git", ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.invalid", ...args], { env, encoding: "utf8" });
  assert.equal(r.status, 0, r.stderr);
  return r.stdout.trim();
};

/** repo with its worktree wt on branch topic, and a copy of its .git, fake, whose config runs planted.sh. */
function scratch(body: (d: string) => void): void {
  const d = mkdtempSync(join(tmpdir(), "night-shift-pin."));
  try {
    sh(d, "init", "--quiet", "repo");
    sh(`${d}/repo`, "commit", "--quiet", "--allow-empty", "-m", "base");
    sh(`${d}/repo`, "worktree", "add", "--quiet", "-b", "topic", `${d}/wt`);
    cpSync(`${d}/repo/.git`, `${d}/fake`, { recursive: true });
    writeFileSync(`${d}/planted.sh`, `#!/bin/sh\ntouch '${d}/planted'\n`);
    chmodSync(`${d}/planted.sh`, 0o755);
    sh(d, "config", "--file", `${d}/fake/config`, "core.fsmonitor", `${d}/planted.sh`);
    body(d);
  } finally {
    rmSync(d, { recursive: true, force: true });
  }
}

function plantGitFile(d: string): void {
  cpSync(`${d}/repo/.git/worktrees/wt`, `${d}/fake-admin`, { recursive: true });
  writeFileSync(`${d}/fake-admin/commondir`, `${d}/fake\n`);
  writeFileSync(`${d}/wt/.git`, `gitdir: ${d}/fake-admin\n`);
}

function plantCommonDir(d: string): void {
  writeFileSync(`${d}/repo/.git/worktrees/wt/commondir`, `${d}/fake\n`);
}

for (const [name, plant] of [[".git file", plantGitFile], ["commondir", plantCommonDir]] as const) {
  test(`gitAt: a worktree whose ${name} leads to a planted config: the plant never runs`, () => {
    scratch((d) => {
      plant(d);
      assert.equal(gitAt(`${d}/repo`, `${d}/wt`, "status", "--porcelain").status, 0);
      assert.equal(onBranch(`${d}/repo`, `${d}/wt`, "topic"), true);
      assert.equal(existsSync(`${d}/planted`), false, "gitAt ran the planted fsmonitor");
      // And the plant works: plain git there runs it.
      git(`${d}/wt`, "status", "--porcelain");
      assert.equal(existsSync(`${d}/planted`), true, "the plant did not take");
    });
  });
}

test("discardStart: a worktree whose commondir leads to a planted config goes, and the plant never runs", () => {
  scratch((d) => {
    plantCommonDir(d);
    assert.equal(discardStart(`${d}/repo`, `${d}/wt`, "topic", sh(`${d}/repo`, "rev-parse", "topic")), "");
    assert.equal(existsSync(`${d}/wt`), false, "the worktree is still there");
    assert.equal(existsSync(`${d}/planted`), false, "git worktree remove ran the planted fsmonitor");
  });
});

test("pin: the main checkout and its worktree, nothing else", () => {
  scratch((d) => {
    const common = `${d}/repo/.git`;
    assert.deepEqual(pin(`${d}/repo`, `${d}/repo`), { GIT_DIR: common, GIT_COMMON_DIR: common, GIT_WORK_TREE: `${d}/repo` });
    assert.deepEqual(pin(`${d}/repo`, `${d}/wt`), { GIT_DIR: `${common}/worktrees/wt`, GIT_COMMON_DIR: common, GIT_WORK_TREE: `${d}/wt` });
    sh(d, "init", "--quiet", "other");
    assert.equal(pin(`${d}/repo`, `${d}/other`), undefined, "another repository");
    assert.equal(pin(`${d}/other`, `${d}/wt`), undefined, "a worktree of another repository");
    assert.equal(gitAt(`${d}/other`, `${d}/wt`, "status").status, 1);
  });
});

test("pin: an admin directory that is a link is not followed", () => {
  scratch((d) => {
    renameSync(`${d}/repo/.git/worktrees/wt`, `${d}/aside`);
    symlinkSync(`${d}/aside`, `${d}/repo/.git/worktrees/wt`);
    assert.equal(pin(`${d}/repo`, `${d}/wt`), undefined);
  });
});
