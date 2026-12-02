// ============================================================================
// multiagents — Cross-platform Executable Resolution
// ============================================================================

import * as fs from "node:fs";
import * as path from "node:path";

/**
 * Extensions that Windows `CreateProcess` / `uv_spawn` (and `Bun.spawnSync`)
 * can execute directly without a shell wrapper.
 */
const WINDOWS_EXECUTABLE_EXTS = [".exe", ".cmd", ".bat", ".com"] as const;
const WINDOWS_EXECUTABLE_EXT_SET = new Set<string>(WINDOWS_EXECUTABLE_EXTS);

export interface FindExecutableOptions {
  env?: Record<string, string | undefined>;
  platform?: NodeJS.Platform;
}

/**
 * Verify that `filePath` exists, is a regular file (following symlinks), and
 * is directly executable on the target platform.
 */
export function isExecutable(filePath: string, platform: NodeJS.Platform = process.platform): boolean {
  if (!filePath) return false;
  try {
    const stat = fs.statSync(filePath);
    if (!stat.isFile()) return false;
    if (platform === "win32") {
      return WINDOWS_EXECUTABLE_EXT_SET.has(path.extname(filePath).toLowerCase());
    }
    fs.accessSync(filePath, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

/**
 * Resolve a concrete candidate path (such as a `KNOWN_PATHS` entry) into an
 * executable file path. On Windows, extensionless candidates are checked with
 * `.exe`, `.cmd`, `.bat`, and `.com` suffixes in order.
 */
export function resolveExecutablePath(
  candidatePath: string,
  platform: NodeJS.Platform = process.platform,
): string | null {
  if (!candidatePath) return null;
  if (isExecutable(candidatePath, platform)) return candidatePath;

  if (platform === "win32" && path.extname(candidatePath) === "") {
    for (const ext of WINDOWS_EXECUTABLE_EXTS) {
      const withExt = `${candidatePath}${ext}`;
      if (isExecutable(withExt, platform)) return withExt;
    }
  }

  return null;
}

function runLocator(
  command: string,
  name: string,
  env?: Record<string, string | undefined>,
): ReturnType<typeof Bun.spawnSync> | null {
  try {
    return Bun.spawnSync([command, name], {
      ...(env ? { env } : {}),
      stdout: "pipe",
      stderr: "ignore",
    });
  } catch {
    return null;
  }
}

/**
 * Locate an executable on PATH using `where.exe` on Windows and `which` on
 * POSIX, verifying that the resolved path is actually an executable file.
 *
 * When `where.exe` returns multiple matches (e.g., an extensionless npm POSIX
 * shim followed by a `.cmd` wrapper), the first executable candidate is chosen.
 */
export function findExecutable(name: string, options: FindExecutableOptions = {}): string | null {
  const trimmed = name.trim();
  if (!trimmed) return null;

  const platform = options.platform ?? process.platform;

  // `where.exe` rejects paths containing directory separators; resolve directly.
  if (trimmed.includes("/") || trimmed.includes("\\")) {
    return resolveExecutablePath(trimmed, platform);
  }

  const command = platform === "win32" ? "where.exe" : "which";
  let result = runLocator(command, trimmed, options.env);

  // If a caller supplied a stripped PATH without System32 on Windows, retry
  // with the absolute System32\where.exe path so PATH lookup still works.
  if (!result && platform === "win32") {
    const systemRoot = options.env?.SystemRoot ?? process.env.SystemRoot ?? "C:\\Windows";
    const systemWhere = path.join(systemRoot, "System32", "where.exe");
    if (isExecutable(systemWhere, platform)) {
      result = runLocator(systemWhere, trimmed, options.env);
    }
  }

  if (!result || result.exitCode !== 0) {
    return null;
  }

  const lines = new TextDecoder()
    .decode(result.stdout)
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean);

  for (const candidate of lines) {
    if (isExecutable(candidate, platform)) {
      return candidate;
    }
  }

  return null;
}

/**
 * Locate an executable via PATH first (`findExecutable`), then fall back to a
 * list of known installation paths (`resolveExecutablePath`).
 */
export function findExecutableWithFallback(
  name: string,
  knownPaths: readonly string[] = [],
  options: FindExecutableOptions = {},
): string | null {
  const fromPath = findExecutable(name, options);
  if (fromPath) return fromPath;

  const platform = options.platform ?? process.platform;
  for (const candidate of knownPaths) {
    const resolved = resolveExecutablePath(candidate, platform);
    if (resolved) return resolved;
  }

  return null;
}
