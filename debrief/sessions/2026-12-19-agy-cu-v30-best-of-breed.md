# Session 2026-12-19: agy-cu v3.0.0 Best-of-Breed Sweep & Adversarial Hardening

## Scope

Audited 9 open-source agent harnesses (`codex`, `gemini-cli`, `opencode`, `pi-mono`, `OpenHands`, `goose`, `hermes-agent`, `openclaw`, `dsh`) plus `AlexsJones/narsil` against `agy-cu` v2.5.3 (`e13e258`). Built Option B (full sweep) at `19eeea9`, ran an isolated adversarial review in `/private/tmp/agy-cu-v3-review-scratch`, fixed all 12 runtime-reproduced findings plus 8 static/race/lifecycle defects at `6fe5293`, reinstalled v3.0.0, and pushed `main` to `origin`.

## Shipped in v3.0.0 (`19eeea9`)

- Persistent `--osa-worker` compiled `OSAScript` cache (`OSAScriptCache.swift`) + loopback-only `ChromeCDPClient` WebSocket pool & passive console/network ring buffers + `[new]` DOM delta tagging.
- Resident `AF_UNIX` daemon (`DaemonServer.swift`, `0600`, same-UID `getpeereid`), shared `ResourceLeaseTable`, and lazy warm `SCStream` frame buffer (`CaptureEngine.swift`).
- Core 4 `--profile minimal` schema mode (`-87.0%` bytes) and concurrent `Task.detached` stdio dispatch.
- Durable append-only `SessionJournal` with WAL `in_flight_intents` (`reap`/`replay`/`export-fault`), server-side `StuckDetector` + 24h `DeadEndStore`, `EventObserver` AX count cache, and `notifications/cancelled` steering.
- Persistent parameterized `RecipeStore`, `OutputGuard` spill-to-file truncation + untrusted taint + OTLP JSONL `PhaseTimer`, tiered `PolicyRule` (`allow`/`ask`/`deny`), `DriverRegistry`, and loopback `RemoteNodeHub`.

## Adversarial Review Triage (`e13e258..19eeea9` -> `6fe5293`)

All 12 runtime-reproduced findings were independently re-verified, fixed, and covered by regression tests in `Sources/agy-cu-tests/main.swift`:

| # | Sev | Defect | Fix & Status |
|---|---|---|---|
| 1 | HIGH | `isCDPLoopbackHost` denylist reused as WS allowlist (`127.evil.com`, `0.0.0.0`, `::`, `[::ffff:127.evil.com]`) | Added `inet_pton` `isStrictLoopbackConnectHost` — Fixed & tested |
| 2 | HIGH | CDP fast path ignored `tabId`/window/tab indices & matched query-param decoys | Require nil explicit IDs, `cdpURLMatchesNeedle` outside query/fragment, fail-closed ambiguity — Fixed & tested |
| 3 | HIGH | `PolicyRule` failed open on malformed JSON, skipped trailing-dot FQDN, unwired `domain`/`riskTier`/`cu_chrome` | Fail-closed `policyLoadError`, `normalizeDomain`, `extractPolicyContext` for mutating/`cu_chrome`/`cu_system` — Fixed & tested |
| 4 | HIGH | `--osa-worker` Signal 5 crash on `timeout_sec: 1e30` (`Int(ceil)`) | `sanitizeTimeout` finite clamp `[0.1, 120.0]` — Fixed & tested (`exit 0`) |
| 5 | HIGH | `StuckDetector` discarded verdict for thrown `CUError`s | Promote 4th repeated thrown `CUError` to `STUCK_LOOP` + record dead end — Fixed & tested |
| 6 | MED | `closeTarget` / `activateCDPTab` path traversal via `targetId` | Strict `[A-Za-z0-9_-]{1,128}` validator — Fixed & tested |
| 7 | MED | CDP ring buffers leaked Bearer tokens, URL userinfo, and `#fragment` | `redactMessage` regexes + `sanitizeNetworkURL` via `URLComponents` — Fixed & tested |
| 8 | MED | `cancelRequest` flipped `session.cancelFlag` for unknown `requestId` | Guard `let task` before cancelling; updated active in-flight test — Fixed & tested |
| 9 | MED | `reapOrphanedSessions` deleted `pid=0` corrupt journals & failed closes | Skip `fold.pid <= 0`; retain journal when `closeOwnedTabsBatch` throws — Fixed & tested |
| 10 | MED | `RecipeStore` double-substitution, slug collision, symlinked parent dirs (`OutputGuard` too) | Single-pass regex, FNV-1a hash suffix, `lstat` parent checks — Fixed & tested |
| 11 | MED | `RemoteNodeHub` duplicate `node_id` leaked old FD | Evict & shutdown prior FD on re-register — Fixed & tested |
| 12 | LOW | `annotateNewElements` `|` delimiter collision & duplicate button collapse | UTF-8 length-prefixed multiset count map — Fixed & tested |

Static/race/lifecycle fixes also landed in `6fe5293`: `InFlightTaskRegistry` (`withLock`, fixes leak + Swift 6 warnings), `--node-port` empty-token fail-closed, `PersistentOSAWorker` `readBuffer` race fix, `SO_NOSIGPIPE` + 4 MB read cap + `callNode` pending cleanup, `CaptureEngine` `warmGeneration` race guard, `ChromeCDPClient.deinit` `invalidateAndCancel()`, and `Session.swift` `handleScope` lease ordering + missing `recordTabUpdated`/`recordTabPinned` calls.

## Verification

- `make test`: `457/457 passed, 0 failed` (exit `0`, zero Swift compiler warnings).
- `--osa-worker` `timeout_sec: 1e30`: `{"exit_code":0,"ok":true,"stderr":"","stdout":"42"}` (exit `0`).
- `node benchmarks/bench_v3.mjs`: `-87.0%` schema bytes (`18,246` -> `2,363`), `0.023 ms` daemon IPC p50, `8/8` concurrent reads in `64.98 ms`, `51.45 ms` 200-event journal replay, `1.58x` warm `--osa-worker` Chrome `tabs` (`166.29 ms` vs `263.17 ms`).
- `make install`: v3.0.0 installed cleanly (`--cli status` `ok: true`, `version: "3.0.0"`).
- `smoke-v24-chrome-lifecycle.py`: Flow A PASS (`0.689s`); Flow B `close_window` hit `user_viewing` due to Chrome `window_index: 1` ordering.
- Context index check: skipped (no local context-index on macOS).
