# Snyk Critical/High Remediation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Eliminate all 11 critical + 82 high Snyk findings from `anything-llm:latest` (37 unique packages across the Docker base image, `server/`, and `collector/`), with documented risk-acceptance for the handful that have no upstream fix.

**Architecture:** Three change surfaces, fixed in increasing-risk order: (1) the Docker base image (Node 18→22, one-line change, clears 15 findings), (2) direct dependency bumps in `server/package.json`, (3) transitive pins via Yarn Classic `resolutions` in `server/` and `collector/`. No-fix vulns are mitigated in code or risk-accepted in a `.snyk` policy file. Every change is verified by the existing Jest suite plus a re-scan diff against the original report.

**Tech Stack:** Yarn Classic v1 (lockfile v1; `resolutions` is the override mechanism — NOT npm `overrides`), Node.js, Jest 29, Docker (Ubuntu noble base + NodeSource), Snyk CLI.

**Spec:** `REMEDIATION_PLAN.md` (repo root) is the authoritative finding/version source. This plan operationalizes it.

**Conventions used throughout:**
- All commands run from the repo root `/home/ubuntu/anything-llm` unless stated.
- **Re-scan verification is two-tier. The Snyk CLI is NOT installed/authed in this environment, so the lockfile-assertion check (Test Plan section A "Fallback") is the PRIMARY, always-runnable verification; the `snyk` commands below are "run only if the CLI is available and authed."**
- "Re-scan (if Snyk CLI available)" = `snyk container test anything-llm:latest --severity-threshold=high` for the image, or `snyk test --severity-threshold=high` inside `server/` or `collector/` for per-manifest checks. When the CLI is absent, verify instead by asserting resolved versions in the regenerated `yarn.lock` meet the targets (shown per task).
- "Run the suite" = `yarn test` from repo root (Jest, 22 test files across `server/__tests__` and `collector/__tests__`). **This requires the bootstrap from Task 0 Step 2 (deps installed + Prisma generated) — `yarn test` errors out cold otherwise.**
- Commit after every task. Never bundle two tasks into one commit.

---

## File Structure

| File | Responsibility | Tasks |
|---|---|---|
| `docs/superpowers/plans/TEST_PLAN-snyk-remediation.md` | The verification/test plan deliverable (regression + security checks per phase) | Task 1 |
| `docker/Dockerfile` | Node base image version (lines 25, 94, 141) | Task 2 |
| `server/package.json` | Direct dep bumps + `resolutions` block | Tasks 3, 4 |
| `server/yarn.lock` | Regenerated lockfile (do not hand-edit) | Tasks 3, 4 |
| `collector/package.json` | `resolutions` block (+ possible langchain bump) | Task 5 |
| `collector/yarn.lock` | Regenerated lockfile (do not hand-edit) | Task 5 |
| `.snyk` (new, repo root) | Documented risk-acceptance for no-fix vulns | Task 6 |
| `.github/workflows/*` (CI) | Snyk gate to prevent regressions | Task 7 |

---

## Task 0: Branch and baseline capture

**Files:** none (git + scratch files only)

- [ ] **Step 1: Create the working branch**

```bash
cd /home/ubuntu/anything-llm
git checkout -b sec/remediate-critical-high
```

- [ ] **Step 2: Bootstrap the workspace, then confirm the build is green before any change**

`yarn test` will error cold (node_modules absent, Prisma client not generated, some tests import Prisma). Reproduce the exact CI bootstrap from `.github/workflows/run-tests.yaml`:

```bash
yarn install --frozen-lockfile
cd server && yarn install --frozen-lockfile && cd ..
cd collector && PUPPETEER_SKIP_DOWNLOAD=true SHARP_IGNORE_GLOBAL_LIBVIPS=true yarn install --frozen-lockfile && cd ..
yarn setup:envs && yarn prisma:setup
yarn test 2>&1 | tee /tmp/baseline-tests.txt
```
Expected: installs succeed, Prisma client generates, then Jest runs the existing suites and reports the pass/fail baseline. Record the exact pass count — every later task must not drop below it. If the baseline already has failures, note them in the commit message of Task 1 so they are not mistaken for regressions.

> Every later task re-runs `yarn install` for the changed manifest (dropping `--frozen-lockfile` so the lockfile can update) and then `yarn test`; the Prisma setup from this step does not need repeating unless `server/prisma/schema.prisma` changes.

- [ ] **Step 3: Record the baseline finding counts**

```bash
grep -c 'severity--critical"' results-container.html   # CSS + cards; cards are the 2nd+ hits
grep -oE 'class="card card--vuln[^"]*severity--(critical|high)' results-container.html | sort | uniq -c
```
Expected: 11 critical + 82 high vuln cards. This is the number to drive to ~0 (minus documented Task 6 acceptances).

- [ ] **Step 4: Commit the branch point (no file changes yet)**

No commit needed — proceed to Task 1. (Branch creation is the checkpoint.)

---

## Task 1: Write the test plan (verification strategy)

This task produces the **test plan document** that every later task references for its "verify" steps. It is a deliverable, not code.

**Files:**
- Create: `docs/superpowers/plans/TEST_PLAN-snyk-remediation.md`

- [ ] **Step 1: Determine whether the Snyk CLI is available for re-scanning**

```bash
which snyk && snyk --version || echo "SNYK CLI NOT AVAILABLE"
```
Expected: either a version string, or the fallback message. This decides which verification path the test plan documents as primary.

- [ ] **Step 2: Write the test plan document**

Create `docs/superpowers/plans/TEST_PLAN-snyk-remediation.md` with exactly this content:

````markdown
# Test Plan — Snyk Critical/High Remediation

## Purpose
Verify that each remediation phase (a) clears its targeted Snyk findings and (b) introduces
no functional regression. Evidence (command output) is required before any phase is marked done.

## A. Security verification (did the findings clear?)

**Primary — Snyk CLI (if available & authed):**
- Per-manifest, during dependency work:
  `cd server && snyk test --severity-threshold=high`
  `cd collector && snyk test --severity-threshold=high`
- Whole image, after the Docker change:
  `snyk container test anything-llm:latest --severity-threshold=high`
- Pass criterion: each module listed for the phase no longer appears at critical/high, OR appears
  only in the documented `.snyk` ignore list.

**Fallback — lockfile assertion (if Snyk CLI unavailable):**
For each fixed package, assert the resolved version in the regenerated lockfile meets the target:
```bash
# example: confirm axios resolved >= 1.15.2 in server
grep -A3 '^axios@' server/yarn.lock
```
Confirm NO resolved entry remains below the target version for that package name.

## B. Regression verification (did anything break?)

**Always:**
- `yarn test` (root) — must stay at or above the Task 0 baseline pass count.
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
≥ baseline, (3) `yarn lint:ci` passes, (4) the relevant smoke test(s) pass. Paste evidence into
the task's commit message or PR comment.
````

- [ ] **Step 3: Verify the document is well-formed**

```bash
ls -l docs/superpowers/plans/TEST_PLAN-snyk-remediation.md
```
Expected: file exists and is non-empty.

- [ ] **Step 4: Commit**

```bash
git add docs/superpowers/plans/TEST_PLAN-snyk-remediation.md
git commit -m "docs: add test plan for Snyk critical/high remediation"
```

---

## Task 2: Phase 1 — bump Docker base image Node 18 → 22 (clears 15 findings)

Highest leverage, smallest diff. Clears the `node` critical + 8 highs and the bundled-npm highs
(`cross-spawn`, `glob`, `pacote`, `tar`).

**Files:**
- Modify: `docker/Dockerfile:25`, `docker/Dockerfile:94`, `docker/Dockerfile:141`

- [ ] **Step 1: Change both NodeSource apt lines (build-arm64 and build-amd64 stages)**

Replace on lines 25 and 94 (both are identical):
```
https://deb.nodesource.com/node_18.x
```
with:
```
https://deb.nodesource.com/node_22.x
```

- [ ] **Step 2: Change the frontend-build base image**

Line 141:
```
FROM --platform=$BUILDPLATFORM node:18-slim AS frontend-build
```
becomes:
```
FROM --platform=$BUILDPLATFORM node:22-slim AS frontend-build
```

- [ ] **Step 3: Confirm no other node_18 / node:18 references remain**

```bash
grep -nE 'node_18|node:18' docker/Dockerfile
```
Expected: no output (all references updated).

- [ ] **Step 4: Build the image**

```bash
docker build -f docker/Dockerfile -t anything-llm:sec-test .
```
Expected: build succeeds. Watch for native-module build failures (onnxruntime, sqlite, sharp) under the newer toolchain — if any fail, that is the risk this phase was flagged for; resolve before continuing.

- [ ] **Step 5: Verify Node version and app boot in the container**

```bash
docker run --rm anything-llm:sec-test node -v
```
Expected: `v22.x.x`. Then run the container and confirm the server + collector start with no native/ABI errors (see Test Plan section B, Node row).

- [ ] **Step 6: Re-scan to confirm the 15 findings cleared**

```bash
snyk container test anything-llm:sec-test --severity-threshold=high | grep -iE 'node|cross-spawn|glob|pacote|tar' || echo "node/global-npm findings cleared"
```
Expected: the node + bundled-npm critical/high findings are gone. (If Snyk CLI unavailable, confirm `node -v` is on a fixed line per `REMEDIATION_PLAN.md` Phase 1 — that is sufficient evidence for the base image.)

- [ ] **Step 7: Commit**

```bash
git add docker/Dockerfile
git commit -m "fix(docker): upgrade base image Node 18 -> 22 (clears node + bundled-npm CVEs)"
```

---

## Task 3: Phase 2 — server direct dependency bumps (multer, MCP SDK)

**Files:**
- Modify: `server/package.json` (`dependencies`)
- Modify: `server/yarn.lock` (regenerated, do not hand-edit)

- [ ] **Step 1: Bump the two safe direct deps**

In `server/package.json` `dependencies`:
- `"multer": "2.0.0"` → `"multer": "^2.0.1"`  (critical: Uncaught Exception + 4 highs)
- `"@modelcontextprotocol/sdk": "^1.24.3"` → `"@modelcontextprotocol/sdk": "^1.25.2"`  (2 highs)

> Do NOT touch `ip` (^2.0.1) here — it has no upstream fix and is handled in Task 6.

- [ ] **Step 2: Regenerate the lockfile**

```bash
cd server && yarn install --network-timeout 100000 && cd ..
```
Expected: install succeeds; `server/yarn.lock` updated.

- [ ] **Step 3: Confirm resolved versions meet targets**

```bash
grep -A2 '^multer@' server/yarn.lock
grep -A2 '@modelcontextprotocol/sdk@' server/yarn.lock
```
Expected: multer ≥ 2.0.1, MCP SDK ≥ 1.25.2 resolved.

- [ ] **Step 4: Run the suite + targeted smoke tests**

```bash
yarn test
yarn lint:ci
```
Expected: tests ≥ baseline, lint passes. Then run the multer (file upload) and MCP smoke tests from the Test Plan.

- [ ] **Step 5: Commit**

```bash
git add server/package.json server/yarn.lock
git commit -m "fix(server): bump multer>=2.0.1 and @modelcontextprotocol/sdk>=1.25.2"
```

---

## Task 4: Phase 3 — server transitive deps via `resolutions`

Fixes the bulk of server highs/criticals (axios is 3 of the 11 criticals). Yarn Classic applies
`resolutions` only after a fresh resolve.

**Files:**
- Modify: `server/package.json` (`resolutions`)
- Modify: `server/yarn.lock` (regenerated)

- [ ] **Step 1: Replace the `resolutions` block in `server/package.json`**

Current block:
```json
"resolutions": {
  "**/graphql-request/form-data": "3.0.4",
  "form-data": "4.0.4"
}
```
Replace with (keep the existing two entries, add the rest):
```json
"resolutions": {
  "**/graphql-request/form-data": "3.0.4",
  "form-data": "4.0.4",
  "axios": "^1.15.2",
  "convict": "^6.2.5",
  "fast-xml-parser": "^5.3.4",
  "@grpc/grpc-js": "^1.14.4",
  "fast-uri": "^3.1.2",
  "follow-redirects": "^1.16.0",
  "jws": "^4.0.1",
  "ajv": "^8.18.0",
  "tmp": "^0.2.6",
  "undici": "^6.21.1",
  "**/express/path-to-regexp": "0.1.13",
  "path-to-regexp": "^8.4.0"
}
```

> **Risk notes (verify in Step 4, do not skip):**
> - `path-to-regexp` needs **two** entries, not one. The server lock has two consumers: Express 4 requires `~0.1.12` (fix = the **0.1.13** backport) and another transitive dep requires `^8.0.0` (resolves to 8.3.0, which is still vulnerable — fix = **8.4.0**). A single blanket `"path-to-regexp": "0.1.13"` would clobber the v8 consumer and break it. The scoped `**/express/path-to-regexp` pins only Express's copy to 0.1.13 (matching the repo's existing `**/graphql-request/form-data` pattern), while the general `path-to-regexp: ^8.4.0` fixes the v8 consumer. Confirm the exact selector with `cd server && yarn why path-to-regexp` before installing.
> - `ajv`: if a dependency pins ajv v6, the v8 pin will fail to resolve — fall back to `^6.14.0`.
> - `axios` is the highest-value entry (3 criticals); the v1.15.x bump is in-major.

- [ ] **Step 2: Regenerate the lockfile**

```bash
cd server && yarn install --network-timeout 100000 && cd ..
```
Expected: install succeeds with no peer-dependency resolution errors. If `path-to-regexp` or `ajv` errors, apply the fallback in the risk note, re-run.

- [ ] **Step 3: Confirm each resolution took effect**

```bash
for p in axios convict fast-xml-parser @grpc/grpc-js fast-uri follow-redirects jws ajv tmp undici path-to-regexp; do
  echo "== $p =="; grep -A2 "^\"\?$p@" server/yarn.lock | head -4
done
```
Expected: every package resolves to a version ≥ its target (or the documented fallback). For `path-to-regexp` specifically, expect **two** resolved blocks — `0.1.13` (the `~0.1.12`/Express range) AND `≥8.4.0` (the `^8.0.0` range). If either is still below target, the scoped resolution didn't apply — recheck the selector.

- [ ] **Step 4: Run suite + smoke tests**

```bash
yarn test
yarn lint:ci
```
Expected: tests ≥ baseline, lint passes. Then run the axios (outbound HTTP) and routing (path-to-regexp) smoke tests from the Test Plan. Boot the server and confirm all routes register with no error.

- [ ] **Step 5: Re-scan the server manifest (if Snyk CLI available)**

```bash
cd server && snyk test --severity-threshold=high ; cd ..
```
Expected: no remaining critical/high except `ip`, `image-size`, `lodash-es` (deferred to Task 6). If the CLI is unavailable, the Step 3 lockfile assertions are the authoritative evidence for this task.

- [ ] **Step 6: Commit**

```bash
git add server/package.json server/yarn.lock
git commit -m "fix(server): pin patched transitive deps via resolutions (axios, convict, etc.)"
```

---

## Task 5: Phase 4 — collector transitive deps via `resolutions` (+ langchain handling)

**Files:**
- Modify: `collector/package.json` (`resolutions`, possibly `dependencies` for langchain)
- Modify: `collector/yarn.lock` (regenerated)

- [ ] **Step 1: Replace the `resolutions` block in `collector/package.json`**

Current block:
```json
"resolutions": {
  "string-width": "^4.2.3",
  "wrap-ansi": "^7.0.0"
}
```
Replace with:
```json
"resolutions": {
  "string-width": "^4.2.3",
  "wrap-ansi": "^7.0.0",
  "protobufjs": "^7.5.6",
  "@protobufjs/utf8": "^1.1.1",
  "basic-ftp": "^5.2.1",
  "@xmldom/xmldom": "^0.8.12",
  "brace-expansion": "^2.0.3",
  "langsmith": "^0.6.0",
  "minimatch": "^9.0.6",
  "nodemailer": "^7.0.11",
  "qs": "^6.14.1",
  "tar-fs": "^3.0.9",
  "underscore": "^1.13.8",
  "undici": "^7.24.0",
  "ws": "^8.17.1"
}
```

> **Why `protobufjs` is `^7.5.6` not `7.5.5`:** the critical is fixed at 7.5.5 but the 4 highs require 7.5.6. Using 7.5.6 clears all five. If `@xenova/transformers → onnxruntime-web` pins protobufjs v6, fall back to `^6.11.6` (covers the same advisories on the v6 line).

- [ ] **Step 2: Handle `@langchain/core` (critical) separately — it is NOT a simple resolution pin**

The collector currently resolves `@langchain/core` on the **0.2.x** line, and its parents
(`langchain`, `@langchain/community`) hard-constrain it to `<0.3.0`. The lowest Snyk fix is
`0.3.80`, which violates those constraints. Determine the current state:
```bash
cd collector
grep -E '"langchain"|"@langchain/community"|"@langchain/core"' package.json
yarn why @langchain/core 2>/dev/null | head -30
cd ..
```
Then choose ONE:
- **Preferred:** bump `langchain` and `@langchain/community` in `collector/package.json` `dependencies` to versions whose peer range allows a patched `@langchain/core` (≥0.3.80), then let it resolve normally. Verify with the langchain smoke test.
- **Fallback (if the bump is too disruptive now):** do NOT force a broken `0.3.80` resolution. Defer this single critical to Task 6 as a documented, time-boxed `.snyk` acceptance with a tracking issue to upgrade langchain.

Record which path was taken in the commit message.

- [ ] **Step 3: Regenerate the lockfile**

```bash
cd collector && yarn install --network-timeout 100000 && cd ..
```
Expected: install succeeds. If protobufjs errors on a v6 pin, apply the fallback from Step 1.

- [ ] **Step 4: Confirm each resolution took effect**

```bash
for p in protobufjs @protobufjs/utf8 basic-ftp @xmldom/xmldom brace-expansion langsmith minimatch nodemailer qs tar-fs underscore undici ws; do
  echo "== $p =="; grep -A2 "^\"\?$p@" collector/yarn.lock | head -4
done
```
Expected: every package resolves ≥ target.

- [ ] **Step 5: Run suite + document-ingestion smoke tests**

```bash
yarn test
yarn lint:ci
```
Expected: tests ≥ baseline, lint passes. Then run the ingestion smoke tests (FTP, XML/DOCX, archive, xlsx, embeddings) and the langchain loader test from the Test Plan — these dependencies all sit in the document pipeline.

- [ ] **Step 6: Re-scan the collector manifest (if Snyk CLI available)**

```bash
cd collector && snyk test --severity-threshold=high ; cd ..
```
Expected: no remaining critical/high except `expr-eval`, `xlsx`, `lodash` (deferred to Task 6), and `@langchain/core` if the Step 2 fallback was taken. If the CLI is unavailable, the Step 4 lockfile assertions are the authoritative evidence for this task.

- [ ] **Step 7: Commit**

```bash
git add collector/package.json collector/yarn.lock
git commit -m "fix(collector): pin patched transitive deps via resolutions (protobufjs, basic-ftp, etc.)"
```

---

## Task 6: Phase 5 — no-upstream-fix findings (mitigate or risk-accept)

These cannot be fixed by a version bump. Each needs an explicit decision with evidence.

**Files:**
- Modify: relevant source files at the call sites (per investigation below)
- Create: `.snyk` (repo root) for any risk-accepted item

- [ ] **Step 1: Locate every consumer of each no-fix package**

```bash
grep -rn "require(['\"]expr-eval" server collector | head
grep -rn "require(['\"]ip['\"]" server | head
grep -rn "image-size" server | head
grep -rn "require(['\"]xlsx" collector server | head
grep -rn "lodash" collector server | grep -iE "merge|set|setwith|template" | head
```
Expected: a list of call sites to evaluate. For transitive-only packages (no direct `require`), the risk is exposure via a parent — those go straight to risk-acceptance unless a parent upgrade removes them.

- [ ] **Step 2: Decide and act per package (per `REMEDIATION_PLAN.md` Phase 5)**

- `expr-eval` (critical ×2, prototype pollution): if a direct/controllable consumer evaluates
  untrusted input, replace with a maintained fork (`expr-eval-fork`) or remove the eval path. If
  exposure is only through langchain internals with no untrusted input reaching it, risk-accept
  with that justification.
- `ip` (high ×2, direct server dep): audit call sites; replace with `ipaddr.js` or Node `net`
  checks at the SSRF-relevant boundaries, OR guard inputs and risk-accept.
- `image-size` (high ×2, DoS): wrap calls in a size cap + timeout, or replace with `sharp`
  metadata. If transitive-only, risk-accept.
- `xlsx` / SheetJS (high): repin to the SheetJS CDN tarball per their advisory, or sandbox/limit
  spreadsheet parsing. If neither is feasible now, risk-accept with a tracking issue.
- `lodash` / `lodash-es` / `underscore` (high, ACI): the only listed fix (`4.18.1`) is not
  published on npm. Confirm no untrusted input reaches `_.merge`/`_.set`/template helpers, then
  risk-accept.

- [ ] **Step 3: Record every risk-acceptance in `.snyk`**

For each item being accepted (not code-fixed), add an ignore with a real reason and an expiry so
it resurfaces for review:
```bash
# requires snyk CLI; repeat per finding ID from the report / `snyk test` output
snyk ignore --id=<SNYK-ID> --reason="No upstream fix; <exposure assessment>; tracked in <issue>" --expiry=2026-12-15
```
If the Snyk CLI is unavailable, hand-author the `.snyk` policy file in the same format (`version`,
`ignore:` map of finding IDs → `{reason, expires}`).

- [ ] **Step 4: Verify mitigations and the policy**

```bash
yarn test
yarn lint:ci
```
Expected: tests ≥ baseline, lint passes. Run the smoke test for each code path you changed (Test Plan section B, Phase 5 row). Then re-scan; accepted items should appear as ignored, not as active critical/high.

- [ ] **Step 5: Commit**

```bash
git add .snyk server collector
git commit -m "fix(security): mitigate or risk-accept no-fix findings (expr-eval, ip, image-size, xlsx, lodash)"
```

---

## Task 7: Phase 6 — final verification and CI regression gate

**Files:**
- Create/Modify: CI workflow under `.github/workflows/`

- [ ] **Step 1: Full rebuild and whole-image re-scan**

```bash
docker build -f docker/Dockerfile -t anything-llm:sec-final .
snyk container test anything-llm:sec-final --severity-threshold=high   # if Snyk CLI available + authed
```
Expected: **0 critical / 0 high** except the documented `.snyk` acceptances from Task 6. Diff against the Task 0 baseline counts and confirm the delta. If the Snyk CLI is unavailable locally, this final whole-image confirmation is deferred to the CI gate (Step 3), which runs Snyk authed with `SNYK_TOKEN`; rely on the per-task lockfile assertions plus `node -v` until then.

- [ ] **Step 2: Full regression pass**

```bash
yarn test
yarn lint:ci
```
Expected: tests ≥ Task 0 baseline; lint passes. Run the full smoke-test matrix from the Test Plan one final time end to end.

- [ ] **Step 3: Add a Snyk CI gate so new critical/high fail the build**

**Prerequisite (out-of-band):** add a `SNYK_TOKEN` repository secret (Settings → Secrets and
variables → Actions). No existing workflow uses Snyk, so this does not exist yet — the gate fails
without it. Note this in the PR description.

Create `.github/workflows/snyk-scan.yaml`, mirroring the scaffolding of `run-tests.yaml`
(checkout → setup-node → install → step), but with Node 22 to match the new base image:
```yaml
name: Snyk dependency scan

on:
  pull_request:
    types: [opened, synchronize, reopened]
    paths:
      - "server/**"
      - "collector/**"
      - "docker/Dockerfile"

jobs:
  snyk:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout repository
        uses: actions/checkout@v4
      - name: Set up Node.js
        uses: actions/setup-node@v4
        with:
          node-version: "22"
      - name: Install Snyk CLI
        run: npm install -g snyk
      - name: Install server deps
        run: cd server && yarn install --frozen-lockfile
      - name: Install collector deps
        run: cd collector && PUPPETEER_SKIP_DOWNLOAD=true SHARP_IGNORE_GLOBAL_LIBVIPS=true yarn install --frozen-lockfile
      - name: Snyk test (server + collector, high/critical gate)
        env:
          SNYK_TOKEN: ${{ secrets.SNYK_TOKEN }}
        run: |
          cd server && snyk test --severity-threshold=high
          cd ../collector && snyk test --severity-threshold=high
```
The `.snyk` policy from Task 6 (placed at repo root) keeps the documented risk-accepted findings
from failing this gate. (`actions/checkout@v2`/`setup-node@v3` are what `run-tests.yaml` currently
uses; v4 is used here as the current standard — keep whichever version the repo standardizes on.)

- [ ] **Step 4: Verify the workflow file is valid**

```bash
ls .github/workflows/
# if actionlint is available:
actionlint .github/workflows/*.yml 2>/dev/null || echo "actionlint not installed; validate YAML manually"
```
Expected: file present and well-formed YAML.

- [ ] **Step 5: Commit and open the PR**

```bash
git add .github docs/superpowers/plans REMEDIATION_PLAN.md
git commit -m "ci: add Snyk high/critical gate; finalize remediation"
git push -u origin sec/remediate-critical-high
```
Then open a PR summarizing: findings before/after, packages changed, and the list of documented risk-acceptances with expiry dates.

---

## Self-Review (spec coverage)

- **Node base image + bundled npm (15 findings)** → Task 2. ✓
- **Server direct deps (multer, MCP SDK)** → Task 3. ✓
- **Server transitive resolutions** → Task 4. ✓
- **Collector transitive resolutions** → Task 5. ✓
- **@langchain/core 0.2.x `<0.3.0` constraint complication** → Task 5 Step 2 (explicit two-path decision). ✓
- **protobufjs 7.5.6 (not 7.5.5)** → Task 5 Step 1 with rationale. ✓
- **path-to-regexp 0.1.13 backport preferred over 8.x** → Task 4 Step 1 risk note. ✓
- **No-fix items (expr-eval, ip, image-size, xlsx, lodash family)** → Task 6. ✓
- **Verification (re-scan + Jest + smoke), CI gate** → Tasks 1 + 7. ✓
- **Requested "task to write a test plan"** → Task 1. ✓
