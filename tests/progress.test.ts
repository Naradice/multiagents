import { describe, expect, test } from "bun:test";
import { assessHealth, getTeamStatus, formatTeamStatusForDisplay } from "../orchestrator/progress.ts";
import type { Slot } from "../shared/types.ts";

function makeSlot(overrides: Partial<Slot> & { task_state?: string } = {}): Slot {
  return {
    id: 1,
    session_id: "sess-1",
    agent_type: "claude",
    display_name: "Engineer",
    role: "Software Engineer",
    status: "disconnected",
    paused: false,
    last_connected: Date.now() - 300_000,
    last_disconnected: Date.now() - 180_000,
    context_snapshot: null,
    ...overrides,
  } as Slot;
}

describe("orchestrator/progress", () => {
  test("assessHealth marks disconnected approved/released agents as completed instead of crashed", () => {
    expect(assessHealth(makeSlot({ task_state: "approved" }))).toBe("completed");
    expect(assessHealth(makeSlot({ task_state: "released" }))).toBe("completed");
    expect(assessHealth(makeSlot({ task_state: "working" }))).toBe("crashed");
    expect(assessHealth(makeSlot({ task_state: "idle" }))).toBe("crashed");
    expect(assessHealth(makeSlot({ task_state: "working", last_connected: null as any }))).toBe("starting");
  });

  test("getTeamStatus marks session completed when all agents are approved/released", async () => {
    const fakeBroker = {
      getSession: async () => ({
        id: "sess-1",
        name: "Demo",
        status: "active",
        created_at: Date.now() - 600_000,
      }),
      listSlots: async () => [
        makeSlot({ id: 1, display_name: "Impl", task_state: "approved" }),
        makeSlot({ id: 2, display_name: "Reviewer", task_state: "released" }),
      ],
      getMessageLog: async () => [],
      getPlan: async () => null,
    } as any;

    const status = await getTeamStatus("sess-1", fakeBroker);
    expect(status.overall).toBe("completed");
    expect(status.issues).toEqual([]);
    expect(status.agents.map((a) => a.health)).toEqual(["completed", "completed"]);

    const formatted = formatTeamStatusForDisplay(status);
    expect(formatted).toContain("Status: completed");
    expect(formatted).toContain("completed");
    expect(formatted).not.toContain("crashed");
    expect(formatted).not.toContain("degraded");
  });
});
