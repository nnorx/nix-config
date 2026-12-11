import { lstatSync } from "node:fs";

/**
 * An empty file nobody may write: what Claude's sandbox mounts over a file it
 * protects, left behind. pr-handoff imports this too.
 */
export function placeholder(f: string): boolean {
  const st = lstatSync(f, { throwIfNoEntry: false });
  return !!st?.isFile() && st.size === 0 && (st.mode & 0o222) === 0;
}
