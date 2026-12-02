// ============================================================================
// multiagents — Detached Broker Daemon Spawner
// ============================================================================

import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

export const BROKER_SCRIPT = fileURLToPath(new URL("../broker.ts", import.meta.url));

export interface SpawnBrokerOptions {
  brokerScript?: string;
  env?: Record<string, string | undefined>;
  stdio?: "ignore" | ["ignore", "ignore", "inherit"];
}

/**
 * Spawn `broker.ts` as a detached background daemon using the running Bun
 * binary (`process.execPath`) so it survives parent exit on Windows and POSIX
 * and never depends on `bun` or `multiagents-broker` being on PATH.
 */
export function spawnBrokerDaemon(opts: SpawnBrokerOptions = {}): number | undefined {
  const script = opts.brokerScript ?? BROKER_SCRIPT;
  const stdio = process.platform === "win32" ? "ignore" : (opts.stdio ?? "ignore");
  const proc = spawn(process.execPath, [script], {
    detached: true,
    stdio,
    windowsHide: true,
    ...(opts.env ? { env: opts.env } : {}),
  });
  proc.on("error", () => { /* caller polls /health until timeout */ });
  proc.unref();
  return proc.pid;
}
