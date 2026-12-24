import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { die, maybe, say, tryRun } from "./proc.ts";
import type { Flag } from "./review.ts";
import { unpinnedEnv } from "../../night-shift/src/pin.ts";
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
  private readonly base: string;
  /** Commits the base has gained since: the gate checks the head without them. */
  private readonly behind: number;

  private constructor(dir: string, tip: string, from: string, base: string, behind: number) {
    this.dir = dir;
    this.tip = tip;
    this.from = from;
    this.base = base;
    this.behind = behind;
  }

  /** For repo, "<host>/<owner>/<name>", a clone of origin at tip, or undefined if it has no gate. */
  static open(repo: string, tip: string, base: string): Gate | undefined {
    if (!(process.env.PR_HANDOFF_GATED ?? "").split(/\s+/).includes(repo)) return undefined;
    if (!/^[0-9a-f]{40}([0-9a-f]{24})?$/.test(tip)) die("GitHub gave a head that is not a commit id");
    const url = maybe("git", "remote", "get-url", "origin") || die("origin has no URL to fetch the PR's head from");
    const dir = mkdtempSync(`${tmpdir()}/pr-handoff-gate.`);
    try {
      // Not the checkout's pin (main.ts): this clone is a repository of its own.
      const git = (...args: string[]) => tryRun("git", ["-C", dir, ...args], { env: unpinnedEnv() });
      // Into refs, so the base's history is there for merge-base and preflight.
      if (git("init", "--quiet").status !== 0 ||
        git("fetch", "--quiet", "--no-tags", "--end-of-options", url,
          `${tip}:refs/gate/head`, `refs/heads/${base}:refs/gate/base`).status !== 0 ||
        git("-c", "advice.detachedHead=false", "checkout", "--quiet", "--detach", tip).status !== 0) {
        die(`could not fetch ${short(tip)} and ${base} from origin for the merge gate`);
      }
      const from = git("merge-base", tip, "refs/gate/base").stdout.toString("utf8").trim() ||
        die(`${short(tip)} shares no history with ${base}`);
      const behind = Number(git("rev-list", "--count", `${from}..refs/gate/base`).stdout.toString("utf8").trim()) || 0;
      return new Gate(dir, tip, from, base, behind);
    } catch (e) {
      rmSync(dir, { recursive: true, force: true });
      throw e;
    }
  }

  /** In place of GitHub's checks: the gate is still to run. Flags a base that moved on. */
  announce(): Flag[] {
    say(`   ${dim(`merge-gate runs on ${short(this.tip)}, origin's head, once you answer`)}`);
    if (!this.behind) return [];
    const commits = this.behind === 1 ? "1 commit" : `${this.behind} commits`;
    return [{
      what: `${this.base} has ${commits} since this branch left it, which the gate does not test:`,
      lines: ["rebase first for a gate on what the merge will hold"],
    }];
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
      env: unpinnedEnv(),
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
