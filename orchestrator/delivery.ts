// ============================================================================
// multiagents — Driver-side message delivery
// ============================================================================
// Hands unacked broker messages for a driver-managed slot to its driver and
// acks them only once the driver confirms the hand-off, so a failed delivery
// is retried on the next cycle instead of being lost.
// ============================================================================

import type { BrokerClient } from "../shared/broker-client.ts";
import type { Message } from "../shared/types.ts";
import { CodexTurnTimeoutError, type CodexDriver } from "./codex-driver.ts";
import type { ClaudeDriver } from "./claude-driver.ts";
import type { AntigravityDriver } from "./antigravity-driver.ts";
import { log } from "../shared/utils.ts";

const LOG_PREFIX = "delivery";

/**
 * Retry bookkeeping for a codex slot: consecutive failed hand-offs back off,
 * a message handed off MAX_DELIVERY_ATTEMPTS times without success is given
 * up (acked, orchestrator told), and a usage/rate limit blocks the slot.
 */
export interface DeliveryRetryState {
  retryAfter?: number;
  failures?: number;
  attempts?: Map<number, number>;
  blocked?: { reason: string; until: number; strikes: number };
}

export type DriverSlot =
  | ({ kind: "codex"; driver: CodexDriver; threadId: string | null; busy: boolean; lastNudge: number; releasedAt?: number } & DeliveryRetryState)
  | { kind: "claude"; driver: ClaudeDriver; busy: boolean; lastNudge: number; releasedAt?: number; inflight?: Set<number> }
  | { kind: "antigravity"; driver: AntigravityDriver; busy: boolean; lastNudge: number; releasedAt?: number; inflight?: Set<number>; retryAfter?: number };

/** How long delivery to a live Antigravity session pauses after it rejected a prompt. */
const REJECTED_PROMPT_RETRY_MS = 30_000;

type StdinDriverSlot = Extract<DriverSlot, { kind: "claude" | "antigravity" }>;

export type DeliveryOutcome = "dead" | "not_ready" | "busy" | "backoff" | "blocked" | "none" | "in_flight" | "steered" | "replied" | "sent" | "failed";

/** Hand-offs of one message before delivery gives up on it and tells the orchestrator. */
export const MAX_DELIVERY_ATTEMPTS = 3;
const FAILURE_BACKOFF_BASE_MS = 30_000;
const FAILURE_BACKOFF_MAX_MS = 30 * 60_000;
const LIMIT_BACKOFF_BASE_MS = 60 * 60_000;
const LIMIT_BACKOFF_MAX_MS = 6 * 60 * 60_000;

/** Wait before the next hand-off after `failures` consecutive failures (30s, 60s, … capped at 30 min). */
export function failureBackoffMs(failures: number): number {
  if (failures <= 0) return 0;
  return Math.min(FAILURE_BACKOFF_BASE_MS * 2 ** (failures - 1), FAILURE_BACKOFF_MAX_MS);
}

/** Whether an error says the account hit a usage, rate or quota limit — retrying soon cannot succeed. */
export function isUsageLimitError(message: string): boolean {
  return /usage limit|rate[ _-]?limit|quota|too many requests|\b429\b|insufficient_quota/i.test(message);
}

/**
 * When a limit error says it lifts ("try again at Dec 29th, 2026 2:26 AM",
 * "try again in 20 minutes", "retry after 30 seconds"), or null if it does not say.
 */
export function parseLimitResetTime(message: string, now = Date.now()): number | null {
  const rel = message.match(/(?:try again|retry)(?: after| in)\s+(\d+(?:\.\d+)?)\s*(second|sec|s|minute|min|m|hour|hr|h)s?\b/i);
  if (rel) {
    const n = Number(rel[1]);
    const unit = rel[2]!.toLowerCase();
    const ms = unit.startsWith("h") ? 3_600_000 : unit.startsWith("m") ? 60_000 : 1000;
    return now + n * ms;
  }
  const abs = message.match(/try again at\s+([^.()]+?\d{1,2}:\d{2}(?:\s*[AP]M)?)/i);
  if (abs) {
    const parsed = Date.parse(abs[1]!.replace(/(\d+)(st|nd|rd|th)\b/g, "$1").trim());
    if (Number.isFinite(parsed) && parsed > now) return parsed;
  }
  return null;
}

/** Until when a slot stays blocked after its `strikes`-th consecutive limit error. */
export function limitBlockUntil(message: string, strikes: number, now = Date.now()): number {
  const fallback = now + Math.min(LIMIT_BACKOFF_BASE_MS * 2 ** Math.max(0, strikes - 1), LIMIT_BACKOFF_MAX_MS);
  return parseLimitResetTime(message, now) ?? fallback;
}

type SenderInfo = { display_name: string | null; role: string | null };

/** One line per message: type, sender name/role and the peer id to reply to. */
export function formatForwardedMessages(messages: Message[], senders: Map<number, SenderInfo>): string {
  return messages.map((m) => {
    const sender = m.from_slot_id !== null ? senders.get(m.from_slot_id) : undefined;
    const name = sender?.display_name ?? (m.from_slot_id !== null ? `slot ${m.from_slot_id}` : m.from_id);
    const role = sender?.role ? ` (${sender.role})` : "";
    const idTag = name !== m.from_id && !isOrchestrator(m.from_id) ? ` [id ${m.from_id}]` : "";
    return `[${m.msg_type}] ${name}${role}${idTag}: ${m.text}`;
  }).join("\n\n---\n\n");
}

function isOrchestrator(peerId: string): boolean {
  return peerId === "orchestrator" || peerId === "__orchestrator__";
}

export function buildForwardingPrompt(formatted: string): string {
  return `[Teammate messages]\n${formatted}\n\nReply with send_message where a reply is expected, then continue your current task.`;
}

/** Deliver whatever is pending for `slotId` through its driver. */
export async function deliverPendingMessages(
  sessionId: string,
  slotId: number,
  state: DriverSlot,
  brokerClient: BrokerClient,
): Promise<DeliveryOutcome> {
  if (!state.driver.alive) return "dead";
  const threadId = state.kind === "codex" ? (state.threadId ?? state.driver.threadId) : null;
  if (state.kind === "codex" && !threadId) return "not_ready";
  if (state.busy) return "busy";
  // Antigravity runs one turn per prompt: mid-turn, messages stay unclaimed so the agent's own tool calls can pick them up.
  if (state.kind === "antigravity" && state.driver.busy) return "busy";
  if (state.kind === "antigravity" && Date.now() < (state.retryAfter ?? 0)) return "backoff";
  if (state.kind === "codex" && Date.now() < (state.retryAfter ?? 0)) return state.blocked ? "blocked" : "backoff";

  const poll = await brokerClient.pollBySlot(slotId, { retain: true });
  const pending = poll.messages ?? [];
  if (pending.length === 0) return "none";

  if (state.kind !== "codex") return deliverOverStdin(sessionId, slotId, state, pending, brokerClient);

  const messages = await dropExhausted(sessionId, slotId, state, pending, brokerClient);
  if (messages.length === 0) return "none";

  const prompt = buildForwardingPrompt(formatForwardedMessages(messages, await senderMap(sessionId, brokerClient)));
  const ids = messages.map((m) => m.id);
  log(LOG_PREFIX, `Forwarding ${messages.length} message(s) to codex slot ${slotId}`);
  countAttempt(state, ids);

  if (state.driver.activeTurnId) {
    try {
      await state.driver.steer(threadId!, prompt);
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      // A turn the driver timed out on may have ended unnoticed: start a new one next time.
      if (state.driver.dropStaleTurn()) log(LOG_PREFIX, `Slot ${slotId}: dropped a timed-out turn the server no longer runs`);
      await recordFailure(sessionId, slotId, state, message, brokerClient);
      log(LOG_PREFIX, `Steer failed for slot ${slotId}: ${message}`);
      return "failed";
    }
    await delivered(slotId, state, ids, brokerClient);
    return "steered";
  }

  state.busy = true;
  state.driver.reply(threadId!, prompt)
    .then(async (result) => {
      state.threadId = result.threadId;
      await delivered(slotId, state, ids, brokerClient);
      await brokerClient.updateSlot({
        id: slotId,
        context_patch: {
          codex_thread_id: result.threadId,
          last_summary: result.content.slice(0, 200),
          last_status: "working",
          updated_at: Date.now(),
        },
      }).catch(() => {});
    })
    .catch(async (err) => {
      if (err instanceof CodexTurnTimeoutError) {
        // The turn started and the model has the messages; it is still running
        // (a wait loop, a long command). Re-sending them would only repeat them.
        log(LOG_PREFIX, `Turn for slot ${slotId} still running after ${Math.round(err.timeoutMs / 1000)}s — messages count as delivered, later ones are steered into it`);
        await delivered(slotId, state, ids, brokerClient);
        return;
      }
      const message = err instanceof Error ? err.message : String(err);
      log(LOG_PREFIX, `Forwarding turn failed for slot ${slotId} (messages stay unacked): ${message}`);
      await recordFailure(sessionId, slotId, state, message, brokerClient);
    })
    .finally(() => {
      state.busy = false;
    });
  return "replied";
}

type CodexDriverSlot = Extract<DriverSlot, { kind: "codex" }>;

function countAttempt(state: CodexDriverSlot, ids: number[]): void {
  const attempts = (state.attempts ??= new Map());
  for (const id of ids) attempts.set(id, (attempts.get(id) ?? 0) + 1);
}

async function delivered(slotId: number, state: CodexDriverSlot, ids: number[], brokerClient: BrokerClient): Promise<void> {
  await ack(brokerClient, ids);
  for (const id of ids) state.attempts?.delete(id);
  state.failures = 0;
  state.retryAfter = undefined;
  if (state.blocked) {
    state.blocked = undefined;
    log(LOG_PREFIX, `Delivery to codex slot ${slotId} resumed`);
    await brokerClient.updateSlot({ id: slotId, context_patch: { delivery_blocked: null } }).catch(() => {});
  }
}

/**
 * A usage/rate limit blocks the slot until the limit lifts (or a long, growing
 * wait) and does not count against the messages; any other failure backs off
 * exponentially. Either way no tick retries before `retryAfter`.
 */
async function recordFailure(
  sessionId: string,
  slotId: number,
  state: CodexDriverSlot,
  error: string,
  brokerClient: BrokerClient,
): Promise<void> {
  const now = Date.now();
  if (isUsageLimitError(error)) {
    const strikes = (state.blocked?.strikes ?? 0) + 1;
    const until = limitBlockUntil(error, strikes, now);
    state.blocked = { reason: "usage_limit", until, strikes };
    state.retryAfter = until;
    // Limit errors are not the messages' fault: they keep their attempt budget.
    for (const [id, n] of state.attempts ?? []) state.attempts!.set(id, Math.max(0, n - 1));
    const untilIso = new Date(until).toISOString();
    log(LOG_PREFIX, `codex slot ${slotId} hit a usage/rate limit — delivery paused until ${untilIso}`);
    await brokerClient.updateSlot({
      id: slotId,
      context_patch: { delivery_blocked: { reason: "usage_limit", until: untilIso, error: error.slice(0, 300), at: now } },
    }).catch(() => {});
    await notifyOrchestrator(sessionId, slotId,
      `BLOCKED: delivery to slot ${slotId} paused until ${untilIso} — the agent's CLI reported a usage/rate limit, so its turns cannot run. ` +
      `Messages stay queued. Replace the agent or end the session if the limit does not lift in time. Error: ${error.slice(0, 200)}`,
      brokerClient);
    return;
  }
  state.failures = (state.failures ?? 0) + 1;
  state.retryAfter = now + failureBackoffMs(state.failures);
}

/** Messages already handed off MAX_DELIVERY_ATTEMPTS times are acked and reported instead of re-sent. */
async function dropExhausted(
  sessionId: string,
  slotId: number,
  state: CodexDriverSlot,
  pending: Message[],
  brokerClient: BrokerClient,
): Promise<Message[]> {
  const exhausted = pending.filter((m) => (state.attempts?.get(m.id) ?? 0) >= MAX_DELIVERY_ATTEMPTS);
  if (exhausted.length === 0) return pending;
  const ids = exhausted.map((m) => m.id);
  await ack(brokerClient, ids);
  for (const id of ids) state.attempts?.delete(id);
  log(LOG_PREFIX, `Gave up on ${ids.length} message(s) to codex slot ${slotId} after ${MAX_DELIVERY_ATTEMPTS} attempts`);
  await notifyOrchestrator(sessionId, slotId,
    `BLOCKED: could not deliver ${ids.length} message(s) to slot ${slotId} after ${MAX_DELIVERY_ATTEMPTS} attempts; they were dropped. ` +
    `Resend if still needed. ` + exhausted.map((m) => `#${m.id} from ${m.from_id}: ${m.text.slice(0, 80)}`).join(" | "),
    brokerClient);
  return pending.filter((m) => !ids.includes(m.id));
}

async function notifyOrchestrator(sessionId: string, slotId: number, text: string, brokerClient: BrokerClient): Promise<void> {
  try {
    await brokerClient.sendMessage({ from_id: `__slot_${slotId}__`, to_id: "orchestrator", text, msg_type: "system", session_id: sessionId });
  } catch (err) {
    log(LOG_PREFIX, `Could not notify the orchestrator about slot ${slotId}: ${err instanceof Error ? err.message : String(err)}`);
  }
}

/**
 * Claude reads queued stdin at its next tool-call boundary and echoes a message
 * only then — minutes later during a long tool call; Antigravity reports a
 * prompt as read when the turn it starts begins. The ack waits for that
 * signal; meanwhile the ids are in flight so no tick writes them again, and a
 * host that exits first leaves them unacked for its successor.
 */
async function deliverOverStdin(
  sessionId: string,
  slotId: number,
  state: StdinDriverSlot,
  pending: Message[],
  brokerClient: BrokerClient,
): Promise<DeliveryOutcome> {
  const inflight = (state.inflight ??= new Set<number>());
  const messages = pending.filter((m) => !inflight.has(m.id));
  if (messages.length === 0) return "in_flight";

  const prompt = buildForwardingPrompt(formatForwardedMessages(messages, await senderMap(sessionId, brokerClient)));
  const ids = messages.map((m) => m.id);
  if (!state.driver.alive) return "dead";
  log(LOG_PREFIX, `Forwarding ${messages.length} message(s) to ${state.kind} slot ${slotId}`);

  for (const id of ids) inflight.add(id);
  state.driver.send(prompt, { echoTimeoutMs: Infinity })
    .then(async (echoed) => {
      if (echoed) {
        await ack(brokerClient, ids);
      } else if (state.kind === "antigravity" && state.driver.alive) {
        state.retryAfter = Date.now() + REJECTED_PROMPT_RETRY_MS;
        log(LOG_PREFIX, `antigravity slot ${slotId} rejected a prompt carrying ${ids.length} message(s) — retrying in ${REJECTED_PROMPT_RETRY_MS / 1000}s`);
      } else {
        log(LOG_PREFIX, `${state.kind} slot ${slotId} exited before reading ${ids.length} message(s) — left for its successor`);
      }
    })
    .catch((err) => log(LOG_PREFIX, `${state.kind} slot ${slotId} send failed (messages stay unacked): ${err instanceof Error ? err.message : String(err)}`))
    .finally(() => { for (const id of ids) inflight.delete(id); });
  return "sent";
}

async function ack(brokerClient: BrokerClient, ids: number[]): Promise<void> {
  try {
    await brokerClient.ackMessages(ids);
  } catch (err) {
    log(LOG_PREFIX, `Ack failed for ${ids.length} message(s): ${err instanceof Error ? err.message : String(err)}`);
  }
}

async function senderMap(sessionId: string, brokerClient: BrokerClient): Promise<Map<number, SenderInfo>> {
  try {
    const slots = await brokerClient.listSlots(sessionId);
    return new Map(slots.map((s) => [s.id, { display_name: s.display_name, role: s.role }]));
  } catch {
    return new Map();
  }
}
