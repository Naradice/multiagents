import { test, expect } from "bun:test";
import { join } from "node:path";

// Runs the PowerShell checks for docker/base/sandbox-lib.ps1 (mount guards, run IDs, per-run
// output folders, compose override). Skipped where pwsh is not installed.
const pwsh = Bun.which("pwsh");
const script = join(import.meta.dir, "..", "docker", "base", "sandbox-lib.tests.ps1");

test.skipIf(!pwsh)("docker/base/sandbox-lib.ps1 checks pass", () => {
  const proc = Bun.spawnSync([pwsh!, "-NoProfile", "-NonInteractive", "-File", script], {
    stdout: "pipe",
    stderr: "pipe",
  });
  const out = new TextDecoder().decode(proc.stdout) + new TextDecoder().decode(proc.stderr);
  if (proc.exitCode !== 0) console.error(out);
  expect(out).toContain("all checks passed");
  expect(proc.exitCode).toBe(0);
}, 60_000);
