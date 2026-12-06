import { say } from "./proc.ts";
import { type Check, listChecks, visible } from "./review.ts";

// Between a publish and the merge's review: the checks waited out, polled
// rather than through `gh pr checks --watch`, which prints their names raw.

// PR_HANDOFF_POLL_MS is for tests/pr-handoff/run.sh.
const POLL_MS = Number(process.env.PR_HANDOFF_POLL_MS) || 15_000;
// Two minutes at 15 seconds: a new PR lists no checks until CI picks it up.
const FIRST_POLLS = 8;

/** One line, rewritten in place on a terminal, a new line per change elsewhere. */
class Status {
  private last = "";

  update(text: string): void {
    if (text === this.last) return;
    this.last = text;
    if (!process.stdout.isTTY) return say(text);
    const cols = (process.stdout.columns || 80) - 1;
    const chars = Array.from(text);
    process.stdout.write(`\r\x1b[2K${chars.length > cols ? `${chars.slice(0, cols - 1).join("")}…` : text}`);
  }

  end(): void {
    if (this.last && process.stdout.isTTY) say();
    this.last = "";
  }
}

function summary(pr: string, checks: Check[]): { line: string; pending: number } {
  const waiting = checks.filter((c) => c.bucket === "pending");
  const passed = checks.filter((c) => c.bucket === "pass" || c.bucket === "skipping").length;
  const failed = checks.length - passed - waiting.length;
  const names = waiting.length ? ` · ${waiting.map((c) => visible(c.label)).join(", ")}` : "";
  return { line: `#${pr}: ${passed} passed, ${waiting.length} pending, ${failed} failed${names}`, pending: waiting.length };
}

/**
 * Whether pr's checks have all finished, passed or not, polled until they
 * have. False when none appear in the first two minutes. Ctrl-C ends the run
 * with the PR as published.
 */
export async function waitForChecks(pr: string): Promise<boolean> {
  const status = new Status();
  const interrupted = () => {
    status.end();
    say(`#${pr} stays published; pr-handoff merge ${pr} carries on.`);
    process.exit(130);
  };
  process.on("SIGINT", interrupted);
  try {
    let seen = false;
    for (let poll = 1; ; poll++) {
      const { checks } = listChecks(pr);
      if (checks.length) {
        seen = true;
        const { line, pending } = summary(pr, checks);
        status.update(line);
        if (!pending) {
          status.end();
          return true;
        }
      } else if (!seen) {
        if (poll >= FIRST_POLLS) {
          status.end();
          say(`#${pr} listed no checks in two minutes; pr-handoff merge ${pr} picks it up later.`);
          return false;
        }
        status.update(`#${pr}: no checks listed yet`);
      }
      await new Promise((done) => setTimeout(done, POLL_MS));
    }
  } finally {
    process.off("SIGINT", interrupted);
  }
}
