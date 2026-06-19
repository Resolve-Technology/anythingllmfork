/* eslint-env jest */
// Regression test for the `diff` major upgrade (7.x -> 8.x) in server/.
// FilesystemManager#applyFileEdits is the real first-party consumer of
// `createTwoFilesPatch` from the `diff` package. A breaking change to that
// API (signature or unified-diff output) would surface here.
const fs = require("fs");
const os = require("os");
const path = require("path");
const FilesystemManager = require("../../../../../../utils/agents/aibitat/plugins/filesystem/lib");

describe("FilesystemManager.applyFileEdits (diff integration)", () => {
  let dir;
  let tmpFile;

  beforeEach(() => {
    dir = fs.mkdtempSync(path.join(os.tmpdir(), "fsmgr-"));
    tmpFile = path.join(dir, "sample.txt");
    fs.writeFileSync(tmpFile, "line one\nline two\nline three\n", "utf-8");
  });

  afterEach(() => {
    try {
      fs.rmSync(dir, { recursive: true, force: true });
    } catch {
      /* ignore cleanup errors */
    }
  });

  test("dryRun returns a unified diff and does not modify the file", async () => {
    const diff = await FilesystemManager.applyFileEdits(
      tmpFile,
      [{ oldText: "line two", newText: "LINE TWO!" }],
      true
    );

    // Markers emitted by `diff`'s createTwoFilesPatch unified output.
    expect(diff).toContain("@@");
    expect(diff).toContain("-line two");
    expect(diff).toContain("+LINE TWO!");
    expect(diff).toContain("```diff");

    // dryRun must leave the original content intact.
    expect(fs.readFileSync(tmpFile, "utf-8")).toContain("line two");
  });

  test("non-dryRun applies the edit and the diff reflects the change", async () => {
    const diff = await FilesystemManager.applyFileEdits(
      tmpFile,
      [{ oldText: "line three", newText: "line 3" }],
      false
    );

    expect(diff).toContain("+line 3");
    expect(diff).toContain("-line three");
    expect(fs.readFileSync(tmpFile, "utf-8")).toContain("line 3");
  });
});
