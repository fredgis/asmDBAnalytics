import type { WorkloadClientAPI } from "@ms-fabric/workload-client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { loadLinks, saveLinkState } from "@/lib/onelake";
import type { SyncLink } from "@/types/workload";

type Part = { path: string; payload: string; payloadType: "InlineBase64" };

const itemId = "0f0e0d0c-0b0a-4909-8807-060504030201";

function part(path: string, value: unknown): Part {
  const bytes = new TextEncoder().encode(JSON.stringify(value));
  return { path, payload: btoa(String.fromCharCode(...bytes)), payloadType: "InlineBase64" };
}

function read(payload: string): unknown {
  return JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(payload), (character) => character.charCodeAt(0))));
}

function itemStore(parts: Part[]) {
  let definition = { format: "json", parts };
  const client = {
    itemCrud: {
      getItemDefinition: vi.fn(async () => ({ definition })),
      updateItemDefinition: vi.fn(async ({ payload }: { payload: { definition: typeof definition } }) => {
        definition = payload.definition;
        return {};
      }),
    },
  } as unknown as WorkloadClientAPI;
  return { client, saved: () => Object.fromEntries(definition.parts.map((entry) => [entry.path, read(entry.payload)])) };
}

beforeEach(() => {
  vi.stubGlobal("window", { location: { pathname: `/sync-hub/${itemId}`, search: "" } });
});

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("item definition storage", () => {
  it("saves links with their lineage, keeps other parts and reads them back", async () => {
    const store = itemStore([part("notes.json", { owner: "analytics" })]);
    const link: SyncLink = {
      id: "link-1",
      source: "commandes – été",
      sourceId: "db_orders",
      target: "Ventes",
      targetId: "lakehouse-1",
      prefix: "asmdb_",
      decoder: "json",
      status: "Active",
    };

    await expect(saveLinkState(store.client, [link])).resolves.toEqual([link]);

    const saved = store.saved();
    expect(saved["notes.json"]).toEqual({ owner: "analytics" });
    expect(saved["links.json"]).toEqual([link]);
    expect(saved["lineage/graph.json"]).toEqual({
      nodes: [
        { id: "db:db_orders", label: "commandes – été", kind: "database" },
        { id: "lakehouse:lakehouse-1", label: "Ventes", kind: "lakehouse" },
      ],
      edges: [{ id: "link-1", source: "db:db_orders", target: "lakehouse:lakehouse-1", status: "Active" }],
    });
    await expect(loadLinks(store.client)).resolves.toEqual([link]);
  });
});
