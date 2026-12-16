---
name: signin-modal-verification-checklist
purpose: What to verify before changing how the sign-in modal and the SAML web sheet are presented and dismissed.
read_when: You change SignInModalView, SignInModalPresenter, SignInModalSheetPresenter, the SignInWebSheet files, or a caller that presents the sign-in modal.
related: [../auth/verification-checklist.md, ../accounts/verification-checklist.md]
type: evolving
status: active
created: 2026-05-28
description: Per-area verification reference; refresh before changing this area
---


# Sign-in modal area — verification checklist

The sign-in modal is a SwiftUI `SignInModalView` hosted in a UIKit form sheet. Callers reach it through
`AppContainer.signInModalSheetPresenter` (`SignInModalSheetPresenter`), which forwards to the static
`SignInModalPresenter`. The caller's completion runs only after the UIKit dismissal has finished, and the
modal is skipped for libraries with no sign-in form. SAML sign-in runs in a separate SwiftUI web sheet
(`SignInWebSheet`). The anchors block at the end lists the symbols this page names.

**Owner area:** `Palace/SignInLogic/SignInModalView.swift`, `Palace/SignInLogic/SignInModalSheetPresenter.swift`, `Palace/SignInLogic/SignInModalPresenter+SignInModalPresenting.swift`, `Palace/SignInLogic/SignInWebSheet.swift`, `Palace/SignInLogic/SignInWebSheetPresenter.swift`, `Palace/SignInLogic/SignInWebSheetViewModel.swift`, `Palace/SignInLogic/SignInWebViewCoordinator.swift`, and the modal entry points in the callers listed below. **Scope distinction:** this file covers the modal *surface* (presentation, dismissal, web-sheet bridge). The sign-in business logic, `TPPSignInBusinessLogic`, auth flow dispatch and `AuthCoordinator` routing are in [the auth checklist](../auth/verification-checklist.md); read both before changing anything that crosses the boundary (for example the modal's completion firing into a coordinator-driven retry).

**Purpose:** the first deliverable of any non-trivial change in this area is *update this file*. Verify what's still true, add what's changed, mark what's UNKNOWN. Three earlier defects here (PP-4114 race, PP-4421 placeholder contrast, HelpSpot 17923 unapproved-copy revert) each came from a precondition that is now written down below.

**Refreshing:** add a row to the refresh history at the bottom of this file.

---

## 1. Call-site map (where the modal is presented / dismissed)

### 1a. `presentSignInModalForCurrentAccount` callers

Found with `git grep -n "presentSignInModalForCurrentAccount" -- Palace`. Every production caller goes through `AppContainer.signInModalSheetPresenter` (or an injected `SignInModalSheetPresenting`), not the static `SignInModalPresenter` API.

| File | Symbol | Trigger | Notes |
|------|--------|---------|-------|
| `Palace/Network/TPPNetworkExecutor.swift` | `TPPNetworkExecutor.presentSignInAfterRefusedRefresh` | Refused token refresh | Fire-and-forget (`completion: nil`). |
| `Palace/Holds/HoldsViewModel.swift` | `HoldsViewModel.init` (`presentSignIn` default) | Holds actions while signed out | SwiftUI view model. |
| `Palace/SignInLogic/TPPReauthenticator.swift` | `TPPReauthenticator.authenticateIfNeeded` | Re-auth orchestration | Uses the container's presenter. |
| `Palace/Book/UI/BookDetail/BookDetailViewModel+AuthGate.swift` | `BookDetailViewModel.ensureAuthAndExecute` | Borrow → sign in → resume | **PP-4114 race site.** Hides the half sheet, presents only after `HalfSheetPresence.runWhenGone` sees it disappear (presented in the same turn, the sign-in sheet sits on the closing half sheet and closes with it), and restores the half sheet in the completion. A sign-in sheet another flow opens on the half sheet (a refused barcode/PIN borrow) holds the half sheet up until it closes (`HalfSheetPresence.watchSignInSheets`). |
| `Palace/AppInfrastructure/AppContainer.swift`, `Palace/MyBooks/DownloadCenterSignInRoute.swift` | `AppContainer.routeDownloadCenterSignIn`, `DownloadCenterSignInRoute.present` | Download-center sign-in prompts | Binds `MyBooksDownloadCenter.presentSignInForCurrentAccount` to the container's presenter. |
| `Palace/MyBooks/TokenRefreshInterceptor.swift` | `TokenRefreshInterceptor.requestCredentialsAndStartDownload` | Credentials needed for a download | `isRequestingCredentials` dedupes concurrent 401s. |
| `Palace/MyBooks/MyBooks/MyBooksViewModel.swift` | `MyBooksViewModel.reloadData` | Signed-out reload of My Books | Fire-and-forget. |
| `Palace/MyBooks/MyBooks/BookCell/BookCellModel.swift` | `BookCellModel.requestDownload`, `BookCellModel.didSelectReserve` | Borrow, download, Listen + reserve from a book row | Two call sites, both through `BookCellModel.signInGate` (`BookCellSignInGate`). A cancelled sheet clears `isLoading`, so the row's button is enabled again (`BookCellModelSignInGateTests`). |
| `Palace/SignInLogic/SignInModalPresenter+SignInModalPresenting.swift` | `CoordinatorSignInModalPresenter.presentSignInModalForCurrentAccount` | `AuthCoordinator` (PalaceAuth) | Async adapter; returns `hasCredentials()` of the account captured before presenting. |

`BorrowReducerCore` emits a `.presentSignInModal` effect that `BorrowOperation` handles; that is an effect name, not a call into this surface.

### 1b. Modal dismissal paths

- **Success:** when a sign-in made in the sheet ends, `AccountDetailViewModel` calls `onSignInCompleted` with the library's auth state, and `SignInModalView` passes it to `SignInModalDismisser.signInCompleted(authState:)`. That calls `dismissWhenSettled()` when `SignInModalView.shouldAutoDismiss` is true. Other changes of the account to signed in do not close the sheet. The hosting controller (`SignInModalDismissalHosting`, fileprivate in `SignInModalView.swift`) fires `onDidFullyDismiss` from `viewDidDisappear` once `presentingViewController == nil`. `SignInModalPresenter.presentSignInModal` clears `isPresenting` in that callback before it runs the caller's completion.
- **User cancel:** Cancel button → `dismissWhenSettled()` → the same `onDidFullyDismiss` → completion runs. Callers check `hasCredentials()` / `authState` to tell success from cancel.
- **Settled dismissal:** `SignInModalDismisser` waits until no presentation or dismissal is in flight in the sheet's chain (bounded by `maxChecks`), then dismisses from the presenter, so an alert the sheet raised while appearing does not crash the dismissal.

### 1c. Web-sheet variants (SAML)

| File | Symbol | Role |
|------|--------|------|
| `Palace/SignInLogic/SignInWebSheet.swift` | `SignInWebSheet` | SwiftUI sheet around the `WKWebView`. |
| `Palace/SignInLogic/SignInWebSheetPresenter.swift` | `SignInWebSheetPresenter` | **Static API** (`present`, `presentOnTop`, `dismissTop`); `cleanup(uuid:)` is fileprivate. |
| `Palace/SignInLogic/SignInWebSheetViewModel.swift` | `SignInWebSheetViewModel` | Navigation decisions, login completion, problem-document recording, cancel, cookie injection. |
| `Palace/SignInLogic/SignInWebViewCoordinator.swift` | `SignInWebViewCoordinator` | `UIViewRepresentable` bridge to `WKWebView`. |
| `Palace/SignInLogic/LegacySAMLAuthAdapter.swift` | `LegacySAMLWebViewPresenter.presentSAMLWebView`, `LegacySAMLWebViewPresenter.dismissSAMLWebView` | Builds `SignInWebSheetViewModel`; calls static `presentOnTop` / `dismissTop`. |
| `Palace/MyBooks/MyBooksDownloadCenter.swift` | `MyBooksDownloadCenter.logInvalidURLRequest` | Builds `SignInWebSheetViewModel` for download-side reauth. |
| `Palace/MyBooks/BookSignInRedirectHandler.swift` | `BookSignInRedirectHandler.handleSAMLStartedState` | Builds `SignInWebSheetViewModel` for borrow-redirect reauth. |

PR #907 (`da9875e28`) converted the SAML web view, the last `UIViewController` in `SignInLogic`, to SwiftUI.

---

## 2. Module ownership

| Module / file | Owner | Public surface (changes break callers) |
|---------------|-------|---------------------------------------|
| `Palace/SignInLogic/SignInModalView.swift` | Main target | `SignInModalView`; `SignInModalPresenter` (`@MainActor @objcMembers`, static `presentSignInModal`, `presentSignInModalForCurrentAccount`, `makeSignInModalController`); `SignInModalDismisser`. `@objcMembers`: search `*.m`/`*.mm` before deleting a member. |
| `Palace/SignInLogic/SignInModalSheetPresenter.swift` | Main target | `SignInModalSheetPresenting`, `SignInModalSheetPresenter` (`@Published presentationState`, a `SignInModalRequestGate`, `productionDriver`), `SignInPresentationState`. Held by `AppContainer.signInModalSheetPresenter`. |
| `Palace/SignInLogic/SignInModalPresenter+SignInModalPresenting.swift` | Main target | `CoordinatorSignInModalPresenter`, the `SignInModalPresenting` adapter that `AppContainer` injects into the PalaceAuth `AuthCoordinator`. |
| `Palace/SignInLogic/SignInWebSheet*.swift` (4 files) | Main target | `SignInWebSheet`, `SignInWebSheetViewModel` (built by 3 callers), `SignInWebSheetPresenter` static API, `SignInWebViewCoordinator`. |

The modal surface has callers outside `SignInLogic/` in `AppInfrastructure`, `Network`, `Holds`, `Book` and `MyBooks` (Section 1a). Moving these files into a package means moving or re-exporting that surface for each of them.

---

## 3. Modal × auth-type matrix

Auth types are `AccountDetails.AuthType`. `UserAccountAuthHelper.needsAuth` is true for `basic`, `oauthIntermediary`, `saml`, `token` and `oidc`.

| Auth type | Initial sign-in | Reauth after a 401 |
|-----------|-----------------|--------------------|
| `.basic` | Modal with barcode and PIN fields | Modal |
| `.token` | Modal with the credential fields | Modal |
| `.oauthIntermediary` (e.g. Clever) | Modal; "Sign In" opens the intermediary URL in the browser (`TPPSignInBusinessLogic.oauthLogIn`) and waits for the redirect | Modal |
| `.saml` | Modal; "Sign In" opens `SignInWebSheet` (`WKWebView`) | Modal or web sheet (see the auth checklist) |
| `.oidc` | Modal; "Sign In" starts `ASWebAuthenticationSession` (`TPPSignInBusinessLogic.oidcLogIn`) | **Silent reauth** in `TokenRefreshInterceptor.triggerOIDCReauth`, not through the modal; its failure path falls back to browser reauth, which reaches the coordinator. |
| `.anonymous`, `.coppa`, `.none` | **No modal.** `presentSignInModalForCurrentAccount` (static and `SignInModalSheetPresenter`) fires the completion without presenting when `needsAuth` is false (SQ-005). | — |

Completion runs after dismissal on success and on cancel alike; callers decide by re-reading credentials.

**Account-switching guard:** `SignInModalPresenter.presentSignInModal` returns without presenting while `accountsManager.isAccountSwitching` is true (F-032).

---

## 4. Presentation lifecycle invariants (do not regress)

1. **One modal at a time, two layers, no dropped request:** `SignInModalSheetPresenter` and the static `SignInModalPresenter` each hold a `SignInModalRequestGate`. Concurrent 401s from catalog refresh, bookmark sync and profile fetch must not stack modals. A request that arrives while a modal is up joins it: `SignInModalRequestGate.admit` keeps its completion, and `SignInModalRequestGate.close` runs it after the first one when the modal closes. Callers such as the auth coordinator's credential refresh wait on that completion, so a dropped one stalls them for the session. Tests: `SignInModalLifecycleTests.testPresenter_singleFlight_secondPresentationBeforeFirstDismisses_joinsAndCompletesWithIt`, `SignInModalRequestGateTests`.
2. **No-form skip:** when `needsAuth` is false, fire the completion and do not present or publish state (SQ-005). Test: `SignInModalLifecycleTests.testPresenter_currentAccountNeedsNoAuth_shortCircuitsWithoutPublishingState`.
3. **Account-switch suppression:** a 401 that arrives during a library switch does not prompt for the old library (F-032), in `SignInModalPresenter.presentSignInModal`. The request completes at once, and its caller re-checks credentials. Test: `SignInModalRequestCompletionTests`.
4. **Completion fires after dismissal:** `SignInModalDismissalHosting.viewDidDisappear` (fired once, `presentingViewController == nil`) is the only place the caller's completion runs. `SignInModalView` passes `completion: nil` and never calls it inline. This is the PP-4114 fix (commit `8ed7451c1`); do not add an inline completion to the view body.
5. **Clear the guards before the completion:** `SignInModalRequestGate.close` opens the gate, and `SignInModalSheetPresenter` clears `presentationState`, before the caller's completion runs. The completion may present a half sheet (BookDetail does). Test: `SignInModalLifecycleTests.testPresenter_presentingToDismissed_clearsPresentationStateOnDriverCompletion`.
6. **Dismiss only once the chain is settled:** `SignInModalDismisser.dismissWhenSettled`. Tests: `SignInModalAutoDismissTests`.
7. **`forceReauthMode` is `true`** in the wrapped `AccountDetailView`. A caller that wants the non-force path is a separate decision and needs the cancel semantics re-evaluated.

---

## 5. Telemetry surface points

The modal surface does not emit its own analytics events. Auth-decision telemetry is in the `AuthCoordinator` path (see the auth checklist, Section 5); when the coordinator presented the modal and it ends without credentials, `AuthCoordinator` records `AuthDecisionStep.coordinatorModalCancelled`. Direct callers (for example `BookCellModel`) are not instrumented. Candidate gaps, to be raised as tickets rather than added unasked:

- a "modal presented" event, to compare modal frequency with the no-form skip rate and find mis-classified libraries;
- separate cancel and success events for direct callers.

A problem document served during SAML sign-in reaches the user through `SignInWebSheetViewModel.recordProblem(document:)`, which `LegacySAMLWebViewPresenter` bridges to the business logic's UI delegate (HelpSpot 17870).

---

## 6. Test surface

| File | Tests | What it covers |
|------|-------|----------------|
| `PalaceTests/SignInLogic/SignInModalPredicateTests.swift` | 3 | `SignInModalView.shouldAutoDismiss` for logged in, logged out and stale credentials (PR #938). |
| `PalaceTests/SignInLogic/SignInModalLifecycleTests.swift` | 9 | `SignInModalSheetPresenter`: single flight, state publish and clear, no-form and nil-account short-circuits, re-presentation, and the `TPPReauthenticator` path through the container seam. |
| `PalaceTests/SignInLogic/SignInModalAutoDismissTests.swift` | 7 | `SignInModalDismisser`: closes once while an alert or presentation is in flight. |
| `PalaceTests/SignInLogic/SignInModalSAMLOIDCTests.swift` | 6 | `needsAuth` per auth type and the borrow re-auth guard by book state. |
| `PalaceTests/SignInLogic/SignInWebSheetViewModelTests.swift` | 31 | Web-sheet view model: navigation decisions, login completion, problem documents, cancel, cookies. |
| `PalaceTests/SignInLogic/SignInWebSheetIntegrationTests.swift` | 2 | Universal-link completion with cookies; cookie injection before the first load. |
| `PalaceTests/SignInLogic/LegacySAMLProblemDocumentPropagationTests.swift` | 7 | Web sheet → adapter → business logic problem-document propagation. |

**End-to-end driving:** `ASWebAuthenticationSession` and the browser are out of process, and XCTest accessibility does not see them. Check SAML and OIDC modal flows end to end on a simulator with an out-of-process UI driver, not with XCTest UI tests.

**Tests that test behaviour (must survive any refactor):**
- The invariants in Section 4.
- SAML web-sheet problem-document propagation.
- The no-form short-circuit.

**Tests that test implementation (can be rewritten when the code underneath changes):**
- Tests on the order of callbacks inside the hosting controller; these change if the modal becomes a SwiftUI `.sheet`.
- Tests on the `SignInWebSheetPresenter` static API; these change if the web-sheet presenter becomes instance-based.

---

## 7. Known traps

- **PP-4421 placeholder contrast** — text-field placeholders rendered grey and looked like disabled fields. Fixed with an explicit `prompt:` in `.secondary` foreground; `AccountDetailView.barcodeInputCell` and `AccountDetailView.pinInputCell` show the pattern. A new field in the modal uses the same pattern, not a bare `TextField("Placeholder", text: $x)`.
- **HelpSpot 17923 / unapproved copy** — a fix added a "Tap here to enter your [label]" caption that had not been through design review; it was reverted in PR #976. Do not add user-facing copy in this area (placeholders, button labels, alert text, captions) without design sign-off recorded in the PR description.
- **`SignInWebSheetPresenter` is static.** `LegacySAMLWebViewPresenter` and the two `Palace/MyBooks/` callers use it. Do not add new static-API callers; an instance-based presenter would need the same treatment `CoordinatorSignInModalPresenter` gives the sign-in modal.
- **The modal is still presented imperatively.** `SignInModalSheetPresenter` publishes `presentationState` for SwiftUI observers, but the presentation itself goes through `SignInModalPresenter.presentSignInModal` and `TPPPresentationUtils.safelyPresent` into a `UIHostingController`. A caller that presents another sheet synchronously in the completion is exposed to the PP-4114 race; drive the next sheet from published state instead.
- **Fire-and-forget callers** — `TPPNetworkExecutor.presentSignInAfterRefusedRefresh` and `MyBooksViewModel.reloadData` pass `completion: nil`. A request with a completion gets it when its modal closes, when the modal it joined closes, or at once during a library switch. One case is not bounded: if `TPPPresentationUtils.safelyPresent` cannot present (no root view controller), the modal never shows, the gate stays closed, and joined requests keep waiting.

---

## 8. Pre-change checklist

Before any non-trivial change in this area:

1. **Refresh Sections 1 and 3** — `git grep -n "presentSignInModalForCurrentAccount\|SignInModalPresenter\|SignInWebSheetViewModel(" -- Palace` catches new call sites.
2. **Confirm the Section 4 invariants** — run `SignInModalPredicateTests`, `SignInModalLifecycleTests` and `SignInModalAutoDismissTests` against current `develop`. Fix a flaky test before starting; do not skip it with `XCTSkip`.
3. **Mutation-test the changed file** — for example `python3 scripts/palace_mutate.py --file Palace/SignInLogic/SignInModalSheetPresenter.swift --tests PalaceTests/SignInModalLifecycleTests`. Report killed, survived and errored.
4. **Check for new user-facing copy** — `git diff develop... -- 'Palace/SignInLogic/SignInModal*.swift' 'Palace/SignInLogic/SignInWeb*.swift'` and read every string literal. New copy waits for design sign-off.
5. **Drive one SAML and one OIDC sign-in in the simulator** on the rebuilt app. XCTest cannot see `ASWebAuthenticationSession` or the browser.
6. **Add a row to Section 9.**

---

## 9. Refresh history

| Date | Refreshed by | Notes |
|------|-------------|-------|
| 2026-12-02 | PP-5708 | Line numbers replaced with symbols and an anchors block. Call sites now go through `SignInModalSheetPresenter`; `SignInModalHostingController` is `SignInModalDismissalHosting`; no `SignInModalPredicates` type exists under `Palace/` (the extracted predicate is `SignInModalView.shouldAutoDismiss`). Added `SignInModalDismisser`, the two-layer duplicate guard, and the OAuth browser path. Removed references to private planning notes. |
| 2026-05-28 | PR #1019 (initial baseline) | Derived from PR #905 (`8ed7451c1`), PR #907 (`da9875e28`), PR #938, PR #976 and PR #1018 (`CoordinatorSignInModalPresenter`). |

---

**This file is owned by the sign-in modal area.** If you change anything in the files listed in Section 2, update the relevant section here before you commit. Changes that touch both this surface and the auth-flow business logic update both checklists.

<!-- anchors
type: HalfSheetPresence SignInModalView SignInModalPresenter SignInModalRequestGate SignInModalSheetPresenter SignInModalSheetPresenting SignInPresentationState SignInModalDismisser SignInModalDismissalHosting CoordinatorSignInModalPresenter
type: BookCellSignInGate
type: SignInWebSheet SignInWebSheetPresenter SignInWebSheetViewModel SignInWebViewCoordinator LegacySAMLWebViewPresenter DownloadCenterSignInRoute UserAccountAuthHelper
member: SignInModalView.shouldAutoDismiss SignInModalPresenter.presentSignInModal SignInModalPresenter.presentSignInModalForCurrentAccount SignInModalPresenter.makeSignInModalController
member: SignInModalSheetPresenter.presentSignInModalForCurrentAccount SignInModalSheetPresenter.presentationState SignInModalSheetPresenter.isPresentingPublisher SignInModalSheetPresenter.productionDriver
member: HalfSheetPresence.runWhenGone HalfSheetPresence.watchSignInSheets
member: SignInModalRequestGate.admit SignInModalRequestGate.close SignInModalRequestGate.isPresenting
member: SignInModalDismisser.dismissWhenSettled SignInModalDismisser.maxChecks SignInModalDismissalHosting.viewDidDisappear CoordinatorSignInModalPresenter.presentSignInModalForCurrentAccount
member: SignInWebSheetPresenter.present SignInWebSheetPresenter.presentOnTop SignInWebSheetPresenter.dismissTop SignInWebSheetViewModel.recordProblem SignInWebSheetViewModel.recordCancel
member: LegacySAMLWebViewPresenter.presentSAMLWebView LegacySAMLWebViewPresenter.dismissSAMLWebView UserAccountAuthHelper.needsAuth AppContainer.signInModalSheetPresenter AppContainer.routeDownloadCenterSignIn
member: TPPNetworkExecutor.presentSignInAfterRefusedRefresh TPPReauthenticator.authenticateIfNeeded BookDetailViewModel.ensureAuthAndExecute TokenRefreshInterceptor.requestCredentialsAndStartDownload
member: TokenRefreshInterceptor.triggerOIDCReauth MyBooksViewModel.reloadData BookCellModel.requestDownload BookCellModel.didSelectReserve MyBooksDownloadCenter.logInvalidURLRequest BookSignInRedirectHandler.handleSAMLStartedState
member: BookCellModel.signInGate
member: TPPSignInBusinessLogic.oauthLogIn TPPSignInBusinessLogic.oidcLogIn AccountDetailView.barcodeInputCell AccountDetailView.pinInputCell
cases: AccountDetails.AuthType = basic coppa anonymous oauthIntermediary saml token oidc none
cases: SignInPresentationState = forCurrentAccount forSpecificAccount
test: SignInModalPredicateTests SignInModalAutoDismissTests SignInModalSAMLOIDCTests SignInWebSheetViewModelTests SignInWebSheetIntegrationTests LegacySAMLProblemDocumentPropagationTests
test: SignInModalLifecycleTests.testPresenter_singleFlight_secondPresentationBeforeFirstDismisses_joinsAndCompletesWithIt
test: SignInModalRequestGateTests SignInModalRequestCompletionTests
test: BookCellModelSignInGateTests
test: SignInModalLifecycleTests.testPresenter_currentAccountNeedsNoAuth_shortCircuitsWithoutPublishingState
test: SignInModalLifecycleTests.testPresenter_presentingToDismissed_clearsPresentationStateOnDriverCompletion
-->
