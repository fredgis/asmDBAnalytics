import type { WorkloadClientAPI } from "@ms-fabric/workload-client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { createNotebook, DependencyError, fetchDatabases } from "@/lib/api";
import { getFabricToken, invalidateFabricToken } from "@/lib/auth-helper";

function respond(status: number, body: unknown) {
  const fetchMock = vi.fn(async () => new Response(JSON.stringify(body), { status }));
  vi.stubGlobal("fetch", fetchMock);
  return fetchMock;
}

async function failure(request: Promise<unknown>): Promise<DependencyError> {
  const error = await request.then(
    () => undefined,
    (reason: unknown) => reason
  );
  expect(error).toBeInstanceOf(DependencyError);
  return error as DependencyError;
}

beforeEach(() => {
  invalidateFabricToken();
  vi.spyOn(console, "error").mockImplementation(() => undefined);
});

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

describe("backend client", () => {
  it("sends the bearer token and keeps only premium databases", async () => {
    const fetchMock = respond(200, {
      databases: [
        { id: "db_orders", tier: "premium" },
        { id: "db_toy", tier: "free" },
      ],
    });

    const databases = await fetchDatabases("user-token");

    expect(databases.map((database) => database.id)).toEqual(["db_orders"]);
    expect(fetchMock).toHaveBeenCalledWith(
      expect.stringMatching(/\/api\/databases$/),
      { headers: expect.objectContaining({ Authorization: "Bearer user-token" }) }
    );
  });

  it("drops the cached token after a 401 so the next call acquires a new one", async () => {
    const acquireFrontendAccessToken = vi.fn(async () => ({
      token: "fabric-token",
      expiry: new Date(Date.now() + 60 * 60 * 1000),
    }));
    const client = { auth: { acquireFrontendAccessToken } } as unknown as WorkloadClientAPI;
    await getFabricToken(client);
    await getFabricToken(client);
    expect(acquireFrontendAccessToken).toHaveBeenCalledTimes(1);

    respond(401, { error: { code: "unauthorized", message: "Invalid token" } });
    expect((await failure(fetchDatabases("fabric-token"))).issue.dependency).toBe("identity");

    await getFabricToken(client);
    expect(acquireFrontendAccessToken).toHaveBeenCalledTimes(2);
  });

  it("names each invalid field from a 400", async () => {
    respond(400, {
      error: {
        code: "bad_request",
        message: "Invalid notebook request body",
        validationErrors: [
          { path: "lakehouseId", message: "Invalid UUID" },
          { path: "displayName", message: "Required" },
        ],
      },
    });

    const error = await failure(
      createNotebook("user-token", {
        workspaceId: "33333333-3333-4333-8333-333333333333",
        displayName: "",
        sourceDatabaseId: "db_orders",
        sourceDatabaseName: "orders",
        lakehouseId: "not-a-uuid",
        lakehouseName: "Sales",
      })
    );

    expect(error.issue.code).toBe("bad_request");
    expect(error.message).toBe("lakehouseId: Invalid UUID; displayName: Required");
  });

  it("attributes each failure to the dependency that caused it", async () => {
    const cases = [
      [502, "upstream_unavailable", "asmDB Cloud returned status 503", "asmdb-cloud"],
      [502, "obo_exchange_failed", "On-behalf-of exchange failed with status 400", "identity"],
      [502, "fabric_unavailable", "Fabric returned status 503", "fabric"],
      [504, "upstream_timeout", "Upstream request timed out", "backend"],
    ] as const;

    for (const [status, code, message, dependency] of cases) {
      respond(status, { error: { code, message } });
      expect((await failure(fetchDatabases("user-token"))).issue.dependency).toBe(dependency);
    }

    vi.stubGlobal("fetch", vi.fn(async () => Promise.reject(new TypeError("Failed to fetch"))));
    const unreachable = await failure(fetchDatabases("user-token"));
    expect(unreachable.issue.dependency).toBe("backend");
    expect(unreachable.message).toBe("Backend is unreachable: Failed to fetch");
  });
});
