#!/usr/bin/env bun
/**
 * Bounded redelivery to Codex slots (ISSUES E3-1 / E3-2 of the CPU pilot 2):
 * - a turn the driver times out on is still running: its messages count as
 *   delivered and later ones are steered into it, never re-sent with turn/start;
 * - failed hand-offs back off, and a message is given up after
 *   MAX_DELIVERY_ATTEMPTS with the orchestrator told;
 * - a usage/rate-limit error pauses delivery until the limit lifts instead of
 *   retrying every tick, and the orchestrator is told.
 * Runs the real CodexDriver against the fake app-server and an in-memory broker
 * (no real Codex or Claude API).
 */

import { test, expect, afterEach, describe } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import type { BrokerClient } from "../shared/broker-client.ts";
import type { Message } from "../shared/types.ts";
import { CodexDriver, CodexTurnTimeoutError } from "../orchestrator/codex-driver.ts";
import {
  deliverPendingMessages,
  failureBackoffMs,
  isUsageLimitError,
  limitBlockUntil,
  MAX_DELIVERY_ATTEMPTS,
  parseLimitResetTime,
  type DriverSlot,
} from "../orchestrator/delivery.ts";

const FAKE_CODEX = fileURLToPath(new URL("./fakes/fake-codex-app-server.ts", import.meta.url));
const cleanups: Array<() => Promise<void>> = [];

afterEach(async () => {
  for (const c of cleanups.splice(0)) await c();
});

async function waitFor(cond: () => boolean | Promise<boolean>, timeoutMs = 5000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!(await cond())) {
    if (Date.now() > deadline) throw new Error("timeout waiting for condition");
    await Bun.sleep(20);
  }
}

/** The broker calls delivery makes, kept in memory. */
function memoryBroker() {
  let nextId = 1;
  const inbox: Array<Message & { acked: boolean }> = [];
  const toOrchestrator: string[] = [];
  const slotContext: Record<string, unknown> = {};
  const client = {
    async pollBySlot(_slotId: number, _opts?: { retain?: boolean }) {
      return { messages: inbox.filter((m) => !m.acked).map(({ acked: _a, ...m }) => m) };
    },
    async ackMessages(ids: number[]) {
      for (const m of inbox) if (ids.includes(m.id)) m.acked = true;
      return { ok: true, acked: ids.length };
    },
    async listSlots() { return []; },
    async updateSlot(req: { context_patch?: Record<string, unknown> }) {
      Object.assign(slotContext, req.context_patch ?? {});
      return {};
    },
    async sendMessage(req: { to_id?: string; text: string }) {
      if (req.to_id === "orchestrator") toOrchestrator.push(req.text);
      return { ok: true };
    },
  } as unknown as BrokerClient;
  const send = (text: string) => {
    inbox.push({ id: nextId++, from_id: "cl-engineer", from_slot_id: null, to_id: "__slot_2__", to_slot_id: 2, text, msg_type: "chat", session_id: "s", sent_at: new Date().toISOString(), delivered: false, delivered_at: null, acked_at: null, held: false, acked: false } as any);
  };
  const unacked = () => inbox.filter((m) => !m.acked).length;
  return { client, send, unacked, toOrchestrator, slotContext };
}

async function fakeCodex(turnTimeoutMs?: number) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "delivery-retry-codex-"));
  const logPath = path.join(dir, "fake.log");
  const driver = await CodexDriver.spawn(dir, { ...process.env, FAKE_CODEX_LOG: logPath }, { command: ["bun", FAKE_CODEX], turnTimeoutMs });
  cleanups.push(() => driver.kill());
  const requests = () => fs.existsSync(logPath)
    ? fs.readFileSync(logPath, "utf-8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((e) => e.request)
    : [];
  const first = await driver.startSession({ prompt: "warm up", cwd: dir });
  return { driver, requests, threadId: first.threadId as string };
}

describe("retry policy helpers", () => {
  test("failure backoff doubles from 30s and is capped at 30 min", () => {
    expect(failureBackoffMs(0)).toBe(0);
    expect(failureBackoffMs(1)).toBe(30_000);
    expect(failureBackoffMs(2)).toBe(60_000);
    expect(failureBackoffMs(3)).toBe(120_000);
    expect(failureBackoffMs(20)).toBe(30 * 60_000);
  });

  test("usage and rate limit errors are recognised, ordinary failures are not", () => {
    expect(isUsageLimitError("Error running remote compact task: You’ve hit your usage limit. Upgrade to Plus")).toBe(true);
    expect(isUsageLimitError("429 Too Many Requests")).toBe(true);
    expect(isUsageLimitError("rate_limit_exceeded")).toBe(true);
    expect(isUsageLimitError("insufficient_quota")).toBe(true);
    expect(isUsageLimitError("boom: simulated model error")).toBe(false);
    expect(isUsageLimitError("context length limit for this model")).toBe(false);
  });

  test("the reset time in a limit error is honoured", () => {
    const now = Date.parse("2026-12-05T07:00:00Z");
    const abs = parseLimitResetTime("You’ve hit your usage limit ... or try again at Dec 29th, 2026 2:26 AM.", now);
    expect(abs).not.toBeNull();
    expect(new Date(abs!).getFullYear()).toBe(2026);
    expect(new Date(abs!).getMonth()).toBe(11);
    expect(new Date(abs!).getDate()).toBe(29);
    expect(parseLimitResetTime("Rate limited, try again in 20 minutes", now)).toBe(now + 20 * 60_000);
    expect(parseLimitResetTime("retry after 30 seconds", now)).toBe(now + 30_000);
    expect(parseLimitResetTime("usage limit reached", now)).toBeNull();
  });

  test("without a reset time a limit blocks for 1h, doubling up to 6h", () => {
    const now = 1_000_000;
    expect(limitBlockUntil("usage limit", 1, now)).toBe(now + 3_600_000);
    expect(limitBlockUntil("usage limit", 2, now)).toBe(now + 7_200_000);
    expect(limitBlockUntil("usage limit", 10, now)).toBe(now + 6 * 3_600_000);
  });
});

describe("CodexDriver turn timeout", () => {
  test("a timed-out turn stays active, takes steered input and clears when it completes", async () => {
    const { driver, threadId } = await fakeCodex(300);
    const turn = driver.reply(threadId, "SCENARIO:slow:1500");
    const err = await turn.catch((e) => e);
    expect(err).toBeInstanceOf(CodexTurnTimeoutError);
    expect(driver.activeTurnId).not.toBeNull();

    await driver.steer(threadId, "late message");
    await waitFor(() => driver.activeTurnId === null, 5000);
    // The finished turn is not mistaken for a later one.
    const next = await driver.reply(threadId, "next");
    expect(next.content).toContain("ack:next");
  });

  test("dropStaleTurn only forgets a turn the driver had timed out on", async () => {
    const { driver, threadId } = await fakeCodex(300);
    const live = driver.reply(threadId, "SCENARIO:slow:3000");
    await waitFor(() => driver.activeTurnId !== null);
    expect(driver.dropStaleTurn()).toBe(false);
    expect(driver.activeTurnId).not.toBeNull();
    await live.catch(() => {});
    expect(driver.dropStaleTurn()).toBe(true);
    expect(driver.activeTurnId).toBeNull();
  });
});

describe("Codex delivery after a turn timeout (E3-1)", () => {
  test("messages of a timed-out turn are acked once and later ones are steered, not re-sent", async () => {
    const broker = memoryBroker();
    const { driver, requests, threadId } = await fakeCodex(300);
    const state: DriverSlot = { kind: "codex", driver, threadId, busy: false, lastNudge: 0 };

    broker.send("SCENARIO:slow:2000 please re-review");
    expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("replied");
    await waitFor(() => !state.busy, 3000);
    expect(broker.unacked()).toBe(0);
    expect(driver.activeTurnId).not.toBeNull();

    // A tick right after the timeout has nothing to re-send.
    expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("none");

    broker.send("progress update");
    expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("steered");
    expect(broker.unacked()).toBe(0);

    const turnStarts = requests().filter((r) => r.request === "turn/start" && r.params.input[0].text.includes("re-review"));
    expect(turnStarts).toHaveLength(1);
    const steers = requests().filter((r) => r.request === "turn/steer");
    expect(steers).toHaveLength(1);
    expect(steers[0].params.input[0].text).toContain("progress update");
    expect(broker.toOrchestrator).toHaveLength(0);
  });

  test("a steer into a timed-out turn that already ended drops it and backs off", async () => {
    const broker = memoryBroker();
    const { driver, threadId } = await fakeCodex(200);
    await driver.reply(threadId, "SCENARIO:slow:600").catch(() => {});
    await waitFor(() => driver.activeTurnId === null);
    // A timed-out turn whose completion never reached the driver: the server no longer runs it.
    (driver as any)._activeTurnId = "turn_gone";
    (driver as any)._abandonedTurns.add("turn_gone");

    const state: DriverSlot = { kind: "codex", driver, threadId, busy: false, lastNudge: 0 };
    broker.send("anyone?");
    expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("failed");
    expect(driver.activeTurnId).toBeNull();
    expect(state.failures).toBe(1);
    expect(state.retryAfter! - Date.now()).toBeGreaterThan(25_000);
    expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("backoff");
    expect(broker.unacked()).toBe(1);
  });
});

describe("Codex delivery failures are bounded", () => {
  test("failed turns back off and a message is given up after the attempt limit, with the orchestrator told", async () => {
    const broker = memoryBroker();
    const { driver, requests, threadId } = await fakeCodex();
    const state: DriverSlot = { kind: "codex", driver, threadId, busy: false, lastNudge: 0 };
    broker.send("SCENARIO:fail review this");

    for (let attempt = 1; attempt <= MAX_DELIVERY_ATTEMPTS; attempt++) {
      expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("replied");
      await waitFor(() => !state.busy);
      expect(state.failures).toBe(attempt);
      expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("backoff");
      state.retryAfter = 0; // skip the wait
    }

    expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("none");
    expect(broker.unacked()).toBe(0);
    expect(requests().filter((r) => r.request === "turn/start" && r.params.input[0].text.includes("review this"))).toHaveLength(MAX_DELIVERY_ATTEMPTS);
    expect(broker.toOrchestrator).toHaveLength(1);
    expect(broker.toOrchestrator[0]).toMatch(/^BLOCKED: could not deliver 1 message/);
  });

  test("a success resets the failure count", async () => {
    const broker = memoryBroker();
    const { driver, threadId } = await fakeCodex();
    const state: DriverSlot = { kind: "codex", driver, threadId, busy: false, lastNudge: 0, failures: 2, retryAfter: 0 };
    broker.send("hello");
    expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("replied");
    await waitFor(() => !state.busy);
    expect(broker.unacked()).toBe(0);
    expect(state.failures).toBe(0);
  });
});

describe("Codex usage limit (E3-2)", () => {
  test("a usage-limit failure pauses delivery until the reset time, keeps the messages and tells the orchestrator once", async () => {
    const broker = memoryBroker();
    const { driver, requests, threadId } = await fakeCodex();
    const state: DriverSlot = { kind: "codex", driver, threadId, busy: false, lastNudge: 0 };
    broker.send("SCENARIO:limit final review please");

    expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("replied");
    await waitFor(() => !state.busy);

    expect(state.blocked?.reason).toBe("usage_limit");
    expect(new Date(state.blocked!.until).getFullYear()).toBe(2099);
    expect((broker.slotContext.delivery_blocked as any).reason).toBe("usage_limit");
    expect(broker.toOrchestrator).toHaveLength(1);
    expect(broker.toOrchestrator[0]).toMatch(/^BLOCKED: delivery to slot 2 paused until 2099-/);

    // Many ticks later: no new turns, the message is still queued.
    for (let i = 0; i < 50; i++) expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("blocked");
    expect(requests().filter((r) => r.request === "turn/start" && r.params.input[0].text.includes("final review"))).toHaveLength(1);
    expect(broker.unacked()).toBe(1);
    expect(state.attempts?.get(1)).toBe(0);
  });

  test("delivery resumes after the block and clears the slot's blocked marker", async () => {
    const broker = memoryBroker();
    const { driver, threadId } = await fakeCodex();
    const state: DriverSlot = { kind: "codex", driver, threadId, busy: false, lastNudge: 0 };
    broker.send("SCENARIO:limit check");
    await deliverPendingMessages("s", 2, state, broker.client);
    await waitFor(() => !state.busy);
    expect(state.blocked).toBeDefined();

    // The limit lifted (simulated) and a fresh message arrives; the queued one is retried with it.
    state.retryAfter = 0;
    broker.send("new note");
    const inbox = (await broker.client.pollBySlot(2)).messages!;
    await broker.client.ackMessages([inbox[0]!.id]); // the limit scenario message would fail again
    expect(await deliverPendingMessages("s", 2, state, broker.client)).toBe("replied");
    await waitFor(() => !state.busy);
    expect(state.blocked).toBeUndefined();
    expect(broker.slotContext.delivery_blocked).toBeNull();
    expect(broker.unacked()).toBe(0);
  });
});
