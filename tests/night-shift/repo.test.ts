// readAgentBytes and night-shift-read-at, the helper it reads through, with
// links, a FIFO, and a directory swapped for a link as the read starts.
// forge.test.ts has the same refusals as a run reports them.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, renameSync, rmSync, symlinkSync, truncateSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { MAX_AGENT_BYTES, readAgentBytes } from "../../pkgs/night-shift/src/repo.ts";

const helper = process.env.NIGHT_SHIFT_READ_AT || (() => {
  throw new Error("NIGHT_SHIFT_READ_AT is not set: run these through preflight");
})();

/** A results directory holding TST-1.md, and a hidden one holding a TST-1.md the agent must not reach. */
function scratch(body: (d: string) => void): void {
  const d = mkdtempSync(join(tmpdir(), "night-shift-repo."));
  try {
    mkdirSync(`${d}/results`);
    writeFileSync(`${d}/results/TST-1.md`, "handoff\nthe agent's own\n");
    mkdirSync(`${d}/hidden`);
    writeFileSync(`${d}/hidden/TST-1.md`, "CANARY\n");
    body(d);
  } finally {
    rmSync(d, { recursive: true, force: true });
  }
}

const notDir = (d: string) => ({ refused: `\`${d}/results\` is not a plain directory` });
const notFile = (d: string) => ({ refused: `\`${d}/results/TST-1.md\` is not a regular file` });

test("readAgentBytes: a regular file in a plain directory is read; none is undefined", () => {
  scratch((d) => {
    assert.deepEqual(readAgentBytes(helper, `${d}/results/TST-1.md`), { bytes: Buffer.from("handoff\nthe agent's own\n") });
    assert.equal(readAgentBytes(helper, `${d}/results/TST-2.md`), undefined, "no file");
    assert.equal(readAgentBytes(helper, `${d}/none/TST-1.md`), undefined, "no directory");
  });
});

test("readAgentBytes: a file that is a link: refused", () => {
  scratch((d) => {
    rmSync(`${d}/results/TST-1.md`);
    symlinkSync(`${d}/hidden/TST-1.md`, `${d}/results/TST-1.md`);
    assert.deepEqual(readAgentBytes(helper, `${d}/results/TST-1.md`), notFile(d));
  });
});

test("readAgentBytes: a directory that is a link: refused", () => {
  scratch((d) => {
    renameSync(`${d}/results`, `${d}/aside`);
    symlinkSync(`${d}/hidden`, `${d}/results`);
    assert.deepEqual(readAgentBytes(helper, `${d}/results/TST-1.md`), notDir(d));
  });
});

test("readAgentBytes: a FIFO: refused, without waiting for a writer", () => {
  scratch((d) => {
    rmSync(`${d}/results/TST-1.md`);
    assert.equal(spawnSync("mkfifo", [`${d}/results/TST-1.md`]).status, 0);
    assert.deepEqual(readAgentBytes(helper, `${d}/results/TST-1.md`), notFile(d));
  });
});

test("readAgentBytes: a FIFO for the directory, or a file past the cap: refused", () => {
  scratch((d) => {
    rmSync(`${d}/results`, { recursive: true });
    assert.equal(spawnSync("mkfifo", [`${d}/results`]).status, 0);
    assert.deepEqual(readAgentBytes(helper, `${d}/results/TST-1.md`), notDir(d));
  });
  scratch((d) => {
    truncateSync(`${d}/results/TST-1.md`, MAX_AGENT_BYTES + 1);
    assert.deepEqual(readAgentBytes(helper, `${d}/results/TST-1.md`), { refused: `\`${d}/results/TST-1.md\` is over 64 MiB` });
  });
});

test("readAgentBytes: the directory swapped for a link as the read starts: refused", () => {
  scratch((d) => {
    const got = readAgentBytes(helper, `${d}/results/TST-1.md`, () => {
      renameSync(`${d}/results`, `${d}/aside`);
      symlinkSync(`${d}/hidden`, `${d}/results`);
    });
    assert.deepEqual(got, notDir(d));
  });
});

test("night-shift-read-at: a directory and a bare name, nothing else", () => {
  scratch((d) => {
    for (const args of [[], [`${d}/results`], [`${d}/results`, "TST-1.md", "x"], [d, "results/TST-1.md"], [`${d}/results`, ""],
      [`${d}/results`, "."], [`${d}/results`, ".."]]) {
      const r = spawnSync(helper, args);
      assert.equal(r.status, 2, JSON.stringify(args));
      assert.equal(r.stdout.length, 0, JSON.stringify(args));
    }
  });
});
