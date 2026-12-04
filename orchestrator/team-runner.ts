// ============================================================================
// multiagents — Reusable Team Session Runner
// ============================================================================
// Encapsulates launching, supervising (delivery + hang watchdog + release),
// messaging, and stopping agent teams so both the Web Dashboard and other
// entry points can start sessions without needing an interactive terminal.
// ============================================================================

import type { Subprocess } from "bun";
import * as fs from "node:fs";
import type { BrokerClient } from "../shared/broker-client.ts";
import { spawnBrokerDaemon } from "../shared/broker-daemon.ts";
import { findExecutable } from "../shared/executable.ts";
import { resolveAgentConfigFromTemplate, VALID_TEMPLATE_AGENT_TYPES, type AgentConfigInput } from "../shared/templates.ts";
import { isPathWithinRoot } from "../dashboard/security.ts";
import type { AgentLaunchConfig, LaunchableAgentType } from "../shared/types.ts";
import { getGitRoot, log, slugify } from "../shared/utils.ts";
import { deliverPendingMessages, type DriverSlot } from "./delivery.ts";
import { announceNewMember, detectAgent, launchAgent, type LaunchResult } from "./launcher.ts";
import {
  clearSlotTracking,
  monitorAntigravityDriver,
  monitorClaudeDriver,
  monitorCodexDriver,
  monitorProcess,
  type AgentEvent,
} from "./monitor.ts";
import {
  DriverRegistry,
  hangVerdict,
  nonOverlapping,
  releaseVerdict,
  resolveHangWatchdogConfig,
} from "./supervision.ts";

const LOG_PREFIX = "team-runner";
const DEFAULT_MAX_AGENTS_PER_SESSION = 6;
const DEFAULT_MAX_ACTIVE_SESSIONS = 4;

function parsePositiveInt(raw: string | undefined, fallback: number): number {
  if (!raw?.trim()) return fallback;
  const n = Number(raw.trim());
  return Number.isInteger(n) && n > 0 ? n : fallback;
}

export interface LaunchSessionRequest {
  project_dir: string;
  session_name: string;
  agents: AgentConfigInput[];
  plan?: { label: string; agent_name?: string }[];
}

export interface LaunchSessionResponse {
  session_id: string;
  project_dir: string;
  agents: { name: string; agent_type: string; role: string; slot_id: number; pid: number }[];
}

export interface AvailableAgentInfo {
  type: LaunchableAgentType;
  available: boolean;
  version?: string;
}

async function closeDriver(state: DriverSlot): Promise<void> {
  if (state.kind === "codex") {
    await state.driver.kill();
  } else {
    await state.driver.close();
  }
}

export class TeamRunner {
  private readonly activeDrivers = new DriverRegistry();
  private readonly activeProcesses = new Map<string, Map<number, Subprocess>>();
  private readonly hangHandled = new WeakSet<DriverSlot>();
  private readonly hangConfig = resolveHangWatchdogConfig();
  private loopTimer: ReturnType<typeof setInterval> | null = null;

  constructor(private readonly broker: BrokerClient) {}

  /** Detect which agent CLIs are locally installed and ready to launch (fast, no npx downloads). */
  async detectAvailableAgents(): Promise<AvailableAgentInfo[]> {
    const entries: { type: LaunchableAgentType; cmd: string }[] = [
      { type: "claude", cmd: "claude" },
      { type: "codex", cmd: "codex" },
      { type: "antigravity", cmd: "agy" },
      { type: "gemini", cmd: "gemini" },
    ];
    return entries.map(({ type, cmd }) => {
      const bin = findExecutable(cmd);
      if (!bin) return { type, available: false };
      let version: string | undefined;
      try {
        const proc = Bun.spawnSync([bin, "--version"], { timeout: 3000, stdout: "pipe", stderr: "ignore" });
        if (proc.exitCode === 0) {
          version = new TextDecoder().decode(proc.stdout).trim().split(/\r?\n/)[0]?.trim() || undefined;
        }
      } catch { /* best-effort */ }
      return { type, available: true, ...(version ? { version } : {}) };
    });
  }

  /** Whether this runner currently manages at least one live process/driver for `sessionId`. */
  isManagingSession(sessionId: string): boolean {
    const procs = this.activeProcesses.get(sessionId);
    if (procs && procs.size > 0) return true;
    for (const [sid, drivers] of this.activeDrivers.sessions()) {
      if (sid === sessionId && drivers.size > 0) return true;
    }
    return false;
  }

  private ensureLoop(): void {
    if (this.loopTimer) return;
    this.loopTimer = setInterval(nonOverlapping(async () => {
      for (const [sessionId, drivers] of this.activeDrivers.sessions()) {
        for (const [slotId, state] of drivers) {
          if (!state.driver.alive) continue;

          try { await this.checkIfHung(sessionId, slotId, state); } catch (err) {
            log(LOG_PREFIX, `Hang check failed for slot ${slotId}: ${err}`);
          }
          if (!state.driver.alive || this.hangHandled.has(state)) continue;

          try {
            const outcome = await deliverPendingMessages(sessionId, slotId, state, this.broker);
            if (outcome === "failed") {
              log(LOG_PREFIX, `Delivery to slot ${slotId} failed — messages stay queued for retry`);
            }
          } catch (err) {
            log(LOG_PREFIX, `Delivery error for slot ${slotId}: ${err}`);
          }

          try { await this.closeIfReleased(sessionId, slotId, state); } catch (err) {
            log(LOG_PREFIX, `Release check failed for slot ${slotId}: ${err}`);
          }
        }
      }
    }), 3_000);
  }

  private async checkIfHung(sessionId: string, slotId: number, state: DriverSlot): Promise<void> {
    if (this.hangConfig.timeoutMs <= 0 || this.hangHandled.has(state) || !state.driver.alive) return;
    const turnActive = state.busy || (state.kind === "codex" ? state.driver.activeTurnId !== null : state.driver.busy);
    const lastOutputAt = state.kind === "codex" ? state.driver.lastNotificationActivity : state.driver.lastActivity;
    const now = Date.now();
    if (!turnActive || now - lastOutputAt < this.hangConfig.timeoutMs) return;

    let paused = false;
    let released = false;
    try {
      const slot = await this.broker.getSlot(slotId);
      paused = slot.paused === true || (slot.paused as unknown as number) === 1;
      released = slot.task_state === "released";
    } catch { /* conservative */ }

    if (hangVerdict({ turnActive, lastOutputAt, paused, released, timeoutMs: this.hangConfig.timeoutMs, now }) !== "hung") {
      return;
    }

    this.hangHandled.add(state);
    const silentMin = Math.round((now - lastOutputAt) / 60_000);
    log(LOG_PREFIX, `${state.kind} driver in slot ${slotId} (session ${sessionId}) silent for ${silentMin}m mid-turn (${this.hangConfig.action})`);
    if (this.hangConfig.action === "kill") {
      state.driver.kill().catch(() => {});
    }
  }

  private async closeIfReleased(sessionId: string, slotId: number, state: DriverSlot): Promise<void> {
    let released = false;
    try {
      const slot = await this.broker.getSlot(slotId);
      released = slot?.task_state === "released";
    } catch {
      return;
    }
    if (!released) return;

    const now = Date.now();
    state.releasedAt ??= now;
    const peek = await this.broker.peekUndelivered(slotId).catch(() => ({ count: 0 }));
    const verdict = releaseVerdict({
      busy: state.busy,
      turnActive: state.kind === "codex" ? state.driver.activeTurnId !== null : state.driver.busy,
      lastOutputAt: state.kind === "codex" ? state.driver.lastNotificationActivity : state.driver.lastActivity,
      releasedAt: state.releasedAt,
      pendingCount: peek.count,
      now,
    });
    if (verdict === "keep") return;
    this.activeDrivers.delete(sessionId, slotId);
    log(LOG_PREFIX, `Slot ${slotId} released and idle — closing ${state.kind} driver`);
    closeDriver(state).catch(() => {});
  }

  private trackLaunch(sessionId: string, result: LaunchResult): void {
    let procs = this.activeProcesses.get(sessionId);
    if (!procs) {
      procs = new Map();
      this.activeProcesses.set(sessionId, procs);
    }
    procs.set(result.slotId, result.process);

    const onEvent = (event: AgentEvent) => {
      log(LOG_PREFIX, `[${event.severity}] ${event.message}`);
    };

    const state: DriverSlot | null = result.claudeDriver
      ? { kind: "claude", driver: result.claudeDriver, busy: false, lastNudge: 0 }
      : result.codexDriver
        ? { kind: "codex", driver: result.codexDriver, threadId: result.codexDriver.threadId, busy: false, lastNudge: 0 }
        : result.antigravityDriver
          ? { kind: "antigravity", driver: result.antigravityDriver, busy: false, lastNudge: 0 }
          : null;

    if (!state) {
      monitorProcess(result.process, result.slotId, sessionId, this.broker, onEvent);
      return;
    }

    const displaced = this.activeDrivers.track(sessionId, result.slotId, state);
    if (displaced) {
      displaced.driver.kill().catch(() => {});
    }

    if (state.kind === "claude") {
      monitorClaudeDriver(state.driver, result.slotId, sessionId, this.broker, onEvent);
    } else if (state.kind === "antigravity") {
      monitorAntigravityDriver(state.driver, result.slotId, sessionId, this.broker, onEvent);
    } else {
      monitorCodexDriver(state.driver, result.slotId, sessionId, this.broker, onEvent);
    }

    state.driver.onExit((code) => {
      this.activeDrivers.detach(sessionId, result.slotId, state);
      const map = this.activeProcesses.get(sessionId);
      if (map?.get(result.slotId) === state.driver.process) map.delete(result.slotId);
      clearSlotTracking(result.slotId);
      void this.broker.updateSlot({ id: result.slotId, status: "disconnected" }).catch(() => {});
      log(LOG_PREFIX, `${state.kind} driver in slot ${result.slotId} exited (code ${code})`);
    });
  }

  private async ensureBrokerAlive(): Promise<void> {
    if (await this.broker.isAlive()) return;
    spawnBrokerDaemon();
    for (let i = 0; i < 30; i++) {
      await Bun.sleep(200);
      if (await this.broker.isAlive()) return;
    }
    throw new Error("Broker is not running and could not be started automatically.");
  }

  /** Create a new session in the broker and launch all requested agents. */
  async launchSession(req: LaunchSessionRequest): Promise<LaunchSessionResponse> {
    const projectDir = req.project_dir?.trim();
    const sessionName = req.session_name?.trim();
    if (!projectDir) throw new Error("project_dir is required.");
    if (!sessionName) throw new Error("session_name is required.");
    if (!Array.isArray(req.agents) || req.agents.length === 0) {
      throw new Error("At least one agent is required.");
    }

    const maxAgents = parsePositiveInt(process.env.MULTIAGENTS_MAX_AGENTS_PER_SESSION, DEFAULT_MAX_AGENTS_PER_SESSION);
    if (req.agents.length > maxAgents) {
      throw new Error(`Too many agents requested (${req.agents.length}); maximum per session is ${maxAgents}.`);
    }

    const maxSessions = parsePositiveInt(process.env.MULTIAGENTS_MAX_ACTIVE_SESSIONS, DEFAULT_MAX_ACTIVE_SESSIONS);
    let activeCount = 0;
    for (const [, procs] of this.activeProcesses) {
      if (procs.size > 0) activeCount++;
    }
    if (activeCount >= maxSessions) {
      throw new Error(`Maximum concurrent dashboard sessions reached (${maxSessions}). Stop an existing session first.`);
    }

    const allowedRoot = process.env.MULTIAGENTS_ALLOWED_WORKSPACE_ROOT?.trim();
    if (allowedRoot && !isPathWithinRoot(projectDir, allowedRoot)) {
      throw new Error(`project_dir "${projectDir}" is outside the allowed workspace root "${allowedRoot}".`);
    }

    const agents: AgentLaunchConfig[] = req.agents.map((entry) =>
      resolveAgentConfigFromTemplate(entry, { projectDir }),
    );

    const unavailable: string[] = [];
    for (const cfg of agents) {
      const detection = await detectAgent(cfg.agent_type);
      if (!detection.available) {
        unavailable.push(`${cfg.name} (${cfg.agent_type})`);
      }
    }
    if (unavailable.length > 0) {
      throw new Error(`Agent CLI(s) not available: ${unavailable.join(", ")}`);
    }

    await this.ensureBrokerAlive();

    if (!fs.existsSync(projectDir)) {
      fs.mkdirSync(projectDir, { recursive: true });
    }

    let gitRoot = await getGitRoot(projectDir);
    if (!gitRoot) {
      try {
        const initProc = Bun.spawnSync(["git", "init"], { cwd: projectDir });
        if (initProc.exitCode === 0) gitRoot = projectDir;
      } catch { /* optional */ }
    }

    let sessionId = slugify(sessionName) || `session-${Date.now()}`;
    try {
      const existing = await this.broker.listSessions();
      const existingIds = new Set(existing.map((s) => s.id));
      if (existingIds.has(sessionId)) {
        let i = 2;
        while (existingIds.has(`${sessionId}-${i}`)) i++;
        sessionId = `${sessionId}-${i}`;
      }
    } catch { /* proceed */ }

    await this.broker.createSession({
      id: sessionId,
      name: sessionName,
      project_dir: projectDir,
      git_root: gitRoot,
    });

    this.ensureLoop();

    const launched: LaunchSessionResponse["agents"] = [];
    const launchedTypes = new Set<string>();
    for (const cfg of agents) {
      if (launchedTypes.has(cfg.agent_type)) {
        await Bun.sleep(3000);
      }
      launchedTypes.add(cfg.agent_type);

      const result = await launchAgent(sessionId, projectDir, cfg, this.broker);
      this.trackLaunch(sessionId, result);

      const slot = await this.broker.getSlot(result.slotId);
      await announceNewMember(sessionId, slot, cfg, this.broker);

      launched.push({
        name: cfg.name,
        agent_type: cfg.agent_type,
        role: cfg.role,
        slot_id: result.slotId,
        pid: result.pid,
      });
    }

    if (req.plan && req.plan.length > 0) {
      const slotByName = new Map(launched.map((a) => [a.name, a.slot_id]));
      const fallbackSlot = launched[launched.length - 1]?.slot_id;
      const items = req.plan
        .map((item) => ({
          label: item.label?.trim() ?? "",
          assigned_to_slot: (item.agent_name ? slotByName.get(item.agent_name) : undefined) ?? fallbackSlot,
        }))
        .filter((item) => item.label.length > 0);
      if (items.length > 0) {
        await this.broker.createPlan({ session_id: sessionId, title: sessionName, items });
      }
    }

    return { session_id: sessionId, project_dir: projectDir, agents: launched };
  }

  /** Send a message from the dashboard user ("orchestrator") to a specific slot or broadcast to all slots. */
  async sendMessage(
    sessionId: string,
    text: string,
    opts: { to_slot_id?: number } = {},
  ): Promise<{ sent: number }> {
    const trimmed = text.trim();
    if (!trimmed) throw new Error("Message text is required.");

    if (opts.to_slot_id !== undefined) {
      await this.broker.sendMessage({
        from_id: "orchestrator",
        to_slot_id: opts.to_slot_id,
        text: trimmed,
        msg_type: "chat",
        session_id: sessionId,
      });
      return { sent: 1 };
    }

    const slots = await this.broker.listSlots(sessionId);
    const targets = slots.filter((s) => s.task_state !== "released");
    for (const s of targets) {
      await this.broker.sendMessage({
        from_id: "orchestrator",
        to_slot_id: s.id,
        text: trimmed,
        msg_type: "broadcast",
        session_id: sessionId,
      });
    }
    return { sent: targets.length };
  }

  /** Stop all agents managed by this runner for `sessionId` and archive the session. */
  async stopSession(sessionId: string): Promise<{ stopped: number }> {
    try {
      const slots = await this.broker.listSlots(sessionId);
      for (const s of slots) {
        await this.broker.updateSlot({ id: s.id, status: "disconnected", task_state: "released" }).catch(() => {});
      }
    } catch { /* broker may be unreachable */ }

    const drivers = this.activeDrivers.dropSession(sessionId);
    const procs = this.activeProcesses.get(sessionId);
    this.activeProcesses.delete(sessionId);

    let stopped = 0;
    for (const [slotId, state] of drivers ?? []) {
      state.driver.kill().catch(() => {});
      clearSlotTracking(slotId);
      stopped++;
    }
    for (const [slotId, proc] of procs ?? []) {
      if (drivers?.has(slotId)) continue;
      try { proc.kill(); } catch { /* already dead */ }
      clearSlotTracking(slotId);
      stopped++;
    }

    await this.broker.updateSession({ id: sessionId, status: "archived" }).catch(() => {});
    return { stopped };
  }

  /** Stop every session managed by this runner (called on dashboard exit). */
  shutdownAll(): void {
    if (this.loopTimer) {
      clearInterval(this.loopTimer);
      this.loopTimer = null;
    }
    for (const sessionId of [...this.activeProcesses.keys()]) {
      const drivers = this.activeDrivers.dropSession(sessionId);
      const procs = this.activeProcesses.get(sessionId);
      this.activeProcesses.delete(sessionId);
      for (const [, state] of drivers ?? []) {
        state.driver.kill().catch(() => {});
      }
      for (const [slotId, proc] of procs ?? []) {
        if (drivers?.has(slotId)) continue;
        try { proc.kill(); } catch { /* ok */ }
      }
    }
  }
}
