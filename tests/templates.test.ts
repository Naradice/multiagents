import { afterEach, describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import {
  compileTemplateRoleDescription,
  deleteAgentTemplate,
  getAgentTemplate,
  loadAgentTemplates,
  resolveAgentConfigFromTemplate,
  upsertAgentTemplate,
} from "../shared/templates.ts";

const tempDirs: string[] = [];

function makeTempDir(prefix = "tpl-test-"): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

afterEach(() => {
  for (const dir of tempDirs.splice(0)) {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

describe("shared/templates store & compiler", () => {
  test("creates, updates, lists, merges project overrides, and deletes templates", () => {
    const dir = makeTempDir();
    const globalPath = path.join(dir, "global", "agent-templates.json");
    const projectDir = path.join(dir, "proj");

    expect(loadAgentTemplates({ globalPath })).toEqual([]);

    const created = upsertAgentTemplate(
      {
        name: "Browser QA",
        agent_type: "claude",
        role: "QA Engineer",
        role_description: "Verifies live UI via browser-cli.",
        rules: ["Do not modify production source files", "Attach screenshots to bug reports"],
        tool_docs: ["C:\\AIWS\\tools\\browser-cli\\README.md"],
        default_file_ownership: ["tests/**"],
        tags: ["qa", "browser"],
      },
      { globalPath },
    );
    expect(created.id).toBe("browser-qa");
    expect(created.created_at).toBeDefined();

    // Update preserves created_at and updates fields
    const updated = upsertAgentTemplate(
      {
        id: "browser-qa",
        name: "Browser QA Specialist",
        agent_type: "antigravity",
        role: "Web QA Engineer",
        role_description: "Updated specialist brief.",
        rules: ["Attach screenshots"],
        tags: ["qa", "ui"],
      },
      { globalPath },
    );
    expect(updated.created_at).toBe(created.created_at);
    expect(updated.agent_type).toBe("antigravity");

    // Project-local template overrides same id and adds new project-only template
    const projTplPath = path.join(projectDir, ".multiagents", "agent-templates.json");
    fs.mkdirSync(path.dirname(projTplPath), { recursive: true });
    fs.writeFileSync(
      projTplPath,
      JSON.stringify({
        version: 1,
        templates: [
          {
            id: "browser-qa",
            name: "Project Browser QA",
            agent_type: "claude",
            role: "QA Engineer",
            role_description: "Project-specific browser checks.",
          },
          {
            id: "sec-auditor",
            name: "Security Auditor",
            agent_type: "codex",
            role: "Code Reviewer",
            role_description: "Checks OWASP Top 10 and auth boundaries.",
          },
        ],
      }),
    );

    const merged = loadAgentTemplates({ globalPath, projectDir });
    expect(merged.length).toBe(2);
    expect(getAgentTemplate("browser-qa", { globalPath, projectDir })?.scope).toBe("project");
    expect(getAgentTemplate("browser-qa", { globalPath, projectDir })?.name).toBe("Project Browser QA");
    expect(getAgentTemplate("sec-auditor", { globalPath, projectDir })?.scope).toBe("project");

    expect(deleteAgentTemplate("browser-qa", { globalPath })).toBe(true);
    expect(deleteAgentTemplate("browser-qa", { globalPath })).toBe(false);
    expect(loadAgentTemplates({ globalPath })).toEqual([]);
  });

  test("compiles role_description and resolves AgentLaunchConfig from template_id with overrides", () => {
    const dir = makeTempDir();
    const globalPath = path.join(dir, "agent-templates.json");

    const tpl = upsertAgentTemplate(
      {
        id: "strict-reviewer",
        name: "Strict Reviewer",
        agent_type: "codex",
        role: "Code Reviewer",
        role_description: "Focus on edge cases and error handling.",
        rules: ["Require tests for every bugfix", "Flag silent catches"],
        tool_docs: ["docs/review-policy.md"],
        default_file_ownership: ["docs/reviews/**"],
      },
      { globalPath },
    );

    const compiled = compileTemplateRoleDescription(tpl, "Pay special attention to Windows paths.");
    expect(compiled).toContain("Focus on edge cases and error handling.");
    expect(compiled).toContain("TASK-SPECIFIC ROLE CONTEXT:\nPay special attention to Windows paths.");
    expect(compiled).toContain("MANDATORY SPECIALIST RULES:\n- Require tests for every bugfix\n- Flag silent catches");
    expect(compiled).toContain("REQUIRED TOOL DOCS / GUIDES (read before starting work):\n- docs/review-policy.md");

    const resolved = resolveAgentConfigFromTemplate(
      {
        template_id: "strict-reviewer",
        initial_task: "Audit PR #12",
        role_description: "Check Windows compat.",
      },
      { globalPath },
    );
    expect(resolved.agent_type).toBe("codex");
    expect(resolved.name).toBe("Strict Reviewer");
    expect(resolved.role).toBe("Code Reviewer");
    expect(resolved.file_ownership).toEqual(["docs/reviews/**"]);
    expect(resolved.role_description).toContain("Check Windows compat.");
    expect(resolved.role_description).toContain("Flag silent catches");

    // Explicit overrides win
    const overridden = resolveAgentConfigFromTemplate(
      {
        template_id: "strict-reviewer",
        agent_type: "claude",
        name: "Lead Auditor",
        file_ownership: ["src/**"],
        initial_task: "Audit auth module",
      },
      { globalPath },
    );
    expect(overridden.agent_type).toBe("claude");
    expect(overridden.name).toBe("Lead Auditor");
    expect(overridden.file_ownership).toEqual(["src/**"]);

    // Unknown template throws clear error
    expect(() =>
      resolveAgentConfigFromTemplate({ template_id: "nonexistent", initial_task: "test" }, { globalPath }),
    ).toThrow(/not found/i);

    // Non-template config remains backward-compatible
    const plain = resolveAgentConfigFromTemplate(
      {
        agent_type: "claude",
        name: "Eng",
        role: "Software Engineer",
        role_description: "Build feature X",
        initial_task: "Implement X",
      },
      { globalPath },
    );
    expect(plain).toEqual({
      agent_type: "claude",
      name: "Eng",
      role: "Software Engineer",
      role_description: "Build feature X",
      initial_task: "Implement X",
    });
  });
});

describe("dashboard /api/templates HTTP CRUD", () => {
  test("serves, creates, updates, and deletes templates without colliding with default ports", async () => {
    const dir = makeTempDir("dash-tpl-");
    const templatesPath = path.join(dir, "agent-templates.json");
    const dashPort = 17991;
    const brokerPort = 17992; // unused port — templates API works even when broker is offline
    const dashToken = "test-dashboard-token-templates";
    const authHeaders = { "X-Multiagents-Token": dashToken };

    const proc = Bun.spawn([process.execPath, "dashboard/server.ts"], {
      cwd: process.cwd(),
      env: {
        ...process.env,
        MULTIAGENTS_NO_OPEN: "1",
        MULTIAGENTS_PORT: String(brokerPort),
        MULTIAGENTS_WEB_PORT: String(dashPort),
        MULTIAGENTS_TEMPLATES_PATH: templatesPath,
        MULTIAGENTS_DASHBOARD_TOKEN: dashToken,
      },
      stdout: "ignore",
      stderr: "ignore",
    });

    const baseUrl = `http://127.0.0.1:${dashPort}`;
    try {
      let ready = false;
      for (let i = 0; i < 40; i++) {
        try {
          const r = await fetch(`${baseUrl}/api/templates`, { headers: authHeaders });
          if (r.ok) { ready = true; break; }
        } catch { /* starting */ }
        await Bun.sleep(100);
      }
      expect(ready).toBe(true);

      // HTML includes Templates tab, New Session modal, auth banner, and message send bar
      const html = await (await fetch(`${baseUrl}/`)).text();
      expect(html).toContain('data-tab="templates"');
      expect(html).toContain('id="panel-templates"');
      expect(html).toContain('id="btn-new-session"');
      expect(html).toContain('id="launch-modal"');
      expect(html).toContain('id="msg-send-bar"');
      expect(html).toContain('id="auth-banner"');

      // GET /api/agents/available returns default_project_dir and 4 CLI entries
      const availRes = await fetch(`${baseUrl}/api/agents/available`, { headers: authHeaders });
      expect(availRes.status).toBe(200);
      const availBody = await availRes.json() as any;
      expect(typeof availBody.default_project_dir).toBe("string");
      expect(availBody.agents.map((a: any) => a.type)).toEqual(["claude", "codex", "antigravity", "gemini"]);

      // POST /api/sessions/create validates empty agents cleanly (400)
      const badCreate = await fetch(`${baseUrl}/api/sessions/create`, {
        method: "POST",
        headers: { ...authHeaders, "Content-Type": "application/json" },
        body: JSON.stringify({ session_name: "demo", project_dir: dir, agents: [] }),
      });
      expect(badCreate.status).toBe(400);

      // POST create
      const postRes = await fetch(`${baseUrl}/api/templates`, {
        method: "POST",
        headers: { ...authHeaders, "Content-Type": "application/json" },
        body: JSON.stringify({
          name: "Python Perf",
          agent_type: "claude",
          role: "Performance Engineer",
          role_description: "Profiles Python hot paths with cProfile.",
          rules: ["Always measure before and after"],
          tags: ["python", "perf"],
        }),
      });
      expect(postRes.status).toBe(201);
      const postBody = await postRes.json() as any;
      expect(postBody.template.id).toBe("python-perf");
      expect(postBody.templates.length).toBe(1);

      // GET list
      const listBody = await (await fetch(`${baseUrl}/api/templates`, { headers: authHeaders })).json() as any;
      expect(listBody.templates.map((t: any) => t.id)).toEqual(["python-perf"]);

      // PUT update
      const putRes = await fetch(`${baseUrl}/api/templates/python-perf`, {
        method: "PUT",
        headers: { ...authHeaders, "Content-Type": "application/json" },
        body: JSON.stringify({
          name: "Python Perf Pro",
          agent_type: "codex",
          role: "Performance Engineer",
          role_description: "Profiles hot paths and benchmarks.",
        }),
      });
      expect(putRes.status).toBe(200);
      const putBody = await putRes.json() as any;
      expect(putBody.template.agent_type).toBe("codex");
      expect(putBody.template.name).toBe("Python Perf Pro");

      // DELETE
      const delRes = await fetch(`${baseUrl}/api/templates/python-perf`, { method: "DELETE", headers: authHeaders });
      expect(delRes.status).toBe(200);
      const delBody = await delRes.json() as any;
      expect(delBody.templates).toEqual([]);

      // DELETE missing -> 404
      const missingRes = await fetch(`${baseUrl}/api/templates/python-perf`, { method: "DELETE", headers: authHeaders });
      expect(missingRes.status).toBe(404);
    } finally {
      proc.kill();
      await proc.exited;
    }
  }, 15_000);
});
