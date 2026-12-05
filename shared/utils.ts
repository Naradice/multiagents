// ============================================================================
// multiagents — Shared Utilities
// ============================================================================

import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import type { AgentType } from "./types.ts";
import { AGENT_ID_PREFIXES } from "./constants.ts";

/** Generate a prefixed peer ID (e.g., "cl-a1b2c3") */
export function generatePeerId(agentType: AgentType): string {
  const prefix = AGENT_ID_PREFIXES[agentType] ?? "cu";
  const chars = "abcdefghijklmnopqrstuvwxyz0123456789";
  let suffix = "";
  for (let i = 0; i < 6; i++) {
    suffix += chars[Math.floor(Math.random() * chars.length)];
  }
  return `${prefix}-${suffix}`;
}

/** Format milliseconds into human-readable duration */
export function formatDuration(ms: number): string {
  if (ms < 1000) return `${ms}ms`;
  const seconds = Math.floor(ms / 1000);
  if (seconds < 60) return `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m ${seconds % 60}s`;
  const hours = Math.floor(minutes / 60);
  return `${hours}h ${minutes % 60}m`;
}

/** Format "time since" a timestamp */
export function timeSince(isoOrEpoch: string | number): string {
  const then =
    typeof isoOrEpoch === "string"
      ? new Date(isoOrEpoch).getTime()
      : isoOrEpoch;
  const diff = Date.now() - then;
  if (diff < 0) return "just now";
  return `${formatDuration(diff)} ago`;
}

/** Format epoch ms to HH:MM time string */
export function formatTime(epochOrIso: number | string): string {
  const date =
    typeof epochOrIso === "string"
      ? new Date(epochOrIso)
      : new Date(epochOrIso);
  return date.toLocaleTimeString("en-US", {
    hour: "2-digit",
    minute: "2-digit",
    hour12: false,
  });
}

/** Log to stderr (stdout is reserved for MCP protocol in stdio servers) */
export function log(prefix: string, msg: string): void {
  console.error(`[${prefix}] ${msg}`);
}

/** Safely parse JSON with a fallback */
export function safeJsonParse<T>(str: string | null, fallback: T): T {
  if (!str) return fallback;
  try {
    return JSON.parse(str) as T;
  } catch {
    return fallback;
  }
}

/** Resolve home directory in a path */
export function expandHome(inputPath: string): string {
  const home = process.env.HOME || os.homedir();
  if (inputPath === "~") return home;
  if (inputPath.startsWith("~/") || inputPath.startsWith("~\\")) {
    return path.join(home, inputPath.slice(2));
  }
  return inputPath;
}

/** Truncate text to max length with ellipsis */
export function truncate(text: string, maxLen: number): string {
  if (text.length <= maxLen) return text;
  return text.slice(0, maxLen - 1) + "…";
}

/** Get git root for a directory */
export async function getGitRoot(cwd: string): Promise<string | null> {
  try {
    const proc = Bun.spawn(["git", "rev-parse", "--show-toplevel"], {
      cwd,
      stdout: "pipe",
      stderr: "ignore",
    });
    const text = await new Response(proc.stdout).text();
    const code = await proc.exited;
    return code === 0 ? text.trim() : null;
  } catch {
    return null;
  }
}

/**
 * The nearest directory at or above `dir` that holds a `.git` entry (a
 * repository or a worktree's `.git` file), found without running git — git
 * itself refuses a repository it does not trust ("dubious ownership" without
 * safe.directory), which must not be mistaken for "no repository".
 */
export function findExistingGitRoot(dir: string): string | null {
  let current = path.resolve(dir);
  for (;;) {
    if (fs.existsSync(path.join(current, ".git"))) return current;
    const parent = path.dirname(current);
    if (parent === current) return null;
    current = parent;
  }
}

/**
 * The project's git root, initialising a repository only where none exists.
 * An existing repository git cannot read (e.g. safe.directory unset in a
 * container) is reported as is, never re-initialised (`git init` would
 * rewrite settings such as core.filemode).
 */
export async function ensureGitRoot(projectDir: string, logPrefix = "git"): Promise<string | null> {
  const gitRoot = await getGitRoot(projectDir);
  if (gitRoot) return gitRoot;
  const existing = findExistingGitRoot(projectDir);
  if (existing) {
    log(logPrefix, `${existing} has a .git that git did not accept (safe.directory?) — using it without git init`);
    return existing;
  }
  try {
    const initProc = Bun.spawnSync(["git", "init"], { cwd: projectDir });
    if (initProc.exitCode === 0) return projectDir;
  } catch { /* git not installed — sessions still work without it */ }
  return null;
}

/** Get parent process TTY */
export function getTty(): string | null {
  if (process.platform === "win32") return null;
  try {
    const ppid = process.ppid;
    if (!ppid) return null;
    const proc = Bun.spawnSync(["ps", "-o", "tty=", "-p", String(ppid)]);
    const tty = new TextDecoder().decode(proc.stdout).trim();
    return tty && tty !== "?" && tty !== "??" ? tty : null;
  } catch {
    return null;
  }
}

/** Convert a string to a URL-friendly slug */
export function slugify(text: string): string {
  return text
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-|-$/g, "");
}

// Re-export AGENT_ID_PREFIXES for convenience
export { AGENT_ID_PREFIXES };

/**
 * When the process with this pid started, or null if that cannot be told.
 * Distinguishes a process from a later one reusing its pid.
 */
export function processStartTime(pid: number): string | null {
  if (!Number.isInteger(pid) || pid <= 0) return null;
  try {
    if (process.platform === "win32") {
      const args = [
        "-NoProfile",
        "-NonInteractive",
        "-Command",
        `(Get-Process -Id ${pid} -ErrorAction SilentlyContinue).StartTime.ToUniversalTime().ToString('o')`,
      ];
      let proc: ReturnType<typeof Bun.spawnSync>;
      try {
        proc = Bun.spawnSync(["powershell.exe", ...args], { stdout: "pipe", stderr: "ignore" });
      } catch {
        const systemRoot = process.env.SystemRoot ?? "C:\\Windows";
        const psExe = path.join(systemRoot, "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
        proc = Bun.spawnSync([psExe, ...args], { stdout: "pipe", stderr: "ignore" });
      }
      if (proc.exitCode !== 0) return null;
      const out = new TextDecoder().decode(proc.stdout).trim();
      return out || null;
    }

    const out = Bun.spawnSync(["ps", "-o", "lstart=", "-p", String(pid)], {
      env: { ...process.env, LC_ALL: "C" },
      stdout: "pipe",
      stderr: "ignore",
    }).stdout.toString().trim();
    return out || null;
  } catch {
    return null;
  }
}
