---
purpose: Steps to support a new way for a library to sign patrons in, from the authentication document to the sign-in flow, re-auth and tests.
read_when: A library's authentication document offers a type the app does not know, or you change how an existing sign-in method is chosen or refreshed.
related: [../architecture/domain-model.md, ../architecture/areas/auth/verification-checklist.md, ../architecture/areas/signin-modal/verification-checklist.md]
---

# Add a sign-in method

A library lists its sign-in methods in its authentication document. The app
parses each into `AccountDetails.Authentication`, maps its
`AccountDetails.AuthType` to `AuthMethodType` (sign-in reducer) and
`AuthMechanism` (re-auth coordinator), and `TPPSignInBusinessLogic` runs the
sign-in. Sign-in is a critical path, so every branch needs a test.

## Steps

1. **Parse it.** Add a case to `AccountDetails.AuthType` (in
   `Palace/Accounts/Library/Account.swift`) whose raw value is the type URI the
   server sends. An unknown URI decodes to `.none`, so without this case the
   method is ignored. In the `AccountDetails.Authentication` initializer, read
   the links the method needs (OIDC reads its `authenticate` and `logout`
   links) and clear the others. Add an `isX` property next to `isOidc` if
   callers need one, and decide `needsAuth`, `isBrowserBased` and
   `reauthStrategy` for it. Tests: `AuthTypeTests`, `AuthenticationTests`,
   `AccountDetailsNeedsAuthAggregateTests`,
   `AccountDetailsAuthenticationIsBrowserBasedTests`.
2. **Map it to the reducer and coordinator families.** The private
   `asAuthMethodType` property (in `TPPSignInBusinessLogic.swift`) maps to
   `AuthMethodType`; `CoordinatorAccountProvider.map(authType:)` maps to `AuthMechanism`.
   If the method behaves like an existing family (an in-app form, or a browser
   redirect), map it there. If not, add a case to `AuthMethodType` and
   `AuthMechanism` (package `PalaceAuth`) and decide
   `AuthMethodType.requiresBrowserRefresh` and
   `AuthMechanism.requiresBrowserFlow`. Tests: `AuthReducerTests`,
   `AuthCoordinatorTests`.
3. **Run the sign-in.** Add an arm to the `switch` in
   `TPPSignInBusinessLogic.logIn(with:)`. Put the flow in its own extension
   file, as `TPPSignInBusinessLogic+OIDC.swift` does with
   `TPPSignInBusinessLogic.oidcLogIn` and
   `TPPSignInBusinessLogic.handleOIDCCallback`. Report progress through the
   reducer actions (`AuthAction`) so the state stays in `AuthReducer`. OIDC
   signs in through `ASWebAuthenticationSession` with its own callback scheme,
   which needs no entry in `PalaceConfig/Palace-Info.plist`; only a scheme the
   system opens through `TPPAppDelegate` or `SceneDelegate` goes in
   `CFBundleURLSchemes` there. Sign-out lives in
   `TPPSignInBusinessLogic+SignOut.swift`.
4. **Re-auth during borrow and download.** `BorrowOperation.failureAuthKind`
   turns the method into `BorrowReducerCore.FailureAuthKind`, which decides
   what a failed borrow does next. It is an `if` chain, and `needsAuth` is a
   hand-written `||` list, so the compiler flags a missing method in neither.
   Check `TokenRefreshInterceptor` for
   per-method branches, and the `DownloadUserAccount` protocol (package
   `PalaceDownloads`, conformed by `TPPUserAccount`), which exposes the
   method to the download code as `isSaml`, `isOidc` and `reauthStrategy`.
   Tests: `BorrowReducerCoreContractTests`.
5. **Show it.** `AccountDetailView` is the sign-in form in Settings and in
   the sign-in sheet; `AccountDetailViewModel` builds its rows as `CellType`
   values (`.authMethod`, `.samlIDP`, `.barcode`, `.pin`). Give every new
   control an accessibility label and use text styles that scale.
6. **Test the flow.** Model the new test file on `TPPSignInOIDCTests.swift`,
   which has one class per concern (for example `OIDCAuthDocumentParsingTests`,
   `OIDCLoginRoutingTests`, `OIDCSignOutRegressionTests`). Lock the call
   order of a redirect callback with a contract snapshot, as
   `SignInTokenContractTests` does. Add new files to the project with
   `scripts/pbxproj_add_swift.rb`.

## Keeping the docs in step

[`domain-model.md`](../architecture/domain-model.md) lists the sign-in
families in its anchors block (`cases: AuthMethodType = ...`). If you added a
case, `python3 scripts/check-doc-references-resolve.py` fails until the list
matches; `--fix` rewrites it. Add the method to the "Sign-in method" glossary
row by hand, and update the auth and sign-in modal checklists named above when
the flow changes what they ask you to re-verify.

<!-- anchors
type: AccountDetails FailureAuthKind TPPAppDelegate SceneDelegate AuthMethodType AuthMechanism AuthReducer AuthAction TPPSignInBusinessLogic CoordinatorAccountProvider BorrowOperation BorrowReducerCore TokenRefreshInterceptor DownloadUserAccount TPPUserAccount AccountDetailView AccountDetailViewModel CellType
member: TPPSignInBusinessLogic.logIn TPPSignInBusinessLogic.oidcLogIn TPPSignInBusinessLogic.handleOIDCCallback CoordinatorAccountProvider.map BorrowOperation.failureAuthKind
member: AuthMethodType.requiresBrowserRefresh AuthMechanism.requiresBrowserFlow
test: AuthTypeTests AuthenticationTests AccountDetailsNeedsAuthAggregateTests AccountDetailsAuthenticationIsBrowserBasedTests AuthReducerTests AuthCoordinatorTests
test: BorrowReducerCoreContractTests OIDCAuthDocumentParsingTests OIDCLoginRoutingTests OIDCSignOutRegressionTests SignInTokenContractTests
-->
