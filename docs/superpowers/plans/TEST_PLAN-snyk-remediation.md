# Test Plan — Snyk Critical/High Remediation

## Purpose
Verify that each remediation phase (a) clears its targeted Snyk findings and (b) introduces
no functional regression. Evidence (command output) is required before any phase is marked done.

## Baseline (captured Task 0)
- Jest baseline: **191 passing**, 3 pre-existing failures — all in
  `collector/__tests__/utils/WhisperProviders/ffmpeg/index.test.js` (environmental: no `ffmpeg`
  binary on host). These 3 are NOT regressions; every phase must hold at 191 pass / only-ffmpeg-fail.
- Scan baseline: 11 critical + 82 high cards in `results-container.html`.

## A. Security verification (did the findings clear?)

**Primary — lockfile assertion (Snyk CLI is not available in this environment):**
For each fixed package, assert the resolved version in the regenerated lockfile meets the target:
```bash
# example: confirm axios resolved >= 1.15.2 in server
grep -A3 '^axios@' server/yarn.lock
```
Confirm NO resolved entry remains below the target version for that package name.

**Secondary — Snyk CLI (only if it becomes available & authed):**
- Per-manifest: `cd server && snyk test --severity-threshold=high` / `cd collector && snyk test --severity-threshold=high`
- Whole image: `snyk container test anything-llm:<tag> --severity-threshold=high`
- Pass criterion: each module listed for the phase no longer appears at critical/high, OR appears
  only in the documented `.snyk` ignore list.

## B. Regression verification (did anything break?)

**Always:**
- `yarn test` (root) — must hold at the Task 0 baseline (191 pass; only the 3 ffmpeg tests may fail).
- `yarn lint:ci` — must pass (no new lint errors from edited manifests).

**Per-surface smoke tests:**

| Phase / change | What to exercise | How |
|---|---|---|
| Node 18→22 (Docker) | container boots; native modules load | Build image; `docker run … node -v` (expect v22.x); start the app; confirm onnxruntime / sqlite / sharp load with no native/ABI errors in logs |
| `multer` >=2.0.1 | file upload | Start server; upload a document via the UI/API; confirm 200 + file processed |
| `@modelcontextprotocol/sdk` >=1.25.2 | MCP integration | Start server with an MCP server configured; confirm it connects and tools list |
| `axios` >=1.15.2 | outbound HTTP | Trigger an LLM/provider call and a webhook; confirm requests succeed |
| `path-to-regexp` | API routing | Hit a representative set of API routes; confirm no route-registration errors at boot |
| collector `protobufjs`/`@xenova` | embedding/transformers path | Run local embedding on a sample doc; confirm vectors produced |
| collector `basic-ftp`/`@xmldom/xmldom`/`tar-fs`/`xlsx` | document ingestion | Ingest one of each: FTP fetch, XML/DOCX, archive, spreadsheet; confirm parsed text |
| `@langchain/core` (collector) | langchain parsing/loaders | Ingest a doc through a langchain loader; confirm no deserialization/runtime error |
| Phase 5 mitigations (expr-eval, ip, image-size, xlsx) | the specific call sites | Per Task 6 — exercise each mitigated/replaced code path |

## C. Acceptance gate (per phase)
A phase is "done" only when: (1) section A shows its findings cleared/ignored, (2) `yarn test`
holds at baseline, (3) `yarn lint:ci` passes, (4) the relevant smoke test(s) pass. Paste evidence
into the task's commit message or PR comment.
