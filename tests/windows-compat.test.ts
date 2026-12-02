import { describe, expect, test } from "bun:test";
import * as os from "node:os";
import * as path from "node:path";
import { DEFAULT_DB_PATH } from "../shared/constants.ts";
import { expandHome, getTty, processStartTime } from "../shared/utils.ts";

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
  });
});
