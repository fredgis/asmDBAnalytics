import { encode } from "@msgpack/msgpack";
import { describe, expect, it } from "vitest";
import { byteLength, clampToUtf8Bytes, CONTENT_LIMIT_BYTES, decodeSample } from "@/lib/decoder";

function base64(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes));
}

describe("sample decoding", () => {
  it("clamps to the byte limit without splitting a character", () => {
    const clamped = clampToUtf8Bytes(`${"a".repeat(CONTENT_LIMIT_BYTES - 1)}é`);

    expect(clamped).toBe("a".repeat(CONTENT_LIMIT_BYTES - 1));
    expect(byteLength(clamped)).toBeLessThanOrEqual(CONTENT_LIMIT_BYTES);
  });

  it("reads hex and base64 samples as UTF-8", () => {
    expect(decodeSample("hex", "68 c3 a9").preview).toBe("hé");
    expect(decodeSample("base64", base64(new TextEncoder().encode("héllo"))).preview).toBe("héllo");
    expect(() => decodeSample("hex", "abc")).toThrow(/complete byte pairs/);
  });

  it("keeps quoted commas, doubled quotes and CRLF rows in CSV", () => {
    const { preview } = decodeSample("csv", 'id,note\r\n1,"a, ""quoted"" note"');

    expect(JSON.parse(preview)).toEqual([
      ["id", "note"],
      ["1", 'a, "quoted" note'],
    ]);
  });

  it("decodes base64 MessagePack into JSON", () => {
    const { status, preview } = decodeSample("messagepack", base64(encode({ id: 7, tags: ["x"] })));

    expect(status).toBe("MessagePack");
    expect(JSON.parse(preview)).toEqual({ id: 7, tags: ["x"] });
  });
});
