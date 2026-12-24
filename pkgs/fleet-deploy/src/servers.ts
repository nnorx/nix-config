// fleet-deploy gate|vault: main onto the servers, the hosts deployed by hand
// behind deploy-guard (docs/recovery.md), through Nick's own login to each
// (home/ssh.nix) and its sudo, whose password he types at each session.
//
// One server at a time, gate first, each:
//
//   1. Its host-status and deploy-guard status, over the name the deploy
//      uses: gate-vpn while forge's tunnel is up. An arm already pending
//      stops the run, since an earlier deploy is still open.
//   2. Preflight's brief against what it runs picks how main goes on
//      (action in brief.ts): a switch; an arm, then a switch; or a rebuild
//      for the next boot, an arm and a reboot. With no brief, the reboot.
//      One question for every server: y takes a plain switch, and anything
//      armed wants the host's name typed.
//   3. An `ssh -t` session in which root builds main from the host's own
//      system.autoUpgrade.flake, at the commit, fetched with the host's own
//      key as nrs does. It must give the toplevel evaluated here.
//   4. Only then a second session, so a connection that drops during the
//      build leaves nothing on the server that goes on to change it: a host
//      bound to Tang checks a server answers before it reboots, then the
//      rebuild, the arm and the reboot.
//   5. A fresh login over the same name, main running with no newly failed
//      units, and after a reboot the countdown running. Only then
//      `deploy-guard confirm`, in a session of its own. Never on a timer: a
//      check that fails leaves the arm to roll the host back.
//
// Away from home, gate takes a plain switch alone. The others can take down
// the tunnel the deploy runs over, and recovering from that needs someone
// at the house.

import { action as actionOf, Briefs, evalHosts, flakeAt, level, type Action } from "./brief.ts";
import { Answers, die, Exit, Fatal, get, grid, Log, run, say, short, since, sleep, step, took, words, type Ran } from "./proc.ts";

/** The countdown every arm gets, in minutes. */
const MINUTES = 15;

interface Server {
  /** Its system.autoUpgrade.flake, which its root fetches and builds. */
  flake?: string;
  toplevel?: string;
  tang?: boolean;
}

const steps = ["status", "brief", "build", "deploy", "back", "confirm"] as const;
interface Row {
  host: string;
  /** The ssh name every step uses: gate-vpn for gate, away from home. */
  target: string;
  log: Log;
  rev: string;
  /** The units failed before the deploy, as its host-status gives them. */
  before: string;
  level?: string;
  action: Action;
  /** The brief's areas that asked for the action. */
  why: string[];
  byName: boolean;
  /** Its own flake at main, for its command lines. */
  ref: string;
  /** Its root unlocks through Tang. */
  tang: boolean;
  go: boolean;
  /** What it is left doing if fleet-deploy stops now. */
  doing?: string;
  result?: string;
  ms: Partial<Record<(typeof steps)[number], number>>;
}

const rows: Row[] = [];

// A fresh connection each time, whatever ~/.ssh/config.local says, so a
// login that answers proves the path still works.
const fresh = ["-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4"];

/** A command on a server with nobody at it: BatchMode refuses what would prompt. */
function quiet(seconds: number, target: string, command: string, out: Parameters<typeof run>[2] = {}): Promise<Ran> {
  return run("timeout", [String(seconds), "ssh", "-n", ...fresh, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "--", target, command], out);
}

/** A session on a server with the terminal, for sudo's prompts. */
function session(target: string, command: string): Promise<Ran> {
  return run("ssh", ["-t", ...fresh, "-o", "ConnectTimeout=10", "--", target, command], { stdin: "inherit", out: "show", err: "show" });
}

const pending = (guard: string) => /^(armed for next boot|countdown running)/m.test(guard);

async function plan(row: Row, briefs: Briefs, main: string, away: boolean): Promise<void> {
  const { host, target, log } = row;
  let t = performance.now();
  const [s, g] = await Promise.all([quiet(60, target, "host-status", { err: "keep" }), quiet(60, target, "deploy-guard status", { err: "keep" })]);
  row.ms.status = since(t);
  if (s.status !== 0 || g.status !== 0) {
    log.indent(s.stderr || g.stderr || "no answer");
    die(`${host} did not answer at ${target}`);
  }
  if (pending(g.stdout)) {
    log.indent(g.stdout);
    die(`${host} is armed from a deploy not yet confirmed: check it, then 'sudo deploy-guard confirm' or 'disarm' there`);
  }
  row.rev = get("revision", s.stdout);
  row.before = get("failed", s.stdout);
  if (row.rev === main) {
    row.result = "already on main";
    log.say("already on main.");
    return;
  }
  if (words(row.before).some((u) => u !== "none")) log.say(`failed before the deploy: ${row.before}`);

  t = performance.now();
  let a: ReturnType<typeof actionOf>;
  if (!(await briefs.onMain(row.rev))) {
    log.say(`!! runs ${short(row.rev)}, which is not a commit on main, so there is no brief for it.`);
  } else {
    const b = await briefs.for(row.rev);
    if (b.json) {
      row.level = level(host, b.json);
      a = actionOf(host, b.json);
    }
    row.ms.brief = since(t);
    log.say(b.json ? `the brief: ${row.level} (${took(row.ms.brief)})` : `!! the brief failed, so what main changes here is unknown.`);
  }
  row.action = a?.action ?? "arm + boot + reboot";
  row.why = a ? a.why : ["no brief"];
  row.byName = !a || row.action !== "switch";
  if (away && host === "gate" && row.action !== "switch") {
    row.result = "not from away";
    log.say(`!! takes ${row.action}, which can cut the tunnel this runs over: deploy it from home, or by hand.`);
  } else if (away && row.action === "arm + boot + reboot") {
    log.say("!! reboots while you are away: if it does not come back, it cannot be fixed until you are home.");
  }
}

/** The one question: y for a plain switch, a name for anything armed. */
async function ask(due: Row[], answers: Answers): Promise<void> {
  const byY = due.filter((r) => !r.byName).map((r) => r.host);
  const byName = due.filter((r) => r.byName).map((r) => r.host);
  say();
  if (byY.length) say(`y deploys ${byY.join(" ")}, a switch each.`);
  if (byName.length) {
    const them = byName.length === 1 ? "it" : "them";
    say(`${byY.length ? "Add" : "Type"} ${byName.join(" ")} to deploy ${them}${byY.length ? " too" : ""}, since each is armed with deploy-guard, or has no brief.`);
  }
  say("Each server asks for your sudo password there to build and again to deploy, and an armed one once more to confirm.");
  const answer = words(await answers.ask("Anything else deploys nothing. Go ahead? "));
  const known = new Set(["y", "Y", ...due.map((r) => r.host)]);
  if (!answer.length || answer.some((w) => !known.has(w))) {
    say(answer.length ? "That is not y or a host above, so nothing is deployed." : "No answer, so nothing is deployed.");
    return;
  }
  const y = answer.includes("y") || answer.includes("Y");
  for (const r of due) r.go = answer.includes(r.host) || (y && byY.includes(r.host));
}

/** What an unconfirmed deploy leaves, by how it went on. */
function notConfirmed(row: Row): void {
  const { host, log } = row;
  if (row.action === "arm + boot + reboot") {
    log.say(`!! not confirmed, so deploy-guard rolls ${host} back ${MINUTES} minutes after it booted, unless you confirm there by hand.`);
  } else if (row.action === "arm + switch") {
    log.say(`!! not confirmed. The arm stays: power-cycling ${host} boots main, then rolls back ${MINUTES} minutes later.`);
    log.say(`   'sudo deploy-guard disarm' there ends it, and it lapses after 6 hours.`);
  } else {
    log.say("!! nothing was armed, so it is yours to fix or roll back by hand (docs/recovery.md).");
  }
}

/** Running main, with no unit failed that had not failed before the deploy. */
function settled(row: Row, status: string, main: string): boolean {
  const rev = get("revision", status);
  if (rev !== main) {
    row.log.say(`!! runs ${short(rev)}, not main (${short(main)}).`);
    return false;
  }
  const was = new Set(words(row.before));
  const units = words(get("failed", status)).filter((u) => u !== "none");
  const old = units.filter((u) => was.has(u));
  const fresh = units.filter((u) => !was.has(u));
  if (old.length) row.log.say(`still failed, as before the deploy: ${old.join(" ")}`);
  if (fresh.length) row.log.say(`!! units failed during the deploy: ${fresh.join(" ")}`);
  return fresh.length === 0;
}

/**
 * Waits for a server to go down and answer again, and returns its status,
 * as fleet-deploy waits for a Pi. Counted in polls, so the tests' sleep can
 * run them out.
 */
async function rebooted(row: Row): Promise<string> {
  const { host, target } = row;
  let polls = 0;
  while ((await quiet(15, target, "host-status", { out: "none", err: "none" })).status === 0) {
    if (++polls >= 36) die(`${host} still answers 3 minutes after its reboot was due. It is armed: reboot it, or 'sudo deploy-guard disarm' there`);
    await sleep(5);
  }
  row.log.say("down; waiting for it to come back (up to 10 minutes)");
  for (polls = 0; ; ) {
    const r = await quiet(30, target, "host-status", { err: "none" });
    if (r.status === 0) return r.stdout;
    if (++polls >= 60) {
      if (row.tang) {
        row.log.say("!! its root may not have unlocked, before deploy-guard can act. Check the Tang servers and the");
        row.log.say("   drills (docs/vault.md, Unlocking), then a console with a graphics card fitted, or the");
        row.log.say("   previous generation at the boot menu.");
      }
      row.log.say(`!! it stays armed: if it boots but cannot be reached, deploy-guard rolls it back ${MINUTES} minutes later.`);
      die(`${host} has not answered at ${target} for 10 minutes since it went down`);
    }
    await sleep(10);
  }
}

/** A new login after a switch, given a minute: the switch may restart sshd. */
async function answersAgain(row: Row): Promise<string> {
  for (let polls = 0; ; polls++) {
    const r = await quiet(30, row.target, "host-status", { err: "keep" });
    if (r.status === 0) return r.stdout;
    if (polls >= 5) {
      if (r.stderr) row.log.indent(r.stderr);
      notConfirmed(row);
      die(`${row.host} has not taken a new login at ${row.target} since the switch`);
    }
    await sleep(10);
  }
}

/** The build session's script, which changes nothing, and exits with what stopped it. */
function buildScript({ host, ref }: Row, want: string): string {
  const attr = `${ref}#nixosConfigurations.${host}.config.system.build.toplevel`;
  return [
    "sudo -v || exit 9",
    `out=$(sudo nix build --no-link --print-out-paths --accept-flake-config '${attr}') || exit 15`,
    `[ "$out" = '${want}' ] || exit 16`,
  ].join("; ");
}

/** The deploy session's script, which exits with what stopped it. */
function script(row: Row): string {
  const { host, ref } = row;
  const rebuild = (how: string) => `sudo nixos-rebuild ${how} --flake '${ref}#${host}' --accept-flake-config || exit ${how === "boot" ? 12 : 14}`;
  const arm = `sudo deploy-guard arm ${MINUTES} || exit 13`;
  const parts = ["sudo -v || exit 9"];
  if (row.action === "arm + boot + reboot") {
    // The unit checks each Tang server against the disk's binding.
    if (row.tang) {
      parts.push("sudo systemctl start fleet-tang-binding || exit 10");
      parts.push("grep -q '^fleet_tang_binding_current{.*} 1$' /run/fleet-metrics/tang.prom || exit 11");
    }
    // The rebuild before the arm, so one that fails leaves nothing armed.
    parts.push(rebuild("boot"), arm, "sudo systemctl reboot");
  } else {
    if (row.action === "arm + switch") parts.push(arm);
    parts.push(rebuild("switch"));
  }
  return parts.join("; ");
}

const failures: Record<number, string> = {
  9: "sudo did not take the password; nothing was changed",
  10: "the Tang check did not run, so nothing was changed",
  11: "no Tang server answered with the keys the disk is bound to (docs/vault.md, Unlocking), so nothing was changed",
  12: "nixos-rebuild boot failed; nothing was armed",
  15: "the build there failed, so nothing was changed",
  16: "it built another system than main's as evaluated here, so nothing was changed",
};

async function deploy(row: Row, main: string, toplevels: Promise<{ hosts?: Record<string, Server>; err: string }>): Promise<void> {
  const { host, target, log } = row;
  const tops = await toplevels;
  const want = tops.hosts?.[host]?.toplevel;
  if (!want) {
    process.stderr.write(tops.err);
    die(`could not evaluate ${host}'s system in main`);
  }
  if (!/^\/nix\/store\/[a-z0-9]{32}-[A-Za-z0-9+._?=-]+$/.test(want)) die(`${want} is not a store path to put in a command line`);

  log.say("building main there; nothing changes yet. Your sudo password there:");
  let t = performance.now();
  const b = await session(target, buildScript(row, want));
  row.ms.build = since(t);
  if (b.status === 255) die(`the connection to ${host} failed or dropped before its build was done; nothing was changed`);
  if (b.status !== 0) die(failures[b.status] ?? `the build session on ${host} ended with ${b.status}; nothing was changed`);
  log.say(`built (${took(row.ms.build)})`);

  log.say(`${row.action}${row.why.length ? ` (${row.why.join(", ")})` : ""}; your sudo password there again:`);
  t = performance.now();
  row.doing = `deploying (${row.action})`;
  const s = await session(target, script(row));
  row.ms.deploy = since(t);
  const failure = failures[s.status];
  if (failure) die(failure);
  if (s.status === 13) {
    die(row.action === "arm + switch" ? "deploy-guard did not arm; nothing was changed" : "deploy-guard did not arm; main is its next boot, unguarded: arm it there before it reboots");
  }
  if (s.status === 14) {
    notConfirmed(row);
    die(`the switch on ${host} failed`);
  }
  // 255 is ssh's own: a reboot or a switch can close the session.
  if (s.status !== 0 && s.status !== 255) die(`the session on ${host} ended with ${s.status}`);

  t = performance.now();
  let status: string;
  if (row.action === "arm + boot + reboot") {
    row.doing = `rebooting, armed: unless confirmed, it rolls back ${MINUTES} minutes after it boots`;
    status = await rebooted(row);
  } else {
    if (row.action === "arm + switch") row.doing = "switched, armed: a power cycle rolls it back until confirmed";
    status = await answersAgain(row);
  }
  row.ms.back = since(t);
  log.say(`answers at ${target} (${took(row.ms.back)})`);
  log.indent(status);
  if (!settled(row, status, main)) {
    notConfirmed(row);
    throw new Exit(1);
  }
  if (row.action === "switch") {
    row.result = "deployed";
    row.doing = undefined;
    return;
  }

  // sshd can answer before deploy-guard's unit has started the countdown.
  const counts = (g: Ran) => /^countdown running now/m.test(g.stdout);
  let g = await quiet(60, target, "deploy-guard status", { err: "keep" });
  for (let polls = 0; row.action === "arm + boot + reboot" && !counts(g) && polls < 6; polls++) {
    await sleep(10);
    g = await quiet(60, target, "deploy-guard status", { err: "keep" });
  }
  if (g.status !== 0 || (row.action === "arm + boot + reboot" ? !counts(g) : !pending(g.stdout))) {
    log.indent(g.stdout || g.stderr);
    die(`deploy-guard on ${host} is not as this deploy left it; check 'deploy-guard status' there`);
  }
  log.say("main runs, over the same path as the deploy: confirming, with your sudo password again");
  t = performance.now();
  const c = await session(target, "sudo deploy-guard confirm");
  const after = await quiet(60, target, "deploy-guard status", { err: "keep" });
  row.ms.confirm = since(t);
  if (c.status !== 0 || after.status !== 0 || pending(after.stdout)) {
    log.indent(after.stdout || after.stderr);
    notConfirmed(row);
    throw new Exit(1);
  }
  log.say(`confirmed (${took(row.ms.confirm)})`);
  row.result = "deployed";
  row.doing = undefined;
}

function table(started: number): void {
  if (!rows.length) return;
  say();
  grid([
    ["host", "result", ...steps],
    ...rows.map((r) => [r.host, r.result ?? "not started", ...steps.map((s) => (r.ms[s] === undefined ? "-" : took(r.ms[s])))]),
  ]);
  say(`   in ${took(since(started))}`);
  process.stdout.write("\x07");
}

/** On Ctrl-C: what each server is left doing, which carries on without this. */
export function serversStopped(): void {
  for (const r of rows) if (r.doing && !r.result) say(`   ${r.host} was ${r.doing}`);
}

export async function deployServers(o: { root: string; main: string; tmp: string; asked: string[]; answers: Answers }): Promise<void> {
  const { main, answers } = o;
  const started = performance.now();
  const key = process.env.FLEET_DEPLOY_SERVER_KEY ?? "";
  if (!key) die("FLEET_DEPLOY_SERVER_KEY names no key for the servers' logins");
  // main goes into command lines on the servers.
  if (!/^[0-9a-f]{40}$/.test(main)) die(`main is ${main}, not a commit id`);
  const keep = "!c.config.system.autoUpgrade.enable && c.config.systemd.services ? deploy-guard";
  const found = await evalHosts<Server>(flakeAt(o.root, main), "tang = c.config.systemd.services ? fleet-tang-binding; flake = c.config.system.autoUpgrade.flake;", undefined, keep);
  if (!found.hosts) {
    process.stderr.write(found.err);
    die(`could not evaluate ${flakeAt(o.root, main)}`);
  }
  const servers = Object.keys(found.hosts);
  for (const h of o.asked) if (!servers.includes(h)) die(`${h} is neither a Pi nor a server (${servers.join(" ")})`);
  // gate first: the others' path to this machine runs through it.
  const hosts = [...new Set(o.asked)].sort((a, b) => (a === "gate" ? -1 : b === "gate" ? 1 : a < b ? -1 : a > b ? 1 : 0));
  for (const h of hosts) if (!/^[a-z0-9-]+$/.test(h)) die(`${h} is not a name to put in a command line`);

  // Started now, and wanted at the build.
  const toplevels = evalHosts<Server>(flakeAt(o.root, main), "toplevel = c.config.system.build.toplevel.outPath;", hosts, keep);
  const briefs = new Briefs(o.root, main, o.tmp, hosts);
  void briefs.side(main);
  // As fleet-status tells: wg-home is up on either of forge's tunnel profiles.
  const away = (await run("ip", ["-o", "link", "show", "dev", "wg-home"], { out: "none", err: "none" })).status === 0;

  if ((await run("ssh-add", ["-T", `${key}.pub`], { out: "show", err: "none" })).status !== 0) {
    say("Loading the key your logins to the servers use:");
    if ((await run("ssh-add", [key], { stdin: "inherit", out: "show" })).status !== 0) die("the key is not loaded");
  }

  const width = Math.max(...hosts.map((h) => h.length));
  for (const host of hosts) {
    const target = host === "gate" && away ? "gate-vpn" : host;
    const { flake, tang } = found.hosts[host] ?? {};
    if (!/^git\+ssh:\/\/[A-Za-z0-9@:/._-]+\?ref=[A-Za-z0-9._/-]+$/.test(flake ?? "")) die(`${host}'s system.autoUpgrade.flake is ${flake}, not a git+ssh flake on a branch`);
    rows.push({ host, target, log: new Log(`${host.padEnd(width)}  `), rev: "", before: "", action: "switch", why: [], byName: false, ref: `${flake}&rev=${main}`, tang: tang === true, go: false, ms: {} });
  }
  say(`main is ${short(main)}; planning its deploy to ${hosts.join(" ")}${away ? ", from away, so gate is gate-vpn" : ""}`);
  await Promise.all(rows.map((r) => plan(r, briefs, main, away)));
  await briefs.errors();

  say();
  grid([
    ["host", "at", "runs", "brief", "deploy"],
    ...rows.map((r) => [r.host, r.target, short(r.rev), r.result ? "" : (r.level ?? "none"), r.result ?? `${r.action}${r.why.length ? ` (${r.why.join(", ")})` : ""}`]),
  ]);
  const due = rows.filter((r) => !r.result);
  if (due.length) await ask(due, answers);
  // ssh -t has the terminal from here, for sudo.
  answers.release();
  for (const r of due) if (!r.go) r.result = "skipped";

  let failed = "";
  for (const r of rows.filter((r) => !r.result)) {
    if (failed) {
      r.result = "not started";
      continue;
    }
    step(`${r.host}, at ${r.target}`);
    try {
      await deploy(r, main, toplevels);
    } catch (e) {
      if (!(e instanceof Fatal || e instanceof Exit)) throw e;
      if (e instanceof Fatal) r.log.say(`!! ${e.message}`);
      r.result = "failed";
      failed = r.host;
      say(`!! ${r.host} failed, so no other server is started.`);
    }
  }
  step("done");
  table(started);
  if (failed) throw new Exit(1);
}
