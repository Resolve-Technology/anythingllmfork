# Remediation Plan — Snyk Container Scan (`anything-llm:latest`)

**Source:** `results-container.html` (Snyk) — 329 total vulns / 4617 paths.
**Scope of this plan:** all **11 Critical** + **82 High** findings = **93 findings**, which
collapse to **37 unique packages** across **4 remediation surfaces** (`undici` appears on both
the server and collector surfaces, so the per-surface rows below sum to 38).

| Surface | Manifest | Findings | How it's fixed |
|---|---|---|---|
| Server deps | `server/package.json` | 43 | 3 direct bumps + `resolutions` |
| Collector deps | `collector/package.json` | 35 | `resolutions` (all transitive) |
| Base image (Node) | `docker/Dockerfile` | 9 | bump NodeSource 18 → 22 |
| Global npm in image | `/usr/lib/node_modules` | 6 | fixed by the Node bump |

**Key facts that shape the approach**
- Both apps use **Yarn Classic (v1)** (`yarn lockfile v1`) → transitive overrides go in the
  **`resolutions`** field (both manifests already use it). There are no npm `overrides`.
- **Almost everything is transitive.** The directly-flagged transitive-vs-direct split: `multer`,
  `ip`, and `@modelcontextprotocol/sdk` are direct server deps. Note also that `@langchain/core` is
  a **direct** server dependency (`server/package.json` = `0.1.61`) even though the *flagged*
  `@langchain/core` critical is on the collector (transitive) — see Phase 4 for why this matters.
- **15 of 93 findings (the entire base-image + global-npm surface) are fixed by one change:**
  upgrading the container's Node from 18.x to a supported line. Node 18 is also **EOL** (since
  Apr 2025), so this is the single highest-leverage fix.

---

## Phase 0 — Baseline & safety net (do first)
1. Reproduce the scan locally so you can measure progress:
   `snyk test --all-projects --severity-threshold=high` (or `snyk container test anything-llm:latest`).
2. Confirm the build is green before touching anything: `cd server && yarn install && yarn test`
   (and the collector). Capture current behavior of the document collector (FTP, xml, xlsx ingestion)
   and the API server — these subsystems are where the risky transitive bumps live.
3. Branch: `git checkout -b sec/remediate-critical-high`.

---

## Phase 1 — Base image: Node 18 → 22 LTS  *(fixes 15 findings, incl. 1 critical)*
**Why first:** biggest blast-radius reduction for the smallest diff, and Node 18 is EOL.

In `docker/Dockerfile`:
- Lines ~25 and ~94: change `node_18.x` → `node_22.x` in both NodeSource `deb` lines (build-arm64 and build-amd64 stages).
- Line ~141: change `FROM --platform=$BUILDPLATFORM node:18-slim AS frontend-build` → `node:22-slim`.

This clears:
- **`node`** — Race Condition (critical) + 8 highs.
- **`cross-spawn`, `glob`, `pacote`, `tar`** (6 highs) — these come from the **npm bundled with Node**
  in `/usr/lib/node_modules`; the newer Node line ships a patched npm.

**Verify:** rebuild the image, then `docker run ... node -v && npm -v`; re-run `snyk container test`
and confirm the 15 findings drop. Smoke-test the running container (Node 22 occasionally surfaces
native-module/ABI issues — watch onnxruntime, sqlite, sharp/`image-size`-adjacent native deps).

---

## Phase 2 — Server direct dependencies *(3 packages, incl. 1 critical)*
Edit `server/package.json` `dependencies`, then `yarn install` to refresh `server/yarn.lock`.

| Package | Current | Target | Severity | Notes |
|---|---|---|---|---|
| `multer` | `2.0.0` | `^2.0.1` | **critical** (Uncaught Exception) + 4 high | Same major — low risk. |
| `@modelcontextprotocol/sdk` | `^1.24.3` | `^1.25.2` | 2 high | Minor bump; check MCP integration still loads. |
| `ip` | `^2.0.1` | *(no fixed version)* | 2 high (SSRF/categorization) | See Phase 5 — needs mitigation/replacement, not a bump. |

**Verify:** `yarn test`; exercise file upload (multer) and any MCP-server connections.

---

## Phase 3 — Server transitive deps via `resolutions` *(fixes the bulk of server highs/criticals)*
Add a `resolutions` block to `server/package.json` (it already has one for `form-data`). Target the
**minimum fixed version** Snyk lists; keep within the existing major where possible to avoid breakage.

```jsonc
"resolutions": {
  // ...existing entries...
  "axios": "^1.15.2",            // 3 critical + 9 high (HTTP response splitting, proto pollution)
  "convict": "^6.2.5",          // 1 critical (prototype pollution)
  "fast-xml-parser": "^5.3.4",  // 5 high
  "@grpc/grpc-js": "^1.14.4",   // 2 high
  "fast-uri": "^3.1.2",         // 2 high
  "follow-redirects": "^1.16.0",// 1 high
  "jws": "^4.0.1",              // 1 high
  "ajv": "^8.18.0",            // 1 high  (use ^6.14.0 if a dep pins ajv v6)
  "tmp": "^0.2.6",             // 2 high
  "undici": "^6.21.1",         // 2 high
  "path-to-regexp": "0.1.13"    // 2 high — Snyk lists fixes at both 0.1.13 and 8.4.0. Express 4 bundles 0.1.x, so 0.1.13 is the low-risk in-major target. Only go to 8.4.0 if the resolved router actually needs v8 (it's a breaking major).
}
```

**Review carefully before merging:**
- `axios` — most-used HTTP client; the v1.15.x bump is in-major and should be safe, but it's the
  highest-value fix (3 of 11 criticals), so test outbound calls (LLM providers, webhooks).
- `path-to-regexp`: prefer the **0.1.13** backport (in-major for Express 4). 8.x is a breaking
  major — only use it if the resolved router genuinely requires v8.
- `lodash-es` (1 high): the in-scope HIGH (Arbitrary Code Injection) is only "fixed" in
  `4.18.1`, **which is not published on npm** (latest is 4.17.21). Treat as **no real upstream
  fix** → handle in Phase 5, don't add a bogus resolution. (Note: the separate *medium* prototype-
  pollution finding does have a real fix at `4.17.23`, but that's out of scope for this plan.)

**Verify:** `yarn install` (resolutions only take effect after a fresh resolve), `yarn test`,
re-run `snyk test` on the server.

---

## Phase 4 — Collector transitive deps via `resolutions` *(fixes 35 incl. 1 critical)*
Add to `collector/package.json` `resolutions` (it already resolves `string-width`/`wrap-ansi`).

```jsonc
"resolutions": {
  // ...existing entries...
  "@langchain/core": "^0.3.80",  // 1 critical (deserialization). ⚠ see warning below — collector is on 0.2.x with <0.3.0 parent constraints; a resolution pin likely won't work, real fix is upgrading langchain itself.
  "protobufjs": "^7.5.6",       // 1 critical + 4 high (arbitrary code injection). NOTE: critical alone is fixed at 7.5.5, but the 4 highs require 7.5.6 — use 7.5.6 to clear all. Use ^6.11.6 only if a dep pins v6.
  "basic-ftp": "^5.2.1",        // 1 critical + 4 high (CRLF injection)
  "@xmldom/xmldom": "^0.8.12",  // 5 high (0.9.9 if on the 0.9 line)
  "@protobufjs/utf8": "^1.1.1", // 1 high
  "brace-expansion": "^2.0.3",  // 1 high
  "langsmith": "^0.6.0",        // 1 high
  "minimatch": "^9.0.6",        // 3 high (use the fixed version matching the resolved major)
  "nodemailer": "^7.0.11",      // 1 high
  "qs": "^6.14.1",             // 2 high
  "tar-fs": "^3.0.9",          // 2 high (2.1.3 if a dep needs tar-fs v2)
  "underscore": "^1.13.8",      // 1 high
  "undici": "^7.24.0",         // 2 high
  "ws": "^8.17.1"              // 1 high
}
```

**Review carefully:**
- `@langchain/core` critical — ⚠ **this is not a simple resolution pin.** The collector currently
  resolves `@langchain/core` on the **0.2.x** line, and its parents (`langchain`,
  `@langchain/community`) hard-constrain it to **`<0.3.0`**. The lowest Snyk fix is `0.3.80`, which
  *violates* those peer constraints — forcing it via `resolutions` will likely break resolution or
  runtime. The realistic fix is to **upgrade `langchain` / `@langchain/community` themselves** to
  versions that depend on a patched `@langchain/core`. Also reconcile the **server's direct
  `@langchain/core@0.1.61`** (not flagged, but stale and inconsistent) in the same change.
- `protobufjs`/`@protobufjs/utf8` — comes via `@xenova/transformers → onnxruntime-web` and via
  `@zilliz/milvus2-sdk-node`/`@grpc/proto-loader`. The v7 line should satisfy both, but if onnx
  pins v6, set `protobufjs` to `^6.11.6`.
- `basic-ftp`, `@xmldom/xmldom`, `tar-fs`, `xlsx` all sit in the **document-ingestion** path —
  regression-test FTP fetch, XML/DOCX parsing, and archive extraction after the bump.
- `lodash` (1 high) and `underscore`: same caveat as `lodash-es` — Snyk's listed `lodash@4.18.1`
  is **not published**. Verify whether a real fix exists; if not, treat as Phase 5.

**Verify:** `yarn install`, run the collector, ingest sample docs of each type.

---

## Phase 5 — No-upstream-fix findings: mitigate / accept *(can't be patched by version bump)*
These have **no fixed version** (or only an unpublished one). Each needs an explicit decision —
mitigate in code, replace the dependency, or risk-accept with justification.

| Package | Severity | Vuln | Recommended action |
|---|---|---|---|
| `expr-eval` | **critical ×2** | Prototype Pollution | No fix published. Find its consumer (langchain tool/calculator path). **Replace** with a maintained fork (`expr-eval-fork`) or sandbox/avoid evaluating untrusted input. Highest priority no-fix item. |
| `ip` | high ×2 | SSRF / address mis-categorization | No fix. It's a **direct** server dep — audit usage; replace with `ipaddr.js` or Node built-in `net` checks, or guard the call sites. |
| `image-size` | high ×2 | DoS / infinite loop | No fix. Cap input size / wrap calls in a timeout, or replace with `sharp` metadata. |
| `xlsx` (SheetJS) | high | Prototype Pollution / ReDoS | npm package is unmaintained; fix is only on SheetJS's own CDN. **Repin to the SheetJS CDN tarball** per their advisory, or sandbox/limit spreadsheet parsing. |
| `lodash` / `lodash-es` / `underscore` | high | Prototype Pollution | Snyk's listed fixed versions aren't on npm. Confirm; if truly unfixed, minimize exposure (avoid `_.merge`/`_.set` on untrusted input) and risk-accept. |

For anything risk-accepted, record it in `.snyk` (`snyk ignore --id=<SNYK-ID> --reason=... --expiry=...`)
so the report stays clean and the decision is auditable.

---

## Phase 6 — Verify & lock in
1. Full rebuild of the container, then re-run the **same** scan that produced `results-container.html`
   and diff the counts — target **0 critical / 0 high** except the documented Phase-5 acceptances.
2. `yarn test` in server and collector; manual smoke test of upload, document ingestion (FTP/XML/
   xlsx/archives), LLM calls, and MCP.
3. Commit the updated `package.json` + `yarn.lock` for both apps and the `Dockerfile`.
4. **Prevent regressions:** add `snyk test --severity-threshold=high` (or `snyk monitor`) to CI so
   new criticals/highs fail the build. Schedule a recurring base-image rebuild for OS/Node CVEs.

---

## Suggested order & effort
1. **Phase 1 (Node bump)** — 15 findings, ~1 line change, highest leverage. *(S)*
2. **Phase 2 (server direct: multer)** — clears a critical fast. *(S)*
3. **Phase 3 + 4 (resolutions)** — the bulk; iterate `yarn install` + test per cluster. *(M–L, test-heavy)*
4. **Phase 5 (no-fix)** — code changes / replacements; expr-eval critical is the priority here. *(M)*
5. **Phase 6 (verify + CI gate)**. *(S)*

> ⚠ Version targets above are the **minimum fixed versions Snyk reported**. Before merging each
> `resolutions` entry, confirm the pinned version satisfies the range required by its parent
> package (a too-new major can break the build) — that's the main risk in Phases 3–4. Re-running
> the scan after each phase is the source of truth.
