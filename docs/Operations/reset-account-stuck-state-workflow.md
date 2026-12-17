---
purpose: What the two reset actions in Settings → Advanced clear, and the log lines they write.
read_when: You change the reset actions or their log lines, or engineering gets an escalated stuck-account case.
related: [firebase-enhanced-error-logging.md]
---

# Reset Library Account

Patrons whose app stays stuck after sign-out, uninstall and reinstall can reset it
themselves. This page says what each reset clears and what it logs. The support
playbook (when to suggest it, what to tell the patron, how to escalate) is in the
Palace Project's internal support wiki.

## Where

**Settings → Advanced → Data & Reset**, visible to every patron:

- **Reset This Library** signs out of the selected library and deletes its downloads,
  its local bookmarks and its saved sign-in on this device. Other libraries are not
  touched, and it does not deauthorize Adobe DRM.
- **Full Reset (All Libraries)** signs out of every library on the device, deauthorizes
  Adobe DRM (it re-activates on the next protected ebook) and clears the app's web data.

Neither touches the patron's loans and holds, or bookmarks and positions already synced
to the server.

## What Full Reset actually clears (technical detail for escalation)

For reference when escalating to engineering — implementation in `TPPSignInBusinessLogic.performForceReset` (Reset This Library is `performScopedReset`):

1. FCM device token DELETE on the Circulation Manager (best-effort, never gates)
2. `bookDownloadsCenter` + `bookRegistry` state for the selected library
3. Adobe DRM device deauthorize (the reset does not wait for it). When Adobe refuses, cannot be reached or does not answer in time, RMSDK keeps the activation on the device and the app records it; the release is tried again at the next sign-in to that library or before the next Adobe activation
4. Keychain credentials (`userAccount.removeAll`), `selectedIDP`, `samlHelper.clearState`
5. `NetworkExecutor` cache + `URLCache.shared.removeAllCachedResponses()` — **this is the step that addresses CFNetwork-cached stale fulfillment URLs surviving uninstall**
6. One-shot flag for next OIDC sign-in to force `prefersEphemeralWebBrowserSession = true` (defeats Safari shared-cookie reuse)
7. `WKWebsiteDataStore.default()` — every data type, from epoch (cookies, IndexedDB, local storage, the lot)

What it does **not** touch:
- CM-side device-token rows (CM team intervention needed)
- IdP-side session
- iCloud-backup-restored stale state on next launch
- Server-synced bookmark / position records (intentional — patron keeps their place when they re-sign-in)

---

## Log lines

Each step logs a line that starts with `[RESET_ACCOUNT]` (Full Reset) or
`[RESET_ACCOUNT scoped]` (Reset This Library). They are info-level lines in the system
log, not in `palace_error.log`.

<!-- anchors
type: AppAdvancedSettingsView DeveloperSettingsViewModel TPPSignInBusinessLogic
member: TPPSignInBusinessLogic.performForceReset TPPSignInBusinessLogic.performScopedReset
member: DeveloperSettingsViewModel.confirmResetThisLibrary DeveloperSettingsViewModel.confirmFullReset
-->
