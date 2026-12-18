---
purpose: The app's domain vocabulary, main entities and state machines, each named as the code names it.
read_when: You meet a domain word (library, patron, loan, hold, fulfillment) or change a state enum, a reducer or a lifecycle rule.
related: [state-management-doctrine.md, account-state-machine.md, per-book-registry-storage.md, triage-bot-v1-as-built.md]
---

# Domain model

The code is the model. This page names each concept, maps it to the type that
holds it, and points at the test that pins its behaviour. It does not restate
transition tables or rules: those live in the code and tests named here. The
anchors block at the end lists the types, members, state lists and tests this
page relies on, and `scripts/check-doc-references-resolve.py` fails a PR that
breaks one.

## Glossary

| Term | Meaning | In the code | Other words in use |
|---|---|---|---|
| Library | An organisation a patron borrows from. | `Account`, held by `AccountsManager`; the selected one is `AccountsManager.currentAccount`. | "account" in code means a library, not a person. |
| Library details | What the library's authentication document says: sign-in methods, loans URL, features. | `AccountDetails`, loaded through `Account.LoadState`. | "auth document". |
| Patron | The person using the app. | Their sign-in at one library is a `TPPUserAccount`, from `AccountsManager.userAccount(for:)`. | "user" in code (`TPPUserAccount`). |
| Credentials | Barcode and PIN, a bearer token, or SAML cookies. | Stored per library by `TPPUserAccount`, in the keychain. A typed barcode and PIN reach sign-in through `AccountDetailViewModel`'s credentials provider, which drops leading and trailing whitespace; inner spaces are kept. | The sign-in fields use the library's own labels (`patronIDLabel`, `pinLabel`), or "Barcode or Username" and "PIN" when it sends none. |
| Managed configuration | Settings a school's MDM pushes to the app, which can name the library to start with and restrict the list to configured libraries. | `ManagedAppConfiguration`, read from the `com.apple.configuration.managed` defaults key; applied by `ManagedLibraryPreconfigurator`. | "MDM configuration", "AppConfig". |
| Sign-in method | How a library authenticates. | `AuthMethodType`. | "auth type", "IdP" for SAML. |
| Book | One title from a catalog feed. | `TPPBook`. | "entry", "publication". |
| Shelf | The books a patron has on loan or on hold at one library. | `TPPBookRegistry`; one `TPPBookRegistryRecord` per book. | "registry", "My Books". |
| Loan | A book the library has lent to the patron. | A record in `downloadNeeded`, `downloading`, `downloadFailed`, `downloadSuccessful`, `used` or `returning` (`SAMLStarted` while a SAML download starts). | "checkout". |
| Borrow | Ask the library for a loan. | `BorrowOperation`, decided by `BorrowReducerCore`. | "check out". |
| Hold | A place in the queue for a book with no free copy, or a reserved copy ready to borrow. | Record state `holding`; feed availability `reserved` or `ready`; `HoldsReducer`. | The UI says "Holds"; code and server say "reservations" (`AccountDetails.supportsReservations`). |
| Return | Give a loan back. | `BookReturnService`, planned by `ReturnReducer`. | "revoke" (the server's word). |
| Download | Fetch a loan's content file. | `MyBooksDownloadCenter`, started through `DownloadStartReducer`. | |
| Fulfillment | Turn a downloaded file into a readable, licensed book for its DRM. | `RightsManagementDispatcher` routes by `MyBooksDownloadInfo.MyBooksDownloadRightsManagement`; LCP goes to `LCPFulfillmentHandler`. | "fulfil", "acquisition". |
| DRM | The protection on a book: Adobe, LCP, a bearer token, or none. | The rights cases above. | |

## Entities

```mermaid
classDiagram
    AccountsManager "1" --> "*" Account : libraries
    Account --> AccountDetails : details
    AccountsManager ..> TPPUserAccount : userAccount(for:)
    TPPBookRegistry "1" --> "*" TPPBookRegistryRecord : one shelf per library
    TPPBookRegistryRecord --> TPPBook : book
    TPPBookRegistryRecord --> TPPBookState : state
```

A library (`Account`) and the patron's sign-in there (`TPPUserAccount`) are two
objects, keyed by the same library UUID. The shelf is per library: switching
libraries switches the shelf. `TPPBookRegistry` is the single source of truth
for a book's state.

## State machines

Each one names its enum, where transitions are decided, and the tests that pin
the table. A diagram marked with a `%%` line is checked against the code.

### Book state

`TPPBookState`. The legal moves are `TPPBookState.allowedTransitions`, consulted
on every `TPPBookRegistry.setState` call: an illegal move calls the registry's
handler (an assertion in debug builds, a log in release) and is still applied.
Other writers set the state without that check: `TPPBookRegistry.addBook` (a
borrow records its result state there), `TPPBookRegistry.updateAndRemoveBook`,
`TPPBookRegistry.validateDownloadedContent`, and the loans-feed merge and
load-time reconciliation in `BookRegistrySync`. Pinned by `TPPBookRegistryMutationContractTests` and
`BookRegistryReconciliationTableTests`. Self-transitions are always allowed and
are not drawn.

```mermaid
stateDiagram-v2
    %% transitions: TPPBookState.allowedTransitions
    unregistered --> downloadNeeded
    unregistered --> downloading
    unregistered --> holding
    unregistered --> unsupported
    downloadNeeded --> unregistered
    downloadNeeded --> downloading
    downloadNeeded --> downloadFailed
    downloadNeeded --> downloadSuccessful
    downloadNeeded --> holding
    downloadNeeded --> SAMLStarted
    downloading --> unregistered
    downloading --> downloadNeeded
    downloading --> downloadFailed
    downloading --> downloadSuccessful
    downloading --> SAMLStarted
    downloadFailed --> unregistered
    downloadFailed --> downloadNeeded
    downloadFailed --> downloading
    downloadFailed --> holding
    downloadSuccessful --> unregistered
    downloadSuccessful --> downloadNeeded
    downloadSuccessful --> returning
    downloadSuccessful --> used
    returning --> unregistered
    returning --> downloadFailed
    holding --> unregistered
    holding --> downloadNeeded
    holding --> downloading
    used --> unregistered
    used --> downloadNeeded
    used --> downloadSuccessful
    used --> returning
    unsupported --> unregistered
    SAMLStarted --> unregistered
    SAMLStarted --> downloadNeeded
    SAMLStarted --> downloading
    SAMLStarted --> downloadFailed
```

Book rows and detail views follow `TPPBookRegistry.bookStatePublisher`, not the
shelf as a whole, so a writer that changes a visible book's state must send it
there. A load sends every book; a loans sync sends each state it changes or adds
(`TPPBookRegistrySyncContractTests.testSync_publishesTheStateOfEachBookItAdds`).
Sign-out and every library reset (`TPPBookRegistry.reset`), a sync that
removes a book, and `TPPBookRegistry.validateDownloadedContent` send no per-book
state. A reset sends the library's ID on `TPPBookRegistry.accountResetPublisher`
instead; the audiobook session stops a book that belongs to that library.

### Library load state

`Account.LoadState`, kept per library UUID by `AccountStateStore` so it
survives `Account` objects being replaced. Readers that need `AccountDetails`
call `Account.awaitReady`, which always has a time limit
(`Account.defaultReadinessTimeout` unless the caller passes one) and throws
`readinessTimedOut` when the state stays non-terminal. A library switch writes `detailsEvicted` to the
previous library. Design and history: [account-state-machine.md](./account-state-machine.md).
Pinned by `AccountStateMachineTests` and `AccountsManagerStateMachineWiringTests`.

```mermaid
stateDiagram-v2
    %% states: Account.LoadState
    [*] --> notLoaded
    notLoaded --> basicInfoLoaded : registry loaded
    basicInfoLoaded --> detailsLoading : auth document fetch
    detailsLoading --> detailsLoaded : parsed
    detailsLoading --> detailsFailed : fetch or parse failed
    detailsFailed --> detailsLoading : retry or reconnect
    detailsLoaded --> detailsEvicted : patron switched library (from any state)
    detailsEvicted --> detailsLoading : library current again
```

### Managed library pre-selection

A school's MDM can name the library a device starts with. With the
`managed_library_configuration_enabled` flag on, `ManagedLibraryLaunchCoordinator`
selects it instead of showing the first-run picker, once per configuration
fingerprint. The flag reads `ManagedLibraryFlagReading` `on`, `off` or
`unknown`; a configured fresh install holds the picker while the flag is
`unknown`, up to `ManagedLibraryPreconfigurator.registryWaitLimit`. States and
events: [managed-library-launch.md](./managed-library-launch.md). Pinned by
`ManagedLibraryLaunchCoordinatorTests`.

### Patron sign-in state

`TPPAccountAuthState` records whether the patron is signed in at one library:
`loggedOut`, `loggedIn`, or `credentialsStale` (the session expired after a 401
but the Adobe activation is still valid, so re-authenticating skips Adobe
activation). The downloads package mirrors it as `DownloadAuthState`; the
mapping is exhaustive and pinned by
`DownloadAccountContextAdapterTests.testDownloadAuthStateMapping_coversEveryState`.
Pinned by `TPPAccountAuthStateEnumTests` and `TPPUserAccountAuthStateTests`.

```mermaid
stateDiagram-v2
    %% states: TPPAccountAuthState
    [*] --> loggedOut
    loggedOut --> loggedIn : sign in
    loggedIn --> credentialsStale : 401 received
    loggedIn --> loggedOut : sign out
    credentialsStale --> loggedIn : re-authenticate
    credentialsStale --> loggedOut : sign out
```

### Shelf load state

`TPPBookRegistry.RegistryState` says where the shelf is between disk and server:
`unloaded`, `loading`, `loaded`, `syncing`, `synced`. Pinned by
`TPPBookRegistryStateConcurrencyTests`.

### Borrow

`BorrowReducerCore` decides: `responseState` maps the server's answer to a
book state (a borrow the server turned into a hold is an error), then
`postResponseEffects` and `failureEffects` plan what runs. `BorrowOperation`
runs the plan; screens reach it through `MyBooksDownloadCenter.borrowAsync`.
On the book detail screen, `BorrowReducer` owns the button slice
(`BorrowAction`). Pinned by `BorrowReducerCoreContractTests`,
`BorrowOperationContractTests` and `BorrowReducerTests`.

```mermaid
sequenceDiagram
    participant MyBooksDownloadCenter
    participant BorrowOperation
    participant BorrowReducerCore
    participant TPPBookRegistry
    MyBooksDownloadCenter->>BorrowOperation: borrowAsync(book)
    BorrowOperation->>BorrowOperation: fetch the acquisition feed
    BorrowOperation->>BorrowReducerCore: responseState(server answer)
    BorrowOperation->>TPPBookRegistry: addBook, setState
    BorrowOperation->>BorrowReducerCore: postResponseEffects
    BorrowOperation->>MyBooksDownloadCenter: startDownload (when asked to)
```

### Download and fulfillment

`DownloadStartReducer` decides how a download starts for the book's state and
the patron's credentials; `DownloadStartCoordinator` admits the start and
`DownloadStartDispatcher` runs the plan. When the file lands,
`RightsManagementDispatcher.dispatch` routes on the rights case. Pinned by `DownloadStartReducerContractTests`, `DownloadStartDispatcherContractTests`,
`RightsManagementDispatchContractTests` and `LCPFulfillmentHandlerTests`.

```mermaid
sequenceDiagram
    participant MyBooksDownloadCenter
    participant DownloadStartCoordinator
    participant DownloadStartDispatcher
    participant DownloadStartReducer
    participant RightsManagementDispatcher
    participant LCPFulfillmentHandler
    participant TPPBookRegistry
    MyBooksDownloadCenter->>DownloadStartCoordinator: startDownloadAsync(book)
    DownloadStartCoordinator->>DownloadStartDispatcher: start for the book's state
    DownloadStartDispatcher->>DownloadStartReducer: reduceRegular / routeWithCredentials
    Note over MyBooksDownloadCenter: the file downloads
    MyBooksDownloadCenter->>RightsManagementDispatcher: dispatch(rights)
    RightsManagementDispatcher->>MyBooksDownloadCenter: fulfillLCPLicense (LCP)
    MyBooksDownloadCenter->>LCPFulfillmentHandler: fulfillLCPLicense
    LCPFulfillmentHandler->>MyBooksDownloadCenter: markDownloadSuccessful
    MyBooksDownloadCenter->>TPPBookRegistry: setState(downloadSuccessful)
```

### Return

`ReturnReducer.startRoute` picks a network revoke or a local clean-up,
`ReturnReducer.classifyError` routes a failed revoke, and
`ReturnReducer.cleanupEffects` plans the clean-up. `BookReturnService` runs it.

A failed revoke takes the first route that applies:

| Failure | Route | Loan on the device |
| --- | --- | --- |
| The answer is not a feed, or the server says the loan is gone | `treatAsSuccessCleanup` | Removed |
| The server asks for a new sign-in | `reauthAndRetry` | Kept until the retry |
| The app cancelled the request, as a library switch does | `endQuietly` | Kept, no alert |
| No connection to the server (`NSError.isConnectivityError`) | `enqueueOffline` | Kept; the return is queued and the patron is told |
| Anything else | `genericFailureAlert` | Kept, with a failure alert |

`OPDSFeedService` throws the `NSURLErrorDomain` error when a request got no
usable response, and `PalaceError.parsing(.opdsFeedInvalid)` when the server's
answer is neither a feed nor a problem document. Only the second one can mean a
finished return.

A patron's return that ends in an alert completes when the alert is gone, by a
tap or not (`ReturnAlertCompletion`), because the completion closes the sheet
under the alert. A queued return is saved before its alert is shown. Closing the
alert sends it; a network change, a loaded shelf or another queued return can
send it earlier, under the open alert. A return run by the offline queue
completes at once.

A queued return belongs to one loan and one patron session. It leaves the queue
unsent when a sync removes the book, for example after the loan expired, and when
the book becomes `.unregistered` (`OfflineQueueCoordinator`): after another
return, or when a download finds the loan over and borrows the book again. A
cancelled hold is queued as `.cancelHold`. It leaves the queue also when the book
is no longer `.holding`, because the patron has borrowed it and the same request
would return the loan; a hold that becomes ready is still `.holding`. It leaves
earlier when the patron taps Borrow: `BorrowOperation` drops it before the loan
request, also when that borrow then fails, and the hold stays. Every entry
also goes when the patron signs out, and a return that fails after the sign-out
is not saved (`OfflineQueueService`). Book detail then shows the registry's state
(`BorrowAction.returnFinished`), so a failed or queued return shows the loan
again.
Pinned by `ReturnReducerContractTests`, `BookReturnServiceContractTests`,
`BookReturnTransportErrorTests`, `BookReturnAlertCompletionTests` and
`OfflineQueueLibraryScopeTests`.

### Holds

`HoldsReducer` keeps the Holds screen: ready and reserved holds are listed
apart from the rest (`HoldsState.reservedBooks`, `HoldsState.heldBooks`).
Pinned by `HoldsReducerTests`.

### Sign-in

`AuthReducer` holds the sign-in lifecycle (`AuthState`, `AuthAction`) for every
`AuthMethodType`. `TPPSignInBusinessLogic` dispatches to it and performs the
network and keychain work; the canonical credential store is `TPPUserAccount`.
Pinned by `AuthReducerTests`.

```mermaid
sequenceDiagram
    participant TPPSignInBusinessLogic
    participant AuthReducer
    participant TPPUserAccount
    TPPSignInBusinessLogic->>AuthReducer: credentialCaptureStarted
    TPPSignInBusinessLogic->>AuthReducer: credentialsValidationStarted
    Note over TPPSignInBusinessLogic: sign-in request to the library
    TPPSignInBusinessLogic->>AuthReducer: credentialsValidationSucceeded or Failed
    TPPSignInBusinessLogic->>TPPUserAccount: store credentials
    TPPSignInBusinessLogic->>AuthReducer: userAccountUpdated
```

### Adobe activation release

Sign-out asks Adobe to release the device's activation, then deletes the
activation identifiers from the keychain whatever Adobe answers. When the
release does not complete (no licensor, no DRM connector, an Adobe error,
offline, or no answer before the timeout), `AdobePendingReleaseLedger` keeps a record of the
activation (library, Adobe user ID, device ID, failed retries) in
`UserDefaults`. RMSDK keeps the activation on the device after a failed
release, so the release can be retried: at the next sign-in to that library,
and before the next device activation, with the newly fetched client token.
Sign-out first asks the library for a fresh client token. Without the library's
details (an offline launch leaves them unloaded) there is no address to ask, and
sign-out goes on with the licensor stored on the account
(`SignOutPendingAdobeReleaseTests.testSignOut_LibraryDetailsNotLoadedOffline_RecordsTheActivation`).
Full Reset (Settings, Advanced) sends and records a release through the same step
(`AdobePendingReleaseLedger.release`), with two differences: it uses the stored
licensor without asking for a fresh token, and it completes without waiting for
Adobe. `FullResetPendingAdobeReleaseTests` covers its outcomes. An app closed
before the answer or the timeout leaves no record; no test covers that case.
`AdobePendingReleases.reduce` applies `AdobePendingReleaseEvent`
(`signOutNotReleased`, `released`, `retryFailed`, `activationIsCurrent`); a
record is dropped after `AdobePendingReleases.maxFailedRetries` failed retries.
The connector's deauthorize releases only the activation whose user ID and
device ID both match (`NYPLADEPT.indexOfActivation`). When none matches, or
either identifier is nil, it releases nothing and its completion reports
failure with `NYPLADEPTErrorUserNotActivated`; it calls its completion once.
That answer is no proof of a release, because RMSDK's list is also empty when it
cannot read the keychain. Sign-out and Full Reset treat it as released only when
Adobe released the same activation after their own release was sent; otherwise
they record it (`AdobeDeauthorization.isNotListedOnDevice`).
Sign-out and Full Reset release the account's stored user ID and device ID
(`AdobeDeauthorization.releaseDecision`). An account with none stored can still
hold an activation: one left by an earlier session (sign-out deletes the
identifiers whatever Adobe answers, and 3.4.2 reported success for a release
it skipped), or one whose identifiers were not written. Then they release the
device's only activation (`TPPDRMAuthorizing.soleActivationIdentifiers`, read
off the main actor and not while a connector workflow runs), and only when the
account holds an Adobe licensor, no other library account on the device stores
that activation or has a pending release of it, and no other signed-in library
holds an Adobe licensor without stored identifiers. The other libraries are the
library list, the current library and every library whose licensor is in the
keychain. Each reason for not releasing logs its own line
(`AdobeDeauthorization.DeclineReason`). Adobe makes the final check: a release
sent with one patron's credentials for another patron's activation fails on
the user mismatch and RMSDK keeps the activation, so the declines prevent
that call rather than being the only guard. Authorization stores the activation that the sign-in created
(`NYPLADEPT.indexOfAuthorizedActivation`): the one pair not on the device
before it. When none or several are new (RMSDK may reuse an activation), it
keeps the last in RMSDK's list, so sign-in does not fail. A retry is still sent only while the
recorded activation is the only one on the device
(`TPPDRMAuthorizing.isSoleActivation`); otherwise the attempt counts as a
failed retry. Pinned by `AdobeDeauthorizeSelectionTests`,
`AdobeAuthorizeSelectionTests`, `AdobePendingReleaseTests` and
`AdobePendingReleaseContractTests`.

```mermaid
stateDiagram-v2
    [*] --> none
    none --> pending : sign-out or Full Reset could not release
    pending --> none : released, or the activation is in use again
    pending --> pending : retry failed or skipped (count below the limit)
    pending --> none : retry failed for the last time
```

### Library logout after an offline sign-out

For an OIDC library, and a SAML library that advertises a logout link,
sign-out also asks the library to end the session, with the patron's bearer
token. The token leaves the account before that request, so when the request
fails with a connection error (`PendingLibraryLogoutLedger.needsRetry`),
`PendingLibraryLogoutLedger` keeps the logout URL and its `Authorization`
value, one record per library, in the keychain: the record is a credential, so
it is not in `UserDefaults` and is never logged. The app sends kept logouts at
launch and each time the device comes back online
(`PendingLibraryLogoutLedger.startSending`). Any answer from the library, a
401 or 404 included, ends the record; another connection error keeps it, up
to `PendingLibraryLogoutLedger.maxFailedSends` sends. Saving new credentials for
the same library (`TPPSignInBusinessLogic.updateUserAccount`) drops the record,
so the old logout cannot end the new session. Pinned by `PendingLibraryLogoutLedgerTests` and
`PendingLibraryLogoutSignOutTests`.

### Audiobook session

`AudiobookSessionState` is what the audiobook player shows for the open book:
`idle`, `loading`, `playing`, `paused` or `error`, each but `idle` carrying the
book's identifier. `AudiobookSessionManager` publishes it. Pinned by
`AudiobookSessionStateTests`.

### Audiobook playback recovery

`AudiobookPlaybackRecoveryReducer.decide` maps one playback failure to an
`AudiobookPlaybackOutcome`: suppress a follow-on failure, or publish a state
and run one `AudiobookPlaybackRecovery` (re-auth, re-fulfil, re-open or
terminal).
`MediaServicesResetRecoveryReducer` handles the system's media-services reset
through `MediaServicesResetRecoveryPhase`. The first play waits on
`PlaybackReadinessGate`. Pinned by `AudiobookPlaybackRecoveryDecisionTableTests`
and `MediaServicesResetRecoveryTableTests`.

```mermaid
stateDiagram-v2
    %% states: MediaServicesResetRecoveryPhase
    [*] --> idle
    idle --> recovering : reset seen
    recovering --> recovered : session re-established
    recovering --> idle : recovery failed or new open
    recovered --> idle : playback began or new open
```

### Catalog

`CatalogState` is the catalog screen: each case carries what the view draws,
so loading-with-error cannot be expressed. Pinned by `CatalogStateTests` and
`CatalogViewModelStateMachineTests`.

### Loan sheet VoiceOver focus

`BorrowSheetFocusSequencer` decides where VoiceOver focus goes in the book
half sheet. `BorrowSheetFocusSequencer.Phase`: `notShown`, `waitingForBook`, `waitingForAnnouncements`,
`finished`. A sheet that opens while the book cannot be opened yet (a borrow
or download is running, or the loan still needs its download) waits for Read,
Listen or streaming Read, then asks `TPPAccessibilityAnnouncementCenter` to
report when speech has settled, then focuses that button. Any other sheet
focuses the book title. A waiting sheet that never shows Read or Listen
(the borrow or download failed, or the loan still needs its download) moves
no focus. Every phase and event pair is pinned by
`BorrowSheetFocusSequencerTests`; the spoken result by
`BookDetailSpeechTests.testBorrow_WithVoiceOver_FocusLandsOnReadAfterStatus`.
The medium sheet is shorter than the content on a 375 by 667 point phone even
at the default size, so `HalfSheetView.detents` then takes the content's height,
and the focused title or button is on screen when the sheet opens. Once the
content has been too tall, the sheet follows the content's height for as long as
it is open. At accessibility text sizes it always opens at full height. The
content still scrolls (`ScrollsWhenTallerThanSheet`) when it is taller than the
screen.
Pinned by `LoanSheetSmallPhoneLayoutTests`.

### Reader footnote focus and way back

With VoiceOver on, a followed link in an EPUB moves VoiceOver focus to its
target (`TPPReaderFootnoteAccessibility.LinkFocus`), and a note gets a way
back (`TPPReaderFootnoteAccessibility.NoteReturn`). A page script reports
each activated link (document address, id, and whether it is the reader's own
way back) before Readium asks whether to follow it. Links to a fragment with
no id get a stable id when the chapter loads (`pp-noteref-<n>` for note
references, `pp-link-<n>` for other links). `NoteReturn` records the followed
link's address, and the next jump hands it to the note: a note with no
`doc-backlink` gets a "Back to text" link at its end (shown, so explore by
touch can reach it).
Following that link is a normal internal link, so focus returns to the
reference, and the reader then announces "Back to text". A link with no page
message offers nothing. Notes with a backlink are unchanged.
About a second after a jump VoiceOver can move to the back button while the
page keeps focus on the target. `TPPReaderFootnoteAccessibility.FocusHold`
focuses the target again, once, if VoiceOver leaves the reader's content
within two seconds of the jump (a patron who moves to the top bar in that
time is brought back once too). Focusing a note again replaces its label, and
on that repeat any other target is blurred first, so VoiceOver sees a focus
change.
The VoiceOver rotor is not used: a container's custom rotors cannot be
reached while VoiceOver is in web content. Each state and event pair is
pinned by `TPPReaderFootnoteAccessibilityTests`, the page side by
`TPPReaderFootnoteAccessibilityDOMTests`, and the spoken result by
`ReaderFootnoteSpeechTests.testEndnoteWithoutBacklink_FollowedWithVoiceOver_OffersBackToTextAndReturns`.

### Triage conversation

`ConversationReducer` drives the in-app help conversation. Its design is in
[triage-bot-v1-as-built.md](./triage-bot-v1-as-built.md).

## Invariants

- `TPPBookRegistry.setState` is the checked seam: it checks the transition
  table and still applies an illegal move
  (`TPPBookRegistryMutationContractTests.testSetState_illegalTransition_invokesHandler_andStillApplies`).
  The unchecked writers are listed under Book state; the sync merge and
  reconciliation table is pinned by `BookRegistryReconciliationTableTests`.
- Library load state is keyed by library UUID, not by `Account` object
  (`AccountStateMachineTests`).
- A library switch gives waiting readers of the old library a final answer
  instead of a hang
  (`AccountsManagerStateMachineWiringTests.testLibraryReselect_priorAccount_terminatesWithLibraryDeselected`).
- A device activation releases any activation that sign-out could not
  release for the same library before it activates again
  (`AdobeActivationPendingReleaseTests.testActivation_PendingRelease_ReleasesBeforeActivatingAndClearsIt`).
- A borrow that the server answers with a hold is reported as an error, while a
  deliberate Place Hold is not
  (`BorrowReducerCoreContractTests.test_responseState_borrowReturnedHold_raceError`,
  `BorrowReducerCoreContractTests.test_responseState_deliberatePlaceHold_noError`).

<!-- anchors
type: BookRegistrySync Account AccountsManager AccountDetails AccountStateStore TPPUserAccount TPPBook TPPBookRegistry TPPBookRegistryRecord
type: BorrowOperation BorrowReducerCore BorrowReducer DownloadStartCoordinator DownloadStartDispatcher DownloadStartReducer MyBooksDownloadCenter
type: RightsManagementDispatcher LCPFulfillmentHandler BookReturnService ReturnAlertCompletion ReturnReducer HoldsReducer HoldsState AuthReducer AuthState TPPSignInBusinessLogic
type: AdobePendingReleaseLedger AdobePendingReleases AdobePendingRelease PendingLibraryLogoutLedger PendingLibraryLogout
type: BorrowAction AuthAction AudiobookSessionManager AudiobookPlaybackOutcome AudiobookPlaybackRecoveryReducer MediaServicesResetRecoveryReducer PlaybackReadinessGate CatalogState ConversationReducer
member: AccountsManager.currentAccount AccountsManager.userAccount Account.awaitReady AccountDetails.supportsReservations TPPBookRegistry.setState
member: BorrowOperation.borrowAsync BorrowReducerCore.responseState BorrowReducerCore.postResponseEffects BorrowReducerCore.failureEffects
member: MyBooksDownloadCenter.borrowAsync MyBooksDownloadCenter.startDownloadAsync MyBooksDownloadCenter.markDownloadSuccessful DownloadStartCoordinator.startDownloadAsync
member: DownloadStartReducer.reduceRegular DownloadStartReducer.routeWithCredentials RightsManagementDispatcher.dispatch LCPFulfillmentHandler.fulfillLCPLicense
member: BorrowAction.returnFinished ReturnReducer.startRoute ReturnReducer.classifyError ReturnReducer.cleanupEffects HoldsState.reservedBooks HoldsState.heldBooks
member: BookRegistrySync.sync TPPBookRegistry.bookStatePublisher TPPBookRegistry.reset TPPBookRegistry.accountResetPublisher
member: BookRegistrySync.armDecision TPPBookRegistry.addBook TPPBookRegistry.updateAndRemoveBook TPPBookRegistry.validateDownloadedContent
member: BorrowReducerCore.alreadyHasActiveLoan MyBooksDownloadCenter.fulfillLCPLicense MyBooksDownloadCenter.startDownload AudiobookPlaybackRecoveryReducer.decide TPPBookRegistryRecord.state TPPBookRegistryRecord.book
cases: TPPBookState = unregistered downloadNeeded downloading downloadFailed downloadSuccessful returning holding used unsupported SAMLStarted
cases: Account.LoadState = notLoaded basicInfoLoaded detailsLoading detailsLoaded detailsFailed detailsEvicted
cases: AuthMethodType = basic oauthIntermediary saml oidc token
cases: MyBooksDownloadInfo.MyBooksDownloadRightsManagement = unknown none adobe simplifiedBearerTokenJSON overdriveManifestJSON lcp
cases: AudiobookPlaybackRecovery = samlReauth overdriveRefulfill overdriveRefulfillExhausted bearerTokenRefulfill coldLoadAwaitContentThenReopen coldLoadReopen terminal
cases: MediaServicesResetRecoveryPhase = idle recovering recovered
cases: TPPAccountAuthState = loggedOut loggedIn credentialsStale
cases: DownloadAuthState = loggedOut loggedIn credentialsStale
cases: TPPBookRegistry.RegistryState = unloaded loading loaded syncing synced
cases: AudiobookSessionState = idle loading playing paused error
cases: CatalogState = loading loaded applyingFacet switchingEntryPoint error offline
cases: ReturnReducer.StartRoute = cleanupWithoutNetwork revokeOverNetwork
cases: ReturnReducer.ErrorRoute = treatAsSuccessCleanup reauthAndRetry endQuietly enqueueOffline genericFailureAlert
cases: AdobePendingReleaseEvent = signOutNotReleased released retryFailed activationIsCurrent
test: TPPBookRegistrySyncContractTests.testSync_publishesTheStateOfEachBookItAdds
test: TPPBookRegistryMutationContractTests.testSetState_illegalTransition_invokesHandler_andStillApplies BookRegistryReconciliationTableTests
test: AccountStateMachineTests AccountsManagerStateMachineWiringTests.testLibraryReselect_priorAccount_terminatesWithLibraryDeselected
test: AdobeReleaseTargetTests AdobePendingReleaseTests AdobePendingReleaseContractTests AdobeActivationPendingReleaseTests.testActivation_PendingRelease_ReleasesBeforeActivatingAndClearsIt AdobeDeauthorizeSelectionTests AdobeAuthorizeSelectionTests
member: AdobePendingReleases.reduce AdobePendingReleases.maxFailedRetries AdobeDeauthorization.releaseDecision
member: PendingLibraryLogoutLedger.needsRetry PendingLibraryLogoutLedger.startSending PendingLibraryLogoutLedger.maxFailedSends TPPSignInBusinessLogic.updateUserAccount
test: PendingLibraryLogoutLedgerTests PendingLibraryLogoutSignOutTests
test: BorrowReducerCoreContractTests.test_responseState_borrowReturnedHold_raceError BorrowReducerCoreContractTests.test_responseState_deliberatePlaceHold_noError
test: BorrowReducerCoreContractTests BorrowOperationContractTests BorrowReducerTests DownloadStartReducerContractTests DownloadStartDispatcherContractTests
test: RightsManagementDispatchContractTests LCPFulfillmentHandlerTests ReturnReducerContractTests BookReturnServiceContractTests BookReturnTransportErrorTests BookReturnAlertCompletionTests HoldsReducerTests AuthReducerTests
test: TPPAccountAuthStateEnumTests TPPUserAccountAuthStateTests DownloadAccountContextAdapterTests.testDownloadAuthStateMapping_coversEveryState
test: TPPBookRegistryStateConcurrencyTests AudiobookSessionStateTests
test: AudiobookPlaybackRecoveryDecisionTableTests MediaServicesResetRecoveryTableTests CatalogStateTests CatalogViewModelStateMachineTests
test: BorrowSheetFocusSequencerTests LoanSheetSmallPhoneLayoutTests
type: ScrollsWhenTallerThanSheet
type: BorrowSheetFocusSequencer.Phase
cases: BorrowSheetFocusSequencer.Phase = notShown waitingForBook waitingForAnnouncements finished
type: TPPReaderFootnoteAccessibility.LinkFocus TPPReaderFootnoteAccessibility.NoteReturn TPPReaderFootnoteAccessibility.FocusHold
member: TPPReaderFootnoteAccessibility.NoteReturn.linkActivated TPPReaderFootnoteAccessibility.NoteReturn.jumpLanded TPPReaderFootnoteAccessibility.focusTargetJavaScript
test: TPPReaderFootnoteAccessibilityTests TPPReaderFootnoteAccessibilityDOMTests
type: ManagedLibraryLaunchCoordinator ManagedLibraryPreconfigurator
cases: ManagedLibraryFlagReading = on off unknown
test: ManagedLibraryLaunchCoordinatorTests
-->
