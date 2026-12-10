import { lstatSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname } from "node:path";
import { QUEUED, type Env } from "./env.ts";
import { all, DOC_FIELDS, DOCS, type Doc, type Linear, LinearError, PROJECTS } from "./linear.ts";
import { readAgentBytes } from "./repo.ts";
import { bold, cyan, diffColor, dim, green, gutter, rule, yellow } from "./style.ts";
import { askTty, commonDir, die, git, run, say, warn } from "./util.ts";

// Drafts for `night-shift file`: <repo>/.git/linear-handoff/<any>.md, written
// by Claude or by hand. A front matter of `key: value` lines, then the text.
//
//   ---
//   title: forge: push to ntfy when runs keep failing     an issue
//   repo: nix-config        default: the repository the draft is in
//   priority: high          urgent, high, medium, low or none (default)
//   project: Night shift    default: none; must exist in the team
//   team: NNO               needed only with more than one team
//   labels: Hands on, Bug   default: none; each one existing label, not repo's
//   ---
//
//   ---
//   project: NAS            a project's document, created or replaced
//   doc: Design
//   updated: 2026-11-07T…   from the export; refused if Linear's is newer
//   ---
//
// Filed as Nick, an issue passes the dispatcher's "created by you" check, so
// each draft is shown and confirmed on its own. An issue lands in the
// backlog, never in Queued: starting an agent stays his move.
//
// Comments: <repo>/.git/linear-comments/comment-<ID>.md, the whole file the
// text. Posted as Nick's own, they read as his answer to an agent waiting on
// that issue, so each is confirmed the same way.

const ISSUE_KEYS = ["title", "repo", "priority", "project", "team", "labels"];
const DOC_KEYS = ["project", "doc", "updated"];
const PRIORITIES: Record<string, number> = { urgent: 1, high: 2, medium: 3, low: 4, none: 0, "": 0 };
const PRIORITY_NAMES = ["no priority", "urgent", "high", "medium", "low"];
const FILED = "_Filed from a draft with `night-shift file`._";

// What Nick reads must be what is filed, so anything that could make them
// differ is refused.
const HIDDEN = /[\u0000-\u0008\u000B-\u001F\u007F-\u009F\p{Cf}\p{Zl}\p{Zp}]/u;

export interface Draft {
  fields: Map<string, string>;
  keys: string[];
  body: string;
}

/** The bytes as text, or why what Nick reads of them could differ from them. */
function decode(raw: Buffer): { text: string } | { why: string } {
  let text: string;
  try {
    // ignoreBOM keeps a byte order mark in the text, for HIDDEN to refuse.
    text = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(raw);
  } catch {
    return { why: "not valid UTF-8" };
  }
  const hidden = HIDDEN.exec(text);
  if (hidden) {
    const code = hidden[0].codePointAt(0)!.toString(16).toUpperCase().padStart(4, "0");
    const line = text.slice(0, hidden.index).split("\n").length;
    return { why: `contains control or invisible characters (U+${code} on line ${line})` };
  }
  return { text };
}

/** The draft, or why it cannot be filed. */
export function parseDraft(raw: Buffer): Draft | string {
  const decoded = decode(raw);
  if ("why" in decoded) return decoded.why;
  const { text } = decoded;
  const lines = text.split("\n");
  if (text.endsWith("\n")) lines.pop();
  const close = lines.indexOf("---", 1);
  if (lines[0] !== "---" || close === -1) return "front matter must open and close with ---";
  const fields = new Map<string, string>();
  const keys: string[] = [];
  for (const line of lines.slice(1, close)) {
    if (!line.trim()) continue;
    const colon = line.indexOf(":");
    const key = colon === -1 ? line : line.slice(0, colon);
    if (!key) continue;
    keys.push(key);
    if (colon === -1 || fields.has(key)) continue;
    const value = line.slice(colon + 1).trim();
    fields.set(key, /^(".*"|'.*')$/.test(value) ? value.slice(1, -1) : value);
  }
  const rest = lines.slice(close + 1);
  const first = rest.findIndex((l) => l.trim() !== "");
  const body = first === -1 ? "" : rest.slice(first).join("\n").replace(/\n+$/, "");
  return { fields, keys, body };
}

interface Workspace {
  viewer: { displayName: string };
  teams: {
    nodes: {
      id: string;
      key: string;
      states: { nodes: { id: string; name: string; type: string; position: number }[] };
      projects: { nodes: { id: string; name: string }[] };
    }[];
  };
  repo: { nodes: { id: string; name: string; team: { id: string } | null }[] };
  labels: { nodes: { id: string; name: string; team: { id: string } | null; parent: { name: string } | null }[] };
}

const WORKSPACE = `query { viewer { displayName }
    teams { nodes { id key states { nodes { id name type position } } projects(first: 100) { nodes { id name } } } }
    repo: issueLabels(first: 250, filter: {parent: {name: {eq: "repo"}}}) { nodes { id name team { id } } } }`;

// A query of its own: joined to WORKSPACE, the two together pass Linear's
// complexity cap.
const LABELS = `query { labels: issueLabels(first: 250, filter: {isGroup: {eq: false}}) {
    nodes { id name team { id } parent { name } } } }`;

interface Filing {
  /** One line: what and where. */
  shown: string;
  title: string;
  /** The text as filed, or for an update the change to it. */
  preview: string;
  diff?: boolean;
  mutation: string;
  variables: Record<string, unknown>;
  filed: (data: any) => string;
  /** The doc as Linear now has it, for the export, whose list can lag a write. */
  doc?: (data: any) => Doc;
}

function issueFiling(d: Draft, repoDir: string, ws: Workspace): Filing | string {
  const unknown = d.keys.find((k) => !ISSUE_KEYS.includes(k));
  if (unknown === "updated") return "updated is for a doc draft, with doc:";
  if (unknown !== undefined) return `unknown key '${unknown}'`;
  const title = d.fields.get("title");
  if (!title) return "no title";
  const repo = d.fields.get("repo") || repoDir;
  let key = d.fields.get("team");
  if (!key) {
    if (ws.teams.nodes.length !== 1) return "more than one team; add team:";
    key = ws.teams.nodes[0]!.key;
  }
  const team = ws.teams.nodes.find((t) => t.key === key);
  if (!team) return `no team '${key}'`;
  // Exactly one repo label of that name that this team can use: the
  // workspace's, or the team's own.
  const labels = ws.repo.nodes.filter((l) => l.name === repo && (l.team === null || l.team.id === team.id));
  if (labels.length !== 1) return `no single repo label '${repo}' for team ${key}`;
  // The backlog, or failing that the first not-started state; never Queued.
  const states = team.states.nodes.filter((s) => s.name !== QUEUED).sort((a, b) => a.position - b.position);
  const state = states.find((s) => s.type === "backlog") ?? states.find((s) => s.type === "unstarted");
  if (!state) return `team ${key} has no backlog state`;
  const named = d.fields.get("priority") ?? "";
  const priority = Object.hasOwn(PRIORITIES, named) ? PRIORITIES[named] : undefined;
  if (priority === undefined) return "priority is urgent, high, medium, low or none";
  const projectName = d.fields.get("project") ?? "";
  const names = [...new Set((d.fields.get("labels") ?? "").split(",").map((n) => n.trim()).filter(Boolean))];
  const labelIds = [labels[0]!.id];
  for (const name of names) {
    const usable = ws.labels.nodes.filter((l) => l.name === name && (l.team === null || l.team.id === team.id));
    if (usable.some((l) => l.parent?.name === "repo")) return `'${name}' is a repo label; name the repository with repo:`;
    if (usable.length !== 1) return `${usable.length ? "more than one" : "no"} label '${name}' for team ${key}`;
    labelIds.push(usable[0]!.id);
  }
  const input: Record<string, unknown> = {
    teamId: team.id,
    title,
    priority,
    description: `${d.body}\n\n${FILED}`,
    labelIds,
    stateId: state.id,
  };
  if (projectName) {
    const projects = team.projects.nodes.filter((p) => p.name === projectName);
    if (projects.length !== 1) return `no single project '${projectName}' in team ${key}`;
    input.projectId = projects[0]!.id;
  }
  const where = [key, repo, PRIORITY_NAMES[priority], ...(projectName ? [projectName] : []), ...(names.length ? [`labels ${names.join(", ")}`] : [])];
  return {
    shown: `${where.join(" · ")} · into ${state.name}`,
    title,
    preview: input.description as string,
    mutation: "mutation($i: IssueCreateInput!) { issueCreate(input: $i) { success issue { identifier url } } }",
    variables: { i: input },
    filed: (data) => `filed ${data.issueCreate.issue.identifier}  ${data.issueCreate.issue.url}`,
  };
}

/** A unified diff of Linear's text against the draft's, hunks only. */
function diff(before: string, after: string): string {
  const dir = mkdtempSync(`${tmpdir()}/night-shift-diff.`);
  try {
    writeFileSync(`${dir}/linear`, `${before}\n`);
    writeFileSync(`${dir}/draft`, `${after}\n`);
    const r = run("git", ["diff", "--no-index", "--no-color", `${dir}/linear`, `${dir}/draft`]);
    return r.stdout.slice(r.stdout.indexOf("@@")).replace(/\n$/, "");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function docFiling(d: Draft, projects: { id: string; name: string }[], allDocs: Doc[]): Filing | string {
  const extra = d.keys.find((k) => !DOC_KEYS.includes(k));
  if (extra !== undefined) return `a doc draft takes project, doc and updated, not ${extra}`;
  const title = d.fields.get("doc");
  if (!title) return "no doc title";
  const projectName = d.fields.get("project");
  if (!projectName) return "a doc draft needs project:";
  if (!d.body) return "no text";
  const matches = projects.filter((p) => p.name === projectName);
  if (matches.length !== 1) return `no single project '${projectName}'`;
  const project = matches[0]!;
  const docs = allDocs.filter((doc) => doc.project?.id === project.id && doc.title === title);
  if (docs.length > 1) return `more than one doc '${title}' in ${projectName}`;
  const updated = d.fields.get("updated");
  const existing = docs[0];
  if (!existing) {
    if (updated) return `no doc '${title}' in ${projectName} any more`;
    return {
      shown: `doc · ${projectName} · new`,
      title,
      preview: d.body,
      mutation: `mutation($i: DocumentCreateInput!) { documentCreate(input: $i) { success document { url ${DOC_FIELDS} } } }`,
      variables: { i: { projectId: project.id, title, content: d.body } },
      filed: (data) => `filed doc '${title}'  ${data.documentCreate.document.url}`,
      doc: (data) => data.documentCreate.document,
    };
  }
  if (!updated) return `${projectName} has a doc '${title}' already; start from its export, with updated:`;
  if (updated !== existing.updatedAt) {
    return `'${title}' changed in Linear at ${existing.updatedAt}, after the export this draft is from (${updated}); start from the new export`;
  }
  const content = (existing.content ?? "").replace(/\n+$/, "");
  if (content === d.body) return "no change from the doc in Linear";
  return {
    shown: `doc · ${projectName} · update`,
    title,
    preview: diff(content, d.body),
    diff: true,
    mutation: `mutation($id: String!, $i: DocumentUpdateInput!) { documentUpdate(id: $id, input: $i) { success document { url ${DOC_FIELDS} } } }`,
    variables: { id: existing.id, i: { content: d.body } },
    filed: (data) => `filed doc '${title}'  ${data.documentUpdate.document.url}`,
    doc: (data) => data.documentUpdate.document,
  };
}

interface Found {
  path: string;
  repo: string;
}

/**
 * Every draft and comment file in every repository under projects, each
 * repository once. A comment file of any name is collected, so a misnamed
 * one is refused rather than passed over.
 */
function findFiles(env: Env): { drafts: Found[]; comments: Found[] } {
  const found = { drafts: [] as Found[], comments: [] as Found[] };
  const seen = new Set<string>();
  let entries: string[] = [];
  try {
    entries = readdirSync(env.projects).sort();
  } catch {
    // No projects directory: no drafts.
  }
  const collect = (dir: string, repo: string, aside: string, done: string, keep: (f: string) => boolean, into: Found[]) => {
    const st = lstatSync(dir, { throwIfNoEntry: false });
    if (!st) return;
    if (!st.isDirectory()) die(`${dir} is not a plain directory`);
    const files = readdirSync(dir).filter((f) => !f.startsWith(".")).sort();
    for (const f of files.filter((f) => f.endsWith(aside))) {
      warn(`${dir}/${f} was being ${done} when a run was cut off; check Linear, then delete it or rename it back to .md`);
    }
    for (const f of files.filter((f) => !f.endsWith(aside) && keep(f))) into.push({ path: `${dir}/${f}`, repo });
  };
  for (const name of entries) {
    const d = `${env.projects}/${name}`;
    if (name.startsWith(".") || !statSync(d, { throwIfNoEntry: false })?.isDirectory()) continue;
    if (git(d, "rev-parse", "--git-dir").status !== 0) continue;
    const common = commonDir(d);
    // A worktree checked out under projects shares its repository's drafts.
    if (!common || seen.has(common)) continue;
    seen.add(common);
    const repo = basename(dirname(common));
    collect(`${common}/linear-handoff`, repo, ".filing", "filed", (f) => f.endsWith(".md"), found.drafts);
    collect(`${common}/linear-comments`, repo, ".posting", "posted", () => true, found.comments);
  }
  return found;
}

function written(path: string): string {
  const t = statSync(path).mtime;
  const p = (n: number) => String(n).padStart(2, "0");
  return `${t.getFullYear()}-${p(t.getMonth() + 1)}-${p(t.getDate())} ${p(t.getHours())}:${p(t.getMinutes())}`;
}

const COMMENT_NAME = /^comment-([A-Z][A-Z0-9]*)-([1-9][0-9]*)\.md$/;

interface Comment {
  ident: string;
  team: string;
  number: number;
  text: string;
}

/** The comment a file holds, or why it cannot be posted. */
function readComment(path: string): Comment | string {
  const m = COMMENT_NAME.exec(basename(path));
  if (!m) return "a comment file is named comment-<TEAM>-<number>.md";
  if (!lstatSync(path).isFile()) return "not a regular file";
  const decoded = decode(readFileSync(path));
  if ("why" in decoded) return decoded.why;
  if (!decoded.text.trim()) return "empty";
  return { ident: `${m[1]}-${m[2]}`, team: m[1]!, number: Number(m[2]), text: decoded.text };
}

interface Target {
  id: string;
  identifier: string;
  title: string;
  url: string;
  state: { name: string; type: string };
}

const TARGETS = `query($f: IssueFilter!) { issues(first: 250, filter: $f, includeArchived: true) {
    nodes { id identifier title url state { name type } } } }`;

/** Text from Linear, made as safe to show as a file's: anything HIDDEN shown as `?`. */
const shown = (s: string) => s.replace(new RegExp(HIDDEN, "gu"), "?");

/** Whether Nick answers y; otherwise the file is kept. */
function confirmed(question: string): boolean {
  if (/^[yY]$/.test(askTty(bold(question)))) return true;
  say(yellow("– kept"));
  return false;
}

/**
 * send's answer, with path moved aside to <name><aside> while it runs: if
 * Linear takes it but the answer is lost, a rerun must not send it again.
 * Gone once sent; back as it was if Linear refused it.
 */
async function once<T>(path: string, aside: string, done: string, what: string, send: () => Promise<T>): Promise<T | undefined> {
  const moved = path.replace(/\.md$/, aside);
  renameSync(path, moved);
  try {
    const data = await send();
    rmSync(moved);
    return data;
  } catch (e) {
    if (!(e instanceof LinearError)) throw e;
    warn(e.message);
    if (e.kind === "offline") {
      warn(`no answer from Linear, so it may be ${done}; check, then delete ${moved} or rename it back to .md`);
    } else {
      renameSync(moved, path);
      warn(`Linear refused it; the ${what} is kept`);
    }
    return undefined;
  }
}

function header(label: string, f: Found): void {
  say();
  say(rule(`${label} · ${f.repo}`));
  say(`   ${dim(`${f.path} · written ${written(f.path)}`)}`);
}

/** Files each draft and posts each comment Nick confirms; returns the docs filed, as Linear answered. */
export async function fileDrafts(env: Env, linear: Linear): Promise<Doc[]> {
  const found = findFiles(env);
  if (found.drafts.length + found.comments.length === 0) {
    say(`no drafts in ${env.projects}/*/.git/linear-handoff/ and no comments in */.git/linear-comments/`);
    return [];
  }
  const drafts = found.drafts.map((f) => {
    const st = lstatSync(f.path);
    return st.isFile() ? parseDraft(readFileSync(f.path)) : "not a regular file";
  });
  const comments = found.comments.map((f) => readComment(f.path));
  const ws = await linear.gql<Omit<Workspace, "labels">>(WORKSPACE);
  const needLabels = drafts.some((d) => typeof d !== "string" && d.fields.has("labels"));
  const { labels } = needLabels ? await linear.gql<Pick<Workspace, "labels">>(LABELS) : { labels: { nodes: [] } };
  const needDocs = drafts.some((d) => typeof d !== "string" && d.keys.includes("doc"));
  const projects = needDocs ? await all<{ id: string; name: string }>(linear, PROJECTS, "projects") : [];
  const docs = needDocs ? await all<Doc>(linear, DOCS, "documents") : [];
  const named = comments.filter((c): c is Comment => typeof c !== "string");
  const filter = { or: named.map((c) => ({ team: { key: { eq: c.team } }, number: { eq: c.number } })) };
  const targets = named.length ? (await linear.gql<{ issues: { nodes: Target[] } }>(TARGETS, { f: filter })).issues.nodes : [];

  // Everything is checked before anything is offered, so a mistake files nothing.
  const filings = drafts.map((d, n) => {
    if (typeof d === "string") return d;
    return d.keys.includes("doc") ? docFiling(d, projects, docs) : issueFiling(d, found.drafts[n]!.repo, { ...ws, labels });
  });
  const posts = comments.map((c) => {
    if (typeof c === "string") return c;
    const target = targets.find((t) => t.identifier === c.ident);
    return target ? { ...c, target } : `no issue ${c.ident} in Linear`;
  });
  const problems = [...filings.map((f, n) => [found.drafts[n]!, f] as const), ...posts.map((p, n) => [found.comments[n]!, p] as const)]
    .filter((p): p is readonly [Found, string] => typeof p[1] === "string");
  for (const [f, why] of problems) warn(`${f.path}: ${why}`);
  if (problems.length) die("nothing filed or posted; fix the files above");

  say(`Filing and posting as ${ws.viewer.displayName}, one at a time.`);
  let filed = 0;
  const fresh: Doc[] = [];
  for (const [n, f] of (filings as Filing[]).entries()) {
    header(`Draft ${n + 1} of ${found.drafts.length}`, found.drafts[n]!);
    say(`   ${cyan(f.shown)}`);
    say();
    say(`   ${bold(f.title)}`);
    say();
    say(gutter(f.preview, f.diff ? diffColor : undefined));
    say();
    if (!confirmed("File this one? [y/N] ")) continue;
    const data = await once(found.drafts[n]!.path, ".filing", "filed", "draft", () => linear.gql(f.mutation, f.variables));
    if (data === undefined) continue;
    say(green(`✓ ${f.filed(data)}`));
    if (f.doc) fresh.push(f.doc(data));
    filed++;
  }

  let posted = 0;
  for (const [n, c] of (posts as (Comment & { target: Target })[]).entries()) {
    const closed = ["completed", "canceled"].includes(c.target.state.type);
    header(`Comment ${n + 1} of ${found.comments.length}`, found.comments[n]!);
    say(`   ${cyan(`comment · ${c.ident} · `)}${(closed ? yellow : cyan)(shown(c.target.state.name))}`);
    say();
    say(`   ${bold(shown(c.target.title))}`);
    say();
    say(gutter(c.text.replace(/\n+$/, "")));
    say();
    if (!confirmed("Post this one? [y/N] ")) continue;
    // Without the dispatcher's marker, so it reads as Nick's, as if pasted.
    const sent = await once(found.comments[n]!.path, ".posting", "posted", "comment", () =>
      linear.gql("mutation($id: String!, $b: String!) { commentCreate(input: {issueId: $id, body: $b}) { success } }", {
        id: c.target.id,
        b: c.text,
      }));
    if (sent === undefined) continue;
    say(green(`✓ posted on ${c.ident}  ${c.target.url}`));
    posted++;
  }
  say();
  say(bold(`filed ${filed} of ${found.drafts.length} drafts, posted ${posted} of ${found.comments.length} comments`));
  return fresh;
}

export interface Taken {
  /** Each draft moved, by its new name, and its title. */
  moved: { name: string; title: string }[];
  /** Each draft left where it was, and why. */
  left: { name: string; why: string }[];
  /** Why none was looked at. */
  refused?: string;
}

/**
 * The drafts an agent left in <ID>.drafts/ beside its result, moved into
 * linear-handoff/ as <ID>-<name>.md. Each is read as the result is, and what
 * lands is the bytes checked, written anew, so nothing the agent links to or
 * swaps in reaches `night-shift file`.
 */
export function takeDrafts(readAt: string, dir: string, handoff: string, ident: string): Taken {
  const taken: Taken = { moved: [], left: [] };
  const d = lstatSync(dir, { throwIfNoEntry: false });
  if (!d) return taken;
  if (!d.isDirectory()) return { ...taken, refused: `\`${dir}\` is not a plain directory` };
  const h = lstatSync(handoff, { throwIfNoEntry: false });
  if (h && !h.isDirectory()) return { ...taken, refused: `\`${handoff}\` is not a plain directory` };
  if (!h) mkdirSync(handoff);
  for (const name of readdirSync(dir).sort()) {
    const shown = name.replace(/[^A-Za-z0-9._-]/g, "?");
    const left = (why: string) => taken.left.push({ name: shown, why });
    if (shown !== name || !name.endsWith(".md")) {
      left("a draft's name is letters, digits, `.`, `_` and `-`, ending in `.md`");
      continue;
    }
    const got = readAgentBytes(readAt, `${dir}/${name}`);
    if (!got) continue;
    if ("refused" in got) {
      left("not a regular file");
      continue;
    }
    const draft = parseDraft(got.bytes);
    const title = typeof draft === "string" ? undefined : draft.fields.get("title") || draft.fields.get("doc");
    if (!title) {
      left(typeof draft === "string" ? draft : "no title");
      continue;
    }
    const to = `${ident}-${name}`;
    try {
      writeFileSync(`${handoff}/${to}`, got.bytes, { flag: "wx" });
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code !== "EEXIST") throw e;
      left(`\`${to}\` is in linear-handoff already`);
      continue;
    }
    rmSync(`${dir}/${name}`);
    taken.moved.push({ name: to, title });
  }
  return taken;
}
