#!/usr/bin/env bun
/**
 * Session launch must never `git init` over an existing repository (ISSUES
 * E0-2 of the CPU pilot 2): in a fresh container git refuses a repository it
 * does not trust ("dubious ownership"), and re-initialising it rewrote
 * core.filemode. An empty `.git` directory stands in for such a repository
 * here — git rejects it just the same.
 */

import { test, expect, afterEach, describe } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { ensureGitRoot, findExistingGitRoot, getGitRoot } from "../shared/utils.ts";

const dirs: string[] = [];
afterEach(() => {
  for (const d of dirs.splice(0)) fs.rmSync(d, { recursive: true, force: true });
});

function tmp(): string {
  const d = fs.mkdtempSync(path.join(os.tmpdir(), "git-root-"));
  dirs.push(d);
  return d;
}

describe("ensureGitRoot", () => {
  test("a .git that git will not read is used as is, not re-initialised", async () => {
    const repo = tmp();
    fs.mkdirSync(path.join(repo, ".git"));
    expect(await getGitRoot(repo)).toBeNull();

    expect(await ensureGitRoot(repo)).toBe(path.resolve(repo));
    expect(fs.readdirSync(path.join(repo, ".git"))).toEqual([]);
  });

  test("a project directory below such a repository resolves to the repository", async () => {
    const repo = tmp();
    fs.mkdirSync(path.join(repo, ".git"));
    const sub = path.join(repo, "work", "out2");
    fs.mkdirSync(sub, { recursive: true });

    expect(findExistingGitRoot(sub)).toBe(path.resolve(repo));
    expect(await ensureGitRoot(sub)).toBe(path.resolve(repo));
    expect(fs.existsSync(path.join(sub, ".git"))).toBe(false);
    expect(fs.readdirSync(path.join(repo, ".git"))).toEqual([]);
  });

  test("a worktree's .git file counts as an existing repository", () => {
    const wt = tmp();
    fs.writeFileSync(path.join(wt, ".git"), "gitdir: /elsewhere/.git/worktrees/wt\n");
    expect(findExistingGitRoot(wt)).toBe(path.resolve(wt));
  });

  test("a directory with no repository anywhere above it is initialised", async () => {
    const fresh = tmp();
    if (findExistingGitRoot(fresh) !== null) return; // the temp dir sits inside a repository on this machine
    if (Bun.spawnSync(["git", "--version"]).exitCode !== 0) return; // git not installed

    const root = await ensureGitRoot(fresh);
    expect(root).toBe(fresh);
    expect(fs.existsSync(path.join(fresh, ".git", "HEAD"))).toBe(true);
  });
});
