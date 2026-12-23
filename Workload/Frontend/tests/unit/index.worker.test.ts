import type { InitParams } from "@ms-fabric/workload-client";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { initialize } from "@/index.worker";

type ActionHandler = (message: { action: string; data: unknown }) => Promise<unknown>;

const host = vi.hoisted(() => ({
  openPage: vi.fn(async () => ({})),
  handler: undefined as ActionHandler | undefined,
}));

vi.mock("@ms-fabric/workload-client", () => ({
  NotificationType: { Error: 2 },
  createWorkloadClient: () => ({
    action: {
      onAction: (handler: ActionHandler) => {
        host.handler = handler;
      },
    },
    page: { open: host.openPage },
    notification: { open: vi.fn(async () => ({})) },
  }),
}));

function act(action: string, data: unknown) {
  if (!host.handler) throw new Error("The worker registered no action handler.");
  return host.handler({ action, data });
}

beforeEach(async () => {
  vi.spyOn(console, "log").mockImplementation(() => undefined);
  host.openPage.mockClear();
  await initialize({} as InitParams);
});

describe("worker actions", () => {
  it("opens the editor of a new item with a route object", async () => {
    const created = await act("item.onCreationSuccess", {
      item: { objectId: "item-1", itemType: "Org.AsmdbAnalytical.SyncHub" },
    });

    expect(created).toEqual({ succeeded: true });
    expect(host.openPage).toHaveBeenCalledWith({
      workloadName: "Org.AsmdbAnalytical",
      route: { path: "/sync-hub/item-1" },
    });
  });

  it("points the About setting at the item's about page", async () => {
    await expect(act("getItemSettings", { item: { objectId: "item-1" } })).resolves.toEqual([
      {
        name: "about",
        displayName: "About",
        workloadSettingLocation: { workloadName: "Org.AsmdbAnalytical", route: "/sync-hub-about/item-1" },
      },
    ]);
  });
});
