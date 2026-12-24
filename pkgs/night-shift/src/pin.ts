import { closeSync, constants, fstatSync, lstatSync, openSync, readdirSync, readFileSync, realpathSync } from "node:fs";
import { dirname, join } from "node:path";

/** The variables that say which repository git works in, ahead of anything on disk. */
export interface Pin {
  GIT_DIR: string;
  GIT_COMMON_DIR: string;
  GIT_WORK_TREE: string;
}

/** Every variable that can point git at another repository, for a run that must have none. */
export const GIT_LOCATION = ["GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE"];

const real = (p: string) => {
  try {
    return realpathSync(p);
  } catch {
    return undefined;
  }
};

const plainDir = (p: string) => {
  try {
    return lstatSync(p).isDirectory();
  } catch {
    return false;
  }
};

/** A regular file's text, opened without following a link, or undefined. */
function plainText(p: string): string | undefined {
  let fd: number;
  try {
    fd = openSync(p, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  } catch {
    return undefined;
  }
  try {
    return fstatSync(fd).isFile() ? readFileSync(fd, "utf8") : undefined;
  } finally {
    closeSync(fd);
  }
}

/**
 * Where git works for dir, repo's main checkout or one of its linked
 * worktrees, taken from repo's own .git and never from dir's: a worktree's
 * .git file and the commondir file under .git/worktrees are within an agent's
 * reach, and the config they lead to is what git reads, and runs commands
 * from, as Nick. undefined when dir is neither.
 */
export function pin(repo: string, dir: string): Pin | undefined {
  const common = `${repo}/.git`;
  const top = real(dir);
  if (!top || !plainDir(common)) return undefined;
  if (top === real(repo)) return { GIT_DIR: common, GIT_COMMON_DIR: common, GIT_WORK_TREE: top };
  let names: string[];
  try {
    names = readdirSync(`${common}/worktrees`);
  } catch {
    return undefined;
  }
  for (const name of names.sort()) {
    const admin = join(common, "worktrees", name);
    const gitdir = plainDir(admin) ? plainText(`${admin}/gitdir`)?.trim() : undefined;
    if (gitdir?.endsWith("/.git") && real(gitdir.slice(0, -"/.git".length)) === top) {
      return { GIT_DIR: admin, GIT_COMMON_DIR: common, GIT_WORK_TREE: top };
    }
  }
  return undefined;
}

/**
 * The nearest directory at or above dir with a .git entry, found without
 * running git there, or undefined.
 */
export function checkoutAround(dir: string): string | undefined {
  let top = real(dir);
  while (top) {
    if (lstatSync(`${top}/.git`, { throwIfNoEntry: false })) return top;
    if (top === dirname(top)) return undefined;
    top = dirname(top);
  }
  return undefined;
}

/** env with dir's pin in place of whatever said where git works. */
export function pinnedEnv(p: Pin, env: NodeJS.ProcessEnv = process.env): NodeJS.ProcessEnv {
  return { ...unpinnedEnv(env), ...p };
}

/** env with nothing that says where git works, so it finds the repository from the directory. */
export function unpinnedEnv(env: NodeJS.ProcessEnv = process.env): NodeJS.ProcessEnv {
  const out = { ...env };
  for (const k of GIT_LOCATION) delete out[k];
  return out;
}
