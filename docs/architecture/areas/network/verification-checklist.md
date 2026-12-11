---
name: network-verification-checklist
purpose: What to verify before changing how requests are built, how a 401 is refreshed and retried, and how the offline queue sends.
read_when: You change TPPNetworkExecutor, TPPNetworkResponder, TPPNetworkQueue, URLSessionNetworkClient, or a caller that enqueues offline requests.
related: [../auth/verification-checklist.md, ../accounts/verification-checklist.md]
type: evolving
status: active
created: 2026-05-28
description: Per-area verification reference; refresh before changing this area
---


# Network area — verification checklist

`TPPNetworkExecutor` builds and sends requests for one library and owns the single-flight token refresh
(`refreshTokenAndResume`). `TPPNetworkResponder` is its session delegate: on a 401 it asks
`AuthErrorClassifier` and either retries once per URL after a refresh or hands browser auth to
`AuthCoordinator`. `TPPNetworkQueue` stores failed writes in SQLite and resends them on reconnect,
handling its own 401s and challenges for the row's library. The anchors block at the end lists the
symbols this page names.

**Owner area:** `Palace/Network/` (`TPPNetworkExecutor.swift` and its extensions, `TPPNetworkResponder.swift`, `TPPNetworkQueue.swift`, `TPPRequestExecuting.swift`, `BasicChallengeScope.swift`, `Core/URLSessionNetworkClient.swift`), plus `Palace/Packages/PalaceAuth/Sources/PalaceAuth/URLResponse+TPPAuthentication.swift` and the test stub `PalaceTests/HTTPStubURLProtocol.swift`. Two consumer-side files still call the legacy predicate and are tracked in Section 1: `Palace/MyBooks/TokenRefreshInterceptor.swift` and `Palace/MyBooks/DownloadAuthRetryHandler.swift`.

**Purpose:** the first deliverable of any non-trivial change in this area is *update this file*. Verify what's still true, add what's changed, mark what's UNKNOWN.

**Refreshing:** add a row to the refresh history at the bottom of this file.

---

## 1. Call-site map (sites in the network layer that handle 401/403, manage token refresh, or hand off to PalaceAuth)

| File | Symbol | What it does | Status |
|------|--------|-------------|--------|
| `Palace/Network/TPPNetworkResponder.swift` | `TPPNetworkResponder.urlSession(_:task:didCompleteWithError:)` | Top-of-pipeline `statusCode == 401` checks that decide whether to call `handleExpiredTokenIfNeeded`. Skipped for a task flagged by `TaskProvenance.skipsAuthRecovery`, and when the owning executor (`owner`, weak) is gone, in which case the 401 completes without a refresh. | **MIGRATED** (PR #1018). The retry budget is per URL: `canRetry(url:)` / `markRetried(url:)` against `maxRetryAttempts` (1), cleared by `clearRetry(url:)` on success, on permanent failure and in `failRetry`. `tokenRefreshAttempts` is declared and reset in `clearAllRetries` but never read. |
| `Palace/Network/TPPNetworkResponder.swift` | `handleExpiredTokenIfNeeded` (file-private function) | Resolves the request's library from `TaskProvenance.account(of:)` (falling back to the selected one), classifies with `AuthErrorClassifier` scoped to that library's `authSurfaceHosts`, and returns early on `.ok`. Browser auth (`reauthStrategy == .browser`): returns for `/patrons/me` and for a library that is no longer selected, otherwise calls `dispatchBrowserReauth` (`AuthCoordinator.refreshCredentialsIfNeeded`). Other auth: `markCredentialsStale()` and, for token or OAuth with a token URL and stored card and PIN, `TPPNetworkExecutor.refreshTokenAndResume`. | **MIGRATED** (PR #1018). See Section 4. |
| `Palace/Network/TPPNetworkExecutor+Egress.swift` | `TPPNetworkExecutor.request(for:useTokenIfAvailable:accountId:)` | Sets `assumesHTTP3Capable = false`, the client User-Agent, the library's bearer token, or a Basic header only for that library's own hosts; installs SAML cookies. Reads one `credentialSnapshot()` per request. | **STABLE.** Do not re-enable HTTP/3 (Section 7). |
| `Palace/Network/TPPNetworkExecutor.swift` | `TPPNetworkExecutor.refreshTokenAndResume(task:accountId:presentsSignInOnFailure:completion:)` | Single-flight token refresh and resume of the original `URLSessionTask` through the responder. A refused refresh marks the credentials stale and, when `presentsSignInOnFailure` (default `true`), presents the sign-in sheet through `presentSignInAfterRefusedRefresh`. A `task: nil` call that finds the slot held fails with `refreshInProgressKey` set in the error's `userInfo`. A failed refresh keeps the token request's own error under `NSUnderlyingErrorKey` (domain and code unchanged), and a refresh held during the pause after a server or network failure carries that failure the same way (`TokenRefreshCoordinator.pauseCause`); `AudiobookLoader` reads it to open a downloaded book offline. A refresh still running after `defaultTokenRefreshWatchdogSeconds` (75 s) is force-released by the watchdog. | **STABLE.** The offline queue also calls it with `task: nil` and `presentsSignInOnFailure: false`. The coordinator's silent refresh does not re-run a specific task, so this stays in the network layer. |
| `Palace/Network/TPPNetworkExecutor.swift` | `TPPNetworkExecutor.preflight` | Shared by both entry points: resolves the library, short-circuits SAML, and refreshes first when the token is near expiry (`authTokenNearExpiry`, token or OAuth with a token URL, only when `enableTokenRefresh`). | **STABLE.** |
| `Palace/Network/TPPNetworkExecutor.swift` | `TPPNetworkExecutor.executeWithoutAuthRecovery`, `TPPNetworkExecutor.performDataTask` | Sends once with no proactive refresh and flags the task with `TaskProvenance.disableAuthRecovery`, so a 401 completes as a failure. | **STABLE.** |
| `Palace/Network/TPPNetworkQueue.swift` | `NetworkQueue.addRequest`, `NetworkQueue.retryQueue`, `NetworkQueue.send`, `NetworkQueue.refreshThenResend`, `NetworkQueue.finishRefresh`, `NetworkQueue.resend`, `NetworkQueue.refundRetry`, `NetworkQueue.deleteRowIfUnchanged`, `RowChallengeResponder`, `NetworkQueue.live`, `NetworkQueue.enqueueOfflineRequest` | SQLite offline queue; `addObserverForOfflineQueue` drains on reconnect. | **Queue-owned 401.** `send` uses `dataTask(with:completionHandler:)`, which does not reach the responder's `didCompleteWithError`, so the queue handles its own 401 and sets a per-task `RowChallengeResponder`. Production builds it with `NetworkQueue.live`, called from `AppContainer._buildCachedAppContainer`. Details in Section 3. |
| `Palace/Packages/PalaceAuth/Sources/PalaceAuth/URLResponse+TPPAuthentication.swift` | `indicatesAuthenticationNeedsRefresh(with:)`, `indicatesAuthenticationNeedsRefresh(with:originalRequestURL:)`, `isSameDomain(as:)` | The legacy boolean auth predicate and the base-domain check. | **Live but fenced.** Still called by the two consumer-side sites below. |
| `Palace/Network/Core/URLSessionNetworkClient.swift` | `URLSessionNetworkClient.send` | Adapts the PalaceNetwork `NetworkClient` protocol onto the executor: builds the request with `executor.request(for:)`, picks `enableTokenRefresh` per verb (true for GET/HEAD/POST/PUT, false for PATCH and DELETE), and makes one awaited `executor.execute(_:enableTokenRefresh:accountId:)`. PATCH is pre-authorised with `TPPNetworkExecutor.bearerAuthorized(request:)`. | **STABLE.** `enableTokenRefresh: false` suppresses only the proactive refresh; see Section 7. |

**Still on the boolean predicate** (explicit PR #1018 deferral): `TokenRefreshInterceptor.handleDownloadFailureWithAuthCheck` and `DownloadAuthRetryHandler.handleAuthFailureIfApplicable` call `indicatesAuthenticationNeedsRefresh(with:originalRequestURL:)`. New code in `Palace/Network/` goes through `AuthErrorClassifier`; do not add callers of the predicate.

---

## 2. Module ownership

| Module | Owner | Public surface (what changes here is a contract break) |
|--------|-------|---------------------------------------------------------|
| `Palace/Network/` | Main target — network layer for the app | `TPPNetworkResponder` (per-URL budget, 401 routing, challenge scoping, and redirect scoping that keeps `Authorization` only for same-host same-scheme hops and the sending library's hosts, never across an https → http downgrade), `TPPNetworkExecutor` (request building, `refreshTokenAndResume`, per-library credential snapshots), `NetworkQueue` (SQLite offline queue), `TPPRequestExecuting`, `TPPUserFriendlyError` |
| `Palace/Packages/PalaceNetwork/` and `Palace/Network/Core/` | Swift package (transport); main-target adapter | `NetworkTransport` (owns the `URLSession` and `ActiveTasksStore`) and the `NetworkClient` protocol live in the package. `URLSessionNetworkClient` is in the main target; its `init` takes the executor with no default, and `AppContainer.catalogAPI` passes its container's `networkExecutor`. |
| `Palace/Packages/PalaceAuth/` | Swift package — auth boundary | `AuthErrorClassifier`, `AuthCoordinator`, `AuthOutcome`, `URLResponse+TPPAuthentication`. PalaceAuth does not import Firebase; it records through `AuthDecisionRecording`. |
| `PalaceTests/HTTPStubURLProtocol.swift` | Test infrastructure | `HTTPStubURLProtocol` and `URLSession.stubbedSession()`. The preferred stubbing seam for new tests, though many other `URLProtocol` subclasses exist under `PalaceTests/` (for example `NoNetworkURLProtocol`, `MockAnnotationsURLProtocol`, `ChaosURLProtocol`). Prefer `HTTPStubURLProtocol` over adding another. |

---

## 3. Request/response flow matrix (verify before changing routing logic)

Rows = HTTP method; columns = server response. Cell = what the network layer does at the responder/executor seam.

| Method | 2xx | 401 | 403 | 5xx | No response | Cross-domain 301/302 → 401 |
|--------|-----|-----|-----|-----|------------|---------------------------|
| GET, POST, PUT, PATCH | completion(.success) | `handleExpiredTokenIfNeeded`: classifier, then refresh-and-retry once per URL (token/OAuth) or `AuthCoordinator` (SAML/OIDC) | completion(.failure) | completion(.failure) | completion(.failure) | classifier returns `.ok`: no stale mark, no refresh |
| DELETE | completion(.success) | no refresh: `handleExpiredTokenIfNeeded` returns early for DELETE | completion(.failure) | completion(.failure) | completion(.failure) | not classified (same early return) |
| Any, sent with `executeWithoutAuthRecovery` | completion(.success) | no recovery: the `TaskProvenance` flag skips `handleExpiredTokenIfNeeded`; completion(.failure) with the 401 | completion(.failure) | completion(.failure) | completion(.failure) | same as the 401 cell |

`TPPNetworkExecutor` and `TPPNetworkResponder` never write to the queue. A request reaches it only when a caller enqueues it.

**What `NetworkQueue` enqueues.** `addRequest` stores the method its caller passes; `HTTPMethodType` has GET, POST, HEAD, PUT, DELETE, OPTIONS and CONNECT, and no PATCH.

| Path | Method | Production caller | Condition |
|------|--------|-------------------|-----------|
| `TPPAnnotations.addToOfflineQueue` → `addRequest` | POST | `TPPAnnotations.postAnnotation` with `queueOffline: true`, reached from the `postReadingPosition` overload that takes `reporting:` (which also serves `postListeningPosition`). `postBookmark` (both overloads) passes `queueOffline: false`. | `postAnnotation` enqueues when the POST failed with an `NSError` code in `NetworkQueue.StatusCodes` (timeouts, host and connection failures, not connected, roaming, call active, data not allowed, secure connection failed). In addition, `postReadingPosition` enqueues a **final** position (`reporting.isFinal`) that failed with a non-4xx response or no response, and schedules a delayed drain (`scheduleOfflineRetry`). |
| `NetworkQueue.enqueueOfflineRequest` → `addRequest` | GET | `TPPCirculationAnalytics.handleOutcome` → `addToOfflineAnalyticsQueue` (open_book and other analytics events). Shape pinned by `TPPCirculationAnalyticsRequestShapeContractTests`; the send and enqueue decision by `CirculationAnalyticsTests`. | No HTTP response and an error code in `TPPCirculationAnalytics.retryableErrorCodes` (`shouldQueueForRetry`). Rows from this path carry `NetworkQueue.skipsAuthRecoveryHeader` and are **dropped** on a 401 at replay instead of refreshing. A package `HTTPMethod` with no `HTTPMethodType` case (PATCH) is stored as GET in release builds; the check is only an `assert`. |

Notes:
- **A queued row that gets a 401 refreshes its library's token and is resent once** (rows that skip auth recovery excepted). `retry` increments the row's `retries` before the send. A 401 from a library that can refresh (`canRefreshToken`: token or OAuth with a token URL and a stored card and PIN) starts the executor's single-flight refresh for the row's library, at most once per library per drain; other libraries keep the row without calling the executor. Rows that 401 while the refresh is in flight wait for it. Outcomes, per library per drain (`finishRefresh`): **succeeded**, each waiting row is re-read and resent once with the current bearer (`resend`; a row superseded meanwhile is left for the next drain), and later 401s resend straight away; **refused or timed out**, rows are kept with the retry spent and later 401s are kept without another refresh; **slot held by another refresh** (`refreshInProgressKey`), rows are kept and their retry refunded (`refundRetry`). A refresh with no answer within `defaultRefreshTimeout` (90 s, above the executor's 75 s watchdog) counts as failed. Queue refreshes pass `presentsSignInOnFailure: false`. A delivered row is deleted only if it still holds what was sent (`deleteRowIfUnchanged`). `retryQueue` deletes rows with `retries > MaxRetriesInQueue` (5) before sending. Pinned by `NetworkQueueTokenRefreshTests`.
- **Authentication challenges on a queued request are answered for the row's library.** Challenge delegate methods are still called for completion-handler tasks (https://developer.apple.com/documentation/foundation/urlsession/1407613-datatask). Each `send` sets `RowChallengeResponder` as the task delegate, which URLSession consults before the session delegate. It answers through `TPPBasicAuth` with `userAccount(for: <row's library>)` and only from that library's hosts (`challengeHostsProvider`, `EgressHostClassifier.libraryServiceHosts`); a library with no credentials declines. Pinned by the challenge and `testLive_*` tests in `NetworkQueueTokenRefreshTests`.
- **Offline returns use a different queue.** `BookReturnService.handleRevokeError`'s `.enqueueOffline` case goes through `offlineReturnEnqueuer` / `OfflineQueueService`, not `NetworkQueue`. An `OfflineAction` records its `libraryID` (#1665); actions saved before that field existed are dropped on decode, and `OfflineQueueService.removeActions(forLibrary:)` purges one library's actions.
- **Cross-domain 401** is detected by `isSameDomain(as:)`, called from the classifier (Rule 4). The historical anti-pattern was marking Palace credentials stale on a 401 from biblioboard.com (commit 10b5ecf0a).

---

## 4. Decision boundary — network layer vs PalaceAuth

**Stays in the network layer:**

1. **Per-URL token-refresh budget** — `TPPNetworkResponder.canRetry(url:)` against `maxRetryAttempts` (1), recorded by `markRetried(url:)`. A request-layer circuit breaker; the coordinator's single flight is a bearer-layer one. Both must exist.
2. **Calling the classifier** — `handleExpiredTokenIfNeeded` constructs `AuthErrorClassifier` with the request library's hosts and routes on its outcome. The cross-domain and foreign-host decisions are the classifier's; the coordinator never sees an `.ok` outcome.
3. **Task resume after refresh** — `TPPNetworkExecutor.refreshTokenAndResume`. The responder resumes through the executor that sent the request (`owner`, bound in that executor's `init` via `bind(to:)`); with no owner, the 401 completes without a refresh (#1661).
4. **`/patrons/me` browser-auth bypass** in `handleExpiredTokenIfNeeded`. Browser auth has two surfaces (bearer and IdP cookie), and the cookie expires first; a 401 from `/patrons/me` while the bearer is good drove the credentials-stale loop fixed in the 3.0.2 hotfix (commits 8d1dacafb, 46da46fb7). Keep this bypass.
5. **HTTP/3 opt-out** in `TPPNetworkExecutor.request(for:useTokenIfAvailable:accountId:)`.
6. **Offline retry queue** — `NetworkQueue` handles its own 401 and challenges for the row's library (Section 3). It does not call `AuthErrorClassifier`.
7. **Active-task bookkeeping for cancellation** — `NetworkTransport.activeTasksStore` registers each task as it starts and removes it when it finishes, so `cancelNonEssentialTasks()` on a library switch acts on in-flight tasks only (#1660). The executor exposes `liveTaskCount`, `registeredTaskCount` and `heldTaskCount` for tests.
8. **Challenge and redirect scoping** — the responder answers Basic only for a host of the library the task was sent for. On a redirect, `redirectRequest(_:from:libraryServiceHosts:)` keeps `Authorization` for a same-host, same-scheme hop and for any host of the sending library, and strips it for any other host and for any https → http downgrade. A task with no library stamp gets no credentials; the selected library is never used as a fallback (PP-5639).

**Delegated to PalaceAuth:**

1. **Auth-error classification** — `AuthErrorClassifier.classify(response:problemDocument:body:originalRequestURL:correlationID:callSite:)` returns an `AuthOutcome` (`.ok`, `.reauthRequired`, `.forbidden`, `.serverError`, `.networkError`).
2. **Dispatch per `AuthMechanism`** — `AuthCoordinator.route`. See the auth checklist, Section 3.
3. **Single flight and cooldown** — `AuthCoordinator` (30 s after a failure). The network layer's per-URL budget is in addition to it.
4. **Telemetry** — only `AuthCoordinator` steps reach Crashlytics; the responder's classifier has no recorder (Section 5).

A new `if statusCode == 401` branch in `Palace/Network/` is a decision that belongs in `AuthErrorClassifier`. The network layer routes; it does not classify.

---

## 5. Telemetry surface points (network layer)

| Surface point | Symbol | Log / event | What it tells you |
|---------------|--------|-------------|-------------------|
| Classifier `.ok` short-circuit | `handleExpiredTokenIfNeeded` | `Log.info — 401 from cross-domain redirect or non-401 outcome (<outcome>) — not marking credentials stale` | Cross-domain or foreign-host 401 detected |
| `/patrons/me` bypass | `handleExpiredTokenIfNeeded` | `Log.info — Browser-auth 401 from /patrons/me/ poll — …; not dispatching coordinator` | The bypass was reached |
| Library no longer selected | `handleExpiredTokenIfNeeded` | `Log.info — Browser-auth 401 for a library that is no longer selected — not dispatching coordinator` | A late 401 for the prior library |
| Browser-auth dispatch | `handleExpiredTokenIfNeeded` | `Log.info — Server returned 401 for browser-based auth on action endpoint — dispatching coordinator with reason=<reason>` | Handed to `AuthCoordinator` |
| Token-refresh dispatch | `handleExpiredTokenIfNeeded` | `Log.info — Server returned 401 - triggering token refresh (server authority); classifier outcome=<outcome>` | Entered `refreshTokenAndResume` |
| Offline queue drain | `NetworkQueue.retryQueue` | `Log.debug — Executing "retry" with N row(s) in the table.` | Row count is the offline backlog |
| Queue 401 refresh | `NetworkQueue.refreshThenResend` | `Log.info — Queued request got 401; refreshing the token for its library` | One refresh for this library in this drain |
| Queue 401 dropped | `NetworkQueue.send` | `Log.info — Queued request without auth recovery got 401; dropping it` | An analytics row got a 401 |
| Queue refresh failed | `NetworkQueue.finishRefresh` | `Log.warn — Token refresh failed; keeping N queued request(s) for a later drain`, or `… did not finish in 90.0s; …` | Refused or timed out |
| Queue refresh slot busy | `NetworkQueue.finishRefresh` | `Log.info — Another token refresh was in progress; keeping N queued request(s) without spending a retry` | Another request held the slot |
| Queue HTTP error | `NetworkQueue.send` | `Log.warn — Queued Request retry failed with status N` | Row kept until `MaxRetriesInQueue` |
| Classifier outcome | `AuthErrorClassifier.classify` | `AuthDecisionStep.classifierClassified` to the classifier's recorder | Not recorded for network-layer 401s: `handleExpiredTokenIfNeeded` and `LoanRenewalService.renew` build the classifier with the default `NullAuthDecisionRecorder`. The Crashlytics-backed `AuthDecisionRecorder` goes only to `AuthCoordinator` (in `AppContainer._buildCachedAppContainer`). |

---

## 6. Test surface

`PalaceTests/Network/` held 45 files matching `*Tests*.swift` on 2026-12-02. The main ones:

Token refresh / auth dispatch:
- `PalaceTests/Network/TokenRefreshTests.swift`, `TokenRefreshAndRetryQueueTests.swift`, `TokenRefreshOnForegroundTests.swift`, `TokenResponseTests.swift`, `TokenRefreshRetryRequestShapeTests.swift` (method, body and headers kept on the retry for GET, POST, PUT, PATCH, DELETE)
- `PalaceTests/MyBooks/TokenRefreshInterceptorTests.swift` (consumer side)

Responder behaviour:
- `PalaceTests/Network/TPPNetworkResponderTests.swift`, `TPPNetworkResponderAuthCoordinatorTests.swift`, `TPPNetworkResponderAuthRecoveryOptOutTests.swift`, `NetworkResponderAuthChallengeWitnessTests.swift`
- `PalaceTests/Network/URLResponseAuthenticationTests.swift` (also holds `CrossDomain401Tests` and `AuthErrorCategoryTests`)
- `Palace/Packages/PalaceUtilities/Tests/PalaceUtilitiesTests/URLResponseNYPLTests.swift`
- `Palace/Packages/PalaceAuth/Tests/PalaceAuthTests/AuthErrorClassifierTests.swift` and `AuthErrorClassifierPropertyTests.swift`

Executor / transport / queue:
- `PalaceTests/Network/TPPNetworkExecutorTests.swift`, `TPPNetworkExecutorTaskRegistryTests.swift` (#1660)
- `PalaceTests/Network/URLSessionNetworkClientCancellationTests.swift`, `URLSessionNetworkClientDispatchTests.swift`, with fixtures in `URLSessionNetworkClientTestSupport.swift`
- `PalaceTests/Network/NetworkQueueTests.swift`, `NetworkQueueTokenRefreshTests.swift`, `NetworkRetryTests.swift`, `ReachabilityTests.swift`
- `PalaceTests/Network/AccountAwareNetworkTests.swift`, `MultiLibraryTokenIsolationTests.swift`, `CookiePersistenceTests.swift`, `SAMLCookieSyncTests.swift`, `CredentialGuardTests.swift`

Domain / contract:
- `PalaceTests/Network/APIContractTests.swift`, `DefaultCatalogAPITests.swift`, `ManifestFetchTests.swift`, `OPDSFormatTests.swift`, `URLRequestExtensionsTests.swift`, `URLRequestNYPLAdditionsTests.swift`
- `Palace/Packages/PalaceUtilities/Tests/PalaceUtilitiesTests/URLExtensionsTests.swift`

**Stubbing pattern for a new network test:**
- `URLSession.stubbedSession()` and `HTTPStubURLProtocol.register { request in … }` per test, where the handler returns a `StubbedResponse?` (`nil` passes the request to the next handler) (`PalaceTests/HTTPStubURLProtocol.swift`).
- Never hit a real `URLSession`; never use `URLSession.shared`.
- Call `HTTPStubURLProtocol.reset()` in `tearDown` (`removeAllHandlers()` also exists).
- For per-library credential tests, inject an `AccountsManager` through `AppContainer` rather than `.shared`.

**Tests that test behaviour (must survive any refactor):**
- 401 → classifier → refresh-and-resume round trip (`TokenRefreshAndRetryQueueTests`, `TPPNetworkResponderAuthCoordinatorTests`)
- Cross-domain 401 does not mark credentials stale (`AuthErrorClassifierTests`, `URLResponseAuthenticationTests`, `TPPNetworkResponderAuthCoordinatorTests`)
- `/patrons/me` browser-auth bypass
- One 401-driven refresh-and-retry per URL (`TokenRefreshTests`, `TokenRefreshAndRetryQueueTests`)
- The offline queue drains on reconnect and enqueues on transport failure, not on a 401 (`NetworkQueueTests`, `NetworkRetryTests`)
- Queued 401 and challenge handling for the row's library (`NetworkQueueTokenRefreshTests`)
- Multi-library credential isolation across concurrent refreshes (`MultiLibraryTokenIsolationTests`)
- Finished tasks leave the active-task store (`TPPNetworkExecutorTaskRegistryTests`)

**Tests that test implementation (can be rewritten when the code underneath changes):**
- Tests on call order inside `TPPNetworkResponder`
- Tests of the `indicatesAuthenticationNeedsRefresh` path (until the two consumer-side sites move to the classifier)

---

## 7. Known traps

- **Do not re-enable optimistic HTTP/3.** `assumesHTTP3Capable = false` in `TPPNetworkExecutor.request(for:useTokenIfAvailable:accountId:)` (and in `URLRequest+Extensions.swift` and `TokenRequest`). Some library servers advertise h3 with broken QUIC; iOS retries twice (~260 ms) before falling back to h2. With the flag off, first requests use h2 and the session upgrades after Alt-Svc. The regression shows only as extra first-contact latency. Test each known-broken-h3 host before changing it.
- **Do not route the cross-domain 401 through the coordinator.** It is `AuthOutcome.ok` from the classifier; routing it to the coordinator would mark Palace credentials stale on a CDN 401 (commit 10b5ecf0a).
- **Base-domain matching is not enough for foreign-library hosts** (#1044). `isSameDomain(as:)` compares the last two host components, so two library backends under `palaceproject.io` match. `handleExpiredTokenIfNeeded` passes the request library's `authSurfaceHosts` to the classifier, read once before the closure is built (#1661), and Rule 4b returns `.ok` for a foreign host. A classifier built without `currentAccountHostsProvider` (default `{ nil }`) loses that rule.
- **One 401-driven refresh-and-retry per URL** (`canRetry(url:)`, `maxRetryAttempts`). Keep both this and the coordinator's single flight. A URL that 401s again after its retry fails instead of looping.
- **Task resume is responder-owned** — `refreshTokenAndResume` through the executor that sent the request. Moving task resume into PalaceAuth would mix two layers.
- **`enableTokenRefresh: false` does not keep a request off the reactive path.** It suppresses only the proactive refresh in `preflight`. `handleExpiredTokenIfNeeded` declines for: DELETE, no stored credentials, a classifier `.ok`, browser auth on `/patrons/me`, browser auth for a library no longer selected, browser auth on an action endpoint (dispatches the coordinator instead), and any auth that is not token or OAuth with a `tokenURL` plus a stored card and PIN. **A SAML or OIDC library never reaches `refreshTokenAndResume` from the responder.** A token library's 401 does, PATCH included. `resendableRetry` copies the request and replaces only `Authorization`; `TokenRefreshRetryRequestShapeTests` pins the methods.
- **`TokenRefreshInterceptor.handleDownloadFailureWithAuthCheck` and `DownloadAuthRetryHandler.handleAuthFailureIfApplicable` still call `indicatesAuthenticationNeedsRefresh`** (PR #1018 deferral). Do not add a third caller.
- **Queued resends do not pass through the responder's completion path.** `NetworkQueue.send` uses a completion-handler task, so the responder's 401 refresh and per-URL budget do not run for it; the queue calls `refreshTokenAndResume(task: nil, accountId:, presentsSignInOnFailure: false)` itself. Keep that refresh silent and bounded (`refreshTimeout`), and do not add a second refresh mechanism in the queue. Whether a queued task carries a `TaskProvenance` stamp (which would change which library the responder's path acts for) was not re-verified in the 2026-12-02 refresh.
- **A queued request's auth challenge is answered by the row's library.** Removing the `RowChallengeResponder` task delegate, creating the task where it is not set, or binding `challengeCredentialsProvider` in `NetworkQueue.live` to the selected account would answer another library's challenge with the wrong card. The responder itself no longer falls back to the selected library (PP-5639), but it answers only for a task stamped with a library.
- **Per-library credential snapshot** — `request(for:useTokenIfAvailable:accountId:)` reads one `credentialSnapshot()` for the resolved library per request, so a library switch mid-request cannot mix two libraries' credentials. Do not optimise it away.

---

## 7b. Problem-document DECODE seam (PR #1462)

Sections 1–7 cover auth-error *classification* over an **already-parsed** problem document.
They say nothing about how the document gets parsed, and that gap shipped a sign-in regression.
This section covers the decode itself.

**Two parse paths, different contracts. Know which one you are on.**

| | `TPPProblemDocument.fromData` | `TPPProblemDocument.fromProblemResponseData` |
|---|---|---|
| behaviour | **throws** on any malformed member | never throws; returns `nil` only if nothing is extractable |
| mechanism | `JSONDecoder` + `.convertFromSnakeCase` | tries `fromData`, falls back to `JSONSerialization` + `as?` casts |
| callers | `URLSessionTask.parseAndLogError(fromProblemDocumentData:…)` in `TPPNetworkResponder.swift` (**sign-in**), `TPPProblemDocument+Localized.swift` (`try?`) | OPDS feed, `TPPUserFriendlyError`, `TokenRequest`, `OPDSParser`, `DownloadCompletionParser`, `LoanRenewalService` (not re-verified 2026-12-02) |

**The throwing contract is load-bearing — do not make `fromData` lenient.** Callers rely on the
throw to tell "this is a problem document" from "this is some other JSON." A never-throwing
`fromData` would make problem documents out of unrelated response bodies.
`fromProblemResponseData` already exists for callers that want leniency. Pinned by
`ProblemDocumentTests.testProblemDocument_fromData_otherMembersStayStrict` and the three
`XCTAssertThrowsError` assertions in `TPPProblemDocumentTests.testFromData_invalidJSON`
(`PalaceTests/Book/TPPBookLocationTests.swift`).

**Declaring a new member on `TPPProblemDocument` is a breaking change to every strict caller.**
Synthesized `Codable` throws `typeMismatch` on a present-but-wrong-typed value and aborts the
whole decode, so a member that was previously an ignored unknown key can now discard the
entire document. On the sign-in path the responder's `catch` arm returns an `NSError` with no
problem document, `userFacingSignInError` receives `nil`, and the patron is told their password
is wrong. Before adding a member, decide explicitly whether it may cost the document. PR #1462's
`show_title` decided no and decodes inside a `do`/`catch`; the five RFC 7807 members decided yes
(pre-existing, deliberately unchanged).

**The `CodingKeys` trap.** `fromData` sets `.convertFromSnakeCase`, which rewrites the incoming
key before `CodingKeys` matching. A case spelled `showTitle = "show_title"` therefore matches
nothing: the feature is lost with no throw and no log, and it passes any test that only asserts
the document decoded. Keep `CodingKeys` raw values camelCase. This is a review-time check (PR #1462).

**No custom `encode(to:)` — deliberately.** `init(from:)` keys on the post-strategy camelCase
name, so the synthesized encoder round-trips through a plain `JSONDecoder`. A hand-written
encoder emitting `show_title` would break that: the flag would survive a `.convertFromSnakeCase`
decoder and be lost by every other one, including `TPPProblemDocumentTests.testCodableRoundTrip`.
Both round trips are pinned in `ProblemDocumentTests`.

**Known debt — the two paths diverge only when a second member is also malformed.** Measured
against the code at PR #1462:

```
{"title":"T","detail":"D","show_title":0}                 fromData: true   fromProblemResponseData: true
{"title":"T","detail":"D","status":"403","show_title":0}  fromData: THREW  fromProblemResponseData: false
```

`show_title: 0` alone does not diverge: `fromData` no longer throws on it, so
`fromProblemResponseData`'s `try? fromData` succeeds and its `JSONSerialization` fallback is
never entered. The fallback is reached only when something else in the body is fatal, and there
`as? Bool` bridges `NSNumber(0)` to `false`, so the lenient path suppresses the title while the
strict path would have shown it. Reconciling means changing `fromDictionary`'s public contract,
which was out of scope for a sign-in fix. Not user-visible today: the circulation manager sends a
real JSON boolean.

**Two testing rules from this incident.** PR #1462 shipped eight well-formed-JSON `show_title`
tests and none of them could see the bug:
1. A test helper that takes the well-formed Swift type cannot produce the malformed body —
   `Bool?` cannot express `"false"` or `0`. Where a member has a wire type, the helper accepts a
   raw literal; see `TPPSignInBusinessLogicTests.blockedByPolicyDocument(showTitleLiteral:)`.
2. When you add a typed member to a decoded model, the wrong-type row decides whether the
   member can cost you the whole document; test it.

**Related, same patron harm.** PP-3956 / PR #935: an `NSError` re-wrap that drops the document
downstream. This section covers the document never being constructed. Both end with the patron
told their password is wrong; check both when triaging that report.

---

## 7c. Delivery isolation — where a completion runs (PP-5301)

Section 7b covers what a response *says*. This section covers *where the answer arrives*,
which is a separate question and the one that crashed 3.3.0.

### The mechanism

The executor's sessions run their delegate callbacks off the main thread, so
`TPPNetworkResponder` calls caller completions on a background thread
(not re-verified 2026-12-02: `NetworkTransport` now builds the sessions).

What changed in 3.3.0 is the language mode (`876f7637f`: `SWIFT_VERSION` 5.0 → 6.0,
`SWIFT_STRICT_CONCURRENCY = complete`). A closure written inside a `@MainActor`
type **inherits main-actor isolation**, and a parameter typed
`(NYPLResult<Data>) -> Void` carries no isolation of its own, so the mismatch
type-checks. Under Swift 5 that was a warning; under Swift 6 the isolation check is an
assert, and the first main-actor-only call inside such a completion traps in
`swift_task_isCurrentExecutorWithFlags`.

Three instances reached patrons or review this way, each found by reading code:

| Where | Found | Outcome |
|---|---|---|
| `AudiobookLoader.refreshTokenIfNeeded` | 3.3.0 field crash (PP-5299) | fixed on 3.3.x with a hop, then made unrepresentable |
| `AudiobookPositionResolver.awaitRemotePosition` | 3.3.0 field crash | fixed separately |
| `EpubSampleFactory.createSample` → `BookCellModel` | reading, PP-5301 | fixed; was reachable by tapping a sample with no network |

### The reviewer rule

Three questions, in order. Stop at the first "no".

1. **Is the closure written inside a `@MainActor` type or function?** If not,
   it is nonisolated and this class cannot apply.
2. **Is it delivered by something that answers off the main actor?** Anything
   through `TPPNetworkExecutor`, `TPPNetworkResponder`, `refreshTokenAndResume`,
   `URLSession`, Firebase Messaging, or a `Task` the callee started. A callee
   that documents main delivery, or one whose parameter is `@Sendable`, is not
   this.
3. **Does the closure body reach main-actor-only work?** A `@MainActor` method
   or property, a published property, UIKit. It reaches it at the **first**
   such statement — a `DispatchQueue.main.async` further down does not protect
   the statements above it.

Three yeses is an instance. The fastest tell is an **asymmetric hop**: one arm of the
same closure wrapped in a main hop and another not. Both 3.3.0 crashes and the
sample-factory instance had that shape.

### The remedy, in preference order

1. **Await the call.** A continuation resumes on the awaiting caller's actor, so
   the hazard cannot be written. PP-5301 did this across sign-in, the audiobook
   load path, the sample paths and the profile document.
2. **Mark the callee's completion parameter `@Sendable`.** The closure can then
   no longer inherit isolation, and the compiler names every call site that relied
   on it. It leaves each caller to arrange its own hop.
3. **Hop inside the closure.** Works only if the hop is the *first* statement and
   nothing above it touches main-actor state. A last resort; say why.

A `@unchecked Sendable` box around a completion is not a remedy for this class. It
silences the Sendable diagnostic, a different question, and leaves the isolation
mismatch as it was.

### Decision: no new gate

An automated check was considered and declined, because the compiler already is one.
Remedies 1 and 2 are compiler-enforced: once a completion parameter is `@Sendable` or
the call is `async`, a future caller cannot reintroduce the mismatch without a build
error. A `check-*` script would need a heuristic for "reaches main-actor-only work",
which is the part reading gets wrong.

- Reading does not enumerate the population. Four sites were traced by hand
  during this work and the consequence was wrong at every one.
- `-enable-actor-data-race-checks` reproduces the class on demand (it turns the
  sign-out suite red at the same assert as the field crash), but it is stricter than
  a release build: it also objects to a completion's own entry. It is useful for
  finding candidates; switching it on in CI means finishing the parameter migration
  everywhere first. It is not on today.

In place instead: `TPPRequestExecuting` has no completion-handler requirement left (its one
requirement is the async `execute`), so the completion shape is not reachable through that
protocol. `executeTokenRefresh(…completion:)` is the requirement of the separate
`TokenRefreshing` protocol in the same file. Where a completion-handler entry point
survives on the concrete executor, the callers that reach main-actor work were converted.

### Still completion-shaped, and why that is safe

Examined and cleared rather than converted (not re-verified 2026-12-02):

- `TPPOPDSFeed.withURL` → `OPDSFeedService` — the handler's exits are dispatched
  through `TPPAsyncDispatch` (the global queue, not main); the Swift consumer is an
  `actor` that bridges it to a continuation. The signature is Objective-C-facing.
- `NetworkExecutorRenewalPoster.post` — a continuation bridge inside a nonisolated
  `Sendable` type; `RenewalPosting` is `async`.
- `NotificationService`'s `addBearerAndExecute` calls — the type is nonisolated, so
  its closures are, and none reaches main-actor-only work.
- `Account.loadAuthenticationDocument` — `Account` is nonisolated, so the closure it
  builds is too. Its callers (`git grep -n 'loadAuthenticationDocument'` lists them)
  pass main-actor-isolated closures and hop. This is remedy 3, and the largest
  remaining completion surface. `Account.loadLogo` takes no closure.

---

## 7d. The three callback surfaces outside the network layer (PP-5301)

### Firebase — clear by construction

`FirebaseManager` and `NotificationService` are `@unchecked Sendable` classes with no
actor isolation, so every closure they hand Firebase Messaging or Remote Config is
nonisolated and question 1 of the rule answers no. A future `@MainActor` consumer of a
Firebase callback needs the rule applied again.

### The reading engine (Readium 3.x) — clear, and enforced by the compiler

`NavigatorDelegate`, `VisualNavigatorDelegate` and `EPUBNavigatorDelegate` are declared
`@MainActor` in the pinned toolkit, so the Palace conformances cannot be entered off the
main actor without a build error (not re-verified 2026-12-02).

`DecorableNavigator` is nonisolated, and `TPPEPUBViewController` conforms
`@preconcurrency`. It is cleared because nothing in Readium calls it on an external
conformer; the only caller is Palace, from the main actor. If a Readium upgrade starts
dispatching decorations itself, re-check this first.

The `@preconcurrency import ReadiumShared` / `ReadiumNavigator` in the reader files are
about `Sendable` on value types (`Locator`, `Decoration`); the reason is in the doc comment
on `TPPBaseReaderViewController`.

### The audiobook toolkit — the hazard is real and the hops are present

Not re-verified 2026-12-02 (the toolkit submodule is not checked out in this tree).
`AudiobookBookmarkDelegate` is a nonisolated protocol, but every completion passed to it
is built inside `DefaultAudiobookManager`, which is `@MainActor`; the closures for
`saveBookmark` and `deleteBookmark` write `bookmarks` on the manager. Palace's conformer,
`AudiobookBookmarkBusinessLogic`, is nonisolated. It does not fire because Palace hops to
main at every exit that reaches those closures (`saveBookmark`, `deleteBookmark`,
`deleteBookmarkByContentMatch`, `finalizeSync`). The durable fix is upstream: marking the
four `AudiobookBookmarkDelegate` completions `@MainActor`.

### `AVSpeechSynthesizerDelegate` in reader TTS

`TPPPublicationSpeechSynthesizer` is `@MainActor` and conforms
`@preconcurrency AVSpeechSynthesizerDelegate`. `speechSynthesizer(_:didFinish:)` calls
`didFinishUtterance()`, which reads main-actor state. A `@preconcurrency` conformance
checks the isolation at runtime, so off-main delivery would trap. The type's doc comment
now states that AVFoundation delivers this callback on the main queue at runtime; the
check that established it is not recorded here. To confirm: build with
`-enable-actor-data-race-checks`, start TTS on an EPUB, and let one utterance finish.

---

## 8. Pre-change checklist

Before any non-trivial change in this area:

1. **Refresh Sections 1, 3 and 4.** `grep -n 'statusCode == 40[13]' Palace/Network/*.swift` — expect three matches in `TPPNetworkResponder.urlSession(_:task:didCompleteWithError:)` and one in `handleExpiredTokenIfNeeded`; anything else needs triage.
2. **Confirm the classifier and bypasses.** `grep -n "AuthErrorClassifier(\|outcome == .ok\|patrons/me" Palace/Network/TPPNetworkResponder.swift` — the classifier construction and `.ok` short-circuit in `handleExpiredTokenIfNeeded`, and the `/patrons/me` mentions in its comments, predicate and log. The responder does not call `indicatesAuthenticationNeedsRefresh`.
3. **Confirm the per-URL budget is the only one.** `grep -n 'maxRetryAttempts\|canRetry(url\|markRetried(url' Palace/Network/TPPNetworkResponder.swift`.
4. **Confirm `AuthErrorClassifier` is the seam.** `git grep -n 'indicatesAuthenticationNeedsRefresh' -- Palace ':!Palace/Packages/PalaceAuth'` — only the two known callers and their comments.
5. **Re-run the test inventory.** `find PalaceTests/Network -name '*Tests*.swift' | wc -l` (45 on 2026-12-02).
6. **Confirm what reaches the offline queue.** `git grep -n 'enqueueOfflineRequest\|addToOfflineAnalyticsQueue\|addToOfflineQueue\|\.addRequest(' -- Palace` — expect `TPPAnnotations`, `TPPCirculationAnalytics`, `NetworkQueue` and the `OfflineRequestEnqueuing` protocol in PalaceNetwork. A new caller means Section 3 changes.
7. **Run the critical-path tests on develop before the change:** `TokenRefreshTests`, `TokenRefreshAndRetryQueueTests`, `URLResponseAuthenticationTests`, `MultiLibraryTokenIsolationTests`, `NetworkQueueTests`, `NetworkQueueTokenRefreshTests`.
8. **Confirm the HTTP/3 opt-out.** `grep -n assumesHTTP3Capable Palace/Network/TPPNetworkExecutor+Egress.swift` — one match in `request(for:useTokenIfAvailable:accountId:)`.
9. **Confirm the queue still owns its 401 and challenge handling.** `grep -n 'code == 401\|task.delegate = \|refreshTokenAndResume(task: nil\|presentsSignInOnFailure: false' Palace/Network/TPPNetworkQueue.swift` — the 401 branches in `send`, the `RowChallengeResponder` delegate, and the refresh call in `refreshThenResend`. `grep -n 'NetworkQueue.live(' Palace/AppInfrastructure/AppContainer.swift` matches once.
10. **Add a row to Section 9.**

---

## 9. Refresh history

| Date | Refreshed by | Notes |
|------|-------------|-------|
| 2026-12-02 | PP-5708 | Line numbers replaced with symbols and an anchors block; the `sources:` fingerprint block removed. Updated for the code since 23ea6f8bb: request building moved to `TPPNetworkExecutor+Egress.swift`; the responder answers challenges and keeps `Authorization` only for the sending library's hosts and no longer falls back to the selected library (PP-5639); a released `owner` completes a 401 without a refresh; analytics rows are enqueued in production and dropped on a 401 at replay; final reading positions are also enqueued after a non-4xx HTTP failure. Statements not re-checked are marked "not re-verified". |
| 2026-10-14 | network checklist refresh | Re-pointed to 23ea6f8bb after #1660, #1661, #1663, #1664, #1665; notes for executor-scoped resume (#1661), the active-task store (#1660) and library-scoped offline returns (#1665). |
| 2026-10-13 | network checklist re-point | Re-checked citations written as `File.swift:NNN` and as bare numbers; replaced the Section 8 step 2 numbers with symbol names. |
| 2026-10-07 | PP-5301 | `TPPRequestExecuting` exposes one async `execute`; account resolution, the SAML short-circuit and the near-expiry refresh share `preflight`. |
| 2026-10-06 | network checklist re-stamp; queued-401 fix; refresh | The queue refreshes its row's library on a 401 and answers challenges for that library; Section 3 corrected to what the queue actually enqueues; DELETE no-refresh row added. |
| 2026-10-06 | owned-services routing | `URLSessionNetworkClient.init` takes the executor with no default. |
| 2026-10-05 | network checklist refresh | Confirmed the PR #1018 classifier migration on develop; corrected the retry budget to one retry per URL. |
| 2026-09-23 | PR #1462 (PP-5202) | Added Section 7b, the problem-document decode seam. |
| 2026-05-28 | PR #1019 (initial baseline) | Initial baseline, mirroring the auth checklist. |

---

**This file is owned by the network area.** If you change anything in `Palace/Network/`, in `URLResponse+TPPAuthentication`, or in the two consumer-side predicate callers, update the relevant section here before you commit. Paired with the auth checklist: auth decisions and network routing meet at the classifier.

<!-- anchors
type: TPPNetworkExecutor TPPNetworkResponder NetworkQueue RowChallengeResponder URLSessionNetworkClient TPPRequestExecuting TokenRefreshing BasicChallengeScope ActiveTasksStore NetworkTransport
type: AuthErrorClassifier AuthCoordinator AuthDecisionRecorder NullAuthDecisionRecorder TPPAnnotations TPPCirculationAnalytics OfflineQueueService OfflineAction TPPProblemDocument
member: TPPNetworkExecutor.refreshTokenAndResume TPPNetworkExecutor.preflight TPPNetworkExecutor.execute TPPNetworkExecutor.executeWithoutAuthRecovery TPPNetworkExecutor.performDataTask
member: TPPNetworkExecutor.request TPPNetworkExecutor.bearerAuthorized TPPNetworkExecutor.presentSignInAfterRefusedRefresh TPPNetworkExecutor.refreshInProgressKey TPPNetworkExecutor.defaultTokenRefreshWatchdogSeconds
member: TPPNetworkExecutor.resendableRetry TPPNetworkExecutor.cancelNonEssentialTasks TPPNetworkExecutor.liveTaskCount TPPNetworkExecutor.registeredTaskCount TPPNetworkExecutor.heldTaskCount
member: TPPNetworkResponder.canRetry TPPNetworkResponder.markRetried TPPNetworkResponder.clearRetry TPPNetworkResponder.failRetry TPPNetworkResponder.clearAllRetries TPPNetworkResponder.maxRetryAttempts
member: TPPNetworkResponder.tokenRefreshAttempts TPPNetworkResponder.owner TPPNetworkResponder.bind TPPNetworkResponder.dispatchBrowserReauth TPPNetworkResponder.redirectRequest URLSessionTask.parseAndLogError
member: NetworkQueue.addRequest NetworkQueue.retryQueue NetworkQueue.send NetworkQueue.refreshThenResend NetworkQueue.finishRefresh NetworkQueue.resend NetworkQueue.refundRetry NetworkQueue.deleteRowIfUnchanged
member: NetworkQueue.live NetworkQueue.enqueueOfflineRequest NetworkQueue.addObserverForOfflineQueue NetworkQueue.StatusCodes NetworkQueue.MaxRetriesInQueue NetworkQueue.defaultRefreshTimeout NetworkQueue.skipsAuthRecoveryHeader
member: URLSessionNetworkClient.send NetworkTransport.activeTasksStore NetworkTransport.cancelNonEssentialTasks AppContainer.catalogAPI AppContainer._buildCachedAppContainer
member: TokenRefreshInterceptor.handleDownloadFailureWithAuthCheck DownloadAuthRetryHandler.handleAuthFailureIfApplicable AuthErrorClassifier.classify AuthCoordinator.route AuthCoordinator.refreshCredentialsIfNeeded
member: TPPAnnotations.postAnnotation TPPAnnotations.postReadingPosition TPPAnnotations.postListeningPosition TPPAnnotations.postBookmark TPPAnnotations.addToOfflineQueue TPPAnnotations.scheduleOfflineRetry
member: TPPCirculationAnalytics.handleOutcome TPPCirculationAnalytics.addToOfflineAnalyticsQueue TPPCirculationAnalytics.shouldQueueForRetry TPPCirculationAnalytics.retryableErrorCodes
member: BookReturnService.handleRevokeError OfflineQueueService.removeActions OfflineAction.libraryID LoanRenewalService.renew Account.authSurfaceHosts Account.loadAuthenticationDocument Account.loadLogo
member: TPPProblemDocument.fromData TPPProblemDocument.fromProblemResponseData TPPPublicationSpeechSynthesizer.speechSynthesizer
cases: HTTPMethodType = GET POST HEAD PUT DELETE OPTIONS CONNECT
cases: AuthOutcome = ok reauthRequired forbidden serverError networkError
test: NetworkQueueTokenRefreshTests NetworkQueueTests NetworkRetryLogicTests TokenRefreshTests TokenRefreshAndRetryQueueTests TokenRefreshRetryRequestShapeTests TPPNetworkExecutorTaskRegistryTests
test: TPPNetworkResponderAuthCoordinatorTests TPPNetworkResponderAuthRecoveryOptOutTests NetworkResponderAuthChallengeWitnessTests URLResponseAuthenticationTests CrossDomain401Tests AuthErrorCategoryTests
test: MultiLibraryTokenIsolationTests AuthErrorClassifierTests URLSessionNetworkClientDispatchTests URLSessionNetworkClientCancellationTests TPPCirculationAnalyticsRequestShapeContractTests CirculationAnalyticsTests
test: ProblemDocumentTests.testProblemDocument_fromData_otherMembersStayStrict TPPProblemDocumentTests.testFromData_invalidJSON TPPProblemDocumentTests.testCodableRoundTrip
-->
