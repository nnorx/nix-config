import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { indent, run, say, short, type Ran } from "./proc.ts";

// Read the way jq reads it, so a brief of the wrong shape fails here as it
// would there, and a failure is `be there`.

function idx(v: unknown, key: string): unknown {
  if (v === null || v === undefined) return null;
  if (typeof v === "object" && !Array.isArray(v)) return (v as Record<string, unknown>)[key] ?? null;
  throw new Error(`cannot index with ${key}`);
}

function each(v: unknown): unknown[] {
  if (Array.isArray(v)) return v;
  if (v !== null && typeof v === "object") return Object.values(v);
  throw new Error("cannot iterate");
}

const truthy = (v: unknown) => v !== null && v !== undefined && v !== false;

/** `a // b`: a's errors count as no value. */
function or(a: () => unknown, b: unknown): unknown {
  try {
    const v = a();
    return truthy(v) ? v : b;
  } catch {
    return b;
  }
}

/**
 * The brief's word on deploying main to a host: be there, review or
 * routine, or unchanged when main changes nothing there but the revision.
 */
export function level(host: string, file: string): string {
  try {
    const b: unknown = JSON.parse(readFileSync(file, "utf8"));
    if (idx(idx(b, "verdict"), "level") === "unknown") return "be there";
    const state = or(() => {
      for (const c of each(idx(b, "configs"))) if (idx(c, "name") === host) return idx(c, "state");
      return null;
    }, "");
    if (state === "unchanged") return "unchanged";
    const findings = each(or(() => idx(idx(idx(b, "hosts"), host), "findings"), []));
    const levels = [...findings, ...each(idx(b, "plan"))].map((x) => idx(x, "level"));
    if (levels.includes("be there")) return "be there";
    if (levels.includes("review")) return "review";
    return "routine";
  } catch {
    return "be there";
  }
}

/**
 * Whether the brief has main reboot the host, for a new kernel, initrd or
 * modules, or undefined when it does not say.
 */
export function reboots(host: string, file: string): boolean | undefined {
  try {
    const b: unknown = JSON.parse(readFileSync(file, "utf8"));
    if (idx(idx(b, "verdict"), "level") === "unknown") return undefined;
    return each(or(() => idx(idx(idx(b, "hosts"), host), "findings"), [])).some((f) => idx(f, "area") === "reboot");
  } catch {
    return undefined;
  }
}

/** How a server takes main, weakest first. */
export const actions = ["switch", "arm + switch", "arm + boot + reboot"] as const;
export type Action = (typeof actions)[number];

// The areas of preflight's findings that ask more of a server than a switch.
// One that changes how the host boots, or the network a deploy runs over,
// is tested only by a reboot, guarded. One that could lock the host out is
// switched behind an arm, so the house keeps routing and a power cycle rolls
// it back.
const byArea: Record<string, Action> = {
  boot: "arm + boot + reboot",
  reboot: "arm + boot + reboot",
  network: "arm + boot + reboot",
  access: "arm + switch",
  firewall: "arm + switch",
};

/**
 * How the brief has main deployed to a server, and the areas that ask for
 * it, or undefined when the brief does not say.
 */
export function action(host: string, file: string): { action: Action; why: string[] } | undefined {
  try {
    const b: unknown = JSON.parse(readFileSync(file, "utf8"));
    if (idx(idx(b, "verdict"), "level") === "unknown") return undefined;
    // The host's own findings alone. The plan's are about the fleet: its
    // addressing finding asks that the hosts deployed by hand be deployed,
    // which this is, and a change to a server's own networking is that
    // server's network finding.
    const findings = each(or(() => idx(idx(idx(b, "hosts"), host), "findings"), []));
    const asked = findings.map((f) => idx(f, "area")).filter((a): a is string => typeof a === "string" && a in byArea);
    const most = Math.max(0, ...asked.map((a) => actions.indexOf(byArea[a]!)));
    return { action: actions[most]!, why: [...new Set(asked.filter((a) => actions.indexOf(byArea[a]!) === most))] };
  } catch {
    return undefined;
  }
}

// --- Evaluating main ---------------------------------------------------------

/** A commit as the checkout fetched it, so evaluating it needs no GitHub login. */
export const flakeAt = (root: string, rev: string) => `git+file://${root}?rev=${rev}`;

/**
 * The hosts in a flake that `keep`, a Nix expression over each config `c`,
 * holds for, or those of them named, with the facts named, each a Nix binding
 * over `c`. No hosts when it did not evaluate, with nix's error.
 */
export async function evalHosts<T>(
  flake: string,
  facts: string,
  only?: string[],
  keep = "c.config.system.autoUpgrade.enable",
): Promise<{ hosts?: Record<string, T>; err: string }> {
  const pick = only ? `builtins.intersectAttrs { ${only.map((h) => `${JSON.stringify(h)} = null;`).join(" ")} }` : "";
  const apply = `
    cs: builtins.mapAttrs (_: c: { ${facts} }) (${pick} (builtins.removeAttrs cs
      (builtins.filter (n: let c = cs.\${n}; in !(${keep})) (builtins.attrNames cs))))
  `;
  const r = await run("nix", ["eval", "--json", "--accept-flake-config", `${flake}#nixosConfigurations`, "--apply", apply], {
    err: "keep",
  });
  try {
    if (r.status === 0) return { hosts: JSON.parse(r.stdout) as Record<string, T>, err: "" };
  } catch {
    // As a failed evaluation.
  }
  return { err: r.stderr };
}

export interface Brief {
  /** The brief, as preflight's --json writes it. */
  json?: string;
  /** What went wrong: nix's or jq's error, or the base not evaluating. */
  err?: string;
}

/**
 * Preflight's brief of main against what hosts run, each revision's made once
 * however many hosts run it. main's scripts/preflight-eval.nix and
 * scripts/preflight-brief.jq, for the hosts being deployed: main passed the
 * rest of preflight in CI.
 */
export class Briefs {
  private readonly sides = new Map<string, Promise<Ran>>();
  private readonly briefs = new Map<string, Promise<Brief>>();
  private program: Promise<string | undefined> | undefined;
  private readonly root: string;
  private readonly main: string;
  private readonly tmp: string;
  private readonly hosts: string[];

  constructor(root: string, main: string, tmp: string, hosts: string[]) {
    this.root = root;
    this.main = main;
    this.tmp = tmp;
    this.hosts = hosts;
  }

  private flakeAt(rev: string): string {
    return flakeAt(this.root, rev);
  }

  /** main's scripts/preflight-eval.nix at a revision, for the hosts named, or every host. */
  side(rev: string, names: string[] | null = this.hosts): Promise<Ran> {
    const k = `${rev} ${names?.join(" ") ?? "*"}`;
    let p = this.sides.get(k);
    if (p) return p;
    // Every host by name, since with no names preflight-eval.nix adds the homes.
    const all = `builtins.attrNames (builtins.getFlake "${this.flakeAt(rev)}").nixosConfigurations`;
    const only = names ? `[ ${names.map((n) => JSON.stringify(n)).join(" ")} ]` : all;
    const expr = `import "\${builtins.getFlake "${this.flakeAt(this.main)}"}/scripts/preflight-eval.nix" { ref = "${this.flakeAt(rev)}"; hosts = ${only}; }`;
    p = run("nix", ["eval", "--impure", "--json", "--expr", expr], { err: "keep" });
    this.sides.set(k, p);
    return p;
  }

  /** main's scripts/preflight-brief.jq, as a file. */
  private briefProgram(): Promise<string | undefined> {
    this.program ??= run("git", ["-C", this.root, "show", `${this.main}:scripts/preflight-brief.jq`], { err: "none" }).then((r) => {
      if (r.status !== 0) return undefined;
      const file = join(this.tmp, "preflight-brief.jq");
      writeFileSync(file, r.stdout);
      return file;
    });
    return this.program;
  }

  /**
   * main against a revision, as preflight.sh briefs it, but for the hosts
   * being deployed. preflight's addressing finding weighs the hosts that
   * upgrade themselves against those deployed by hand, so a change to
   * lib/net.nix briefs every host. No package versions: fleet-deploy shows
   * the level alone.
   */
  private async make(rev: string): Promise<Brief> {
    const diff = await run("git", ["-C", this.root, "diff", "--name-only", rev, this.main], { err: "keep" });
    if (diff.status !== 0) return { err: diff.stderr };
    const files = diff.stdout.split("\n").filter(Boolean);
    const names = files.includes("lib/net.nix") ? null : this.hosts;
    const [jq, head, base] = await Promise.all([this.briefProgram(), this.side(this.main, names), this.side(rev, names)]);
    if (!jq) return { err: `main has no scripts/preflight-brief.jq` };
    if (head.status !== 0) return { err: head.stderr };
    // As in preflight.sh: a base that does not evaluate makes the brief unknown.
    const ok = base.status === 0;
    const input = join(this.tmp, `brief-input-${rev}.json`);
    writeFileSync(
      input,
      `{"head": ${head.stdout}, "base": ${ok ? base.stdout : '{"hosts": {}, "homes": {}}'}, "ok": ${ok},
      "files": ${JSON.stringify(files)}, "versions": {}, "rev": "${short(rev)}"}`,
    );
    const r = await run("jq", ["-r", "--arg", "format", "json", "-f", jq, input], { err: "keep" });
    if (r.status !== 0) return { err: r.stderr };
    const json = join(this.tmp, `brief-${rev}.json`);
    writeFileSync(json, r.stdout);
    return { json, err: ok ? undefined : base.stderr };
  }

  for(rev: string): Promise<Brief> {
    let p = this.briefs.get(rev);
    if (!p) {
      p = this.make(rev).catch((e: unknown) => ({ err: String(e) }));
      this.briefs.set(rev, p);
    }
    return p;
  }

  /** A commit on main, which a dirty tree's or a branch's revision is not. */
  async onMain(rev: string): Promise<boolean> {
    return (
      /^[0-9a-f]{40}$/.test(rev) && (await run("git", ["-C", this.root, "merge-base", "--is-ancestor", rev, this.main], { err: "none" })).status === 0
    );
  }

  /** The briefs' errors, once per revision. */
  async errors(): Promise<void> {
    for (const [rev, p] of this.briefs) {
      const b = await p;
      if (!b.err) continue;
      indent(tail(b.err));
      say(b.json ? `!! ${short(rev)} did not evaluate, so what main changes is unknown.` : `!! the brief against ${short(rev)} failed above.`);
    }
  }
}

/** nix's error without its warnings, and its end, where the reason is. */
export function tail(err: string): string {
  return err
    .split("\n")
    .filter((l) => l && !l.startsWith("warning:"))
    .slice(-15)
    .join("\n");
}
