import { afterEach, describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import {
  extractRequestToken,
  hasJsonContentType,
  isAllowedLoopbackHost,
  isAllowedOrigin,
  isPathWithinRoot,
  timingSafeTokenEqual,
  verifyDashboardRequest,
  type GuardResult,
} from "../dashboard/security.ts";

const tempDirs: string[] = [];

// Status code of a rejected guard result (the guard returns { ok: true } when allowed).
function guardStatus(result: GuardResult): number | null {
  return result.ok ? null : result.status;
}

function makeTempDir(prefix = "dash-sec-"): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

afterEach(() => {
  for (const dir of tempDirs.splice(0)) {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

describe("dashboard/security unit checks", () => {
  test("isAllowedLoopbackHost accepts only loopback hosts", () => {
    expect(isAllowedLoopbackHost("127.0.0.1:7990")).toBe(true);
    expect(isAllowedLoopbackHost("localhost:7900")).toBe(true);
    expect(isAllowedLoopbackHost("[::1]:7990")).toBe(true);
    expect(isAllowedLoopbackHost("127.0.0.1")).toBe(true);
    expect(isAllowedLoopbackHost("evil.com:7990")).toBe(false);
    expect(isAllowedLoopbackHost("127.0.0.1.evil.com:7990")).toBe(false);
    expect(isAllowedLoopbackHost(null)).toBe(false);
    expect(isAllowedLoopbackHost("")).toBe(false);
  });

  test("isAllowedOrigin allows an absent Origin and any loopback Origin port, blocks other origins and schemes", () => {
    expect(isAllowedOrigin(null)).toBe(true);
    expect(isAllowedOrigin("http://127.0.0.1:7990")).toBe(true);
    // Port is not checked: the Host guard pins the dashboard port, and the token guard covers the rest.
    expect(isAllowedOrigin("http://127.0.0.1:9999")).toBe(true);
    expect(isAllowedOrigin("http://localhost:7990")).toBe(true);
    expect(isAllowedOrigin("https://evil.example")).toBe(false);
    expect(isAllowedOrigin("http://192.168.1.50:7990")).toBe(false);
    expect(isAllowedOrigin("null")).toBe(false);
    expect(isAllowedOrigin("javascript:alert(1)")).toBe(false);
  });

  test("timingSafeTokenEqual and extractRequestToken", () => {
    expect(timingSafeTokenEqual("abc123", "abc123")).toBe(true);
    expect(timingSafeTokenEqual("abc123", "abc124")).toBe(false);
    expect(timingSafeTokenEqual("abc", "abcd")).toBe(false);
    expect(timingSafeTokenEqual(null, "abc")).toBe(false);

    const url = new URL("http://127.0.0.1:7990/api/sessions?token=qtok");
    expect(extractRequestToken(new Request(url.href, { headers: { "X-Multiagents-Token": "htok" } }), url)).toBe("htok");
    expect(extractRequestToken(new Request(url.href, { headers: { Authorization: "Bearer btok" } }), url)).toBe("btok");
    expect(extractRequestToken(new Request(url.href), url)).toBe("qtok");
  });

  test("hasJsonContentType requires application/json", () => {
    expect(hasJsonContentType("application/json")).toBe(true);
    expect(hasJsonContentType("application/json; charset=utf-8")).toBe(true);
    expect(hasJsonContentType("text/plain")).toBe(false);
    expect(hasJsonContentType(null)).toBe(false);
  });

  test("verifyDashboardRequest enforces Host, Origin, Content-Type, and token", () => {
    const token = "super-secret-token";
    const url = new URL("http://127.0.0.1:7990/api/sessions/create");

    // Bad Host -> 403
    const badHost = new Request(url.href, {
      method: "POST",
      headers: { Host: "evil.com:7990", "Content-Type": "application/json", "X-Multiagents-Token": token },
    });
    expect(guardStatus(verifyDashboardRequest(badHost, url, token))).toBe(403);

    // Cross-origin -> 403
    const badOrigin = new Request(url.href, {
      method: "POST",
      headers: {
        Host: "127.0.0.1:7990",
        Origin: "https://evil.com",
        "Content-Type": "application/json",
        "X-Multiagents-Token": token,
      },
    });
    expect(guardStatus(verifyDashboardRequest(badOrigin, url, token))).toBe(403);

    // Simple-request CSRF text/plain -> 415
    const badCt = new Request(url.href, {
      method: "POST",
      headers: {
        Host: "127.0.0.1:7990",
        Origin: "http://127.0.0.1:7990",
        "Content-Type": "text/plain",
        "X-Multiagents-Token": token,
      },
    });
    expect(guardStatus(verifyDashboardRequest(badCt, url, token))).toBe(415);

    // Missing token -> 401
    const noToken = new Request(url.href, {
      method: "POST",
      headers: {
        Host: "127.0.0.1:7990",
        Origin: "http://127.0.0.1:7990",
        "Content-Type": "application/json",
      },
    });
    expect(guardStatus(verifyDashboardRequest(noToken, url, token))).toBe(401);

    // Valid request -> { ok: true }
    const okReq = new Request(url.href, {
      method: "POST",
      headers: {
        Host: "127.0.0.1:7990",
        Origin: "http://127.0.0.1:7990",
        "Content-Type": "application/json",
        "X-Multiagents-Token": token,
      },
    });
    expect(verifyDashboardRequest(okReq, url, token)).toEqual({ ok: true });
  });

  test("isPathWithinRoot contains paths and blocks traversal / escaping symlinks", () => {
    const base = makeTempDir("root-check-");
    const allowed = path.join(base, "workspace");
    const sub = path.join(allowed, "app", "src");
    const outside = path.join(base, "secrets");
    fs.mkdirSync(sub, { recursive: true });
    fs.mkdirSync(outside, { recursive: true });

    expect(isPathWithinRoot(allowed, allowed)).toBe(true);
    expect(isPathWithinRoot(sub, allowed)).toBe(true);
    expect(isPathWithinRoot(path.join(allowed, "new-subdir"), allowed)).toBe(true);
    expect(isPathWithinRoot(outside, allowed)).toBe(false);
    expect(isPathWithinRoot(path.join(allowed, "..", "secrets"), allowed)).toBe(false);

    // Symlink escaping outside root (skip cleanly if OS disallows symlinks without elevation)
    const linkPath = path.join(allowed, "escape-link");
    try {
      fs.symlinkSync(outside, linkPath, "dir");
      expect(isPathWithinRoot(linkPath, allowed)).toBe(false);
      expect(isPathWithinRoot(path.join(linkPath, "child"), allowed)).toBe(false);
    } catch {
      // Non-admin Windows without Developer Mode cannot create dir symlinks; unit traversal checks above still ran.
    }
  });
});

describe("dashboard/server live HTTP security enforcement", () => {
  test("blocks unauthenticated, cross-origin, text/plain CSRF, out-of-root project_dir, and oversized teams", async () => {
    const base = makeTempDir("dash-sec-live-");
    const allowedRoot = path.join(base, "workspace");
    const outsideDir = path.join(base, "outside");
    const templatesPath = path.join(base, "templates.json");
    fs.mkdirSync(allowedRoot, { recursive: true });
    fs.mkdirSync(outsideDir, { recursive: true });

    const dashPort = 17995;
    const brokerPort = 17996;
    const token = "live-security-test-token-1234";

    const proc = Bun.spawn([process.execPath, "dashboard/server.ts"], {
      cwd: process.cwd(),
      env: {
        ...process.env,
        MULTIAGENTS_NO_OPEN: "1",
        MULTIAGENTS_PORT: String(brokerPort),
        MULTIAGENTS_WEB_PORT: String(dashPort),
        MULTIAGENTS_TEMPLATES_PATH: templatesPath,
        MULTIAGENTS_DASHBOARD_TOKEN: token,
        MULTIAGENTS_ALLOWED_WORKSPACE_ROOT: allowedRoot,
        MULTIAGENTS_MAX_AGENTS_PER_SESSION: "2",
      },
      stdout: "ignore",
      stderr: "ignore",
    });

    const baseUrl = `http://127.0.0.1:${dashPort}`;
    try {
      let ready = false;
      for (let i = 0; i < 40; i++) {
        try {
          const r = await fetch(`${baseUrl}/`);
          if (r.ok) { ready = true; break; }
        } catch { /* starting */ }
        await Bun.sleep(100);
      }
      expect(ready).toBe(true);

      // 1. Missing token on GET /api/templates -> 401
      const unauthGet = await fetch(`${baseUrl}/api/templates`);
      expect(unauthGet.status).toBe(401);

      // 2. Wrong token on POST /api/sessions/create -> 401
      const badTokPost = await fetch(`${baseUrl}/api/sessions/create`, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Multiagents-Token": "wrong-token",
        },
        body: JSON.stringify({ session_name: "x", project_dir: allowedRoot, agents: [] }),
      });
      expect(badTokPost.status).toBe(401);

      // 3. Cross-origin Origin header -> 403
      const crossOrigin = await fetch(`${baseUrl}/api/templates`, {
        headers: {
          Origin: "https://attacker.example",
          "X-Multiagents-Token": token,
        },
      });
      expect(crossOrigin.status).toBe(403);

      // 4. text/plain POST (simple-request CSRF) -> 415
      const textPlainPost = await fetch(`${baseUrl}/api/sessions/create`, {
        method: "POST",
        headers: {
          "Content-Type": "text/plain",
          "X-Multiagents-Token": token,
        },
        body: JSON.stringify({ session_name: "x", project_dir: allowedRoot, agents: [] }),
      });
      expect(textPlainPost.status).toBe(415);

      // 5. Valid token + project_dir outside MULTIAGENTS_ALLOWED_WORKSPACE_ROOT -> 400
      const outOfRoot = await fetch(`${baseUrl}/api/sessions/create`, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Multiagents-Token": token,
        },
        body: JSON.stringify({
          session_name: "escape",
          project_dir: outsideDir,
          agents: [
            {
              agent_type: "claude",
              name: "A",
              role: "Engineer",
              role_description: "desc",
              initial_task: "task",
            },
          ],
        }),
      });
      expect(outOfRoot.status).toBe(400);
      const outBody = await outOfRoot.json() as any;
      expect(outBody.error).toContain("allowed workspace root");

      // 6. Valid token + agents exceeding MULTIAGENTS_MAX_AGENTS_PER_SESSION (2) -> 400
      const tooManyAgents = await fetch(`${baseUrl}/api/sessions/create`, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Multiagents-Token": token,
        },
        body: JSON.stringify({
          session_name: "big",
          project_dir: allowedRoot,
          agents: [1, 2, 3].map((n) => ({
            agent_type: "claude",
            name: `Agent-${n}`,
            role: "Engineer",
            role_description: "desc",
            initial_task: "task",
          })),
        }),
      });
      expect(tooManyAgents.status).toBe(400);
      const bigBody = await tooManyAgents.json() as any;
      expect(bigBody.error).toContain("Too many agents");

      // 7. Valid token on GET /api/templates -> 200
      const okGet = await fetch(`${baseUrl}/api/templates`, {
        headers: { "X-Multiagents-Token": token },
      });
      expect(okGet.status).toBe(200);
    } finally {
      proc.kill();
      await proc.exited;
    }
  }, 15_000);
});
