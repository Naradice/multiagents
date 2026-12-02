// ============================================================================
// multiagents — Orchestrator supervision
// ============================================================================
// Decisions the orchestrator's background loops make about driver-managed
// agents, kept apart from the MCP server so they can be tested on their own.
// ============================================================================

import type { DriverSlot } from "./delivery.ts";
import type { PeekResult } from "../shared/types.ts";

/** Driver-managed agents per session; a slot holds at most one driver. */
export class DriverRegistry {
  private bySession = new Map<string, Map<number, DriverSlot>>();

  get(sessionId: string, slotId: number): DriverSlot | undefined {
    return this.bySession.get(sessionId)?.get(slotId);
  }

  has(sessionId: string, slotId: number): boolean {
    return this.get(sessionId, slotId) !== undefined;
  }

  isLive(sessionId: string, slotId: number): boolean {
    return this.get(sessionId, slotId)?.driver.alive === true;
  }

  sessions(): IterableIterator<[string, Map<number, DriverSlot>]> {
    return this.bySession.entries();
  }

  sessionIds(): IterableIterator<string> {
    return this.bySession.keys();
  }

  /** Registers `state` for the slot; returns a live driver it displaces, which the caller must stop. */
  track(sessionId: string, slotId: number, state: DriverSlot): DriverSlot | null {
    let slots = this.bySession.get(sessionId);
    if (!slots) {
      slots = new Map();
      this.bySession.set(sessionId, slots);
    }
    const previous = slots.get(slotId);
    slots.set(slotId, state);
    return previous && previous !== state && previous.driver.alive ? previous : null;
  }

  /** Forgets `state` if the slot still holds it; false means it was already replaced or its session dropped. */
  detach(sessionId: string, slotId: number, state: DriverSlot): boolean {
    const slots = this.bySession.get(sessionId);
    if (!slots || slots.get(slotId) !== state) return false;
    slots.delete(slotId);
    return true;
  }

  delete(sessionId: string, slotId: number): DriverSlot | undefined {
    const slots = this.bySession.get(sessionId);
    const state = slots?.get(slotId);
    slots?.delete(slotId);
    return state;
  }

  dropSession(sessionId: string): Map<number, DriverSlot> | undefined {
    const slots = this.bySession.get(sessionId);
    this.bySession.delete(sessionId);
    return slots;
  }
}

/** Wraps a loop body so a tick that starts while the previous one still runs is skipped. */
export function nonOverlapping(fn: () => Promise<void>): () => Promise<void> {
  let running = false;
  return async () => {
    if (running) return;
    running = true;
    try {
      await fn();
    } finally {
      running = false;
    }
  };
}

/** An agent told to keep polling may never end its turn: "idle" also means no output for this long after release. */
export const RELEASE_IDLE_MS = 60_000;
/** After this long since release the driver is closed whatever it is doing. */
export const RELEASE_MAX_WAIT_MS = 10 * 60_000;

export interface ReleaseInput {
  /** A forwarding turn started by the delivery loop is in progress. */
  busy: boolean;
  turnActive: boolean;
  /** Last time the driver produced output; for Codex that is a notification, since heartbeat replies prove nothing. */
  lastOutputAt: number;
  releasedAt: number;
  /** Messages (the release notice among them) not yet delivered to the agent. */
  pendingCount: number;
  now: number;
}

export function releaseVerdict(input: ReleaseInput): "keep" | "close" {
  if (input.now - input.releasedAt >= RELEASE_MAX_WAIT_MS) return "close";
  if (input.busy) return "keep";
  if (input.turnActive && input.now - input.lastOutputAt < RELEASE_IDLE_MS) return "keep";
  if (input.pendingCount > 0) return "keep";
  return "close";
}

export interface WatchdogInbox {
  count: number;
  msg_types: string[];
  oldest_at: number;
}

/**
 * The inbox the watchdog judges a slot by. A connected agent is only "not
 * polling" while messages stay unclaimed — a claimed but unacked one is merely
 * waiting for the agent's next tool call. A disconnected slot needs a respawn
 * for anything unacked. Paused agents are never judged.
 */
export function watchdogInbox(slot: { status: string; paused: boolean }, peek: PeekResult): WatchdogInbox | null {
  if (slot.paused === true || (slot.paused as unknown as number) === 1) return null;
  if (slot.status === "connected") {
    return { count: peek.unclaimed_count, msg_types: peek.unclaimed_msg_types, oldest_at: peek.unclaimed_oldest_at };
  }
  return { count: peek.count, msg_types: peek.msg_types, oldest_at: peek.oldest_at };
}

// ---------------------------------------------------------------------------
// Zero-output hang watchdog (replaces token-burning [NUDGE] polling)
// ---------------------------------------------------------------------------

/** Default silence threshold while a driver turn is active before treating it as hung (15 min). */
export const DEFAULT_HANG_TIMEOUT_MS = 15 * 60_000;

export type HangAction = "kill" | "alert";

export interface HangWatchdogConfig {
  /** Zero or negative disables the hang watchdog. */
  timeoutMs: number;
  /** "kill" terminates the hung driver so crash-recovery respawns/resumes it; "alert" only notifies the orchestrator. */
  action: HangAction;
}

function parseNonNegativeInt(raw: string | undefined, fallback: number): number {
  if (raw === undefined || raw.trim() === "") return fallback;
  const n = Number(raw.trim());
  return Number.isInteger(n) && n >= 0 ? n : fallback;
}

export function resolveHangWatchdogConfig(
  env: Record<string, string | undefined> = process.env,
): HangWatchdogConfig {
  const timeoutMs = parseNonNegativeInt(env.MULTIAGENTS_HANG_TIMEOUT_MS, DEFAULT_HANG_TIMEOUT_MS);
  const rawAction = env.MULTIAGENTS_HANG_ACTION?.trim().toLowerCase();
  const action: HangAction = rawAction === "alert" ? "alert" : "kill";
  return { timeoutMs, action };
}

export interface HangInput {
  /** Driver currently has an active turn or forwarding call in progress. */
  turnActive: boolean;
  /** Last timestamp (ms) when the driver emitted real output / notifications. */
  lastOutputAt: number;
  paused: boolean;
  released: boolean;
  timeoutMs: number;
  now: number;
}

/**
 * Pure hang decision: only an active turn with zero output for `timeoutMs`
 * counts as hung. Idle agents waiting for teammates are never considered hung.
 */
export function hangVerdict(input: HangInput): "ok" | "hung" {
  if (input.timeoutMs <= 0) return "ok";
  if (input.paused || input.released) return "ok";
  if (!input.turnActive) return "ok";
  return input.now - input.lastOutputAt >= input.timeoutMs ? "hung" : "ok";
}

// ---------------------------------------------------------------------------
// Opt-in [NUDGE] configuration (disabled by default to avoid wasting tokens)
// ---------------------------------------------------------------------------

export const DEFAULT_NUDGE_THRESHOLD_MS = 5 * 60_000;
export const DEFAULT_NUDGE_COOLDOWN_MS = 5 * 60_000;
export const DEFAULT_NUDGE_MAX_COUNT = 1;

export interface NudgeConfig {
  enabled: boolean;
  thresholdMs: number;
  cooldownMs: number;
  maxCount: number;
}

export function resolveNudgeConfig(
  env: Record<string, string | undefined> = process.env,
): NudgeConfig {
  const enabled = env.MULTIAGENTS_NUDGE === "1" || env.MULTIAGENTS_NUDGE?.toLowerCase() === "true";
  return {
    enabled,
    thresholdMs: parseNonNegativeInt(env.MULTIAGENTS_NUDGE_THRESHOLD_MS, DEFAULT_NUDGE_THRESHOLD_MS),
    cooldownMs: parseNonNegativeInt(env.MULTIAGENTS_NUDGE_COOLDOWN_MS, DEFAULT_NUDGE_COOLDOWN_MS),
    maxCount: parseNonNegativeInt(env.MULTIAGENTS_NUDGE_MAX_COUNT, DEFAULT_NUDGE_MAX_COUNT),
  };
}

export interface NudgeInput {
  config: NudgeConfig;
  taskState: string | undefined;
  paused: boolean;
  driverBusy: boolean;
  pendingCount: number;
  lastActivityAt: number;
  lastNudgedAt: number;
  nudgesSent: number;
  now: number;
}

/**
 * Only nudge when explicitly enabled AND a working/addressing_feedback agent
 * is idle with no pending messages, respecting threshold, cooldown, and maxCount.
 */
export function shouldSendNudge(input: NudgeInput): boolean {
  const { config } = input;
  if (!config.enabled || config.thresholdMs <= 0 || config.maxCount <= 0) return false;
  if (input.paused || input.driverBusy) return false;
  if (input.taskState !== "working" && input.taskState !== "addressing_feedback") return false;
  if (input.pendingCount > 0) return false;
  if (input.nudgesSent >= config.maxCount) return false;
  if (input.now - input.lastActivityAt < config.thresholdMs) return false;
  if (input.lastNudgedAt > 0 && input.now - input.lastNudgedAt < config.cooldownMs) return false;
  return true;
}
