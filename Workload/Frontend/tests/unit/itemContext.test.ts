import { describe, expect, it } from "vitest";
import { resolveCurrentItemId } from "@/lib/itemContext";

const itemId = "0f0e0d0c-0b0a-4909-8807-060504030201";

function at(pathname: string, search = "") {
  return resolveCurrentItemId({ pathname, search } as Location);
}

describe("item id resolution", () => {
  it("prefers an item id passed as a query parameter", () => {
    expect(at("/sync-hub/other", `?itemObjectId=${itemId}`)).toMatchObject({
      itemId,
      source: "query parameter itemObjectId",
    });
  });

  it("reads the segment after the editor route, then the first GUID", () => {
    expect(at(`/sync-hub/${itemId}`)).toMatchObject({ itemId, source: "route segment after /sync-hub" });
    expect(at(`/workload/${itemId}/view`)).toMatchObject({ itemId, source: "first GUID route segment" });
  });

  it("says which route it expected when none carries an item", () => {
    const resolution = at("/");

    expect(resolution.itemId).toBeNull();
    expect(resolution.diagnostic).toContain("Expected /sync-hub/<itemId>");
  });
});
