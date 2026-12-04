// ============================================================================
// multiagents — Web Dashboard Security Guards
// ============================================================================
// Protects dashboard control/launch endpoints against:
//   - CSRF (Origin check + strict Content-Type: application/json)
//   - DNS Rebinding (Host header loopback allowlist)
//   - Unauthorized local callers / sandboxed sub-agents (per-launch token)
//   - Workspace path escapes (MULTIAGENTS_ALLOWED_WORKSPACE_ROOT containment)
// ============================================================================

import * as crypto from "node:crypto";
import * as fs from "node:fs";
import * as path from "node:path";

const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "::1", "[::1]"]);

export function generateDashboardToken(): string {
  return crypto.randomBytes(24).toString("hex");
}

function extractHostname(hostHeader: string): string {
  const trimmed = hostHeader.trim().toLowerCase();
  if (!trimmed) return "";
  if (trimmed.startsWith("[")) {
    const end = trimmed.indexOf("]");
    return end !== -1 ? trimmed.slice(0, end + 1) : "";
  }
  const colon = trimmed.indexOf(":");
  return colon !== -1 ? trimmed.slice(0, colon) : trimmed;
}

/** Reject non-loopback Host headers to prevent DNS rebinding attacks. */
export function isAllowedLoopbackHost(hostHeader: string | null): boolean {
  if (!hostHeader) return false;
  return LOOPBACK_HOSTS.has(extractHostname(hostHeader));
}

/** Allow absent Origin (non-browser) or loopback Origins only. */
export function isAllowedOrigin(originHeader: string | null): boolean {
  if (!originHeader) return true;
  try {
    const parsed = new URL(originHeader);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return false;
    return LOOPBACK_HOSTS.has(parsed.hostname.toLowerCase());
  } catch {
    return false;
  }
}

export function hasJsonContentType(contentType: string | null): boolean {
  if (!contentType) return false;
  return contentType.split(";")[0]!.trim().toLowerCase() === "application/json";
}

export function timingSafeTokenEqual(provided: string | null | undefined, expected: string): boolean {
  if (!provided) return false;
  const a = Buffer.from(provided, "utf-8");
  const b = Buffer.from(expected, "utf-8");
  if (a.length !== b.length) return false;
  return crypto.timingSafeEqual(a, b);
}

export function extractRequestToken(req: Request, url: URL): string | null {
  const headerToken = req.headers.get("x-multiagents-token")?.trim();
  if (headerToken) return headerToken;
  const auth = req.headers.get("authorization")?.trim();
  if (auth && auth.toLowerCase().startsWith("bearer ")) {
    return auth.slice(7).trim() || null;
  }
  const queryToken = url.searchParams.get("token")?.trim();
  return queryToken || null;
}

export type GuardResult =
  | { ok: true }
  | { ok: false; status: number; error: string };

/**
 * Validate Host, Origin, Content-Type (for JSON mutations), and token auth on
 * dashboard `/api/*` and `/ws` requests.
 */
export function verifyDashboardRequest(
  req: Request,
  url: URL,
  expectedToken: string | null,
  opts: { isWebSocket?: boolean } = {},
): GuardResult {
  if (!isAllowedLoopbackHost(req.headers.get("host"))) {
    return { ok: false, status: 403, error: "Forbidden host header" };
  }

  if (!isAllowedOrigin(req.headers.get("origin"))) {
    return { ok: false, status: 403, error: "Cross-origin request rejected" };
  }

  if (!opts.isWebSocket && (req.method === "POST" || req.method === "PUT")) {
    if (!hasJsonContentType(req.headers.get("content-type"))) {
      return { ok: false, status: 415, error: "Content-Type must be application/json" };
    }
  }

  if (expectedToken) {
    const provided = extractRequestToken(req, url);
    if (!timingSafeTokenEqual(provided, expectedToken)) {
      return { ok: false, status: 401, error: "Unauthorized: valid dashboard token required" };
    }
  }

  return { ok: true };
}

/** Resolve the deepest existing ancestor via realpath so symlinks cannot escape `allowedRoot`. */
function resolveRealWithMissingTail(targetPath: string): string {
  const abs = path.resolve(targetPath);
  const tail: string[] = [];
  let cursor = abs;

  while (true) {
    if (fs.existsSync(cursor)) {
      const realBase = fs.realpathSync(cursor);
      return tail.length > 0 ? path.join(realBase, ...tail.reverse()) : realBase;
    }
    const parent = path.dirname(cursor);
    if (parent === cursor) {
      return abs;
    }
    tail.push(path.basename(cursor));
    cursor = parent;
  }
}

/** Return true iff `targetPath` is equal to or inside `allowedRoot` (symlink-safe). */
export function isPathWithinRoot(targetPath: string, allowedRoot: string): boolean {
  if (!targetPath.trim() || !allowedRoot.trim()) return false;
  const realRoot = resolveRealWithMissingTail(allowedRoot);
  const realTarget = resolveRealWithMissingTail(targetPath);
  const rel = path.relative(realRoot, realTarget);
  if (rel === "") return true;
  return !rel.startsWith("..") && !path.isAbsolute(rel);
}
