---
name: auth-verification-checklist
purpose: What to verify before changing how a 401 or 403 is classified and how the app re-authenticates the patron.
read_when: You change AuthErrorClassifier, AuthCoordinator, a site that handles a 401/403, or the sign-in business logic dispatch.
related: [../signin-modal/verification-checklist.md, ../accounts/verification-checklist.md, ../network/verification-checklist.md, ../../../3.2.0-auth-idp-catalog.md]
type: evolving
status: active
created: 2026-05-27
description: Per-area verification reference; refresh before changing this area
---


# Auth area — verification checklist

`AuthErrorClassifier` (PalaceAuth) turns an HTTP response into an `AuthOutcome`. `AuthCoordinator` refreshes
credentials for the current library: one refresh at a time, a 30-second cooldown after a failure, a silent
refresh for `basic` and `token` on an expired token, and the sign-in modal otherwise. The 401 sites in the
network, borrow, download, return and audiobook code hand off to these two types, and each keeps its own
per-task or per-book guard. The anchors block at the end lists the symbols this page names.

**Owner area:** `Palace/SignInLogic/`, `Palace/Packages/PalaceAuth/`, `Palace/Accounts/`, and the auth-error decision points in `Palace/Network/TPPNetworkResponder.swift`, `Palace/MyBooks/TokenRefreshInterceptor.swift`, `Palace/MyBooks/DownloadAuthRetryHandler.swift`, `Palace/MyBooks/BorrowOperation.swift`, `Palace/MyBooks/BookReturnService.swift`, `Palace/MyBooks/LoanRenewalService.swift`, `Palace/Audiobooks/AudiobookSessionManager.swift`.

**Purpose:** the first deliverable of any non-trivial change in this area is *update this file*. Verify what's still true, add what's changed, mark what's UNKNOWN.

**Refreshing:** add a row to the refresh history at the bottom of this file.

---

## 1. Call-site map (sites that handle 401/403, mutate TPPUserAccount, or read AccountDetails)

| File | Symbol | What it does | Status |
|------|--------|-------------|--------|
| `Palace/Network/TPPNetworkResponder.swift` | `TPPNetworkResponder.urlSession(_:task:didCompleteWithError:)` → `handleExpiredTokenIfNeeded` | 401 on any executor task. Classifies with `AuthErrorClassifier` scoped to the request account's `authSurfaceHosts`. Browser auth (`reauthStrategy == .browser`) dispatches `AuthCoordinator` through `dispatchBrowserReauth` (skipped for `/patrons/me` and for a library no longer selected); other auth marks stale and calls `TPPNetworkExecutor.refreshTokenAndResume`. | **MIGRATED** (PR #1018). Per-URL retry budget `canRetry(url:)` / `maxRetryAttempts` (1); DELETE requests are not refreshed. |
| `Palace/MyBooks/TokenRefreshInterceptor.swift` | `TokenRefreshInterceptor.handleDownloadFailureWithAuthCheck`, `TokenRefreshInterceptor.handleProblem`, `TokenRefreshInterceptor.triggerCoordinatorReauth`, `TokenRefreshInterceptor.triggerBrowserReauth` | Per-book download auth failures. Dispatches `AuthCoordinator`. | **MIGRATED** (PR #1018). OIDC keeps its silent `triggerOIDCReauth` (`ASWebAuthenticationSession`); its failure path goes through `triggerBrowserReauth`. |
| `Palace/MyBooks/DownloadAuthRetryHandler.swift` | `DownloadAuthRetryHandler.handleBrowserSessionExpired`, `DownloadAuthRetryHandler.handleNoActiveLoanAsSessionExpiry` | Browser-session-expired and no-active-loan retry through the coordinator. | **MIGRATED** (PR #1018). |
| `Palace/MyBooks/BorrowOperation.swift` | `BorrowOperation.coordinatorRetryBorrow` | Borrow-flow auth errors through the coordinator. | **MIGRATED** (PR #1018). Per-book circuit breaker `BorrowOperation.hasBorrowReauthBeenAttempted` (`BorrowReauthTracker`) kept. OIDC silent reauth is `BorrowOperation.attemptOIDCSilentReauth`. |
| `Palace/MyBooks/BookReturnService.swift` | `BookReturnService.handleRevokeError` (`.reauthAndRetry` route) | Return-flow auth errors through the coordinator, then retries the return. | **MIGRATED** (PR #1018). The `else` branch without a coordinator is used only by tests that inject none. |
| `Palace/MyBooks/LoanRenewalService.swift` | `LoanRenewalService.renew` | Classifies the renew response with `AuthErrorClassifier`. | Uses the classifier. |
| `Palace/Audiobooks/AudiobookSessionManager.swift` | `AudiobookSessionManager.handleManagerState` (`.samlReauth` recovery) | Playback failure re-auth through the coordinator with `.samlSessionExpired`, then re-fetches the fulfill link. | **MIGRATED** (PR #1018). The decision is `AudiobookPlaybackRecoveryReducer.shouldTriggerSAMLReauthForPlaybackFailure`. |
| `Palace/SignInLogic/TPPSignInBusinessLogic.swift` | `TPPSignInBusinessLogic.dispatch`, `TPPSignInBusinessLogic.makeRequest`, `TPPSignInBusinessLogic.refreshAuthIfNeeded`, `TPPSignInBusinessLogic.updateUserAccount`, `TPPSignInBusinessLogic.isSamlPossible` | Auth-type branches inside the sign-in pipeline. | Internal to the sign-in pipeline, not consumer-side 401 handling. |
| `Palace/Accounts/Library/Account.swift` | `AccountDetails.Authentication.isBrowserBased`, `AccountDetails.Authentication.reauthStrategy` | `isBrowserBased` is `isOauth || isSaml || isOidc`. `reauthStrategy`: `.browser` for SAML and OIDC, `.tokenRefresh` for OAuth-intermediary and token, `.credentialPrompt` for basic, `.none` otherwise. | **LANDED** (PR #1018). Note the two disagree on OAuth-intermediary. |
| `Palace/Settings/AccountDetailViewModel.swift` | `AccountDetailViewModel.canSignIn`, `AccountDetailViewModel.shouldShowSignInPrompt`, `AccountDetailViewModel.businessLogicWillSignIn` | Auth-type-driven UI gating. `canSignIn` lists `isOauth`/`isSaml`/`isOidc`; the other two use `isBrowserBased`. | |
| `Palace/Settings/AccountDetailView.swift` | `AccountDetailView.signInButtonSection`, `AccountDetailView.body` | SAML IdP list; OIDC auto sign-in in `forceReauthMode` when credentials are stale. | |

**Still on the boolean predicate:** `TokenRefreshInterceptor.handleDownloadFailureWithAuthCheck` and `DownloadAuthRetryHandler.handleAuthFailureIfApplicable` call `indicatesAuthenticationNeedsRefresh(with:originalRequestURL:)` instead of `AuthErrorClassifier`. Both carry an inline foreign-host guard (Section 7).

---

## 2. Module ownership

| Module | Owner | Public surface (what changes here is a contract break) |
|--------|-------|---------------------------------------------------------|
| `Palace/Packages/PalaceAuth/` | Swift package | `AuthErrorClassifier`, `AuthCoordinator`, `AuthOutcome` / `ReauthReason` / `ForbiddenReason`, `AuthRefreshCancellation`, `AuthMechanism` and the seams in `AuthCoordinatorSeams.swift`, `AuthDecisionPayload` / `AuthDecisionStep` / `AuthDecisionRecording`, `TPPSAMLHelper`, `AuthReducer`, `TokenRequest`, `TPPUserAccountFrontEndValidation`, `URLResponse+TPPAuthentication` |
| `Palace/SignInLogic/` | Main target — sign-in UI and business logic | `TPPSignInBusinessLogic` and its extensions, `TPPReauthenticator`, the sign-in modal and web-sheet files, `LegacySAMLAuthAdapter`. PR #936 moved leaf files into PalaceAuth; the rest stays in the main target. |
| `Palace/Accounts/` | Main target | `Account`, `AccountDetails`, `AccountsManager`, `TPPUserAccount`, and the coordinator adapters `CoordinatorUserAccountAdapter`, `CoordinatorAccountProvider`, plus `TPPReauthenticator: Reauthenticating` (in `SignInLogic/`) and `CoordinatorSignInModalPresenter` (in `SignInLogic/`). |
| `Palace/Network/` | Main target | `TPPNetworkResponder` (routes errors), `TPPNetworkExecutor` (sends requests and refreshes tokens). |

---

## 3. AuthCoordinator dispatch (verify before changing routing logic)

`AuthCoordinator.refreshCredentialsIfNeeded(reason:)` takes a `ReauthReason`; `AuthCoordinator.route(reason:mechanism:)` decides:

| `AuthMechanism` | `.expiredToken` | `.invalidCredentials`, `.samlSessionExpired`, `.oidcRefreshFailed`, `.unknown401` |
|---|---|---|
| `.basic` | silent refresh (`Reauthenticating.authenticateIfNeeded(usingExistingCredentials: true)`), modal if it fails | modal |
| `.token` | silent refresh, modal if it fails | modal |
| `.saml` | modal | modal |
| `.oidc` | modal (silent OIDC reauth is in `TokenRefreshInterceptor.triggerOIDCReauth` and `BorrowOperation.attemptOIDCSilentReauth`, not in the coordinator) | modal |
| `.oauthIntermediary` | modal | modal |

Before routing, the coordinator calls `markCredentialsStale()`. With no current mechanism it returns `.failure(.noActiveAccount)`. Concurrent callers join the one in-flight refresh. After a failure, calls within `failureCooldown` (30 s) return `.failure(.refreshAlreadyFailed)` without prompting. A modal that ends without credentials returns `.failure(.userCancelled)`.

`AuthOutcome.forbidden`, `.serverError` and `.networkError` never reach the coordinator; the call site handles them.

---

## 4. IdP × scenario truth table (summary of `docs/3.2.0-auth-idp-catalog.md`)

This table describes server behaviour per identity provider, not app code, and was not re-verified in the 2026-12-02 refresh. The catalog marks the cells that still need a recording as `UNKNOWN`.

| IdP | Success | Expired token | Invalid creds | Server 5xx | Network fail | Malformed problem doc |
|-----|---------|--------------|--------------|-----------|-------------|---------------------|
| Basic | 200, no problem doc | 401 + problem doc `expired_token` | 401 + problem doc `invalid_credentials` | 5xx | nil response | 401 + non-JSON body |
| OAuth-intermediary (Clever) | 200 via redirect | 401 + redirect to IdP | 401 + cleared cookies | 5xx | nil | 401 + HTML body |
| OIDC | 200 + ID token | 401 + `expired_token`; silent reauth via `ASWebAuthenticationSession` | 401 + IdP rejection | 5xx | nil | 401 + IdP-specific JSON |
| SAML (no SLO) | 200 + SAML assertion cookie | 401 + cookie expired (server-side) | 401 + IdP-specific redirect | 5xx | nil | varies by IdP |
| SAML (with SLO) | 200 + assertion cookie + SLO endpoint | Same as no-SLO | Same | Same | Same | Same |
| Library-specific Shibboleth | see the catalog | UNKNOWN for some | UNKNOWN for some | UNKNOWN for some | UNKNOWN for some | UNKNOWN for some |

---

## 5. Telemetry surface points

Events are `AuthDecisionStep` cases recorded through `AuthDecisionRecording`. In the app the recorder is `AuthDecisionRecorder` (`Palace/AppInfrastructure/Telemetry/AuthDecisionRecorder.swift`), which records each payload to Crashlytics as a non-fatal; PalaceAuth does not import Firebase.

| Step | Emitted by | Notes |
|------|-----------|-------|
| `classifierClassified` | `AuthErrorClassifier.classify` | Goes nowhere today: both production classifiers (`TPPNetworkResponder.handleExpiredTokenIfNeeded`, `LoanRenewalService.renew`) are built with the default `NullAuthDecisionRecorder`. |
| `coordinatorRefreshStarted` | `AuthCoordinator.refreshCredentialsIfNeeded` | Once per real refresh; decision `started.<route>`. |
| `coordinatorRefreshCompleted` | `AuthCoordinator.refreshCredentialsIfNeeded` | Also for the cooldown and no-account short-circuits. |
| `coordinatorModalCancelled` | `AuthCoordinator.presentModal` | Modal ended without credentials. |
| `coordinatorSilentRefresh` | `AuthCoordinator.performRefresh` | Silent refresh result. |
| `samlCookieValidationFailed` | `AuthCoordinator.recordSAMLCookieValidationFailure` | No production caller today (tests only). |
| `tokenRefreshCompleted` | `AuthCoordinator.recordTokenRefreshCompleted` | No production caller today (tests only). |

---

## 6. Test surface

**Test files** (counts of `test*` methods, 2026-12-02):
- `PalaceTests/SignInLogic/TPPSAMLSignInTests.swift` (28), `PalaceTests/SignInLogic/TPPSAMLFlowTests.swift` (31)
- `PalaceTests/SignInLogic/SignInModalSAMLOIDCTests.swift` (6)
- `PalaceTests/SignInLogic/TPPBasicAuthTests.swift` (18)
- `PalaceTests/SignInLogic/SignInWebSheetIntegrationTests.swift` (4): the sign-in web view's in-memory data store and the cookie hand-off at login completion
- `PalaceTests/Network/SAMLCookieSyncTests.swift` (8)
- `PalaceTests/Network/URLResponseAuthenticationTests.swift` — classes `URLResponseAuthenticationTests`, `CrossDomain401Tests`, `AuthErrorCategoryTests` (30 in total)
- `PalaceTests/Accounts/AccountsManagerStateMachineWiringTests.swift` (round-trip reference)
- `PalaceTests/Accounts/AccountDetailsAuthenticationIsBrowserBasedTests.swift` (10)
- `PalaceTests/Accounts/AccountAuthSurfaceHostsTests.swift` (7)
- `Palace/Packages/PalaceAuth/Tests/PalaceAuthTests/AuthErrorClassifierTests.swift` (40)
- `Palace/Packages/PalaceAuth/Tests/PalaceAuthTests/AuthErrorClassifierPropertyTests.swift` (2, generated inputs)
- `Palace/Packages/PalaceAuth/Tests/PalaceAuthTests/AuthCoordinatorTests.swift` (24)
- `Palace/Packages/PalaceAuth/Tests/PalaceAuthTests/AuthCoordinatorWiringTests.swift` (2)
- `Palace/Packages/PalaceAuth/Tests/PalaceAuthTests/AuthDecisionPayloadTests.swift` (21)
- `Palace/Packages/PalaceAuth/Tests/PalaceAuthTests/AuthTelemetryEmissionTests.swift` (15)
- `PalaceTests/AppInfrastructure/AppContainerAuthCoordinatorWiringTests.swift` (3)
- `PalaceTests/AppInfrastructure/AuthCoordinatorTelemetryTests.swift` (5)
- `PalaceTests/AppInfrastructure/AuthDecisionEventEmissionTests.swift` (7)
- `PalaceTests/MyBooks/BookReturnServiceAuthCoordinatorTests.swift` (3)
- `PalaceTests/MyBooks/BorrowOperationAuthCoordinatorTests.swift` (6)
- `PalaceTests/MyBooks/TokenRefreshInterceptorAuthCoordinatorTests.swift` (8)
- `PalaceTests/MyBooks/DownloadAuthRetryHandlerAuthCoordinatorTests.swift` (6)
- `PalaceTests/Network/TPPNetworkResponderAuthCoordinatorTests.swift` (5)

The former `SAMLHelperTests.swift` is no longer in the tree; `TPPSAMLHelper` is exercised through `TPPSAMLFlowTests` and `TPPSAMLSignInTests`.

**Tests that test behaviour (must survive any refactor):**
- Sign-in flow end to end (basic, SAML, OIDC, OAuth, token)
- Sign-out, including the credential clear
- 401 → coordinator → silent refresh or modal
- Multi-account credential isolation
- Round-trip state-machine wiring (`AccountsManagerStateMachineWiringTests`)

**Tests that test implementation (can be rewritten when the code underneath changes):**
- Tests on call order inside `TPPSignInBusinessLogic`
- Tests of the `markCredentialsStale` path in `BookReturnService` without a coordinator (relevant until that branch is removed)

---

## 7. Known traps

- **Foreign-library cross-host 401** (PR #1044, which fixed a cross-host logout from PR #1018): a 401 from a host that shares a base domain with the current library but is not one of its auth-surface hosts (another library's backend under `palaceproject.io`) is not `.reauthRequired`. The base-domain `isSameDomain` check does not catch this. The fix is `Account.authSurfaceHosts` → `AuthErrorClassifier`'s `currentAccountHostsProvider` → Rule 4b (foreign-host 401 → `.ok`). Tests: the host-scoping tests in `AuthErrorClassifierTests`, `AccountAuthSurfaceHostsTests`, and `AuthErrorClassifierPropertyTests.testInvariant8_foreignHost401_alwaysYieldsOk`. `TokenRefreshInterceptor.handleDownloadFailureWithAuthCheck` and `DownloadAuthRetryHandler.handleAuthFailureIfApplicable` carry the same guard inline.
- **Two-surface auth model:** the bearer token and the IdP cookie expire independently. `handleExpiredTokenIfNeeded` does not dispatch on a browser-auth 401 from `/patrons/me`; user actions dispatch on a real borrow or fulfillment failure.
- **OIDC silent reauth uses `ASWebAuthenticationSession` directly**, not `AuthCoordinator`. Routing it through the coordinator would replace the silent path with a modal.
- **Per-book circuit breaker** in `BorrowOperation` (`hasBorrowReauthBeenAttempted`) and the coordinator's single flight do different jobs; neither replaces the other.
- **Per-URL retry budget** in `TPPNetworkResponder` (`canRetry(url:)`, `maxRetryAttempts` = 1). The cross-domain 401 carve-out is now `AuthErrorClassifier` Rule 4.
- **SAML cookie sync** between `WKWebView` and `URLSession` is easy to break. Do not change cookie handling without testing each IdP on a device.
- **The SAML web sheet uses an in-memory data store.** `SignInWebView.makeWebView` passes a configuration with `WKWebsiteDataStore.nonPersistent()` to the `WKWebView` initializer, so IdP cookies are not written to disk. `WKWebView.configuration` returns a copy: setting `websiteDataStore` on it after creation has no effect. The app keeps the cookies it needs from the `loginCompletion` and `bookFound` callbacks (`TPPUserAccount.setCookies`) and injects them into the next sheet (`SignInWebSheetViewModel.injectCookiesAndLoad`), so nothing relies on the web store surviving a relaunch.
- **Eviction vs `.accountNotFound`** was split in PR #1022: a library switch writes `Account.LoadState.detailsEvicted`, and `AccountLoadError.accountNotFound` means an unknown UUID. See the accounts checklist, Section 4.

---

## 8. Pre-change checklist

Before any non-trivial change in this area:

1. **Refresh Sections 1-3** — confirm the call-site map, module ownership and dispatch table. Add new sites or mark removed ones.
2. **Find the 401 handling sites** — `git grep -n "refreshCredentialsIfNeeded\|AuthErrorClassifier(\|indicatesAuthenticationNeedsRefresh" -- 'Palace/*.swift'`. New matches outside Section 1 need triage.
3. **Re-run the test inventory** — `find PalaceTests Palace/Packages/PalaceAuth/Tests -name "*Auth*Tests.swift" -o -name "*SignIn*Tests.swift" -o -name "*SAML*Tests.swift" | wc -l` — and update Section 6.
4. **Re-run the scattered-predicate search** — `git grep -n "isOauth.*isSaml\|isSaml.*isOauth\|isOauth.*isOidc" -- Palace` — any new matches outside Section 1 need triage.
5. **Run the must-survive behaviour tests from Section 6 against current `develop`** before the change starts, so later regressions are attributable.
6. **Add a row to Section 9.**

---

## 9. Refresh history

| Date | Refreshed by | Notes |
|------|-------------|-------|
| 2026-12-02 | PP-5705 | Added the SAML web sheet's in-memory data store to Section 7 and `SignInWebSheetIntegrationTests` to Section 6. |
| 2026-12-02 | PP-5708 | Line numbers replaced with symbols and an anchors block. Dispatch table rewritten from `AuthCoordinator.route`. Per-task refresh budget corrected to the per-URL `canRetry(url:)`. Telemetry rows matched to `AuthDecisionStep`, noting the steps with no production emitter. Removed the missing `find-auth-call-sites.py` and `SAMLHelperTests.swift` and references to notes outside the repo. |
| 2026-05-28 | PR #1018 | Initial baseline derived from the PR #1018 investigation docs (`docs/3.2.0-auth-recon.md`, `docs/3.2.0-auth-deps.md`, `docs/3.2.0-auth-test-inventory.md`, `docs/3.2.0-auth-idp-catalog.md`). |

---

**This file is owned by the auth area.** If you change anything in the modules listed in Section 2, update the relevant section here before you commit.

<!-- anchors
type: AuthErrorClassifier AuthCoordinator AuthDecisionRecorder NullAuthDecisionRecorder CoordinatorUserAccountAdapter CoordinatorAccountProvider CoordinatorSignInModalPresenter TPPReauthenticator
type: SignInWebView SignInWebSheetViewModel
type: TPPNetworkResponder TokenRefreshInterceptor DownloadAuthRetryHandler BorrowOperation BorrowReauthTracker BookReturnService LoanRenewalService AudiobookPlaybackRecoveryReducer TPPSAMLHelper
member: AuthErrorClassifier.classify AuthErrorClassifier.currentAccountHostsProvider AuthCoordinator.refreshCredentialsIfNeeded AuthCoordinator.route AuthCoordinator.performRefresh AuthCoordinator.presentModal AuthCoordinator.failureCooldown
member: AuthCoordinator.recordSAMLCookieValidationFailure AuthCoordinator.recordTokenRefreshCompleted
member: TPPNetworkResponder.dispatchBrowserReauth TPPNetworkResponder.canRetry TPPNetworkResponder.maxRetryAttempts TPPNetworkExecutor.refreshTokenAndResume
member: TokenRefreshInterceptor.handleDownloadFailureWithAuthCheck TokenRefreshInterceptor.handleProblem TokenRefreshInterceptor.triggerCoordinatorReauth TokenRefreshInterceptor.triggerBrowserReauth TokenRefreshInterceptor.triggerOIDCReauth
member: DownloadAuthRetryHandler.handleBrowserSessionExpired DownloadAuthRetryHandler.handleNoActiveLoanAsSessionExpiry DownloadAuthRetryHandler.handleAuthFailureIfApplicable
member: BorrowOperation.coordinatorRetryBorrow BorrowOperation.hasBorrowReauthBeenAttempted BorrowOperation.attemptOIDCSilentReauth BookReturnService.handleRevokeError LoanRenewalService.renew
member: AudiobookSessionManager.handleManagerState AudiobookPlaybackRecoveryReducer.shouldTriggerSAMLReauthForPlaybackFailure Account.authSurfaceHosts
member: TPPSignInBusinessLogic.dispatch TPPSignInBusinessLogic.makeRequest TPPSignInBusinessLogic.refreshAuthIfNeeded TPPSignInBusinessLogic.updateUserAccount TPPSignInBusinessLogic.isSamlPossible
member: SignInWebView.makeWebView SignInWebSheetViewModel.injectCookiesAndLoad TPPUserAccount.setCookies
member: AccountDetailViewModel.canSignIn AccountDetailViewModel.shouldShowSignInPrompt AccountDetailViewModel.businessLogicWillSignIn AccountDetailView.signInButtonSection
cases: AuthMechanism = basic token oauthIntermediary saml oidc
cases: AuthOutcome = ok reauthRequired forbidden serverError networkError
cases: ReauthReason = expiredToken invalidCredentials samlSessionExpired oidcRefreshFailed unknown401
cases: AuthRefreshCancellation = userCancelled noActiveAccount refreshAlreadyFailed unsupportedAuthenticationType
cases: AuthDecisionStep = classifierClassified coordinatorRefreshStarted coordinatorRefreshCompleted coordinatorModalCancelled coordinatorSilentRefresh samlCookieValidationFailed tokenRefreshCompleted
test: AuthErrorClassifierTests AuthCoordinatorTests AuthCoordinatorWiringTests AuthDecisionPayloadTests AuthTelemetryEmissionTests CrossDomain401Tests AuthErrorCategoryTests URLResponseAuthenticationTests
test: SignInWebSheetIntegrationTests
test: TPPSAMLSignInTests TPPSAMLFlowTests TPPBasicAuthTests SAMLCookieSyncTests AccountDetailsAuthenticationIsBrowserBasedTests AccountAuthSurfaceHostsTests
test: BookReturnServiceAuthCoordinatorTests BorrowOperationAuthCoordinatorTests TokenRefreshInterceptorAuthCoordinatorTests DownloadAuthRetryHandlerAuthCoordinatorTests TPPNetworkResponderAuthCoordinatorTests
test: AuthErrorClassifierPropertyTests.testInvariant8_foreignHost401_alwaysYieldsOk AuthDecisionEventEmissionTests AuthCoordinatorTelemetryTests
-->
