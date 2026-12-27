import { afterEach, describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { DEFAULT_DB_PATH } from "../shared/constants.ts";
import { expandHome, getTty, processStartTime } from "../shared/utils.ts";

const tempDirs: string[] = [];

afterEach(() => {
  for (const dir of tempDirs.splice(0)) {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

describe("cross-platform utils & constants", () => {
  test("DEFAULT_DB_PATH does not contain literal 'undefined'", () => {
    expect(DEFAULT_DB_PATH).not.toContain("undefined");
    expect(DEFAULT_DB_PATH).toEndWith(path.join(".multiagents", "peers.db"));
  });

  test("expandHome resolves ~ using HOME or os.homedir()", () => {
    const expectedHome = process.env.HOME || os.homedir();
    expect(expandHome("~")).toBe(expectedHome);
    expect(expandHome("~/foo/bar")).toBe(path.join(expectedHome, "foo/bar"));
    expect(expandHome("~\\foo\\bar")).toBe(path.join(expectedHome, "foo\\bar"));
    expect(expandHome("/abs/path")).toBe("/abs/path");
  });

  test("getTty returns null cleanly on Windows and never throws", () => {
    const tty = getTty();
    if (process.platform === "win32") {
      expect(tty).toBeNull();
    } else {
      expect(tty === null || typeof tty === "string").toBe(true);
    }
  });

  test("processStartTime returns a non-empty string for the current process and null for invalid pids", () => {
    const started = processStartTime(process.pid);
    expect(typeof started).toBe("string");
    expect(started!.length).toBeGreaterThan(0);
    expect(processStartTime(0)).toBeNull();
    expect(processStartTime(-1)).toBeNull();
    expect(processStartTime(999_999_999)).toBeNull();
  }, 30_000);

  test("broker start creates nested DB dir, survives parent exit, and stops cleanly via CLI", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "broker-lifecycle-"));
    tempDirs.push(dir);
    const port = "17961";
    const dbPath = path.join(dir, "nested", ".multiagents", "peers.db");
    const env = {
      ...process.env,
      MULTIAGENTS_PORT: port,
      MULTIAGENTS_DB: dbPath,
    };
    const decode = (buf: Uint8Array) => new TextDecoder().decode(buf);
    const runCli = (args: string[]) =>
      Bun.spawnSync([process.execPath, "cli.ts", ...args], {
        cwd: process.cwd(),
        env,
        stdout: "pipe",
        stderr: "pipe",
      });

    try {
      const start = runCli(["broker", "start"]);
      expect(start.exitCode).toBe(0);
      expect(decode(start.stdout)).toContain(`Broker started on http://127.0.0.1:${port}`);
      expect(fs.existsSync(dbPath)).toBe(true);

      // Broker must still be alive in a subsequent process after `broker start` exited.
      const status = runCli(["status"]);
      expect(status.exitCode).toBe(0);
      expect(decode(status.stdout)).toContain(`Broker: running on http://127.0.0.1:${port}`);

      const brokerStatus = runCli(["broker", "status"]);
      expect(brokerStatus.exitCode).toBe(0);
      expect(decode(brokerStatus.stdout)).toContain(`Broker is running on http://127.0.0.1:${port}`);

      const stop = runCli(["broker", "stop"]);
      expect(stop.exitCode).toBe(0);
      expect(decode(stop.stdout)).toContain("Broker stopped.");

      const afterStop = runCli(["broker", "status"]);
      expect(afterStop.exitCode).toBe(0);
      expect(decode(afterStop.stdout)).toContain("Broker is not running.");
    } finally {
      runCli(["broker", "stop"]);
    }
  }, 15_000);
});
