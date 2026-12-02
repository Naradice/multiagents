/**
 * Orchestrator supervision decisions, isolated from the MCP server: which driver
 * a slot currently owns, whether a loop tick may start, when a released driver
 * is closed, and which inbox numbers the watchdog judges a slot by.
 */

import { test, expect, describe } from "bun:test";
import {
  DEFAULT_HANG_TIMEOUT_MS,
  DEFAULT_NUDGE_COOLDOWN_MS,
  DEFAULT_NUDGE_MAX_COUNT,
  DEFAULT_NUDGE_THRESHOLD_MS,
  DriverRegistry,
  hangVerdict,
  nonOverlapping,
  releaseVerdict,
  resolveHangWatchdogConfig,
  resolveNudgeConfig,
  shouldSendNudge,
  watchdogInbox,
  RELEASE_IDLE_MS,
  RELEASE_MAX_WAIT_MS,
} from "../orchestrator/supervision.ts";
import type { DriverSlot } from "../orchestrator/delivery.ts";

function claudeState(alive = true): DriverSlot {
  return { kind: "claude", driver: { alive } as any, busy: false, lastNudge: 0 };
}

describe("DriverRegistry", () => {
  test("tracking a slot that already has a live driver returns that driver so the caller can stop it", () => {
    const registry = new DriverRegistry();
    const first = claudeState();
    const second = claudeState();
    expect(registry.track("s", 1, first)).toBeNull();
    expect(registry.track("s", 1, second)).toBe(first);
    expect(registry.get("s", 1)).toBe(second);
  });

  test("a dead driver is replaced silently", () => {
    const registry = new DriverRegistry();
    const dead = claudeState(false);
    registry.track("s", 1, dead);
    expect(registry.track("s", 1, claudeState())).toBeNull();
  });

  test("detach only forgets the driver that is still registered", () => {
    const registry = new DriverRegistry();
    const old = claudeState();
    const current = claudeState();
    registry.track("s", 1, old);
    registry.track("s", 1, current);
    expect(registry.detach("s", 1, old)).toBe(false);
    expect(registry.get("s", 1)).toBe(current);
    expect(registry.detach("s", 1, current)).toBe(true);
    expect(registry.get("s", 1)).toBeUndefined();
  });

  test("isLive reports a registered driver whose process is up", () => {
    const registry = new DriverRegistry();
    registry.track("s", 1, claudeState());
    registry.track("s", 2, claudeState(false));
    expect(registry.isLive("s", 1)).toBe(true);
    expect(registry.isLive("s", 2)).toBe(false);
    expect(registry.isLive("s", 3)).toBe(false);
  });

  test("dropSession hands back the drivers and forgets the session", () => {
    const registry = new DriverRegistry();
    const state = claudeState();
    registry.track("s", 1, state);
    expect([...registry.dropSession("s")!.values()]).toEqual([state]);
    expect(registry.get("s", 1)).toBeUndefined();
    expect([...registry.sessions()]).toEqual([]);
  });
});

describe("nonOverlapping", () => {
  test("a tick that starts while the previous one is still running is skipped", async () => {
    let runs = 0;
    let release!: () => void;
    const tick = nonOverlapping(async () => { runs++; await new Promise<void>((r) => { release = r; }); });
    const first = tick();
    await tick();
    expect(runs).toBe(1);
    release();
    await first;
    const third = tick();
    expect(runs).toBe(2);
    release();
    await third;
  });

  test("a tick that throws does not block the next one", async () => {
    let runs = 0;
    const tick = nonOverlapping(async () => { runs++; throw new Error("boom"); });
    await expect(tick()).rejects.toThrow("boom");
    await expect(tick()).rejects.toThrow("boom");
    expect(runs).toBe(2);
  });
});

describe("releaseVerdict", () => {
  const now = 1_000_000;
  const base = { busy: false, turnActive: false, lastOutputAt: now, releasedAt: now, pendingCount: 0, now };

  test("a released driver with nothing in flight or pending closes", () => {
    expect(releaseVerdict(base)).toBe("close");
  });

  test("a driver still producing output in its turn is kept", () => {
    expect(releaseVerdict({ ...base, turnActive: true, lastOutputAt: now - RELEASE_IDLE_MS + 1 })).toBe("keep");
  });

  test("a turn that has produced no output for the idle period is closed", () => {
    expect(releaseVerdict({ ...base, turnActive: true, lastOutputAt: now - RELEASE_IDLE_MS })).toBe("close");
  });

  test("the release message itself still being undelivered keeps the driver", () => {
    expect(releaseVerdict({ ...base, pendingCount: 1 })).toBe("keep");
  });

  test("a forwarding turn in progress keeps the driver", () => {
    expect(releaseVerdict({ ...base, busy: true })).toBe("keep");
  });

  test("the hard cap closes a driver that never goes quiet", () => {
    const releasedAt = now - RELEASE_MAX_WAIT_MS;
    expect(releaseVerdict({ ...base, turnActive: true, lastOutputAt: now, releasedAt })).toBe("close");
    expect(releaseVerdict({ ...base, pendingCount: 2, releasedAt })).toBe("close");
    expect(releaseVerdict({ ...base, busy: true, releasedAt })).toBe("close");
  });
});

describe("watchdogInbox", () => {
  const peek = { count: 3, msg_types: ["feedback", "chat", "system"], oldest_at: 100, unclaimed_count: 1, unclaimed_msg_types: ["system"], unclaimed_oldest_at: 300 };

  test("a connected agent is judged by what no delivery mechanism picked up", () => {
    expect(watchdogInbox({ status: "connected", paused: false }, peek)).toEqual({ count: 1, msg_types: ["system"], oldest_at: 300 });
  });

  test("a disconnected agent is judged by everything still unacked", () => {
    expect(watchdogInbox({ status: "disconnected", paused: false }, peek)).toEqual({ count: 3, msg_types: ["feedback", "chat", "system"], oldest_at: 100 });
  });

  test("a paused agent is never judged", () => {
    expect(watchdogInbox({ status: "connected", paused: true }, peek)).toBeNull();
    expect(watchdogInbox({ status: "connected", paused: 1 as unknown as boolean }, peek)).toBeNull();
  });
});

describe("hangVerdict & resolveHangWatchdogConfig", () => {
  const now = 10_000_000;

  test("defaults to 15m timeout with kill action and respects env overrides", () => {
    expect(resolveHangWatchdogConfig({})).toEqual({ timeoutMs: DEFAULT_HANG_TIMEOUT_MS, action: "kill" });
    expect(resolveHangWatchdogConfig({ MULTIAGENTS_HANG_TIMEOUT_MS: "0" })).toEqual({ timeoutMs: 0, action: "kill" });
    expect(resolveHangWatchdogConfig({ MULTIAGENTS_HANG_TIMEOUT_MS: "600000", MULTIAGENTS_HANG_ACTION: "alert" })).toEqual({
      timeoutMs: 600_000,
      action: "alert",
    });
    expect(resolveHangWatchdogConfig({ MULTIAGENTS_HANG_TIMEOUT_MS: "invalid", MULTIAGENTS_HANG_ACTION: "unknown" })).toEqual({
      timeoutMs: DEFAULT_HANG_TIMEOUT_MS,
      action: "kill",
    });
  });

  test("only flags an active turn with zero output for at least timeoutMs", () => {
    const base = { turnActive: true, lastOutputAt: now - DEFAULT_HANG_TIMEOUT_MS, paused: false, released: false, timeoutMs: DEFAULT_HANG_TIMEOUT_MS, now };
    expect(hangVerdict(base)).toBe("hung");
    expect(hangVerdict({ ...base, lastOutputAt: now - DEFAULT_HANG_TIMEOUT_MS + 1 })).toBe("ok");
    expect(hangVerdict({ ...base, turnActive: false })).toBe("ok");
    expect(hangVerdict({ ...base, paused: true })).toBe("ok");
    expect(hangVerdict({ ...base, released: true })).toBe("ok");
    expect(hangVerdict({ ...base, timeoutMs: 0 })).toBe("ok");
  });
});

describe("resolveNudgeConfig & shouldSendNudge", () => {
  const now = 10_000_000;

  test("nudging is disabled by default and opt-in via MULTIAGENTS_NUDGE=1", () => {
    expect(resolveNudgeConfig({})).toEqual({
      enabled: false,
      thresholdMs: DEFAULT_NUDGE_THRESHOLD_MS,
      cooldownMs: DEFAULT_NUDGE_COOLDOWN_MS,
      maxCount: DEFAULT_NUDGE_MAX_COUNT,
    });
    expect(resolveNudgeConfig({ MULTIAGENTS_NUDGE: "1", MULTIAGENTS_NUDGE_MAX_COUNT: "2" })).toEqual({
      enabled: true,
      thresholdMs: DEFAULT_NUDGE_THRESHOLD_MS,
      cooldownMs: DEFAULT_NUDGE_COOLDOWN_MS,
      maxCount: 2,
    });
  });

  test("never nudges when disabled, busy, waiting in idle/done_pending_review, or over maxCount/cooldown", () => {
    const enabledCfg = { enabled: true, thresholdMs: 300_000, cooldownMs: 300_000, maxCount: 1 };
    const base = {
      config: enabledCfg,
      taskState: "working",
      paused: false,
      driverBusy: false,
      pendingCount: 0,
      lastActivityAt: now - 300_000,
      lastNudgedAt: 0,
      nudgesSent: 0,
      now,
    };

    expect(shouldSendNudge(base)).toBe(true);
    expect(shouldSendNudge({ ...base, taskState: "addressing_feedback" })).toBe(true);
    expect(shouldSendNudge({ ...base, config: { ...enabledCfg, enabled: false } })).toBe(false);
    expect(shouldSendNudge({ ...base, taskState: "idle" })).toBe(false);
    expect(shouldSendNudge({ ...base, taskState: "done_pending_review" })).toBe(false);
    expect(shouldSendNudge({ ...base, taskState: "approved" })).toBe(false);
    expect(shouldSendNudge({ ...base, taskState: "released" })).toBe(false);
    expect(shouldSendNudge({ ...base, paused: true })).toBe(false);
    expect(shouldSendNudge({ ...base, driverBusy: true })).toBe(false);
    expect(shouldSendNudge({ ...base, pendingCount: 1 })).toBe(false);
    expect(shouldSendNudge({ ...base, nudgesSent: 1 })).toBe(false);
    expect(shouldSendNudge({ ...base, lastActivityAt: now - 299_999 })).toBe(false);
    expect(shouldSendNudge({
      ...base,
      config: { ...enabledCfg, maxCount: 2 },
      nudgesSent: 1,
      lastNudgedAt: now - 100_000,
    })).toBe(false);
    expect(shouldSendNudge({
      ...base,
      config: { ...enabledCfg, maxCount: 2 },
      nudgesSent: 1,
      lastNudgedAt: now - 300_000,
    })).toBe(true);
  });
});
