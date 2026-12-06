import { closeSync, constants, fstatSync, lstatSync, openSync, readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { bold, dim, green, gutter, red, yellow } from "../../night-shift/src/style.ts";
import { die, maybe, must, say, tryRun } from "./proc.ts";

// What the review shows before anything is published: the PR is public, and
// this runs as Nick on text that agents wrote.

export interface Handoff {
  /** The first line: the title, or the squash's subject. */
  head: string;
  /** The rest, less its leading blank lines, as bytes for gh's --body-file. */
  body: Buffer;
}

/**
 * The handoff at path, in dir. Never evaluated: it reaches gh as an argument
 * and a file, so nothing Claude writes can make this do more than publish it.
 */
export function readHandoff(dir: string, path: string): Handoff {
  if (lstatSync(dir, { throwIfNoEntry: false })?.isSymbolicLink()) die(`${dir} is a link; publish by hand`);
  const notFile = `no handoff at ${path}, or not a plain file; ask Claude to write one`;
  const st = lstatSync(path, { throwIfNoEntry: false });
  if (!st?.isFile()) die(notFile);
  // Read only the file just checked, so a link swapped in after the lstat is
  // refused rather than followed. O_NONBLOCK: a FIFO swapped in would
  // otherwise hold the open.
  let fd: number;
  try {
    fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  } catch {
    die(notFile);
  }
  let raw: Buffer;
  try {
    const f = fstatSync(fd);
    if (!f.isFile() || f.dev !== st.dev || f.ino !== st.ino) die(notFile);
    raw = readFileSync(fd);
  } finally {
    closeSync(fd);
  }
  if (raw.length === 0) die(`no handoff at ${path}; ask Claude to write one`);
  plain(`the handoff ${path}`, raw);
  const nl = raw.indexOf(0x0a);
  const head = (nl === -1 ? raw : raw.subarray(0, nl)).toString("utf8");
  if (!head) die(`the first line of ${path}, the title, is empty`);
  let rest = nl === -1 ? Buffer.alloc(0) : raw.subarray(nl + 1);
  while (rest[0] === 0x0a) rest = rest.subarray(1);
  return { head, body: rest };
}

/**
 * Refuses text with a control character but tab or newline, C1 as UTF-8, or
 * bytes that are not UTF-8, since the terminal would act on it as it is
 * shown, or show other than what is published.
 */
export function plain(what: string, text: Buffer): void {
  for (let i = 0, line = 1; i < text.length; i++) {
    const b = text[i]!;
    if (b === 0x0a) line++;
    else if (b <= 0x08 || (b >= 0x0b && b <= 0x1f) || b === 0x7f || (b === 0xc2 && text[i + 1]! >= 0x80 && text[i + 1]! <= 0x9f)) {
      die(`line ${line} of ${what} has a control character; nothing shown or published`);
    }
  }
  try {
    new TextDecoder("utf-8", { fatal: true }).decode(text);
  } catch {
    die(`${what} is not valid UTF-8; nothing shown or published`);
  }
}

// What looks like an IP or MAC address. lib/net.nix's own addresses are
// public and match too, so a hit is a reason to look, not to refuse.
const ADDRESS = /\b([0-9]{1,3}\.){3}[0-9]{1,3}\b|\b([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b/;

/** Each line of text that looks like an address, as grep -n has it. */
function addresses(text: string): string[] {
  const lines = text.split("\n");
  if (text.endsWith("\n")) lines.pop();
  return lines.flatMap((l, n) => (ADDRESS.test(l) ? [`${n + 1}:${l}`] : []));
}

/** Something to read before answering, and the lines it is about. */
export interface Flag {
  what: string;
  lines: string[];
}

/** A heading, then the title or subject and the body behind a gutter. */
export function show(h: Handoff, title: string): Flag[] {
  const body = h.body.toString("utf8").replace(/\n$/, "");
  say();
  say(bold(title));
  say(gutter(h.head));
  say(bold("Body"));
  say(body ? gutter(body) : `   ${dim("(empty)")}`);
  const hits = addresses(`${h.head}\n${h.body.toString("utf8")}`);
  return hits.length ? [{ what: "These lines look like an IP or MAC address:", lines: hits }] : [];
}

/**
 * The same check over each commit message in range. A branch's commits stay
 * listed on its PR after the squash merge, so their messages are published
 * with it.
 */
export function checkCommits(range: string): Flag[] {
  const hits = must("git", "rev-list", "--reverse", range)
    .split("\n")
    .filter(Boolean)
    .flatMap((c) => addresses(must("git", "show", "-s", "--format=%B", c)).map((hit) => `${c.slice(0, 7)}:${hit}`));
  return hits.length ? [{ what: "These commit message lines look like an IP or MAC address:", lines: hits }] : [];
}

// What plain refuses, as code points, and tab and newline, as a check is one
// line.
const CONTROL = /[\u0000-\u001f\u007f-\u009f]/g;

/** text with each control character written as \xHH, never raw. */
export function visible(text: string): string {
  return text.replace(CONTROL, (ch) => `\\x${ch.charCodeAt(0).toString(16).padStart(2, "0")}`);
}

const MARK = new Map<string, (s: string) => string>([
  ["pass", (s) => green(`✓ ${s}`)],
  ["skipping", (s) => dim(`- ${s}`)],
  ["pending", (s) => yellow(`• ${s}`)],
]);

/** A check as gh lists it: its name, raw, and its bucket. */
export interface Check {
  label: string;
  bucket: string;
}

/**
 * The PR's checks, and what gh said on stderr. Whether one passed is its
 * bucket, whatever gh exits with: asked for JSON, it exits 0 for any. An
 * answer that does not parse is no checks.
 */
export function listChecks(pr: string): { checks: Check[]; said: string } {
  const r = spawnSync("gh", ["pr", "checks", pr, "--json", "name,workflow,bucket"], { stdio: ["ignore", "pipe", "pipe"] });
  let parsed: unknown;
  try {
    parsed = JSON.parse((r.stdout ?? "").toString("utf8"));
  } catch {
    parsed = [];
  }
  const checks = (Array.isArray(parsed) ? (parsed as (Record<string, unknown> | null)[]) : []).map((c) => {
    const field = (key: string) => String(c?.[key] ?? "");
    return { label: field("workflow") ? `${field("workflow")} / ${field("name")}` : field("name"), bucket: field("bucket") };
  });
  return { checks, said: (r.stderr ?? "").toString("utf8").trim() };
}

/**
 * The PR's checks, a line each. Their names come from workflow files, which
 * the branch can change, so they are read as data and shown escaped rather
 * than printed as gh prints them.
 */
export function showChecks(pr: string): Flag[] {
  const { checks, said } = listChecks(pr);
  if (!checks.length) {
    return [{ what: "gh listed no checks:", lines: said ? said.split("\n").map(visible) : [] }];
  }
  let control = false;
  let unpassed = false;
  for (const { label, bucket } of checks) {
    const shown = visible(label);
    if (shown !== label) control = true;
    if (bucket !== "pass" && bucket !== "skipping") unpassed = true;
    const mark = MARK.get(bucket) ?? ((s: string) => red(`✗ ${s}`));
    say(`   ${mark(shown)}  ${dim(visible(bucket))}`);
  }
  const flags: Flag[] = [];
  if (unpassed) flags.push({ what: "Not every check has passed.", lines: [] });
  if (control) flags.push({ what: "A check name has a control character, shown escaped.", lines: [] });
  return flags;
}

/** Every flag together, last before the question, so none scrolls away. */
export function showFlags(flags: Flag[]): void {
  say();
  if (!flags.length) {
    say(green("✓ nothing flagged"));
    return;
  }
  say(bold(yellow("Check first")));
  for (const f of flags) {
    say(`   ${yellow(`!! ${f.what}`)}`);
    for (const line of f.lines) say(`        ${line}`);
  }
}

// Files the branch changes that run on Nick's machine once he works in the
// checkout, rather than on GitHub's: hooks, build and test setup, editor and
// environment config. More patterns, extended regular expressions on the
// path, from the repository's git config:
// `git config --add pr-handoff.watch '^ci/local/'`.
const WATCHED =
  "(^|/)(\\.husky|\\.githooks|scripts|\\.claude|\\.vscode|\\.github/workflows)/|(^|/)(Makefile|[^/]*\\.mk|pyproject\\.toml|package\\.json|\\.yarnrc\\.yml|\\.envrc|flake\\.nix|\\.pre-commit-config\\.yaml)$";

/** The paths range changes that match, by grep -E, as git config's are. */
export function watched(range: string): string[] {
  const extra = (maybe("git", "config", "--get-all", "pr-handoff.watch") ?? "").split("\n").filter(Boolean);
  const names = must("git", "diff", "--name-only", range);
  const r = spawnSync("grep", ["-E", [WATCHED, ...extra].join("|")], { input: names, stdio: ["pipe", "pipe", "inherit"] });
  if (r.status === 2) die("grep refused a pr-handoff.watch pattern; fix it in git config");
  return r.stdout.toString("utf8").split("\n").filter(Boolean);
}

/**
 * Whether the .lfsconfig git-lfs would read here differs from base's.
 * git-lfs reads it from the working tree, else the index, else HEAD, and it
 * says where LFS objects go (lfs.url, lfs.pushurl). Untracked, neither the
 * diff nor the uncommitted check shows it, and `git lfs push` would upload
 * the branch's objects wherever it says. --no-filters: the bytes git-lfs
 * reads, not what a .gitattributes rule would make of them.
 */
export function lfsconfigMoved(base: string): boolean {
  const top = must("git", "rev-parse", "--show-toplevel").trim();
  const verify = (rev: string) => maybe("git", "rev-parse", "--quiet", "--verify", rev) ?? "";
  let ours: string;
  if (lstatSync(`${top}/.lfsconfig`, { throwIfNoEntry: false })) {
    const r = tryRun("git", ["hash-object", "--no-filters", "--", `${top}/.lfsconfig`], { stdio: ["ignore", "pipe", "ignore"] });
    if (r.status !== 0) return true;
    ours = r.stdout.toString("utf8").trim();
  } else {
    ours = verify(":.lfsconfig") || verify("HEAD:.lfsconfig");
  }
  return ours !== verify(`${base}:.lfsconfig`);
}
