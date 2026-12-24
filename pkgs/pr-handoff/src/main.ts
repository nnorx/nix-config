// Publishes a PR that Claude Code prepared but cannot push, and squash-merges
// it. See home/pr-handoff.nix.

import { lstatSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname } from "node:path";
import { die, Exit, Fatal, maybe, must, mustShow, onPath, page, say, shown, shownWith, tryRun, Tty } from "./proc.ts";
import { checkoutAround, GIT_LOCATION, type Pin, pin, pinnedEnv } from "../../night-shift/src/pin.ts";
import { bold, dim, rule, yellow } from "../../night-shift/src/style.ts";
import { checkCommits, type Flag, type Handoff, lfsconfigMoved, plain, readHandoff, show, showChecks, showFlags, watched } from "./review.ts";
import { waitForChecks } from "./wait.ts";
import { Gate } from "./gate.ts";
import { placeholder } from "../../night-shift/src/placeholder.ts";

const USAGE = `usage: pr-handoff [--base <branch>] [--force-with-lease]
           push this branch and open its PR, or update the open one
           and, with its squash message ready, offer to wait for checks and merge
       pr-handoff merge <number>
           squash-merge a PR with its prepared message, once its merge gate
           passes on origin's head where the repository has one, delete
           the branch and the worktree it is out in, and fast-forward the
           checkout that has its base out
       pr-handoff gitlens [<base>]
           open what this branch adds since it left <base>, the default
           branch unless given, in GitLens
`;

class Usage extends Error {}

const short = (sha: string) => sha.slice(0, 7);

/** The main checkout of the repository this run works in, one PR_HANDOFF_REPOS names. */
let trusted = "";

/**
 * The checkout or worktree around dir, pinned to one of the repositories
 * PR_HANDOFF_REPOS names (home/pr-handoff.nix), or the run ends. Every git and
 * gh run here inherits it, so none reads a config an agent's worktree points
 * at (night-shift's pin.ts).
 */
function pinHere(dir: string): Pin {
  const top = checkoutAround(dir) ?? die("not in a git checkout");
  const repos = (process.env.PR_HANDOFF_REPOS ?? "").split(":").filter(Boolean);
  for (const repo of repos) {
    const p = pin(repo, top);
    if (p) {
      trusted = repo;
      return p;
    }
  }
  return die(`${top} is not a checkout or worktree of ${repos.join(", ") || "any repository"}, which PR_HANDOFF_REPOS names (home/pr-handoff.nix)`);
}

/** The environment for git in dir, another worktree of this repository, or undefined if it is not one. */
function envAt(dir: string): NodeJS.ProcessEnv | undefined {
  const p = pin(trusted, dir);
  return p && pinnedEnv(p);
}

// The terminal, opened at the first question and held for the run, so a file
// standing in for it is read on from one question to the next.
// PR_HANDOFF_TTY is for tests/pr-handoff/run.sh.
let tty: Tty | undefined | null = null;

/** The answer to prompt, or "" with no terminal or no answer. */
function ask(prompt: string): string {
  if (tty === null) tty = Tty.open(process.env.PR_HANDOFF_TTY || "/dev/tty");
  if (!tty) return "";
  process.stdout.write(prompt);
  return tty.line() ?? "";
}

const yes = (reply: string) => /^(y|yes)$/i.test(reply);

/**
 * Yes or no. `d` pages through the change in full before asking again, and
 * `g` opens it in GitLens, where it is easier to move between files. The
 * summary above the question is enough for a docs fix, not for code going
 * out under Nick's name.
 */
async function confirm(question: string, into: string, tip: string, diff: string[]): Promise<boolean> {
  for (;;) {
    const reply = ask(`${question} [y/N/d=diff/g=GitLens] `);
    if (yes(reply)) return true;
    if (/^d$/i.test(reply)) await page(diff);
    else if (/^g$/i.test(reply)) gitlens(into, tip);
    else return false;
  }
}

/**
 * Opens what head adds since it left origin/<base> in GitLens's Search &
 * Compare view, in the VS Code window already open, through the extension's
 * own link format. The left side is the merge base, so this is the PR's
 * three-dot diff. path= names the main checkout, which GitLens matches before
 * anything else; a worktree shares its refs, so the comparison is the same
 * from either. Returns rather than dies: at a prompt, a failure here should
 * not abandon the publish or merge.
 */
function gitlens(base: string, head: string): boolean {
  if (!onPath("code")) {
    process.stderr.write("pr-handoff: no code on PATH to open GitLens with\n");
    return false;
  }
  if (tryRun("git", ["fetch", "--quiet", "origin", base]).status !== 0) return false;
  // A PR's head may exist only on GitHub, when merging from another clone.
  const have = tryRun("git", ["cat-file", "-e", `${head}^{commit}`], { stdio: "ignore" }).status === 0;
  if (!have && tryRun("git", ["fetch", "--quiet", "origin", head]).status !== 0) return false;
  const from = maybe("git", "merge-base", `origin/${base}`, head);
  const to = maybe("git", "rev-parse", `${head}^{commit}`);
  const common = maybe("git", "rev-parse", "--path-format=absolute", "--git-common-dir");
  if (!from || !to || !common) return false;
  const r = tryRun("code", ["--open-url", `vscode://eamodio.gitlens/link/r/-/compare/${from}...${to}?path=${dirname(common)}`], {
    stdio: ["ignore", "pipe", "pipe"],
  });
  // forge's code passes Wayland flags that its CLI warns about on every call.
  const said = `${r.stdout}${(r as { stderr?: Buffer }).stderr ?? ""}`.split("\n");
  const kept = said.filter((l) => l && !l.includes("is not in the list of known options"));
  if (kept.length) process.stderr.write(`${kept.join("\n")}\n`);
  return true;
}

/**
 * As origin answers, never refs/remotes/origin/HEAD: the shared refs are the
 * sandbox's to write, from any checkout. GitHub's API if origin names none.
 */
function defaultBranch(): string {
  const said = maybe("git", "ls-remote", "--symref", "origin", "HEAD") ?? "";
  const ref =
    /^ref: refs\/heads\/(\S*)\s*HEAD$/m.exec(said)?.[1] ||
    maybe("gh", "repo", "view", "--json", "defaultBranchRef", "-q", ".defaultBranchRef.name");
  return ref || die("neither origin nor GitHub names a default branch");
}

/** The commit origin has branch at, from origin, or "". */
function remoteHead(branch: string): string {
  const r = tryRun("git", ["ls-remote", "origin", `refs/heads/${branch}`]);
  if (r.status !== 0) die(`could not ask origin for ${branch}`);
  for (const line of r.stdout.toString("utf8").split("\n")) {
    const [sha, ref] = line.split(/\s+/);
    if (ref === `refs/heads/${branch}`) return sha!;
  }
  return "";
}

/**
 * The number, state and base of the newest PR from branch, as GitHub answers,
 * which may be closed or merged; empty strings for none.
 */
function newestPr(branch: string): [string, string, string] {
  const info = tryRun("gh", ["pr", "view", branch, "--json", "number,state,baseRefName", "-q", '"\\(.number) \\(.state) \\(.baseRefName)"'], {
    stdio: ["ignore", "pipe", "ignore"],
  });
  const [number = "", state = "", base = ""] = info.status === 0 ? info.stdout.toString("utf8").trim().split(/\s+/) : [];
  return [number, state, base];
}

function withBody<T>(h: Handoff, use: (file: string) => T): T {
  const tmp = mkdtempSync(`${tmpdir()}/pr-handoff.`);
  try {
    writeFileSync(`${tmp}/body`, h.body);
    return use(`${tmp}/body`);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

async function publish(dir: string, args: string[]): Promise<void> {
  let base = "";
  let force = false;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--base" && i + 1 < args.length) base = args[++i]!;
    else if (args[i] === "--force-with-lease") force = true;
    else throw new Usage();
  }

  const branch = maybe("git", "symbolic-ref", "--quiet", "--short", "HEAD") || die("not on a branch");
  const fallback = defaultBranch();
  if (branch === fallback) die(`on ${branch}; publish from a feature branch`);
  const h = readHandoff(dir, `${dir}/${branch}.md`);

  const [number, state, prBase] = newestPr(branch);
  let action: string;
  let pr = "";
  if (state === "OPEN") {
    action = `update #${number}`;
    if (base && base !== prBase) die(`#${number} is based on ${prBase}, not ${base}; change that on GitHub`);
    base = prBase;
    pr = number;
  } else {
    action = "open a PR";
    base ||= fallback;
  }

  must("git", "fetch", "--quiet", "origin", base);
  // The commits the review is of, and those pushed, fixed here: an agent
  // still at work could commit or move refs while the question waits, and
  // that must not go out unread, as `merge` holds GitHub to its head. The
  // base and the lease are origin's answers, not refs here.
  const baseSha = remoteHead(base);
  if (!baseSha || tryRun("git", ["cat-file", "-e", `${baseSha}^{commit}`]).status !== 0) {
    die(`origin has no ${base}, or its head did not fetch`);
  }
  const held = force ? remoteHead(branch) : "";
  const tip = must("git", "rev-parse", "HEAD").trim();
  if (Number(must("git", "rev-list", "--count", `${baseSha}..${tip}`)) === 0) {
    die(`${branch} has no commits beyond origin's ${base}`);
  }
  for (const c of must("git", "rev-list", `${baseSha}..${tip}`).split("\n").filter(Boolean)) {
    plain(`commit ${short(c)}'s message`, tryRun("git", ["show", "-s", "--format=%B", c]).stdout);
  }

  const flags: Flag[] = [];
  if (must("git", "status", "--porcelain", "--untracked-files=no").trim()) {
    flags.push({ what: "Uncommitted changes, which will not be pushed.", lines: [] });
  }
  if (lfsconfigMoved(baseSha)) {
    die(`the .lfsconfig here is not ${base}'s, and it decides where LFS objects are pushed; read it, and remove it or publish by hand`);
  }
  const touched = watched(`${baseSha}...${tip}`);
  if (touched.length) {
    flags.push({ what: "The branch changes files that run code on this machine; read these first:", lines: touched });
  }

  say();
  say(rule(`Push ${branch} → ${base} (${action})`));
  const stat = must("git", "diff", "--stat", `${baseSha}...${tip}`).trimEnd().split("\n").at(-1)!.trim();
  say(`   ${dim(`origin's ${base} at ${short(baseSha)} · ${stat}`)}`);
  say();
  say(bold("Commits"));
  for (const line of must("git", "log", "--format=%h %s", `${baseSha}..${tip}`).trimEnd().split("\n")) {
    const space = line.indexOf(" ");
    say(`   ${yellow(line.slice(0, space))}${line.slice(space)}`);
  }
  flags.push(...show(h, "Title"), ...checkCommits(`${baseSha}..${tip}`));
  showFlags(flags);
  say();
  if (!(await confirm(`Push ${branch} and ${action}?`, base, tip, ["git", "diff", `${baseSha}...${tip}`]))) {
    die("nothing published");
  }

  const now = must("git", "rev-parse", "HEAD").trim();
  if (now !== tip) {
    die(`nothing published: ${branch} moved from ${short(tip)} to ${short(now)} during the review.`,
      "Run pr-handoff again to review the new head.");
  }

  // With hooks off, the pre-push hook that uploads a repository's LFS objects
  // does not run, so this does. The .lfsconfig is checked again first: one
  // left during the review would otherwise choose where they go.
  const lfs = tryRun("git", ["lfs", "env"], { stdio: "ignore" }).status === 0 &&
    tryRun("git", ["grep", "-q", "-e", "filter=lfs", tip, "--", ":(top,glob)**/.gitattributes"]).status === 0;
  if (lfs) {
    if (lfsconfigMoved(baseSha)) die(`nothing published: an .lfsconfig that is not ${base}'s appeared during the review`);
    mustShow("git", "lfs", "push", "origin", tip);
  }
  // By commit, not by name, so nothing that lands on the branch now goes too.
  // A push sets no upstream for a commit, so that is set after. With no
  // branch on origin, there is nothing to lease.
  mustShow("git", "push", ...(held ? [`--force-with-lease=refs/heads/${branch}:${held}`] : []), "origin", `${tip}:refs/heads/${branch}`);
  shown("git", "branch", "--quiet", "--set-upstream-to", `origin/${branch}`, branch);
  withBody(h, (body) => {
    if (pr) {
      must("gh", "pr", "edit", pr, "--title", h.head, "--body-file", body);
      mustShow("gh", "pr", "view", pr, "--json", "url", "-q", ".url");
    } else {
      mustShow("gh", "pr", "create", "--base", base, "--head", branch, "--title", h.head, "--body-file", body);
    }
  });

  // On to the merge only when Claude has written its message too.
  if (!lstatSync(`${dir}/${branch}.squash.md`, { throwIfNoEntry: false })) return;
  if (!pr) {
    const [made, open, into] = newestPr(branch);
    if (open === "OPEN" && into === base && /^[0-9]+$/.test(made)) pr = made;
  }
  say();
  if (!pr) {
    say(yellow("GitHub did not name the new PR; pr-handoff merge <number> reviews its merge."));
    return;
  }
  if (!yes(ask("Wait for the checks, then review the merge? [y/N] "))) {
    say(dim(`pr-handoff merge ${pr} reviews the merge later.`));
    return;
  }
  if (await waitForChecks(pr)) await merge(dir, [pr]);
}

async function merge(dir: string, args: string[]): Promise<void> {
  const n = args[0];
  if (args.length !== 1 || !/^[0-9]+$/.test(n!)) throw new Usage();
  const info = must("gh", "pr", "view", n!, "--json", "state,headRefName,baseRefName,headRefOid,url",
    "-q", '"\\(.state) \\(.headRefName) \\(.baseRefName) \\(.headRefOid) \\(.url)"');
  const [state = "", branch = "", base = "", tip = "", url = ""] = info.trim().split(/\s+/);
  if (state !== "OPEN") die(`#${n} is ${state}`);
  const repo = new RegExp(`^https://([^/]+/[^/]+/[^/]+)/pull/${n}$`).exec(url)?.[1] ?? die(`GitHub gave #${n} no usable URL`);
  const h = readHandoff(dir, `${dir}/${branch}.squash.md`);
  if (!h.head.endsWith(`(#${n})`)) h.head = `${h.head} (#${n})`;
  const named = leftover(branch, tip);
  const removes = named.tree && !named.keep ? named.tree : undefined;

  const gate = Gate.open(repo, tip, base);
  try {
    say();
    say(rule(`Squash-merge #${n} · ${branch} → ${base}`));
    say();
    say(bold("Checks"));
    const flags = [...(gate ? gate.announce() : showChecks(n!)), ...show(h, "Subject")];
    showFlags(flags);
    say();
    // GitHub's diff of the PR, which is what merges, whatever is checked out here.
    const what = removes ? `#${n} into ${base}, delete ${branch} and remove ${removes}` : `#${n} into ${base} and delete ${branch}`;
    const question = gate ? `Run merge-gate, then squash-merge ${what} if it passes?` : `Squash-merge ${what}?`;
    if (!(await confirm(question, base, tip, ["gh", "pr", "diff", n!]))) {
      die("nothing merged");
    }
    if (gate && !gate.run()) die("nothing merged");
  } finally {
    gate?.close();
  }

  // Only the head read above, which the review was of. Merging deploys the
  // Pis that night, so a push to the branch since then must not ride along.
  // --repo turns off gh's own local delete, which tidy does instead: gh
  // removes a worktree it is not run from unchecked, and fails the run when
  // its delete does, before it deletes the remote branch.
  const merged = withBody(h, (body) =>
    shown("gh", "pr", "merge", n!, "--repo", repo, "--squash", "--delete-branch", "--match-head-commit", tip,
      "--subject", h.head, "--body-file", body) === 0);
  if (!merged) {
    const now = maybe("gh", "pr", "view", n!, "--json", "headRefOid", "-q", ".headRefOid") || tip;
    if (now !== tip) {
      die(`nothing merged: ${branch} moved from ${short(tip)} to ${short(now)} during the review.`,
        `Run pr-handoff merge ${n} again to review the new head.`);
    }
    die("nothing merged");
  }
  rmSync(`${dir}/${branch}.md`, { force: true });
  rmSync(`${dir}/${branch}.squash.md`, { force: true });
  tidy(branch, tip, removes);
  fastForward(base);
}

/** A worktree as `git worktree list --porcelain` has it. */
interface Tree {
  path: string;
  head: string;
  branch: string;
  flags: string[];
}

function worktrees(): Tree[] {
  return (maybe("git", "worktree", "list", "--porcelain") ?? "").split("\n\n").filter(Boolean).map((b) => {
    const lines = b.split("\n");
    const field = (k: string) => lines.find((l) => l.startsWith(`${k} `))?.slice(k.length + 1) ?? "";
    return { path: field("worktree"), head: field("HEAD"), branch: field("branch"), flags: lines.map((l) => l.split(" ")[0]!) };
  });
}

/** Where the merged branch is left, and whether it goes with the merge. */
interface Leftover {
  /** The linked worktree with the branch out. */
  tree?: string;
  /** Why the worktree and branch stay, or "" when they go. */
  keep: string;
  /** Only placeholders are uncommitted, which --force removes. */
  force: boolean;
  /** git's record of a worktree whose directory is gone. */
  prune: boolean;
}

/**
 * A worktree goes only if it is linked, still on branch at the merged tip,
 * and has nothing uncommitted but the sandbox's placeholders. Ignored files
 * go with it, as with git worktree remove.
 */
function leftover(branch: string, tip: string): Leftover {
  const trees = worktrees();
  const l: Leftover = { keep: "", force: false, prune: false };
  const t = trees.find((x) => x.branch === `refs/heads/${branch}`);
  if (!t) return l;
  if (t.flags.includes("prunable")) return { ...l, prune: true };
  if (/[\x00-\x1f\x7f-\x9f]/.test(t.path)) return { ...l, keep: "the path of its worktree has a control character." };
  l.tree = t.path;
  if (t === trees[0]) return { ...l, tree: undefined, keep: "it is checked out in the main checkout." };
  if (t.flags.includes("locked")) return { ...l, keep: "its worktree is locked." };
  if (t.head !== tip) return { ...l, keep: `it is at ${short(t.head)}, and the PR merged ${short(tip)}.` };
  const env = envAt(t.path);
  if (!env) return { ...l, tree: undefined, keep: "git's record of its worktree does not lead back to it." };
  // Paths quoted whatever the repo's config says, so none reaches the
  // terminal raw, and no fsmonitor command run.
  const st = tryRun("git", ["-c", "core.quotePath=true", "-c", "core.fsmonitor=false", "-C", t.path, "status", "--porcelain", "--untracked-files=all"], { env });
  const dirty: string[] = [];
  for (const x of st.stdout.toString("utf8").split("\n").filter(Boolean)) {
    if (x.startsWith("?? ") && placeholder(`${t.path}/${x.slice(3)}`)) l.force = true;
    else dirty.push(x.slice(3));
  }
  if (st.status !== 0) return { ...l, keep: "git could not read its status." };
  if (dirty.length) return { ...l, keep: `it has changes not committed: ${dirty.slice(0, 3).join(", ")}${dirty.length > 3 ? ", ..." : ""}` };
  return l;
}

/**
 * The merged branch and its worktree removed, as leftover allows, once more
 * after the merge. A worktree goes only if it is the one the prompt named.
 * The merge has already happened, so a failure is reported, not fatal.
 */
function tidy(branch: string, tip: string, named: string | undefined): void {
  const l = leftover(branch, tip);
  if (!l.keep && l.tree && l.tree !== named) l.keep = "the prompt did not name its worktree.";
  const ref = `refs/heads/${branch}`;
  const at = maybe("git", "rev-parse", "--verify", "--quiet", ref);
  if (!l.keep && at && at !== tip) l.keep = `it is at ${short(at)}, and the PR merged ${short(tip)}.`;
  if (l.keep) {
    if (!at) return;
    say(yellow(`Kept ${l.tree ?? branch}, since ${l.keep}`));
    say(dim(`  ${l.tree ? `git worktree remove ${l.tree} && ` : ""}git branch -D ${branch}`));
    return;
  }
  if (l.tree) {
    const main = pin(trusted, trusted)!;
    if (shownWith(pinnedEnv(main), "git", "-C", trusted, "worktree", "remove", ...(l.force ? ["--force"] : []), l.tree) !== 0) {
      say(yellow(`${l.tree} was not removed, so ${branch} stays.`));
      return;
    }
    say(`Removed ${l.tree}`);
    // The shell's directory, maybe, and so this process's, and the pin's.
    process.chdir(trusted);
    Object.assign(process.env, main);
  } else if (l.prune) {
    shown("git", "worktree", "prune");
  }
  if (!at) return;
  // Only from the tip, so nothing committed since the check goes with it.
  if (shown("git", "update-ref", "-d", ref, tip) !== 0) {
    say(yellow(`${branch} was not deleted; git branch -D ${branch} does it.`));
    return;
  }
  const section = `branch.${branch}`;
  const escaped = section.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  if (maybe("git", "config", "--get-regexp", `^${escaped}\\.`) && shown("git", "config", "--remove-section", section) !== 0) {
    say(yellow(`Deleted ${branch}, but not its config; git config --remove-section ${section} does it.`));
    return;
  }
  say(`Deleted ${branch}`);
}

/**
 * The checkout with base out, if any, fast-forwarded to origin's. The merge
 * has already happened, so a pull that cannot fast-forward is reported, not
 * fatal.
 */
function fastForward(base: string): void {
  const blocks = (maybe("git", "worktree", "list", "--porcelain") ?? "").split("\n\n");
  const out = blocks.find((b) => b.split("\n").includes(`branch refs/heads/${base}`));
  const wt = out && /^worktree (.*)$/m.exec(out)?.[1];
  if (!wt) return;
  const env = envAt(wt);
  if (!env) {
    say(yellow(`${base} in ${wt} was left alone: git's record of that worktree does not lead back to it.`));
  } else if (shownWith(env, "git", "-C", wt, "pull", "--ff-only", "--quiet", "origin", base) === 0) {
    const now = tryRun("git", ["-C", wt, "log", "--oneline", "-1"], { env }).stdout.toString("utf8").trim();
    say(`${base} in ${wt} is now ${now}`);
  } else {
    say(yellow(`${base} in ${wt} did not fast-forward; pull it by hand.`));
  }
}

async function main(argv: string[]): Promise<void> {
  // The review prints straight to the terminal. A pager would stop it halfway.
  process.env.GIT_PAGER = "cat";
  process.env.GH_PAGER = "cat";
  // No git hook runs, for any command here, git's or gh's: every checkout is
  // written by agents too, and its hooks would run with Nick's login. `git
  // push --no-verify` would skip only pre-push. CI runs the checks hooks
  // would. forge empties hooksPath for every repository (home/claude.nix);
  // this covers the Mac.
  const n = Number(process.env.GIT_CONFIG_COUNT ?? 0);
  process.env[`GIT_CONFIG_KEY_${n}`] = "core.hooksPath";
  process.env[`GIT_CONFIG_VALUE_${n}`] = "/dev/null";
  process.env.GIT_CONFIG_COUNT = String(n + 1);

  const [cmd, ...rest] = argv;
  if (cmd === "-h" || cmd === "--help") throw new Usage();
  const here = pinHere(process.cwd());
  for (const k of GIT_LOCATION) delete process.env[k];
  Object.assign(process.env, here);
  if (cmd === "gitlens") {
    if (rest.length > 1) throw new Usage();
    if (!gitlens(rest[0] ?? defaultBranch(), "HEAD")) throw new Exit(1);
    return;
  }
  // Under the common dir, so every worktree shares one place and nothing here
  // is ever committed. Commands in Claude's sandbox can write there.
  const dir = `${must("git", "rev-parse", "--path-format=absolute", "--git-common-dir").trim()}/pr-handoff`;
  if (cmd === "merge") await merge(dir, rest);
  else await publish(dir, argv);
}

try {
  await main(process.argv.slice(2));
} catch (e) {
  if (e instanceof Usage) {
    process.stderr.write(USAGE);
    process.exitCode = 64;
  } else if (e instanceof Fatal) {
    process.stderr.write(`pr-handoff: ${e.message}\n`);
    process.exitCode = 1;
  } else if (e instanceof Exit) {
    process.exitCode = e.status;
  } else {
    throw e;
  }
}
