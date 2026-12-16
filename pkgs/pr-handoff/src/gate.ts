import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { die, maybe, say, tryRun } from "./proc.ts";
import type { Flag } from "./review.ts";
import { dim, green, red, rule } from "../../night-shift/src/style.ts";

// The merge gate: checks a pull request passes on this machine before
// `pr-handoff merge` merges it, for the repositories PR_HANDOFF_GATED names
// (home/pr-handoff.nix). It is the PR's own flake app, merge-gate, run with
// --base <commit>, where the branch left its base. Other repositories show
// GitHub's checks instead.
//
// It runs in a clone of its own, fetched from origin by the commit id GitHub
// gave, with none of the checkout's config, hooks or objects: agents write
// those, and nothing they wrote may count as a pass. The app is the PR's own
// code, run as Nick, so it runs only once he has said yes to the merge.

const short = (sha: string) => sha.slice(0, 7);

export class Gate {
  private readonly dir: string;
  private readonly tip: string;
  /** Where the branch left its base. */
  private readonly from: string;

  private constructor(dir: string, tip: string, from: string) {
    this.dir = dir;
    this.tip = tip;
    this.from = from;
  }

  /** For repo, "<host>/<owner>/<name>", a clone of origin at tip, or undefined if it has no gate. */
  static open(repo: string, tip: string, base: string): Gate | undefined {
    if (!(process.env.PR_HANDOFF_GATED ?? "").split(/\s+/).includes(repo)) return undefined;
    if (!/^[0-9a-f]{40}([0-9a-f]{24})?$/.test(tip)) die("GitHub gave a head that is not a commit id");
    const url = maybe("git", "remote", "get-url", "origin") || die("origin has no URL to fetch the PR's head from");
    const dir = mkdtempSync(`${tmpdir()}/pr-handoff-gate.`);
    try {
      const git = (...args: string[]) => tryRun("git", ["-C", dir, ...args]);
      // Into refs, so the base's history is there for merge-base and preflight.
      if (git("init", "--quiet").status !== 0 ||
        git("fetch", "--quiet", "--no-tags", "--end-of-options", url,
          `${tip}:refs/gate/head`, `refs/heads/${base}:refs/gate/base`).status !== 0 ||
        git("-c", "advice.detachedHead=false", "checkout", "--quiet", "--detach", tip).status !== 0) {
        die(`could not fetch ${short(tip)} and ${base} from origin for the merge gate`);
      }
      const from = git("merge-base", tip, "refs/gate/base").stdout.toString("utf8").trim() ||
        die(`${short(tip)} shares no history with ${base}`);
      return new Gate(dir, tip, from);
    } catch (e) {
      rmSync(dir, { recursive: true, force: true });
      throw e;
    }
  }

  /** In place of GitHub's checks: the gate is still to run, and flags nothing. */
  announce(): Flag[] {
    say(`   ${dim(`merge-gate runs on ${short(this.tip)}, origin's head, once you answer`)}`);
    return [];
  }

  /** Whether the gate passed. Its output goes straight to the terminal. */
  run(): boolean {
    say();
    say(rule(`merge-gate on ${short(this.tip)}, against ${short(this.from)}`));
    const started = Date.now();
    // Ctrl-C reaches the gate too. Held here until it ends, as a failure.
    const hold = () => {};
    process.on("SIGINT", hold);
    const r = spawnSync("nix", ["run", ".#merge-gate", "--", "--base", this.from], {
      cwd: this.dir,
      stdio: ["ignore", "inherit", "inherit"],
    });
    process.off("SIGINT", hold);
    const s = Math.round((Date.now() - started) / 1000);
    const took = `${Math.floor(s / 60)}m ${s % 60}s`;
    say();
    if (r.status === 0) {
      say(green(`✓ merge-gate passed on ${short(this.tip)} in ${took}`));
      return true;
    }
    say(red(`✗ merge-gate failed on ${short(this.tip)} after ${took}`));
    return false;
  }

  close(): void {
    rmSync(this.dir, { recursive: true, force: true });
  }
}
