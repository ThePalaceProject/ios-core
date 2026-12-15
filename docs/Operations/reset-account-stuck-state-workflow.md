---
purpose: Support steps for a patron whose app stays stuck after sign-out and reinstall, using the reset actions in Settings → Advanced.
read_when: A HelpSpot ticket shows a device-bound loading failure, or you change the reset actions or their log lines.
related: [firebase-enhanced-error-logging.md]
---

# Reset Library Account — Support Workflow

**Purpose:** Help patrons whose Palace app has gotten into a stuck state that sign-out + uninstall + reinstall does NOT fix.

**Where:** **Settings → Advanced → Data & Reset**, visible to every patron. No Firebase or Remote Config step is needed: the earlier per-device `reset_account_enabled_device_<id>` parameter is retired and the app no longer reads it.

---

## When to use this workflow

Look for any of these patterns in a ticket:

- Patron reports that an audiobook or ebook **loaded once, then refuses to load** on every subsequent open.
- Patron tried **sign-out → uninstall → reinstall** and the failure persists.
- **Different patron credentials on the same device** also fail; or the **same patron credentials on a different device** succeed — i.e. the failure is tied to the device, not the patron or the title.
- In-app error overlays the patron sees: *"Audiobook Unavailable,"* *"A Problem Has Occurred,"* or *"The download could not be completed."*
- "It's hit or miss" / "sometimes it loads and sometimes it doesn't" for the same checkout.

Reference reports: HelpSpot 17716 (the original case this feature was built for), 17929, 17964, 17981.

If the symptom is **"can borrow but can't READ an EPUB"** (audio works, ebook spins forever) that's a different bug (PP-3649, Adobe DRM device activation). Full Reset deauthorizes Adobe DRM as part of the cleanup, which can incidentally help — but the underlying fix lives elsewhere.

---

## Workflow

### Step 1 — Check the patron can see the reset

Ask the patron to open **Settings → Advanced**. They should see a **Data & Reset** section with **Reset This Library** and **Full Reset (All Libraries)**. If Settings has no **Advanced** row, ask them to update Palace from the App Store first.

### Step 2 — Start with Reset This Library

Send the patron this:

> 1. **Make sure you're connected to Wi-Fi** (cellular works too, but Wi-Fi is more reliable).
> 2. Open the Palace app and **force-quit it** (swipe up from the bottom and flick the Palace card away), then re-open it.
> 3. Make sure the library with the problem is the one selected.
> 4. Go to **Settings → Advanced** and tap **Reset This Library**, then **Reset Library** to confirm.
> 5. Sign back in with your library card and PIN.
> 6. **Try the book again** that was failing.

Reset This Library signs out of the selected library and deletes its downloads, its local bookmarks and its saved sign-in on this device. Other libraries are not touched, and it does not deauthorize Adobe DRM.

### Step 3 — If that did not help, Full Reset

Ask the patron to go to **Settings → Advanced**, tap **Full Reset (All Libraries)** and confirm with **Full Reset**. This signs out of every library on the device, deauthorizes Adobe DRM (it re-activates on the next protected ebook) and clears the app's web data. Then they sign in again and retry the book.

### Step 4 — Verify the reset ran end-to-end

If the patron can send a sysdiagnose (or you have other diagnostic access), look for these log lines.

Reset This Library:

```
[RESET_ACCOUNT scoped] start — libraryAccountID=<uuid>
[RESET_ACCOUNT scoped] step 1 ok — FCM token DELETE dispatched; hasUpdatedToken cleared
[RESET_ACCOUNT scoped] step 2 ok — downloads + registry reset for <uuid>
[RESET_ACCOUNT scoped] step 3 ok — userAccount.removeAll, selectedIDP=nil, samlHelper.clearState (DRM deauth intentionally skipped)
[RESET_ACCOUNT scoped] complete — <n> host(s) cleared; other libraries untouched
```

Full Reset:

```
[RESET_ACCOUNT] start — libraryAccountID=<uuid>
[RESET_ACCOUNT] step 1 ok — FCM token DELETE dispatched (fire-and-forget); hasUpdatedToken cleared
[RESET_ACCOUNT] step 2 ok — bookDownloadsCenter + bookRegistry reset for <uuid>
[RESET_ACCOUNT] step 2.5 — dispatching DRM deauthorize (the reset does not wait for it)
[RESET_ACCOUNT] step 3 ok — userAccount.removeAll, selectedIDP=nil, samlHelper.clearState
[RESET_ACCOUNT] step 4 ok — networkExecutor cache cleared
[RESET_ACCOUNT] step 5 ok — nextOIDCSessionEphemeral flag set
[RESET_ACCOUNT] step 6 ok — WKWebsiteDataStore wiped (all types, since epoch)
[RESET_ACCOUNT] complete — patron should be returned to sign-in flow
```

A "step 1 skipped" line is fine: there was no account row.

Step 2.5 also logs how the Adobe release ended:

- "Adobe activation released": the slot is free.
- "Adobe did not confirm the activation release" with "org.nypl.labs.ADEPTErrorDomain 3": the activation is not in the device's list. If no "recorded to release" line follows, a sign-out just before the reset already released it, and there is nothing to do. If that line follows, treat the slot as still in use, as below.
- "Adobe did not confirm the activation release" with any other reason, "not sent", or "Adobe deauthorization did not answer in time": the slot is still in use. The app recorded the activation ("recorded to release at the next sign-in or activation"). Ask the patron to sign in to the same library again, then look for "Pending Adobe activation released". That is an info line: it is in the device's system log, not in `palace_error.log`.
- "step 2.5 skipped": nothing was released or recorded. That is fine when the reason is that the account has no Adobe licensor. Any other reason in the line can mean that a slot is still in use.
- None of these: the app was closed before Adobe answered, so nothing was recorded.

### Step 5 — If the reset fixed it

Reply to the patron confirming the issue is resolved, and tag the HelpSpot ticket with `reset-account-fixed`. There is nothing to turn off afterwards.

### Step 6 — If the reset did NOT fix it

This is still valuable signal. It means the failure is **below the local-state layer** — it's not URLCache, not Keychain, not bookRegistry. Likely culprits:

- **CM-side state corruption** (device-token rows, license fulfillment cache). Ask the CM team to inspect the patron's account.
- **iCloud-restored bad state.** If the patron has iCloud Backup enabled and the bad state is in the backup, every reset gets clobbered by the next iCloud restore. Workaround: ask the patron to temporarily disable iCloud Backup for Palace (**Settings → [name] → iCloud → Manage Account Storage → Backups → [device] → Palace** → toggle off), do another reset, then re-enable iCloud after the next successful checkout.
- **IdP-side session** (SAML/OIDC libraries only). The library's identity provider still has the patron's session active. For Open Athens / SAML libraries, the patron may need to clear cookies in Safari too: **Settings → Safari → Clear History and Website Data**.
- **A real client bug we haven't yet identified.** Escalate to iOS engineering with the patron's Device ID (**Settings → Advanced → Send Error Logs → Copy Device ID**), the failing book IDs, and a sysdiagnose if available.

---

## What the patron loses when they reset

Be transparent about this when you describe the step:

**Cleared on this device:**
- Sign-in (will need to re-enter library card + PIN)
- Downloaded book files (re-download from My Books after sign-in)
- Local reading positions / bookmarks **for any book that hasn't synced to the server yet** (server-synced positions come back on sign-in)
- Full Reset only: the Adobe DRM device activation (re-activates automatically on next protected ebook open) and the web sign-in data of every library

**Not affected:**
- The patron's library checkouts / holds (those live on the server)
- Server-synced bookmarks and reading positions
- With Reset This Library: other libraries the patron has added
- The patron's account at the library itself

---

## Email template for the first reply

Adapt as needed:

> Hi <name>,
>
> Thank you for the detailed report and screenshots — they were very helpful.
>
> Palace has a recovery step for situations like this. It clears the local data for your library on this device without affecting your checkouts or holds on the library's side.
>
> 1. Open Palace and go to **Settings → Advanced**.
> 2. Make sure the library with the problem is selected, then tap **Reset This Library** and confirm.
> 3. Sign back in with your library card and PIN, and try the book again.
>
> If you don't see **Advanced** in Settings, please update Palace from the App Store first. Let me know how it goes.
>
> Best,
> <your name>

---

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

## Quick reference

**Where:** Settings → Advanced → Data & Reset → **Reset This Library** (first) or **Full Reset (All Libraries)**.

**Confirm in logs (sysdiagnose):**

```
grep "RESET_ACCOUNT" <sysdiagnose path>
```

<!-- anchors
type: AppAdvancedSettingsView DeveloperSettingsViewModel TPPSignInBusinessLogic
member: TPPSignInBusinessLogic.performForceReset TPPSignInBusinessLogic.performScopedReset
member: DeveloperSettingsViewModel.confirmResetThisLibrary DeveloperSettingsViewModel.confirmFullReset
-->
