import { test, expect } from "bun:test";
import { join } from "node:path";

// Runs the offline checks of the collection container (docker/collect: entrypoint.py, collectlib.py).
// No network, no Docker. Skipped where python is not installed.
// On Windows `python3` can be the Store stub, which prints "Python " and exits: take the first that runs.
const python = ["python3", "python"].map((n) => Bun.which(n)).find((p) => {
  if (!p) return false;
  const v = Bun.spawnSync([p, "-c", "import sys; print(sys.version_info[0])"], { stdout: "pipe", stderr: "pipe" });
  return v.exitCode === 0 && new TextDecoder().decode(v.stdout).trim() === "3";
});
const script = join(import.meta.dir, "..", "docker", "collect", "test_collect.py");

test.skipIf(!python)("docker/collect entrypoint and collectlib checks pass", () => {
  const proc = Bun.spawnSync([python!, "-I", script], { stdout: "pipe", stderr: "pipe" });
  const out = new TextDecoder().decode(proc.stdout) + new TextDecoder().decode(proc.stderr);
  if (proc.exitCode !== 0) console.error(out);
  expect(out).toContain("OK");
  expect(proc.exitCode).toBe(0);
}, 60_000);

// Refusals of collect.ps1 before Docker (branch pinned to main, unmerged source/script, existing version).
const pwsh = Bun.which("pwsh");
const git = Bun.which("git");
const launcherChecks = join(import.meta.dir, "..", "docker", "collect", "collect.tests.ps1");

test.skipIf(!pwsh || !git)("docker/collect/collect.ps1 refuses before Docker and creates nothing", () => {
  const proc = Bun.spawnSync([pwsh!, "-NoProfile", "-NonInteractive", "-File", launcherChecks], { stdout: "pipe", stderr: "pipe" });
  const out = new TextDecoder().decode(proc.stdout) + new TextDecoder().decode(proc.stderr);
  if (proc.exitCode !== 0) console.error(out);
  expect(out).toContain("all checks passed");
  expect(proc.exitCode).toBe(0);
}, 120_000);
