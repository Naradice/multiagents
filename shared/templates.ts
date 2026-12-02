// ============================================================================
// multiagents — Reusable Specialist Agent Templates
// ============================================================================
// Persists user-defined specialist templates in ~/.multiagents/agent-templates.json
// (with optional per-project overrides in <project>/.multiagents/agent-templates.json).
// Shared between the Web Dashboard (CRUD UI) and the Orchestrator MCP server
// (`list_agent_templates`, `create_team`, `add_agent`).
// ============================================================================

import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import type { AgentLaunchConfig, LaunchableAgentType } from "./types.ts";
import { slugify } from "./utils.ts";

export const VALID_TEMPLATE_AGENT_TYPES: readonly LaunchableAgentType[] = [
  "claude",
  "codex",
  "antigravity",
  "gemini",
] as const;

export interface AgentTemplate {
  id: string;
  name: string;
  agent_type: LaunchableAgentType;
  role: string;
  role_description: string;
  rules?: string[];
  tool_docs?: string[];
  default_file_ownership?: string[];
  tags?: string[];
  created_at?: string;
  updated_at?: string;
}

export interface ScopedAgentTemplate extends AgentTemplate {
  scope: "global" | "project";
}

export interface TemplateStoreOptions {
  projectDir?: string;
  globalPath?: string;
}

export interface TemplateUpsertInput {
  id?: string;
  name: string;
  agent_type: string;
  role: string;
  role_description: string;
  rules?: string[];
  tool_docs?: string[];
  default_file_ownership?: string[];
  tags?: string[];
}

export interface AgentConfigInput {
  template_id?: string;
  agent_type?: LaunchableAgentType;
  name?: string;
  role?: string;
  role_description?: string;
  initial_task: string;
  file_ownership?: string[];
}

export function resolveGlobalTemplatesPath(
  env: Record<string, string | undefined> = process.env,
): string {
  const custom = env.MULTIAGENTS_TEMPLATES_PATH?.trim();
  if (custom) return custom;
  const home = env.HOME || os.homedir();
  return path.join(home, ".multiagents", "agent-templates.json");
}

export function resolveProjectTemplatesPath(projectDir: string): string {
  return path.join(projectDir, ".multiagents", "agent-templates.json");
}

function cleanStringList(values: unknown): string[] | undefined {
  if (!Array.isArray(values)) return undefined;
  const cleaned = values
    .map((v) => (typeof v === "string" ? v.trim() : ""))
    .filter(Boolean);
  return cleaned.length > 0 ? cleaned : undefined;
}

function isLaunchableAgentType(value: unknown): value is LaunchableAgentType {
  return typeof value === "string" && (VALID_TEMPLATE_AGENT_TYPES as readonly string[]).includes(value);
}

function normalizeTemplate(raw: unknown): AgentTemplate | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const obj = raw as Record<string, unknown>;
  const id = typeof obj.id === "string" ? obj.id.trim() : "";
  const name = typeof obj.name === "string" ? obj.name.trim() : "";
  const role = typeof obj.role === "string" ? obj.role.trim() : "";
  const roleDescription = typeof obj.role_description === "string" ? obj.role_description.trim() : "";
  if (!id || !name || !role || !roleDescription || !isLaunchableAgentType(obj.agent_type)) {
    return null;
  }

  return {
    id,
    name,
    agent_type: obj.agent_type,
    role,
    role_description: roleDescription,
    ...(cleanStringList(obj.rules) ? { rules: cleanStringList(obj.rules) } : {}),
    ...(cleanStringList(obj.tool_docs) ? { tool_docs: cleanStringList(obj.tool_docs) } : {}),
    ...(cleanStringList(obj.default_file_ownership)
      ? { default_file_ownership: cleanStringList(obj.default_file_ownership) }
      : {}),
    ...(cleanStringList(obj.tags) ? { tags: cleanStringList(obj.tags) } : {}),
    ...(typeof obj.created_at === "string" ? { created_at: obj.created_at } : {}),
    ...(typeof obj.updated_at === "string" ? { updated_at: obj.updated_at } : {}),
  };
}

function readTemplateFile(filePath: string): AgentTemplate[] {
  if (!fs.existsSync(filePath)) return [];
  try {
    const raw = JSON.parse(fs.readFileSync(filePath, "utf-8")) as unknown;
    const list = Array.isArray(raw)
      ? raw
      : raw && typeof raw === "object" && Array.isArray((raw as { templates?: unknown }).templates)
        ? (raw as { templates: unknown[] }).templates
        : [];
    const results: AgentTemplate[] = [];
    for (const item of list) {
      const normalized = normalizeTemplate(item);
      if (normalized) results.push(normalized);
    }
    return results;
  } catch {
    return [];
  }
}

function writeTemplateFile(filePath: string, templates: AgentTemplate[]): void {
  const dir = path.dirname(filePath);
  if (dir && !fs.existsSync(dir)) {
    fs.mkdirSync(dir, { recursive: true });
  }
  const body = JSON.stringify({ version: 1, templates }, null, 2) + "\n";
  fs.writeFileSync(filePath, body, "utf-8");
}

/** Load global templates merged with optional project-local templates (project wins on matching id). */
export function loadAgentTemplates(opts: TemplateStoreOptions = {}): ScopedAgentTemplate[] {
  const globalPath = opts.globalPath ?? resolveGlobalTemplatesPath();
  const byId = new Map<string, ScopedAgentTemplate>();

  for (const tpl of readTemplateFile(globalPath)) {
    byId.set(tpl.id, { ...tpl, scope: "global" });
  }

  if (opts.projectDir) {
    const projectPath = resolveProjectTemplatesPath(opts.projectDir);
    if (path.resolve(projectPath) !== path.resolve(globalPath)) {
      for (const tpl of readTemplateFile(projectPath)) {
        byId.set(tpl.id, { ...tpl, scope: "project" });
      }
    }
  }

  return [...byId.values()];
}

export function getAgentTemplate(
  id: string,
  opts: TemplateStoreOptions = {},
): ScopedAgentTemplate | null {
  const needle = id.trim();
  if (!needle) return null;
  return loadAgentTemplates(opts).find((t) => t.id === needle) ?? null;
}

export function upsertAgentTemplate(
  input: TemplateUpsertInput,
  opts: { globalPath?: string } = {},
): AgentTemplate {
  const name = input.name?.trim() ?? "";
  const role = input.role?.trim() ?? "";
  const roleDescription = input.role_description?.trim() ?? "";
  const rawId = input.id?.trim() ? slugify(input.id.trim()) : slugify(name);

  if (!name) throw new Error("Template 'name' is required.");
  if (!rawId) throw new Error("Template 'id' could not be derived; provide an alphanumeric id or name.");
  if (!role) throw new Error("Template 'role' is required.");
  if (!roleDescription) throw new Error("Template 'role_description' is required.");
  if (!isLaunchableAgentType(input.agent_type)) {
    throw new Error(
      `Invalid agent_type "${String(input.agent_type)}". Must be one of: ${VALID_TEMPLATE_AGENT_TYPES.join(", ")}.`,
    );
  }

  const filePath = opts.globalPath ?? resolveGlobalTemplatesPath();
  const existing = readTemplateFile(filePath);
  const now = new Date().toISOString();
  const prevIdx = existing.findIndex((t) => t.id === rawId);
  const prev = prevIdx >= 0 ? existing[prevIdx] : undefined;

  const next: AgentTemplate = {
    id: rawId,
    name,
    agent_type: input.agent_type,
    role,
    role_description: roleDescription,
    ...(cleanStringList(input.rules) ? { rules: cleanStringList(input.rules) } : {}),
    ...(cleanStringList(input.tool_docs) ? { tool_docs: cleanStringList(input.tool_docs) } : {}),
    ...(cleanStringList(input.default_file_ownership)
      ? { default_file_ownership: cleanStringList(input.default_file_ownership) }
      : {}),
    ...(cleanStringList(input.tags) ? { tags: cleanStringList(input.tags) } : {}),
    created_at: prev?.created_at ?? now,
    updated_at: now,
  };

  if (prevIdx >= 0) {
    existing[prevIdx] = next;
  } else {
    existing.push(next);
  }

  writeTemplateFile(filePath, existing);
  return next;
}

export function deleteAgentTemplate(
  id: string,
  opts: { globalPath?: string } = {},
): boolean {
  const needle = id.trim();
  if (!needle) return false;
  const filePath = opts.globalPath ?? resolveGlobalTemplatesPath();
  const existing = readTemplateFile(filePath);
  const filtered = existing.filter((t) => t.id !== needle);
  if (filtered.length === existing.length) return false;
  writeTemplateFile(filePath, filtered);
  return true;
}

/** Combine a template's brief, mandatory rules, tool docs, and optional per-task additions. */
export function compileTemplateRoleDescription(
  template: AgentTemplate,
  extraRoleDescription?: string,
): string {
  const sections: string[] = [template.role_description.trim()];
  const extra = extraRoleDescription?.trim();
  if (extra && extra !== template.role_description.trim()) {
    sections.push(`TASK-SPECIFIC ROLE CONTEXT:\n${extra}`);
  }
  if (template.rules && template.rules.length > 0) {
    sections.push(
      `MANDATORY SPECIALIST RULES:\n${template.rules.map((r) => `- ${r}`).join("\n")}`,
    );
  }
  if (template.tool_docs && template.tool_docs.length > 0) {
    sections.push(
      `REQUIRED TOOL DOCS / GUIDES (read before starting work):\n${template.tool_docs.map((p) => `- ${p}`).join("\n")}`,
    );
  }
  return sections.join("\n\n");
}

/**
 * Resolve a `create_team` / `add_agent` agent entry into a full `AgentLaunchConfig`.
 * When `template_id` is omitted, validates and returns the explicit fields as-is.
 */
export function resolveAgentConfigFromTemplate(
  input: AgentConfigInput,
  opts: TemplateStoreOptions = {},
): AgentLaunchConfig {
  const initialTask = input.initial_task?.trim();
  if (!initialTask) {
    throw new Error("Agent 'initial_task' is required.");
  }

  if (!input.template_id?.trim()) {
    if (!input.agent_type || !isLaunchableAgentType(input.agent_type)) {
      throw new Error("Agent 'agent_type' is required when 'template_id' is not specified.");
    }
    if (!input.name?.trim()) throw new Error("Agent 'name' is required when 'template_id' is not specified.");
    if (!input.role?.trim()) throw new Error("Agent 'role' is required when 'template_id' is not specified.");
    if (!input.role_description?.trim()) {
      throw new Error("Agent 'role_description' is required when 'template_id' is not specified.");
    }
    return {
      agent_type: input.agent_type,
      name: input.name.trim(),
      role: input.role.trim(),
      role_description: input.role_description.trim(),
      initial_task: initialTask,
      ...(input.file_ownership ? { file_ownership: input.file_ownership } : {}),
    };
  }

  const template = getAgentTemplate(input.template_id, opts);
  if (!template) {
    throw new Error(
      `Agent template "${input.template_id}" not found. Call list_agent_templates to see available templates.`,
    );
  }

  const agentType = input.agent_type ?? template.agent_type;
  if (!isLaunchableAgentType(agentType)) {
    throw new Error(`Invalid agent_type "${String(agentType)}".`);
  }

  const ownership =
    input.file_ownership && input.file_ownership.length > 0
      ? input.file_ownership
      : template.default_file_ownership;

  return {
    agent_type: agentType,
    name: input.name?.trim() || template.name,
    role: input.role?.trim() || template.role,
    role_description: compileTemplateRoleDescription(template, input.role_description),
    initial_task: initialTask,
    ...(ownership && ownership.length > 0 ? { file_ownership: ownership } : {}),
  };
}
