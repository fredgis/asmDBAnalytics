import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { DependencyError } from "@/lib/api";
import { deleteNotebook, runNotebookNow, runOutcome } from "@/lib/fabric-notebooks";

const workspaceId = "33333333-3333-4333-8333-333333333333";
const notebookId = "55555555-5555-4555-8555-555555555555";

function respond(status: number, body?: unknown) {
  const fetchMock = vi.fn(async () => new Response(body === undefined ? null : JSON.stringify(body), { status }));
  vi.stubGlobal("fetch", fetchMock);
  return fetchMock;
}

beforeEach(() => {
  vi.spyOn(console, "error").mockImplementation(() => undefined);
});

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

describe("Fabric notebook client", () => {
  it("treats a notebook that is already gone as deleted", async () => {
    respond(404, { errorCode: "ItemNotFound", message: "The requested item was not found" });

    await expect(deleteNotebook("fabric-token", workspaceId, notebookId)).resolves.toBeUndefined();
  });

  it("still reports a delete that Fabric refuses", async () => {
    respond(403, { errorCode: "InsufficientPrivileges", message: "The caller is not authorized." });

    const error = await deleteNotebook("fabric-token", workspaceId, notebookId).catch((reason: unknown) => reason);

    expect(error).toBeInstanceOf(DependencyError);
    expect((error as DependencyError).message).toBe(
      "The caller is not authorized. Consent or Fabric permissions are missing."
    );
  });

  it("accepts the empty 202 that Run now returns", async () => {
    const fetchMock = respond(202);

    await expect(runNotebookNow("fabric-token", workspaceId, notebookId)).resolves.toEqual({});
    expect(fetchMock).toHaveBeenCalledWith(
      `https://api.fabric.microsoft.com/v1/workspaces/${workspaceId}/items/${notebookId}/jobs/RunNotebook/instances`,
      expect.objectContaining({ method: "POST" })
    );
  });

  it("maps Fabric job states to link outcomes", () => {
    const states = ["Completed", "Failed", "Cancelled", "InProgress", "NotStarted", "Deduped"];

    expect(states.map((status) => runOutcome({ status }))).toEqual([
      "succeeded",
      "failed",
      "failed",
      "running",
      "running",
      "unknown",
    ]);
  });
});
