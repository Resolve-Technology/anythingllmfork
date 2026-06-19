/* eslint-env jest */
// Regression test for the `officeparser` major upgrade (4.x -> 6.x) and the
// `uuid` major upgrade (9.x -> 11.x) in collector/.
//
// officeparser v6 removed `parseOfficeAsync(path) -> string` and replaced it
// with `parseOffice(path) -> AST` + `ast.toText()`. asOfficeMime is the real
// first-party consumer; this test feeds it a genuine .xlsx (built offline with
// node-xlsx, the collector's own spreadsheet dep) so a breaking change in the
// parser API or in uuid's v4 export would fail the assertions below.
const fs = require("fs");
const os = require("os");
const path = require("path");
const xlsx = require("node-xlsx");

// Mock filesystem/document side-effects so the test stays offline and does not
// touch the server documents directory. The parser itself is NOT mocked.
jest.mock("../../utils/files", () => ({
  createdDate: jest.fn(() => "2024-01-01T00:00:00.000Z"),
  trashFile: jest.fn(),
  writeToServerDocuments: jest.fn(({ data }) => ({ ...data })),
}));
jest.mock("../../utils/tokenizer", () => ({
  tokenizeString: jest.fn((str) => (str ? str.length : 0)),
}));

const asOfficeMime = require("../../processSingleFile/convert/asOfficeMime");
const { writeToServerDocuments } = require("../../utils/files");

const UUID_V4 =
  /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function buildXlsx(dir) {
  const buffer = xlsx.build([
    {
      name: "Sheet1",
      data: [
        ["ALPHA_CELL", "BETA_CELL"],
        ["gamma_value", "1234"],
      ],
    },
  ]);
  const filePath = path.join(dir, "sample.xlsx");
  fs.writeFileSync(filePath, buffer);
  return filePath;
}

describe("asOfficeMime (officeparser v6 + uuid integration)", () => {
  let dir;

  beforeEach(() => {
    jest.clearAllMocks();
    dir = fs.mkdtempSync(path.join(os.tmpdir(), "office-"));
  });

  afterEach(() => {
    try {
      fs.rmSync(dir, { recursive: true, force: true });
    } catch {
      /* ignore cleanup errors */
    }
  });

  test("extracts text from a real .xlsx and assigns a uuid v4 id", async () => {
    const filePath = buildXlsx(dir);

    const result = await asOfficeMime({
      fullFilePath: filePath,
      filename: "sample.xlsx",
      // absolutePath:true keeps asOfficeMime from trashing our temp fixture.
      options: { absolutePath: true },
      metadata: {},
    });

    expect(result.success).toBe(true);
    expect(Array.isArray(result.documents)).toBe(true);
    const doc = result.documents[0];
    expect(doc.pageContent).toContain("ALPHA_CELL");
    expect(doc.pageContent).toContain("gamma_value");
    expect(doc.id).toMatch(UUID_V4);
    expect(writeToServerDocuments).toHaveBeenCalledTimes(1);
  }, 20000);

  test("returns a failure result when the file is not a valid office document", async () => {
    const bad = path.join(dir, "broken.xlsx");
    fs.writeFileSync(bad, "this is plainly not an office document");

    const result = await asOfficeMime({
      fullFilePath: bad,
      filename: "broken.xlsx",
      options: { absolutePath: true },
      metadata: {},
    });

    expect(result.success).toBe(false);
    expect(result.documents).toEqual([]);
    expect(writeToServerDocuments).not.toHaveBeenCalled();
  }, 20000);
});
