/* eslint-env jest */
// Regression test for the `uuid` major upgrade (9.x -> 11.x) in server/.
// `sourceIdentifier` is the real first-party consumer that falls back to
// uuid.v4() when a source document has no stable identity. A breaking change
// to uuid's named `v4` export would surface here.
const { sourceIdentifier } = require("../../../utils/chats");

const UUID_V4 =
  /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

describe("sourceIdentifier (uuid v4 integration)", () => {
  test("returns a valid uuid v4 when the document lacks title/published", () => {
    const id = sourceIdentifier({});
    expect(typeof id).toBe("string");
    expect(id).toMatch(UUID_V4);
  });

  test("produces unique ids across many calls", () => {
    const ids = new Set(Array.from({ length: 50 }, () => sourceIdentifier({})));
    expect(ids.size).toBe(50);
  });

  test("uses the stable title/timestamp identifier when present (no uuid)", () => {
    const id = sourceIdentifier({ title: "doc.csv", published: "2024-01-01" });
    expect(id).toBe("title:doc.csv-timestamp:2024-01-01");
    expect(id).not.toMatch(UUID_V4);
  });
});
