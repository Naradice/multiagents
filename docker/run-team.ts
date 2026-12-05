#!/usr/bin/env bun
// In-container supervisor for one multiagents team session (profile 2).
//
// The host-side orchestrator (`multiagents-orch`) talks to the host broker, so a team that must
// run inside the sandbox is launched from inside the container instead: this process owns the
// TeamRunner (which keeps the agent drivers alive while it runs), logs every message and slot
// state change, and stops the session when every agent is approved/released (or on a STOP file,
// or after the time limit).
//
//   bun /opt/multiagents/docker/run-team.ts <spec.json> <log_dir> [--timeout-min N] [--grace-sec S]
//
// spec.json is a LaunchSessionRequest (project_dir, session_name, agents, plan, ...) plus the
// optional runner key `stop_when_all_approved` (default true). After everyone is approved the
// session keeps running for --grace-sec (default 30) so agents can finish post-approval steps
// (e.g. writing a note to /out) before their drivers are closed. Exit code: 0 when every agent
// ended approved/released, 2 when stopped by the STOP file, 3 on the time limit, 69 when the
// broker (started by the container entrypoint) is not reachable within 60 s.
// docker/sandbox.ps1 -TeamSpec runs this with `docker exec` and writes RUN.md afterwards.
import { BrokerClient } from "../shared/broker-client.ts";
import { brokerUrl } from "../shared/broker-url.ts";
import { TeamRunner } from "../orchestrator/team-runner.ts";
import { appendFileSync, existsSync, mkdirSync } from "node:fs";

const args = process.argv.slice(2);
const timeoutIdx = args.indexOf("--timeout-min");
const timeoutMin = timeoutIdx >= 0 ? Number(args.splice(timeoutIdx, 2)[1]) : 120;
const graceIdx = args.indexOf("--grace-sec");
const graceSec = graceIdx >= 0 ? Number(args.splice(graceIdx, 2)[1]) : 30;
const [specPath, logDir] = args;
if (!specPath || !logDir || !Number.isFinite(timeoutMin) || timeoutMin <= 0 || !Number.isFinite(graceSec) || graceSec < 0) {
  console.error("usage: run-team.ts <spec.json> <log_dir> [--timeout-min N] [--grace-sec S]");
  process.exit(64);
}

mkdirSync(logDir, { recursive: true });
const spec = await Bun.file(specPath).json();
const stopWhenApproved: boolean = spec.stop_when_all_approved ?? true;
delete spec.stop_when_all_approved;

const POLL_MS = Number(process.env.RUN_TEAM_POLL_MS ?? 5_000);
const ts = () => new Date().toISOString();
const append = (file: string, line: string) => appendFileSync(`${logDir}/${file}`, line + "\n");
const event = (line: string) => {
  append("events.log", `${ts()} ${line}`);
  console.log(`[run-team] ${line}`);
};

const broker = new BrokerClient(brokerUrl());
const runner = new TeamRunner(broker);

// The entrypoint starts the broker in the background; `docker compose up` returns before it listens.
const brokerDeadline = Date.now() + 60_000;
while (!(await broker.isAlive())) {
  if (Date.now() > brokerDeadline) {
    event(`BROKER_UNREACHABLE ${brokerUrl()} after 60s`);
    process.exit(69);
  }
  await Bun.sleep(1_000);
}

const res = await runner.launchSession(spec);
await Bun.write(`${logDir}/session.json`, JSON.stringify(res, null, 2));
event(`LAUNCHED ${res.session_id} ${res.agents.map((a: any) => `${a.name}=slot${a.slot_id}`).join(" ")}`);

const sid = res.session_id;
const seen = new Set<string>();
let lastSlots = "";

/** Logs new messages and slot changes; returns true when every agent is approved/released. */
async function poll(): Promise<boolean> {
  const log = await broker.getMessageLog(sid, { limit: 500 });
  for (const m of [...log].reverse() as any[]) {
    const key = String(m.id ?? `${m.sent_at}-${m.from_id}-${m.to_slot_id}`);
    if (seen.has(key)) continue;
    seen.add(key);
    append("messages.jsonl", JSON.stringify(m));
    const text = String(m.text ?? "");
    event(`MSG ${m.msg_type} ${m.from_id} -> ${m.to_slot_id ?? m.to_id} | ${text.replace(/\s+/g, " ").slice(0, 300)}`);
  }
  const slots = await broker.listSlots(sid);
  const desc = slots.map((s: any) => `${s.display_name ?? s.id}:${s.task_state}/${s.status}`).join(" ");
  if (desc !== lastSlots) {
    event(`SLOTS ${desc}`);
    lastSlots = desc;
  }
  return slots.length > 0 && slots.every((s: any) => s.task_state === "approved" || s.task_state === "released");
}

const deadline = Date.now() + timeoutMin * 60_000;
let exitCode = 0;
while (true) {
  await Bun.sleep(POLL_MS);
  try {
    const allDone = await poll();
    if (existsSync(`${logDir}/STOP`)) {
      event("STOP file found");
      exitCode = 2;
      break;
    }
    if (stopWhenApproved && allDone) {
      event(`ALL_APPROVED_OR_RELEASED (stopping in ${graceSec}s)`);
      await Bun.sleep(graceSec * 1000);
      break;
    }
  } catch (err) {
    event(`POLL_ERR ${String(err)}`);
  }
  if (Date.now() > deadline) {
    event(`TIMEOUT after ${timeoutMin} min`);
    exitCode = 3;
    break;
  }
}
await poll().catch(() => {});
const r = await runner.stopSession(sid);
event(`STOPPED ${JSON.stringify(r)}`);
process.exit(exitCode);
