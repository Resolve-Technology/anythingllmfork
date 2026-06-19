# Residual Remediation — `results-container-high.json` (re-scan)

Re-scan of `anything-llm:latest` after the work in `REMEDIATION_PLAN.md`. OS layer is clean
(`uniqueCount: 0`). All residual high/critical findings are in the three bundled Node apps and fall
into four root-cause buckets. **Important:** the container scan ran with `policy: ignore: {}` — it did
**not** load the repo `.snyk`, so findings already formally accepted there still appear in this report.

| Surface | Unique H/C | Root cause | Action |
|---|---|---|---|
| `/app/server/package.json` | 23 | Server `resolutions` never got the entries the collector has | **Bucket A** — fixed |
| `/app/collector/package.json` | 5 | All already risk-accepted in `.snyk` (no upstream fix) | **Bucket B** — scan-config |
| `/usr/lib/node_modules` (global npm) | 3 | npm bundled with base image is slightly old | **Bucket D** — fixed |

---

## Bucket A — Server `resolutions` gap *(DONE)*
`server/yarn.lock` still resolved vulnerable copies because `server/package.json` `resolutions` lacked
these. Added (in-major / scoped per the agreed "safer backport" strategy), `yarn install` re-resolved,
verified against the **production** tree (`yarn install --production` prunes devDeps from the image):

| Package | Image was | Now (prod) | Clears | Notes |
|---|---|---|---|---|
| `protobufjs` | 6.11.4 | 7.6.4 | 1 crit + 3 high | No v6 fix for the highs → v7. `onnx-proto@^6.8.8` verified loads against v7. |
| `@protobufjs/utf8` | 1.1.0 | 1.1.1 | 1 high | |
| `qs` | 6.14.0 | 6.15.2 | 2 high | in-major |
| `tar-fs` | 2.1.1 / 3.0.6 | 2.1.4 / 3.1.2 | 2 high | scoped: `prebuild-install`→v2, `sharp`→v3 |
| `minimatch` | 3.1.2 | 3.1.5 / 5.1.9 | 2 high | fixed via `yarn upgrade` (in-range bump, no resolution) |
| `brace-expansion` | 1.1.11 | 1.1.13 | 1 high | global v1 pin; `minimatch@5` now shares 1.1.13 (1.x↔2.x API-compatible — **smoke-test archive/zip**) |

**`langsmith` (1 high, `SNYK-JS-LANGSMITH-16658749` / CVE-2026-45134) — risk-accepted in `.snyk`.**
Fix is `0.6.0`, which needs `@langchain/core@0.3.x`; forcing it under `langchain@0.1.36` would very
likely break LLM features at import time. Not exploitable here — the vulnerable path is
`client.pullPrompt` of untrusted LangSmith Hub prompts by `owner/name`, and there is **no** first-party
`langsmith` / `pullPrompt` / `LANGCHAIN_TRACING` usage in server or collector (it's a transitive
telemetry client only). Accepted with expiry `2026-12-15`; the real fix lands with the langchain 0.3
migration (Bucket C).

## Bucket B — Already accepted, no upstream fix *(scan-config, no code change)*
`expr-eval ×2` (crit), `ip ×2`, `image-size ×2`, `xlsx`, `lodash`, `lodash-es`, `@langchain/core` (crit),
and `langsmith` (high) are all in `.snyk` (expiry 2026-12-15, reasons populated). They appear here only
because the container scan didn't apply the policy. To get a clean container report:

```
snyk container test anything-llm:latest --severity-threshold=high --file=docker/Dockerfile --policy-path=.snyk
```

The CI gate already runs `snyk test --severity-threshold=high` (which honors `.snyk`) in both apps.

## Bucket C — `@langchain/core` critical (CVE-2025-68665) *(tracked follow-up)*
Accepted in `.snyk` (commit `f4467b6a`). Real fix = migrating `langchain` 0.1.x/`@langchain/community`
off the `<0.3.0` line so a patched `@langchain/core` (≥0.3.80) resolves. Server is on `@langchain/core
0.1.61`, collector on 0.2.36. `langsmith@0.6.0` (accepted in `.snyk`, see Bucket A) rides along on this
same migration — it requires `@langchain/core@0.3.x`, so it clears once core moves off `<0.3.0`.

## Bucket D — Global npm in image *(DONE)*
`brace-expansion 2.0.2`, `pacote 20.0.1`, `picomatch 4.0.3` ship with the npm bundled in NodeSource
`node_22`. Added `npm install -g npm@latest` after the `nodejs` install in both build stages of
`docker/Dockerfile` (pulls `pacote ≥21.5.1`, `picomatch ≥4.0.4`, `brace-expansion ≥2.0.3`).

---

## Verify (must run in Docker/CI — not reproducible in this workspace)
1. Rebuild the image, then
   `snyk container test anything-llm:latest --severity-threshold=high --policy-path=.snyk`.
   Target: **0 critical / 0 high** except the documented Bucket B/C acceptances.
2. Smoke-test the protobufjs-sensitive and archive paths: native embedder / `@xenova/transformers`,
   gRPC vector DBs (Milvus), document ingestion (tar/xlsx/xml), and **archive/zip export**
   (`archiver`→`readdir-glob`→`minimatch@5`, now on `brace-expansion@1.1.13`).
3. Confirm `node -v` / `npm -v` in the image and that the global npm CVEs cleared.
