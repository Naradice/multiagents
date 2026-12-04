#!/usr/bin/env bun
// ============================================================================
// multiagents — Web Dashboard Server
// ============================================================================
// Standalone Bun.serve() on port 7900. Fetches state from broker (7899) and
// pushes live updates to connected browsers via WebSocket.
//
// Usage:
//   bun dashboard/server.ts [session-id]
//   multiagents web [session-id]
// ============================================================================

import { fileURLToPath } from "node:url";
import { BrokerClient } from "../shared/broker-client.ts";
import { DASHBOARD_REFRESH } from "../shared/constants.ts";
import { resolveBrokerPort, brokerUrl } from "../shared/broker-url.ts";
import { deleteAgentTemplate, loadAgentTemplates, upsertAgentTemplate, type TemplateUpsertInput } from "../shared/templates.ts";
import { TeamRunner, type LaunchSessionRequest } from "../orchestrator/team-runner.ts";
import { generateDashboardToken, isAllowedLoopbackHost, verifyDashboardRequest } from "./security.ts";
import type { Session, Slot, Peer, Message, GuardrailState, FileLock, FileOwnership } from "../shared/types.ts";
import type { PlanState } from "../shared/broker-client.ts";

// --- Configuration ---

const WEB_DASHBOARD_PORT = parseInt(process.env.MULTIAGENTS_WEB_PORT ?? "7900", 10);
const WEB_DASHBOARD_HOST = process.env.MULTIAGENTS_WEB_HOST?.trim() || "127.0.0.1";
const BROKER_PORT = resolveBrokerPort();
const BROKER_URL = brokerUrl();
const broker = new BrokerClient(BROKER_URL);
const teamRunner = new TeamRunner(broker);
const DEFAULT_PROJECT_DIR = process.env.MULTIAGENTS_DEFAULT_PROJECT_DIR?.trim() || process.cwd();

// Per-launch dashboard auth token. Immediately stripped from process.env so
// sub-agents spawned by TeamRunner never inherit it and cannot call /api/*.
const DASHBOARD_TOKEN: string | null = process.env.MULTIAGENTS_DASHBOARD_NO_AUTH === "1"
  ? null
  : (process.env.MULTIAGENTS_DASHBOARD_TOKEN?.trim() || generateDashboardToken());
delete process.env.MULTIAGENTS_DASHBOARD_TOKEN;

// --- Session resolution (same logic as TUI) ---

async function resolveSessionId(explicit?: string): Promise<string | null> {
  if (explicit) return explicit;

  // Try local session file
  try {
    const path = require("node:path");
    const fs = require("node:fs");
    const sessionPath = path.resolve(process.cwd(), ".multiagents", "session.json");
    const data = JSON.parse(fs.readFileSync(sessionPath, "utf-8"));
    if (data.session_id) return data.session_id;
  } catch { /* no local session */ }

  // Try broker — find most recent active session
  try {
    const sessions = await broker.listSessions();
    const active = sessions
      .filter((s: Session) => s.status === "active" || s.status === "paused")
      .sort((a: Session, b: Session) => (b.last_active_at ?? 0) - (a.last_active_at ?? 0));
    return active[0]?.id ?? null;
  } catch { /* broker down */ }

  return null;
}

// --- Dashboard state (mirrors TUI DashboardState) ---

interface DashboardState {
  sessionId: string | null;
  session: Session | null;
  slots: Slot[];
  peers: Peer[];
  messages: Message[];
  guardrails: GuardrailState[];
  fileLocks: FileLock[];
  fileOwnership: FileOwnership[];
  plan: PlanState | null;
  knowledge: Array<{ key: string; value: string; category: string; created_by_name: string | null; updated_at: number }>;
  brokerAlive: boolean;
  timestamp: number;
}

async function fetchState(sessionId: string | null): Promise<DashboardState> {
  const state: DashboardState = {
    sessionId,
    session: null,
    slots: [],
    peers: [],
    messages: [],
    guardrails: [],
    fileLocks: [],
    fileOwnership: [],
    plan: null,
    knowledge: [],
    brokerAlive: false,
    timestamp: Date.now(),
  };

  try {
    state.brokerAlive = await broker.isAlive();
  } catch {
    return state;
  }

  if (!state.brokerAlive || !sessionId) return state;

  try {
    const [session, slots, messages, guardrails, fileLocks, fileOwnership, plan, knowledge] = await Promise.all([
      broker.getSession(sessionId).catch(() => null),
      broker.listSlots(sessionId).catch(() => []),
      broker.getMessageLog(sessionId, { limit: 200 }).catch(() => []),
      broker.getGuardrails(sessionId).catch(() => []),
      broker.listFileLocks(sessionId).catch(() => []),
      broker.listFileOwnership(sessionId).catch(() => []),
      broker.getPlan(sessionId).catch(() => null),
      broker.listKnowledge(sessionId).catch(() => []),
    ]);

    // Get peers for slot enrichment
    const peers = await broker.listPeers({
      scope: "machine",
      cwd: process.cwd(),
      git_root: null,
    }).catch(() => []);

    state.session = session;
    state.slots = slots;
    state.peers = peers;
    state.messages = messages;
    state.guardrails = guardrails;
    state.fileLocks = fileLocks;
    state.fileOwnership = fileOwnership;
    state.plan = plan;
    state.knowledge = knowledge;
  } catch (e) {
    console.error(`[web-dashboard] Fetch error: ${e}`);
  }

  return state;
}

// --- WebSocket management ---

const wsClients = new Set<any>();
let currentState: DashboardState | null = null;
let pollTimer: ReturnType<typeof setTimeout> | null = null;
let pollGeneration = 0; // Incremented on session switch to kill stale poll loops
let userPinnedSession = false; // True when user explicitly selected a session — disables auto-switch

function broadcastState(state: DashboardState) {
  const json = JSON.stringify({ type: "state", data: state });
  for (const ws of wsClients) {
    try {
      ws.send(json);
    } catch {
      wsClients.delete(ws);
    }
  }
}

/** Check if a session is effectively complete (all agents done + disconnected) */
function isSessionComplete(state: DashboardState): boolean {
  if (!state.slots.length) return false;
  const allDisconnected = state.slots.every(s => s.status === "disconnected");
  if (!allDisconnected) return false;
  const allDone = state.slots.every(s =>
    s.task_state === "approved" || s.task_state === "released" || s.task_state === "done_pending_review"
  );
  return allDone;
}

async function startPolling() {
  // Cancel any existing poll loop
  if (pollTimer) clearTimeout(pollTimer);
  const gen = ++pollGeneration;

  // Initial fetch
  currentState = await fetchState(sessionId);
  broadcastState(currentState);

  // Recursive tick — reads the global `sessionId` each cycle
  async function tick() {
    // If a new startPolling() was called, this stale loop must die
    if (gen !== pollGeneration) return;

    const complete = currentState ? isSessionComplete(currentState) : false;
    const status = currentState?.session?.status;

    // For completed or archived sessions: auto-switch to newer active session (unless user pinned)
    if (!userPinnedSession && (complete || status === "archived") && sessionId) {
      try {
        const sessions = await broker.listSessions();
        const newer = sessions.find((s: any) =>
          s.status === "active" && s.id !== sessionId &&
          (s.created_at ?? 0) > (currentState?.session?.created_at ?? 0)
        );
        if (newer) {
          sessionId = newer.id;
          console.error(`[web-dashboard] Auto-switched to new session: ${newer.id}`);
        }
      } catch { /* broker down */ }
    }

    currentState = await fetchState(sessionId);
    broadcastState(currentState);

    // Stop if superseded
    if (gen !== pollGeneration) return;

    // Schedule next tick: slow for completed/archived, fast for active
    const nextComplete = isSessionComplete(currentState);
    const nextStatus = currentState?.session?.status;
    const delay = (nextComplete || nextStatus === "archived") ? 3000
      : nextStatus === "paused" ? 2000
      : DASHBOARD_REFRESH;
    pollTimer = setTimeout(tick, delay);
  }

  pollTimer = setTimeout(tick, DASHBOARD_REFRESH);
}

// --- Resolve session and start ---

const sessionArg = process.argv[2];
let sessionId = await resolveSessionId(sessionArg);

// --- HTML serving ---

const indexHtml = Bun.file(fileURLToPath(new URL("./index.html", import.meta.url)));

const server = Bun.serve({
  port: WEB_DASHBOARD_PORT,
  hostname: WEB_DASHBOARD_HOST,

  async fetch(req, server) {
    const url = new URL(req.url);

    // WebSocket upgrade (verify Host, Origin, and token)
    if (url.pathname === "/ws") {
      const guard = verifyDashboardRequest(req, url, DASHBOARD_TOKEN, { isWebSocket: true });
      if (!guard.ok) {
        return Response.json({ error: guard.error }, { status: guard.status });
      }
      const upgraded = server.upgrade(req);
      if (!upgraded) {
        return new Response("WebSocket upgrade failed", { status: 400 });
      }
      return undefined as any;
    }

    // All /api/* endpoints require loopback Host, same-origin/loopback Origin,
    // strict application/json Content-Type on POST/PUT, and valid dashboard token.
    if (url.pathname.startsWith("/api/")) {
      const guard = verifyDashboardRequest(req, url, DASHBOARD_TOKEN);
      if (!guard.ok) {
        return Response.json({ error: guard.error }, { status: guard.status });
      }
    }

    // API: switch session
    if (url.pathname === "/api/session" && req.method === "POST") {
      const body = await req.json() as { session_id?: string };
      if (body.session_id) {
        sessionId = body.session_id;
        userPinnedSession = true; // User explicitly chose — don't auto-switch away
        await startPolling();
        return Response.json({ ok: true, session_id: sessionId });
      }
      return Response.json({ error: "session_id required" }, { status: 400 });
    }

    // API: list sessions
    if (url.pathname === "/api/sessions" && req.method === "GET") {
      try {
        const sessions = await broker.listSessions();
        return Response.json(sessions);
      } catch {
        return Response.json([]);
      }
    }

    // API: detect available agent CLIs & default project dir for session launcher
    if (url.pathname === "/api/agents/available" && req.method === "GET") {
      const agents = await teamRunner.detectAvailableAgents();
      return Response.json({ default_project_dir: DEFAULT_PROJECT_DIR, agents });
    }

    // API: launch a new team session directly from the dashboard
    if (url.pathname === "/api/sessions/create" && req.method === "POST") {
      try {
        const body = await req.json() as LaunchSessionRequest;
        const result = await teamRunner.launchSession(body);
        sessionId = result.session_id;
        userPinnedSession = true;
        await startPolling();
        return Response.json({ ok: true, ...result }, { status: 201 });
      } catch (e) {
        return Response.json({ error: e instanceof Error ? e.message : String(e) }, { status: 400 });
      }
    }

    // API: stop a running session and archive it
    if (url.pathname === "/api/sessions/stop" && req.method === "POST") {
      try {
        const body = await req.json() as { session_id?: string };
        const targetId = body.session_id || sessionId;
        if (!targetId) return Response.json({ error: "session_id required" }, { status: 400 });
        const result = await teamRunner.stopSession(targetId);
        await startPolling();
        return Response.json({ ok: true, session_id: targetId, ...result });
      } catch (e) {
        return Response.json({ error: e instanceof Error ? e.message : String(e) }, { status: 500 });
      }
    }

    // API: send a direct or broadcast message from the dashboard user
    if (url.pathname === "/api/messages/send" && req.method === "POST") {
      try {
        const body = await req.json() as { session_id?: string; to_slot_id?: number; text?: string };
        const targetSession = body.session_id || sessionId;
        if (!targetSession) return Response.json({ error: "session_id required" }, { status: 400 });
        const result = await teamRunner.sendMessage(targetSession, body.text ?? "", {
          ...(body.to_slot_id !== undefined ? { to_slot_id: Number(body.to_slot_id) } : {}),
        });
        return Response.json({ ok: true, ...result });
      } catch (e) {
        return Response.json({ error: e instanceof Error ? e.message : String(e) }, { status: 400 });
      }
    }

    // API: guardrail adjust
    if (url.pathname === "/api/guardrail" && req.method === "POST") {
      const body = await req.json() as { session_id: string; guardrail_id: string; value: number; reason?: string };
      try {
        const result = await broker.updateGuardrail({
          session_id: body.session_id,
          guardrail_id: body.guardrail_id,
          new_value: body.value,
          reason: body.reason ?? "Adjusted via web dashboard",
          changed_by: "web-dashboard",
        });
        return Response.json(result);
      } catch (e) {
        return Response.json({ error: String(e) }, { status: 500 });
      }
    }

    // API: pause/resume session
    if (url.pathname === "/api/session/control" && req.method === "POST") {
      const body = await req.json() as { session_id: string; action: "pause" | "resume" };
      try {
        const result = await broker.updateSession({
          id: body.session_id,
          status: body.action === "pause" ? "paused" : "active",
          pause_reason: body.action === "pause" ? "Paused via web dashboard" : undefined,
          paused_at: body.action === "pause" ? Date.now() : undefined,
        });
        return Response.json(result);
      } catch (e) {
        return Response.json({ error: String(e) }, { status: 500 });
      }
    }

    // API: agent templates (list / create / update / delete)
    const templateProjectDir = currentState?.session?.project_dir ?? undefined;
    if (url.pathname === "/api/templates" && req.method === "GET") {
      return Response.json({ templates: loadAgentTemplates({ projectDir: templateProjectDir }) });
    }
    if (url.pathname === "/api/templates" && req.method === "POST") {
      try {
        const body = await req.json() as TemplateUpsertInput;
        const template = upsertAgentTemplate(body);
        return Response.json(
          { ok: true, template, templates: loadAgentTemplates({ projectDir: templateProjectDir }) },
          { status: 201 },
        );
      } catch (e) {
        return Response.json({ error: e instanceof Error ? e.message : String(e) }, { status: 400 });
      }
    }
    if (url.pathname.startsWith("/api/templates/")) {
      const id = decodeURIComponent(url.pathname.slice("/api/templates/".length));
      if (req.method === "PUT") {
        try {
          const body = await req.json() as TemplateUpsertInput;
          const template = upsertAgentTemplate({ ...body, id });
          return Response.json({
            ok: true,
            template,
            templates: loadAgentTemplates({ projectDir: templateProjectDir }),
          });
        } catch (e) {
          return Response.json({ error: e instanceof Error ? e.message : String(e) }, { status: 400 });
        }
      }
      if (req.method === "DELETE") {
        const deleted = deleteAgentTemplate(id);
        if (!deleted) {
          return Response.json({ error: `Template "${id}" not found in global store` }, { status: 404 });
        }
        return Response.json({
          ok: true,
          templates: loadAgentTemplates({ projectDir: templateProjectDir }),
        });
      }
    }

    // Serve index.html for root (still enforce loopback Host to block DNS rebinding)
    if (url.pathname === "/" || url.pathname === "/index.html") {
      if (!isAllowedLoopbackHost(req.headers.get("host"))) {
        return new Response("Forbidden host header", { status: 403 });
      }
      return new Response(indexHtml, {
        headers: { "Content-Type": "text/html; charset=utf-8" },
      });
    }

    return new Response("Not found", { status: 404 });
  },

  websocket: {
    open(ws) {
      wsClients.add(ws);
      // Send current state immediately on connect
      if (currentState) {
        ws.send(JSON.stringify({ type: "state", data: currentState }));
      }
    },
    message(ws, msg) {
      // Handle ping/pong for keepalive
      if (msg === "ping") {
        ws.send("pong");
      }
    },
    close(ws) {
      wsClients.delete(ws);
    },
  },
});

// Start polling
await startPolling();

const dashboardUrl = DASHBOARD_TOKEN
  ? `http://127.0.0.1:${WEB_DASHBOARD_PORT}/?token=${DASHBOARD_TOKEN}`
  : `http://127.0.0.1:${WEB_DASHBOARD_PORT}`;

const logUrl = (DASHBOARD_TOKEN && process.env.MULTIAGENTS_DASHBOARD_QUIET_TOKEN === "1")
  ? `http://127.0.0.1:${WEB_DASHBOARD_PORT}/ (token-protected)`
  : dashboardUrl;

console.error(`[web-dashboard] Listening on ${logUrl}`);
console.error(`[web-dashboard] Session: ${sessionId ?? "(none — waiting for session)"}`);

// Auto-open in browser (skip in test mode)
if (!process.env.MULTIAGENTS_NO_OPEN) {
  try {
    const platform = process.platform;
    const url = dashboardUrl;
    if (platform === "darwin") {
      Bun.spawn(["open", url], { stdio: ["ignore", "ignore", "ignore"] }).unref();
    } else if (platform === "linux") {
      Bun.spawn(["xdg-open", url], { stdio: ["ignore", "ignore", "ignore"] }).unref();
    } else if (platform === "win32") {
      Bun.spawn(["cmd", "/c", "start", "", url], { stdio: ["ignore", "ignore", "ignore"] }).unref();
    }
  } catch { /* non-critical */ }
}

function shutdownDashboard() {
  teamRunner.shutdownAll();
  server.stop();
  process.exit(0);
}
process.on("SIGINT", shutdownDashboard);
process.on("SIGTERM", shutdownDashboard);
