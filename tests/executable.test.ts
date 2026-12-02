import { afterEach, describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import {
  findExecutable,
  findExecutableWithFallback,
  isExecutable,
  resolveExecutablePath,
} from "../shared/executable.ts";

const REPO_ROOT = process.cwd();
const BUN_BIN = process.execPath;
const IS_WIN = process.platform === "win32";
const tempDirs: string[] = [];

function makeTempDir(prefix = "exec-test-"): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

function makeFakeCli(dir: string, baseName: string, versionText = "1.2.3"): string {
  if (IS_WIN) {
    const filePath = path.join(dir, `${baseName}.cmd`);
    fs.writeFileSync(filePath, `@echo off\r\necho ${versionText}\r\n`);
    return filePath;
  }
  const filePath = path.join(dir, baseName);
  fs.writeFileSync(filePath, `#!/bin/sh\necho "${versionText}"\n`, { mode: 0o755 });
  return filePath;
}

function decode(output: Uint8Array | null | undefined): string {
  return new TextDecoder().decode(output ?? new Uint8Array());
}

afterEach(() => {
  for (const dir of tempDirs.splice(0)) {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

describe("isExecutable / resolveExecutablePath", () => {
  test("rejects missing paths and directories", () => {
    const dir = makeTempDir();
    expect(isExecutable("")).toBe(false);
    expect(isExecutable(path.join(dir, "missing.exe"))).toBe(false);
    expect(isExecutable(dir)).toBe(false);
    expect(isExecutable(dir, "win32")).toBe(false);
    expect(isExecutable(dir, "linux")).toBe(false);
  });

  test("validates Windows executable extensions and rejects shims/scripts", () => {
    const dir = makeTempDir();
    const exeFile = path.join(dir, "claude.exe");
    const cmdFile = path.join(dir, "codex.cmd");
    const batFile = path.join(dir, "tool.BAT");
    const shShim = path.join(dir, "codex");
    const ps1File = path.join(dir, "tool.ps1");

    fs.writeFileSync(exeFile, "");
    fs.writeFileSync(cmdFile, "@echo off\r\n");
    fs.writeFileSync(batFile, "@echo off\r\n");
    fs.writeFileSync(shShim, "#!/bin/sh\n");
    fs.writeFileSync(ps1File, "Write-Output hi\n");

    expect(isExecutable(exeFile, "win32")).toBe(true);
    expect(isExecutable(cmdFile, "win32")).toBe(true);
    expect(isExecutable(batFile, "win32")).toBe(true);
    expect(isExecutable(shShim, "win32")).toBe(false);
    expect(isExecutable(ps1File, "win32")).toBe(false);

    // Extensionless KNOWN_PATHS entries resolve to .exe / .cmd on Windows.
    expect(resolveExecutablePath(path.join(dir, "claude"), "win32")).toBe(exeFile);
    expect(resolveExecutablePath(path.join(dir, "codex"), "win32")).toBe(cmdFile);
    expect(resolveExecutablePath(ps1File, "win32")).toBeNull();
  });

  test("checks execute permission bits on POSIX", () => {
    if (IS_WIN) return;
    const dir = makeTempDir();
    const execFile = path.join(dir, "run");
    const plainFile = path.join(dir, "plain");
    fs.writeFileSync(execFile, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    fs.writeFileSync(plainFile, "#!/bin/sh\nexit 0\n", { mode: 0o644 });

    expect(isExecutable(execFile, process.platform)).toBe(true);
    expect(isExecutable(plainFile, process.platform)).toBe(false);
    expect(resolveExecutablePath(execFile, process.platform)).toBe(execFile);
    expect(resolveExecutablePath(plainFile, process.platform)).toBeNull();
  });
});

describe("findExecutable / findExecutableWithFallback", () => {
  test("finds executable on PATH and skips non-executable shims on Windows", () => {
    const binDir = makeTempDir();
    if (IS_WIN) {
      // Simulate npm's Windows bin directory: extensionless POSIX shim + .cmd wrapper.
      // `where.exe` returns the extensionless shim on line 1 and `.cmd` on line 2.
      fs.writeFileSync(path.join(binDir, "demo-cli"), "#!/bin/sh\necho posix\n");
      const cmdPath = makeFakeCli(binDir, "demo-cli");

      const found = findExecutable("demo-cli", {
        env: { ...process.env, PATH: binDir },
      });
      expect(found?.toLowerCase()).toBe(cmdPath.toLowerCase());
    } else {
      const binPath = makeFakeCli(binDir, "demo-cli");
      const found = findExecutable("demo-cli", {
        env: { ...process.env, PATH: `${binDir}${path.delimiter}/usr/bin${path.delimiter}/bin` },
      });
      expect(found).toBe(binPath);
    }
  });

  test("returns null when PATH only contains a non-executable match and falls back to KNOWN_PATHS", () => {
    const pathDir = makeTempDir();
    const fallbackDir = makeTempDir();

    if (IS_WIN) {
      fs.writeFileSync(path.join(pathDir, "demo-agent"), "#!/bin/sh\n");
    } else {
      fs.writeFileSync(path.join(pathDir, "demo-agent"), "#!/bin/sh\n", { mode: 0o644 });
    }

    const fallbackBin = makeFakeCli(fallbackDir, "demo-agent");
    const env = {
      ...process.env,
      PATH: IS_WIN ? pathDir : `${pathDir}${path.delimiter}/usr/bin${path.delimiter}/bin`,
    };

    expect(findExecutable("demo-agent", { env })).toBeNull();

    const resolved = findExecutableWithFallback(
      "demo-agent",
      [path.join(fallbackDir, "demo-agent")],
      { env },
    );
    expect(resolved?.toLowerCase()).toBe(fallbackBin.toLowerCase());
  });

  test("handles explicit paths with separators directly", () => {
    const dir = makeTempDir();
    const binPath = makeFakeCli(dir, "explicit-cli");

    expect(findExecutable(binPath)?.toLowerCase()).toBe(binPath.toLowerCase());
    expect(findExecutable(path.join(dir, "does-not-exist"))).toBeNull();
  });
});

describe("cli/setup detectAgent & cli/install-mcp findAgentCli", () => {
  test("detects agents via PATH and falls back to KNOWN_PATHS", () => {
    const home = makeTempDir("agent-home-");
    const pathBin = path.join(home, "path-bin");
    const localBin = path.join(home, ".local", "bin");
    fs.mkdirSync(pathBin, { recursive: true });
    fs.mkdirSync(localBin, { recursive: true });

    // `claude` only in KNOWN_PATHS (~/.local/bin), `codex` on PATH (with POSIX shim on Windows)
    const claudeKnown = makeFakeCli(localBin, "claude", "2.0.0-test");
    if (IS_WIN) {
      fs.writeFileSync(path.join(pathBin, "codex"), "#!/bin/sh\n");
    }
    const codexOnPath = makeFakeCli(pathBin, "codex", "0.9.9-test");

    const safeSysPath = IS_WIN
      ? path.join(process.env.SystemRoot ?? "C:\\Windows", "System32")
      : "/usr/bin:/bin";

    const env: Record<string, string | undefined> = {
      ...process.env,
      HOME: home,
      USERPROFILE: home,
      LOCALAPPDATA: path.join(home, "AppData", "Local"),
      PATH: `${pathBin}${path.delimiter}${safeSysPath}`,
    };

    const proc = Bun.spawnSync(
      [
        BUN_BIN,
        "-e",
        [
          'import { detectAgent } from "./cli/setup.ts";',
          'import { findAgentCli } from "./cli/install-mcp.ts";',
          'console.log(JSON.stringify({',
          '  setupClaude: detectAgent("claude"),',
          '  setupCodex: detectAgent("codex"),',
          '  setupMissing: detectAgent("agy"),',
          '  mcpClaude: findAgentCli("claude"),',
          '  mcpCodex: findAgentCli("codex"),',
          '  mcpMissing: findAgentCli("agy"),',
          '}));',
        ].join(" "),
      ],
      { cwd: REPO_ROOT, env, stdout: "pipe", stderr: "pipe" },
    );

    expect(proc.exitCode).toBe(0);
    const parsed = JSON.parse(decode(proc.stdout));

    expect(parsed.setupClaude.available).toBe(true);
    expect(parsed.setupClaude.version).toBe("2.0.0-test");
    expect(parsed.setupClaude.resolvedPath.toLowerCase()).toBe(claudeKnown.toLowerCase());

    expect(parsed.setupCodex.available).toBe(true);
    expect(parsed.setupCodex.version).toBe("0.9.9-test");
    expect(parsed.setupCodex.resolvedPath.toLowerCase()).toBe(codexOnPath.toLowerCase());

    expect(parsed.setupMissing.available).toBe(false);

    expect(parsed.mcpClaude.toLowerCase()).toBe(claudeKnown.toLowerCase());
    expect(parsed.mcpCodex.toLowerCase()).toBe(codexOnPath.toLowerCase());
    expect(parsed.mcpMissing).toBeNull();
  });
});
