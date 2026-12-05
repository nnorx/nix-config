// fleet-deploy: main, onto the Pis, by day, through each Pi's deploy login
// (modules/deploy-agent.nix). home/fleet-deploy.nix installs it, with
// FLEET_DEPLOY_KEY naming the deploy key.
//
//   fleet-deploy [host...]                   deploy main, by default to every Pi
//   fleet-deploy status|hold|release [host...]
//
// Run from a nix-config checkout. status, hold and release read the Pis from
// the checkout as it is and touch neither GitHub nor main, so a hold works
// while either is broken.
//
// The brief is preflight's, by main's scripts/preflight-eval.nix and
// scripts/preflight-brief.jq, but of the hosts being deployed alone: main
// passed the rest of preflight in CI. It starts as soon as the Pis are known,
// beside the evaluation of their systems.
//
// A deploy asks once, then needs nobody:
//
//   1. The plan: every host's `status` and brief at once, in one table. A
//      held host, or one on main, is left alone.
//   2. One question. y takes every host whose brief allows it; `be there`, or
//      no brief, wants the host's name typed. `reboot` reboots into a staged
//      main now, outside the reboot window; without it a host is left staged.
//   3. The first host in the nightly order, lifeline, as the canary, then the
//      rest at once, each line begun with its host. Each waits for its system
//      in the cache, while cache.yml runs for main, since the upgrade
//      substitutes or fails; runs `upgrade`, which starts the nightly unit;
//      and is seen to go down and come back from any reboot, its window's
//      own included.
//
// A host not ending on main, running, with no newly failed units, fails. The
// canary failing starts no other host, so a bad main reaches one resolver;
// after any failure nothing more is asked of a host, and the run waits for
// what the others are doing. Neither that nor Ctrl-C stops a host: what was
// asked for belongs to systemd on the Pi. gate is deployed by hand.
//
// Each step's line ends with how long it took, and a deploy ends with a bell
// and a table of them per host.
//
// confirm() is the one place a host's go-ahead is decided.

import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { level, reboots } from "./brief.ts";
import { Answers, die, Exit, Fatal, indent, killAll, Log, run, say, step, took, type Ran } from "./proc.ts";

const USAGE = "usage: fleet-deploy [host...] | fleet-deploy status|hold|release [host...]\n";
const REPO = "https://github.com/nnorx/nix-config";
const CACHE = "https://nnorx-nix-config.cachix.org";

class Usage extends Error {}

interface Pi {
  at?: unknown;
  toplevel?: string;
  window?: { lower?: unknown; upper?: unknown } | null;
  tz?: string | null;
}

const steps = ["status", "brief", "cache", "upgrade", "reboot"] as const;
interface Row {
  host: string;
  log: Log;
  rev: string;
  /** The units failed before the deploy, as its status gives them. */
  before: string;
  /** upgrade, or staged: main is staged for its next boot, and deploying is the reboot. */
  state: "held" | "on main" | "staged" | "upgrade";
  /** The brief's level, or none when there is no brief. */
  level?: string;
  /** -, needed (outside the window), by itself (inside it), or ? */
  reboot: string;
  go: boolean;
  rebootNow: boolean;
  /** What it is doing now that would carry on without fleet-deploy. */
  doing?: string;
  result?: string;
  ms: Partial<Record<(typeof steps)[number], number>>;
}

const key = process.env.FLEET_DEPLOY_KEY ?? "";
const answers = new Answers();
const rows: Row[] = [];
const started = performance.now();
let root = "";
let tmp = "";
let main = "";
let pis: Record<string, Pi> = {};
let deploying: string[] = [];
let toplevels: Promise<{ hosts?: Record<string, Pi>; err: string }> = Promise.resolve({ err: "" });
/** The first host that failed, after which nothing more is asked of a host. */
let failed = "";

const since = (t: number) => performance.now() - t;
const short = (rev: string) => rev.slice(0, 12);

/** One fact from a status, by key, as awk would give it. */
function get(key: string, status: string): string {
  return status
    .split("\n")
    .map((l) => l.split("\t"))
    .filter((f) => f[0] === key)
    .map((f) => f[1] ?? "")
    .join("\n");
}

const words = (s: string) => s.split(/\s+/).filter(Boolean);

// sleep and date are commands, not timers, so the tests' stand-ins answer.
const sleep = (s: number) => run("sleep", [String(s)]);

/**
 * One request to a host's deploy login, given up after that long. timeout
 * covers a host that takes the session and then hangs, as one with a failing
 * root device does. -n, as ssh otherwise reads stdin.
 */
function agent(seconds: number, host: string, verb: string, out: Parameters<typeof run>[2] = {}): Promise<Ran> {
  return run(
    "timeout",
    [
      String(seconds),
      "ssh",
      "-n",
      "-i",
      key,
      "-o",
      "IdentitiesOnly=yes",
      "-o",
      "BatchMode=yes",
      "-o",
      "ConnectTimeout=10",
      "-o",
      "ServerAliveInterval=15",
      "-o",
      "ServerAliveCountMax=4",
      "--",
      `deploy@${host}`,
      verb,
    ],
    out,
  );
}

/**
 * Every host in a flake that upgrades itself, or those of them named, with
 * the facts named, each a Nix binding over its config `c`. No hosts when it
 * did not evaluate, with nix's error.
 */
async function evalHosts(flake: string, facts: string, only?: string[]): Promise<{ hosts?: Record<string, Pi>; err: string }> {
  const pick = only ? `builtins.intersectAttrs { ${only.map((h) => `${JSON.stringify(h)} = null;`).join(" ")} }` : "";
  const apply = `
    cs: builtins.mapAttrs (_: c: { ${facts} }) (${pick} (builtins.removeAttrs cs
      (builtins.filter (n: !cs.\${n}.config.system.autoUpgrade.enable) (builtins.attrNames cs))))
  `;
  const r = await run("nix", ["eval", "--json", "--accept-flake-config", `${flake}#nixosConfigurations`, "--apply", apply], {
    err: "keep",
  });
  try {
    if (r.status === 0) return { hosts: JSON.parse(r.stdout) as Record<string, Pi>, err: "" };
  } catch {
    // As a failed evaluation.
  }
  return { err: r.stderr };
}

async function hostsOf(flake: string, facts: string): Promise<Record<string, Pi>> {
  const r = await evalHosts(flake, facts);
  if (r.hosts) return r.hosts;
  process.stderr.write(r.err);
  die(`could not evaluate ${flake}`);
}

// --- The brief ---------------------------------------------------------------

interface Brief {
  /** The brief, as preflight's --json writes it. */
  json?: string;
  /** What went wrong: nix's or jq's error, or the base not evaluating. */
  err?: string;
}

const flakeAt = (rev: string) => `git+file://${root}?rev=${rev}`;

// Each started once.
const sides = new Map<string, Promise<Ran>>();
const briefs = new Map<string, Promise<Brief>>();
let program: Promise<string | undefined> | undefined;

/** main's scripts/preflight-eval.nix at a revision, for the hosts named, or every host. */
function side(rev: string, names: string[] | null): Promise<Ran> {
  const k = `${rev} ${names?.join(" ") ?? "*"}`;
  let p = sides.get(k);
  if (p) return p;
  // Every host by name, since with no names preflight-eval.nix adds the homes.
  const all = `builtins.attrNames (builtins.getFlake "${flakeAt(rev)}").nixosConfigurations`;
  const only = names ? `[ ${names.map((n) => JSON.stringify(n)).join(" ")} ]` : all;
  const expr = `import "\${builtins.getFlake "${flakeAt(main)}"}/scripts/preflight-eval.nix" { ref = "${flakeAt(rev)}"; hosts = ${only}; }`;
  p = run("nix", ["eval", "--impure", "--json", "--expr", expr], { err: "keep" });
  sides.set(k, p);
  return p;
}

/** main's scripts/preflight-brief.jq, as a file. */
function briefProgram(): Promise<string | undefined> {
  program ??= run("git", ["-C", root, "show", `${main}:scripts/preflight-brief.jq`], { err: "none" }).then((r) => {
    if (r.status !== 0) return undefined;
    const file = join(tmp, "preflight-brief.jq");
    writeFileSync(file, r.stdout);
    return file;
  });
  return program;
}

/**
 * main against a revision, as preflight.sh briefs it, but for the hosts being
 * deployed. preflight's addressing finding weighs the hosts that upgrade
 * themselves against those deployed by hand, so a change to lib/net.nix
 * briefs every host. No package versions: fleet-deploy shows the level alone.
 */
async function makeBrief(rev: string): Promise<Brief> {
  const diff = await run("git", ["-C", root, "diff", "--name-only", rev, main], { err: "keep" });
  if (diff.status !== 0) return { err: diff.stderr };
  const files = diff.stdout.split("\n").filter(Boolean);
  const names = files.includes("lib/net.nix") ? null : deploying;
  const [jq, head, base] = await Promise.all([briefProgram(), side(main, names), side(rev, names)]);
  if (!jq) return { err: `main has no scripts/preflight-brief.jq` };
  if (head.status !== 0) return { err: head.stderr };
  // As in preflight.sh: a base that does not evaluate makes the brief unknown.
  const ok = base.status === 0;
  const input = join(tmp, `brief-input-${rev}.json`);
  writeFileSync(
    input,
    `{"head": ${head.stdout}, "base": ${ok ? base.stdout : '{"hosts": {}, "homes": {}}'}, "ok": ${ok},
      "files": ${JSON.stringify(files)}, "versions": {}, "rev": "${short(rev)}"}`,
  );
  const r = await run("jq", ["-r", "--arg", "format", "json", "-f", jq, input], { err: "keep" });
  if (r.status !== 0) return { err: r.stderr };
  const json = join(tmp, `brief-${rev}.json`);
  writeFileSync(json, r.stdout);
  return { json, err: ok ? undefined : base.stderr };
}

/** The brief for a revision, made once however many hosts run it. */
function briefFor(rev: string): Promise<Brief> {
  let p = briefs.get(rev);
  if (!p) {
    p = makeBrief(rev).catch((e: unknown) => ({ err: String(e) }));
    briefs.set(rev, p);
  }
  return p;
}

/** A commit on main, which a dirty tree's or a branch's revision is not. */
async function onMain(rev: string): Promise<boolean> {
  return /^[0-9a-f]{40}$/.test(rev) && (await run("git", ["-C", root, "merge-base", "--is-ancestor", rev, main], { err: "none" })).status === 0;
}

/** nix's error without its warnings, and its end, where the reason is. */
function tail(err: string): string {
  return err
    .split("\n")
    .filter((l) => l && !l.startsWith("warning:"))
    .slice(-15)
    .join("\n");
}

// --- The plan ----------------------------------------------------------------

/**
 * Inside the host's reboot window, where the upgrade reboots for a new kernel
 * by itself. nixpkgs' comparison, on the host's clock.
 */
async function inWindow(host: string): Promise<boolean> {
  const pi = pis[host] ?? {};
  const str = (v: unknown) => (v === undefined || v === null || v === false ? "" : String(v));
  const lower = str(pi.window?.lower);
  const upper = str(pi.window?.upper);
  if (!lower || !upper) return false;
  const now = (await run("date", ["+%H:%M"], { env: { ...process.env, TZ: pi.tz || "UTC" } })).stdout.trim();
  return lower < upper ? now > lower && now < upper : now < upper || now > lower;
}

/** A host's status and brief, for its row of the plan. */
async function plan(row: Row): Promise<void> {
  const { host, log } = row;
  let t = performance.now();
  const s = await agent(60, host, "status", { err: "keep" });
  row.ms.status = since(t);
  if (s.status !== 0) {
    if (s.stderr) log.indent(s.stderr);
    die(`${host} did not answer its deploy login`);
  }
  row.rev = get("revision", s.stdout);
  row.before = get("failed", s.stdout);
  const staged = get("staged", s.stdout) === "yes";
  if (get("hold", s.stdout) === "yes") {
    row.state = "held";
    row.result = "held";
    log.say(`held, so left alone. 'fleet-deploy release ${host}' lets it upgrade again.`);
    return;
  }
  if (staged && get("next-boot", s.stdout) === main) row.state = "staged";
  else if (row.rev === main) {
    row.state = "on main";
    row.result = "already on main";
    log.say("already on main.");
    return;
  }
  if (words(row.before).some((u) => u !== "none")) log.say(`failed before the deploy: ${row.before}`);

  t = performance.now();
  let rb: boolean | undefined;
  if (!(await onMain(row.rev))) {
    log.say(`!! runs ${short(row.rev)}, which is not a commit on main, so there is no brief for it.`);
  } else {
    const b = await briefFor(row.rev);
    if (b.json) {
      row.level = level(host, b.json);
      rb = reboots(host, b.json);
    }
    row.ms.brief = since(t);
    log.say(b.json ? `the brief: ${row.level} (${took(row.ms.brief)})` : `!! the brief failed, so what main changes here is unknown.`);
  }
  // A kernel staged earlier and skipped is staged again by the upgrade.
  if (row.state === "staged") row.reboot = "needed";
  else if (rb === undefined && !staged) row.reboot = "?";
  else if (rb || staged) row.reboot = (await inWindow(host)) ? "by itself" : "needed";
}

/** The briefs' errors, once per revision. */
async function briefErrors(): Promise<void> {
  for (const [rev, p] of briefs) {
    const b = await p;
    if (!b.err) continue;
    indent(tail(b.err));
    say(b.json ? `!! ${short(rev)} did not evaluate, so what main changes is unknown.` : `!! the brief against ${short(rev)} failed above.`);
  }
}

function grid(cells: string[][]): void {
  const widths = cells[0]!.map((_, i) => Math.max(...cells.map((c) => c[i]!.length)));
  for (const c of cells) say(`   ${c.map((v, i) => v.padEnd(widths[i]!)).join("  ")}`.trimEnd());
}

/**
 * The one question, which decides every host's go-ahead and every reboot
 * outside the window, so nothing asks later. An answer is words: y, the names
 * of hosts, and reboot. Anything else deploys nothing.
 */
async function confirm(due: Row[]): Promise<void> {
  const byY = due.filter((r) => r.level !== undefined && r.level !== "be there").map((r) => r.host);
  const byName = due.filter((r) => !byY.includes(r.host)).map((r) => r.host);
  say();
  if (byY.length) say(`y deploys ${byY.join(" ")}.`);
  if (byName.length) {
    const them = byName.length === 1 ? "it" : "them";
    say(`${byY.length ? "Add" : "Type"} ${byName.join(" ")} to deploy ${them}${byY.length ? " too" : ""}, since the brief says be there, or there is none.`);
  }
  if (due.some((r) => r.reboot === "needed" || r.reboot === "?")) {
    say("Add reboot to reboot a host into a staged main now; without it, one is left staged for tonight's window.");
  }
  const answer = words(await answers.ask("Anything else deploys nothing. Go ahead? "));
  const known = new Set(["y", "Y", "reboot", ...due.map((r) => r.host)]);
  if (!answer.length || answer.some((w) => !known.has(w))) {
    say(answer.length ? "That is not y, reboot or a host above, so nothing is deployed." : "No answer, so nothing is deployed.");
    return;
  }
  const y = answer.includes("y") || answer.includes("Y");
  for (const r of due) {
    r.go = answer.includes(r.host) || (y && byY.includes(r.host));
    r.rebootNow = answer.includes("reboot");
  }
}

// --- The cache ---------------------------------------------------------------

/** 0 when the cache has a store path, 1 when it does not, 2 when it did not say. */
async function cached(path: string): Promise<0 | 1 | 2> {
  const url = `${CACHE}/${basename(path).slice(0, 32)}.narinfo`;
  const r = await run("curl", ["-sS", "-o", "/dev/null", "--max-time", "15", "-w", "%{http_code}", url], { err: "none" });
  const code = r.status === 0 ? r.stdout : "000";
  return code === "200" ? 0 : code === "404" ? 1 : 2;
}

/**
 * cache.yml's run for main, "<status> <conclusion>", `none` when GitHub lists
 * none, or `unknown` when it did not answer, its rate limit included: 60
 * calls an hour without a token, shared with everything on this address.
 */
async function cacheRun(): Promise<string> {
  const url = `https://api.github.com/repos/nnorx/nix-config/actions/workflows/cache.yml/runs?head_sha=${main}&per_page=1`;
  const r = await run("curl", ["-sS", "--max-time", "15", url], { err: "none" });
  if (r.status !== 0) return "unknown";
  const text = (v: unknown) => (typeof v === "string" ? v : JSON.stringify(v));
  try {
    const runs: unknown = (JSON.parse(r.stdout) as { workflow_runs?: unknown } | null)?.workflow_runs;
    if (!Array.isArray(runs)) return "unknown";
    if (runs.length === 0) return "none";
    const first = runs[0] as { status?: unknown; conclusion?: unknown };
    const c = first.conclusion;
    return `${text(first.status ?? null)} ${c === undefined || c === null || c === false ? "-" : text(c)}`;
  } catch {
    return "unknown";
  }
}

/**
 * The hosts' systems in the cache, waited for together so GitHub is asked
 * once for all of them. The cache asked every 30 seconds, GitHub every other
 * minute, for its rate limit.
 */
async function waitForCache(upgrading: Row[]): Promise<void> {
  if (!upgrading.length) return;
  const t = performance.now();
  const tops = await toplevels;
  if (!tops.hosts) {
    process.stderr.write(tops.err);
    die(`could not evaluate github:nnorx/nix-config/${main}`);
  }
  const path = (r: Row) => tops.hosts?.[r.host]?.toplevel ?? "";
  let missing = upgrading;
  for (let polls = 0; ; polls++) {
    const status = await Promise.all(missing.map((r) => cached(path(r))));
    missing = missing.filter((_, i) => status[i] !== 0);
    if (!missing.length) break;
    const names = missing.map((r) => r.host).join(" ");
    const whose = missing.length === 1 ? `${names}'s system is` : `the systems of ${names} are`;
    if (polls % 4 === 0) {
      const r = await cacheRun();
      const [state = "", ...rest] = r.split(" ");
      if (r.startsWith("completed")) {
        // Pushed between the two questions, or not at all.
        missing = (await Promise.all(missing.map(async (m) => ((await cached(path(m))) === 0 ? undefined : m)))).filter((m) => m !== undefined);
        if (!missing.length) break;
        die(`cache.yml finished for main (${rest.length ? rest.join(" ") : r}) but ${whose} not in the cache: ${REPO}/actions/workflows/cache.yml`);
      }
      // A push takes a moment to show up as a run.
      if (r === "none" && polls >= 10) die(`no cache.yml run for main after 5 minutes: ${REPO}/actions/workflows/cache.yml`);
      if (r === "unknown") say(`   ${whose} not in the cache yet, and GitHub did not say how cache.yml is doing; asking again`);
      else say(`   ${whose} not in the cache yet; cache.yml is ${state}, ${Math.floor(polls / 2)} min so far (Ctrl-C stops only this)`);
    }
    if (status.includes(2)) say("   the cache did not answer; asking again");
    await sleep(30);
  }
  for (const r of upgrading) {
    r.ms.cache = since(t);
    r.log.say(`its system is in the cache (${took(r.ms.cache)})`);
  }
}

// --- A host ------------------------------------------------------------------

/**
 * Waits for a host to go down and answer again, and returns its status. Going
 * down is what says it rebooted: the old system answers while it stops, and a
 * request that never arrived looks to ssh like one cut off by the reboot.
 * Counted in polls, not by the clock, so the tests' sleep can run them out.
 */
async function rebooted(row: Row): Promise<string> {
  const host = row.host;
  let polls = 0;
  while ((await agent(15, host, "status", { out: "none", err: "none" })).status === 0) {
    if (++polls >= 36) die(`${host} still answers 3 minutes after its reboot was due, so it did not reboot; check on it`);
    await sleep(5);
  }
  row.log.say("down; waiting for it to come back (up to 10 minutes)");
  for (polls = 0; ; ) {
    const r = await agent(30, host, "status", { err: "none" });
    if (r.status === 0) return r.stdout;
    if (++polls >= 60) die(`${host} has not answered for 10 minutes since it went down; check on it`);
    await sleep(10);
  }
}

/** Running main, with no unit failed that had not failed before the deploy. */
function settled(row: Row, status: string): boolean {
  const rev = get("revision", status);
  if (rev !== main) {
    row.log.say(`!! runs ${short(rev)}, not main (${short(main)}). If main moved during the deploy, the brief above was not for it.`);
    return false;
  }
  const was = new Set(words(row.before));
  const units = words(get("failed", status)).filter((u) => u !== "none");
  const old = units.filter((u) => was.has(u));
  const fresh = units.filter((u) => !was.has(u));
  if (old.length) row.log.say(`still failed, as before the deploy: ${old.join(" ")}`);
  if (fresh.length) {
    row.log.say(`!! units failed during the deploy: ${fresh.join(" ")}`);
    return false;
  }
  return true;
}

/** Waits out a reboot asked for at t, and checks the boot. */
async function back(row: Row, t: number): Promise<void> {
  const status = await rebooted(row);
  row.ms.reboot = since(t);
  row.log.say(`back (${took(row.ms.reboot)})`);
  row.log.indent(status);
  if (!settled(row, status)) throw new Exit(1);
  row.result = "deployed";
}

function leftStaged(row: Row, why: string): void {
  row.log.say(`left staged${why}; tonight's upgrade reboots it inside the window.`);
  row.result = "left staged";
}

async function rebootIntoMain(row: Row): Promise<void> {
  const host = row.host;
  const t = performance.now();
  row.doing = "rebooting";
  const { status } = await agent(150, host, "reboot", { out: "indent", err: "indent", log: row.log });
  // 255 is ssh's own: the reboot can close the session before the answer,
  // and so can a request that never got there. rebooted tells them apart.
  if (status === 75) die(`${host} refused to reboot while something ran that it would cut off; run fleet-deploy again when it ends`);
  if (status !== 0 && status !== 255) die(`${host} did not reboot`);
  await back(row, t);
}

const staged = "main is staged for its next boot: a new kernel, initrd or modules.";

async function deploy(row: Row): Promise<void> {
  const { host, log } = row;
  if (failed) {
    row.result = "not started";
    return;
  }
  if (row.state === "staged") {
    log.say(staged);
    await rebootIntoMain(row);
    return;
  }
  log.say("upgrading; a substitute-only run takes minutes");
  row.doing = "upgrading";
  const t = performance.now();
  // The agent gives up on the upgrade after an hour.
  const s = await agent(3700, host, "upgrade", { err: "keep" });
  row.ms.upgrade = since(t);
  if (s.status === 69) die(`${host} was held while this ran`);
  if (s.status !== 0) {
    if (s.stderr) log.indent(s.stderr);
    die(s.status === 75 ? `${host} was busy; run fleet-deploy again when its run ends` : `the upgrade on ${host} failed`);
  }
  log.say(`upgraded (${took(row.ms.upgrade)})`);
  log.indent(s.stdout);

  if (get("staged", s.stdout) !== "yes") {
    if (!settled(row, s.stdout)) throw new Exit(1);
    row.result = "deployed";
    return;
  }
  const next = get("next-boot", s.stdout);
  if (next !== main) {
    log.say(`!! staged ${short(next)}, not main (${short(main)}). If main moved during the deploy, the brief above was not for it.`);
    throw new Exit(1);
  }
  log.say(staged);
  if (await inWindow(host)) {
    // Asking for a second reboot would race the one already scheduled.
    log.say("inside the reboot window, so the upgrade has scheduled its own reboot a minute out");
    row.doing = "rebooting by itself, inside its window";
    await back(row, performance.now());
  } else if (failed) {
    leftStaged(row, `, since ${failed} failed`);
  } else if (row.rebootNow) {
    await rebootIntoMain(row);
  } else {
    leftStaged(row, "");
  }
}

/** What each host still doing something is doing, which carries on regardless. */
function busy(then: string): void {
  for (const r of rows) {
    if (r.doing && !r.result) say(`   ${r.host} is ${r.doing}, which systemd on ${r.host} carries on with${then}`);
  }
}

/** A host's deploy, whose failure is its own: the others finish what they are doing. */
async function guarded(row: Row): Promise<void> {
  try {
    await deploy(row);
  } catch (e) {
    if (!(e instanceof Fatal || e instanceof Exit)) throw e;
    if (e instanceof Fatal) row.log.say(`!! ${e.message}`);
    row.result = "failed";
    if (failed) return;
    failed = row.host;
    say(`!! ${row.host} failed, so no host is asked for anything more.`);
    busy("; fleet-deploy waits for it.");
  }
}

/** Each host's steps, timed, and a bell for whoever walked away. */
function table(stopped: string): void {
  if (!rows.length) return;
  say();
  grid([
    ["host", "result", ...steps],
    ...rows.map((r) => [
      r.host,
      r.result ?? (r.doing ? stopped : "not started"),
      ...steps.map((s) => (r.ms[s] === undefined ? "-" : took(r.ms[s]))),
    ]),
  ]);
  say(`   in ${took(since(started))}`);
  process.stdout.write("\x07");
}

// --- The run -----------------------------------------------------------------

async function deployAll(hosts: string[], evaluated: number): Promise<void> {
  const width = Math.max(...hosts.map((h) => h.length));
  for (const host of hosts) {
    rows.push({ host, log: new Log(`${host.padEnd(width)}  `), rev: "", before: "", state: "upgrade", reboot: "-", go: false, rebootNow: false, ms: {} });
  }
  say(`main is ${short(main)}; planning its deploy to ${hosts.join(" ")} (evaluated in ${took(since(evaluated))})`);
  await Promise.all(rows.map(plan));
  await briefErrors();

  say();
  grid([
    ["host", "runs", "state", "brief", "reboot"],
    ...rows.map((r) => [r.host, short(r.rev), r.state, r.level ?? (r.result ? "" : "none"), r.result ? "" : r.reboot]),
  ]);
  const due = rows.filter((r) => !r.result);
  if (due.length) await confirm(due);
  for (const r of due) {
    if (!r.go) r.result = "skipped";
    else if (r.state === "staged" && !r.rebootNow) leftStaged(r, "");
  }

  const going = due.filter((r) => !r.result);
  const [canary, ...rest] = going;
  if (canary) {
    step(`${canary.host}, the canary`);
    await waitForCache(canary.state === "upgrade" ? [canary] : []);
    await guarded(canary);
  }
  if (rest.length && !failed) {
    step(rest.map((r) => r.host).join(" "));
    await waitForCache(rest.filter((r) => r.state === "upgrade"));
    await Promise.all(rest.map(guarded));
  }
  for (const r of rest) r.result ??= "not started";
  step("done");
  table("");
  if (failed) throw new Exit(1);
}

async function fleetDeploy(argv: string[]): Promise<void> {
  if (!key) die("FLEET_DEPLOY_KEY names no deploy key");
  let verb = "deploy";
  let asked = argv;
  if (["status", "hold", "release"].includes(argv[0] ?? "")) {
    verb = argv[0]!;
    asked = argv.slice(1);
  } else if (argv[0]?.startsWith("-")) {
    throw new Usage();
  }

  const top = await run("git", ["rev-parse", "--show-toplevel"], { err: "none" });
  if (top.status !== 0) {
    process.stderr.write("fleet-deploy: run it from a nix-config checkout\n");
    throw new Exit(64);
  }
  root = top.stdout.replace(/\n+$/, "");
  if (!(await run("git", ["-C", root, "remote", "get-url", "origin"], { err: "none" })).stdout.includes("nnorx/nix-config")) {
    process.stderr.write(`fleet-deploy: ${root} is not a nix-config checkout\n`);
    throw new Exit(64);
  }
  tmp = mkdtempSync(join(tmpdir(), "fleet-deploy."));

  const t = performance.now();
  if (verb === "deploy") {
    // What GitHub calls main, which is what the hosts' upgrade fetches.
    if ((await run("git", ["-C", root, "fetch", "--quiet", "origin", "main"])).status !== 0) die("could not fetch main");
    main = (await run("git", ["-C", root, "rev-parse", "FETCH_HEAD"])).stdout.trim();
    // From main on GitHub, as the hosts fetch it, so a Pi added or retimed
    // there is deployed as main has it and each toplevel is the path their
    // upgrade asks the cache for.
    pis = await hostsOf(
      `github:nnorx/nix-config/${main}`,
      `
    at = c.config.system.autoUpgrade.dates;
    window = c.config.system.autoUpgrade.rebootWindow;
    tz = c.config.time.timeZone;`,
    );
  } else {
    pis = await hostsOf(`git+file://${root}`, "at = c.config.system.autoUpgrade.dates;");
  }
  const at = (h: string) => String(pis[h]?.at ?? "");
  const order = Object.keys(pis).sort((a, b) => (at(a) < at(b) ? -1 : at(a) > at(b) ? 1 : 0));

  for (const h of asked) {
    if (!order.includes(h)) die(`${h} has no deploy login; only the Pis do (${order.join(" ")}). gate is deployed by hand.`);
  }
  const hosts = asked.length ? order.filter((h) => asked.includes(h)) : order;

  if (verb === "deploy") {
    deploying = hosts;
    // The toplevels are most of evaluating main and wanted only at the cache
    // step, so they run beside the brief, whose side for main every revision
    // shares.
    toplevels = evalHosts(`github:nnorx/nix-config/${main}`, "toplevel = c.config.system.build.toplevel.outPath;", hosts);
    void side(main, hosts);
  }

  // Loaded once, so the logins never stop to ask for its passphrase; BatchMode
  // then makes anything else that would prompt a refusal rather than a hang.
  if ((await run("ssh-add", ["-T", `${key}.pub`], { out: "show", err: "none" })).status !== 0) {
    say("Loading the deploy key, which every login below uses:");
    if ((await run("ssh-add", [key], { stdin: "inherit", out: "show" })).status !== 0) die("the deploy key is not loaded");
  }

  if (verb !== "deploy") {
    let bad = 0;
    for (const host of hosts) {
      step(`${host} ${verb}`);
      // The agent's own deadline for hold and release is 2 minutes.
      if ((await agent(150, host, verb, { out: "indent", err: "indent" })).status !== 0) bad = 1;
    }
    throw new Exit(bad);
  }
  await deployAll(hosts, t);
}

function cleanup(): void {
  killAll();
  if (!tmp) return;
  rmSync(tmp, { recursive: true, force: true });
  tmp = "";
}

function stop(status: number): never {
  say();
  busy(".");
  table("stopped");
  cleanup();
  process.exit(status);
}
process.on("SIGINT", () => stop(130));
process.on("SIGTERM", () => stop(143));

let status = 0;
try {
  await fleetDeploy(process.argv.slice(2));
} catch (e) {
  if (e instanceof Usage) {
    process.stderr.write(USAGE);
    status = 64;
  } else if (e instanceof Fatal) {
    table("failed");
    process.stderr.write(`fleet-deploy: ${e.message}\n`);
    status = 1;
  } else if (e instanceof Exit) {
    status = e.status;
  } else {
    cleanup();
    throw e;
  }
}
cleanup();
process.exit(status);
