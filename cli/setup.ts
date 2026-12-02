// ============================================================================
// multiagents — Setup: detect agents + install MCP globally
// ============================================================================

import { resolveBrokerPort, brokerUrl } from "../shared/broker-url.ts";
import { BrokerClient } from "../shared/broker-client.ts";
import { findExecutable, findExecutableWithFallback, resolveExecutablePath } from "../shared/executable.ts";
import * as path from "node:path";
import * as os from "node:os";

const BROKER_PORT = resolveBrokerPort();
const BROKER_URL = brokerUrl();

const LOCAL_APPDATA = process.env.LOCALAPPDATA ?? path.join(os.homedir(), "AppData", "Local");

/** Known install locations per agent type. */
const KNOWN_PATHS: Record<string, string[]> = {
  claude: [
    path.join(os.homedir(), ".local", "bin", "claude"),
    path.join(os.homedir(), ".claude", "bin", "claude"),
    "/usr/local/bin/claude",
    "/opt/homebrew/bin/claude",
  ],
  codex: [
    "/usr/local/bin/codex",
    path.join(os.homedir(), ".local", "bin", "codex"),
    path.join(os.homedir(), ".npm-global", "bin", "codex"),
    "/opt/homebrew/bin/codex",
  ],
  gemini: [
    path.join(os.homedir(), ".local", "bin", "gemini"),
    "/usr/local/bin/gemini",
    "/opt/homebrew/bin/gemini",
    path.join(os.homedir(), ".npm-global", "bin", "gemini"),
  ],
  agy: [
    path.join(os.homedir(), ".local", "bin", "agy"),
    ...(process.platform === "win32" ? [path.join(LOCAL_APPDATA, "agy", "bin", "agy")] : []),
    "/usr/local/bin/agy",
    "/opt/homebrew/bin/agy",
  ],
};

export function detectAgent(name: string): { available: boolean; version?: string; resolvedPath?: string } {
  const agentPath = findExecutableWithFallback(name, KNOWN_PATHS[name]);

  if (!agentPath) return { available: false };

  let version: string | undefined;
  try {
    const ver = Bun.spawnSync([agentPath, "--version"], { timeout: 5000 });
    if (ver.exitCode === 0) {
      version = new TextDecoder().decode(ver.stdout).trim().split(/\r?\n/)[0]?.trim() || undefined;
    }
  } catch { version = undefined; }

  return { available: true, version, resolvedPath: agentPath };
}

export async function setup(): Promise<void> {
  console.log(`
\x1b[1m\x1b[36m  multiagents setup\x1b[0m
\x1b[90m  Configure MCP + detect agents\x1b[0m
\x1b[90m  ─────────────────────────────────\x1b[0m
`);

  // 1. Detect agents
  console.log("\x1b[1mDetecting installed agents...\x1b[0m\n");
  const agents = [
    { name: "Claude Code", cmd: "claude", info: detectAgent("claude") },
    { name: "Codex CLI", cmd: "codex", info: detectAgent("codex") },
    { name: "Antigravity CLI", cmd: "agy", info: detectAgent("agy") },
    { name: "Gemini CLI (legacy)", cmd: "gemini", info: detectAgent("gemini") },
  ];

  for (const a of agents) {
    const icon = a.info.available ? "\x1b[32m✔\x1b[0m" : "\x1b[31m✗\x1b[0m";
    const ver = a.info.version ? ` \x1b[90m(${a.info.version})\x1b[0m` : "";
    console.log(`  ${icon} ${a.name}${ver}`);
  }

  const available = agents.filter(a => a.info.available);
  if (available.length === 0) {
    console.error("\n\x1b[31mNo supported agents found. Install at least one: claude, codex, or agy (Antigravity CLI).\x1b[0m");
    process.exit(1);
  }

  // 2. Install global MCP config
  console.log("\n\x1b[1mConfiguring MCP servers...\x1b[0m\n");
  const { installMcpSilent } = await import("./install-mcp.ts");
  await installMcpSilent();

  // 3. Start broker
  console.log("\n\x1b[1mStarting broker...\x1b[0m");
  const client = new BrokerClient(BROKER_URL);
  let brokerAlive = await client.isAlive();
  if (!brokerAlive) {
    const brokerBin = findBrokerBinary();
    const proc = Bun.spawn([brokerBin], { stdio: ["ignore", "ignore", "ignore"] });
    proc.unref();
    for (let i = 0; i < 30; i++) {
      if (await client.isAlive()) { brokerAlive = true; break; }
      await Bun.sleep(200);
    }
  }
  if (brokerAlive) {
    console.log(`  \x1b[32m✔\x1b[0m Broker running on ${BROKER_URL}`);
  } else {
    console.log(`  \x1b[33m!\x1b[0m Broker not started — will auto-start when agents connect`);
  }

  // 4. Done
  console.log(`
\x1b[1m\x1b[32mSetup complete!\x1b[0m

\x1b[1mUsage:\x1b[0m
  1. Restart Claude Code to load the multiagents tools.
  2. In Claude Code, ask it to use the multiagents tools.
  3. Or use the orchestrator to create a team:
     \x1b[90mmultiagents create-team --project /path/to/project\x1b[0m

\x1b[1mAvailable commands:\x1b[0m
  \x1b[90mmultiagents dashboard\x1b[0m     Live monitoring
  \x1b[90mmultiagents status\x1b[0m        Broker health + peers
  \x1b[90mmultiagents peers\x1b[0m         List connected agents
  \x1b[90mmultiagents install-mcp\x1b[0m   Reconfigure MCP if needed
`);
}

function findBrokerBinary(): string {
  const fromPath = findExecutable("multiagents-broker");
  if (fromPath) return fromPath;
  const bun = resolveExecutablePath(path.join(os.homedir(), ".bun", "bin", "multiagents-broker"));
  if (bun) return bun;
  return "multiagents-broker";
}
