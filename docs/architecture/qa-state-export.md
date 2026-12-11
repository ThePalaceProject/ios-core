---
purpose: The zip that the Testing menu's "Export QA State" writes, what it may hold, and why it holds no identifier.
read_when: You add a file, a preference key or a registry field to the QA state export, or change where the log, the registry or the preferences are stored.
related: [per-book-registry-storage.md, domain-model.md]
---

# QA state export

The Testing menu (TestFlight, debug and simulator builds) has "Export QA State".
It writes one zip with the app's log, each library's registry files and an
allow-listed part of the preferences, and offers it in the share sheet. A QA
tester sends it to a Mac by AirDrop, where the QA toolkit parses it to prove
borrow, position, sign-out and upgrade rows on bytes.

## Why an export, and not file sharing

A tester's phone runs the TestFlight build, so the app's data container is not
readable from a Mac without Xcode. Turning on `UIFileSharingEnabled` would
expose the files of every patron's install, including book content. The export
copies only the files below, on the tester's tap, with identifiers removed.

## Contents

| Path in the zip | Source |
|---|---|
| `manifest.json` | format `palace-qa-export`, version 1, `created` (UTC), app bundle id, version and build, every other file with its SHA-256 and size, the exported preference keys |
| `preferences.json` | allow-listed `UserDefaults` keys only |
| `accounts.json` | one row per current and added library: `id` (`urn:uuid:`), `name` (one line, at most 100 code points, empty while the library's details are not loaded), `signed_in` |
| `container/Documents/Logs/palace_error[.N].log` | the persisted log (`PersistentLogger`), passed through `LogRedaction` again and through `QAStateLogFilter` |
| `container/Library/Application Support/<bundle id>[/<account id>]/registry/...` | `registry.json`, `registry.json.bak`, `books-state.json`, `books/*.json`, `books.migrating/*.json` |

Paths under `container/` are the file's path in the data container. The first
account in `AccountsManager.TPPAccountUUIDs` keeps its registry in the bundle
folder; every other account in a folder named by its `urn:uuid:` id
(`TPPBookContentMetadataFilesHelper.directory(for:)`). Nothing else is read:
no book content, cookies, caches, keychain or Adobe files.

The entries are stored, not compressed (`StoredZipArchive`): the app links no
zip library, and the files are small text.

## What is removed

The reader of the zip refuses one that has a file, key or identifier outside
these rules, so a change here needs the same change on the reader's side.

- **Registry records** (`QAStateExport.sanitizeRecord`): `metadata` keeps only
  `id` and `title` (links, which can name a loan, are dropped). `state` and
  `location` are kept. `fulfillmentId` and each bookmark's `device` (an Adobe
  or app device id) become `"redacted"` when present. Bookmarks keep their
  position fields and lose `annotationId`. Any other record key is dropped.
- **Positions** (`QAStateExport.withoutPositionIdentifiers`): a position's
  `locationString`, and a bookmark's `location`, is JSON text. An audiobook
  position (`AudioBookmark`) holds the server annotation id there once it
  syncs, so `annotationId` and `device` are removed from it at any depth.
- **Per-book files**: `identifier`, `sequence` and `location` are kept; a
  `record` and a `location` are reduced as above.
- **Logs** (`QAStateLogFilter`): authorization and cookie headers, bearer
  tokens, JWTs, e-mail addresses, device identifiers (UDID forms), card and
  barcode digit runs (12 to 19 digits, and grouped forms), and `key=value` or
  `key: value` pairs whose key names a credential become `[redacted]`. A log
  file is left out when the filter cannot be built.
- **Preferences** (`QAStateExport.isAllowedPreferenceKey`): only
  `QAStateExport.allowedPreferenceKeys` (which names the three override keys
  that do not end in `LocalOverride`), keys of the form
  `RemoteFeatureFlags.<name>LocalOverride`, and the `TPPAppRating<name>` counters.
  A value that is not JSON (a date) is left out. A key in
  `QAStateExport.forbiddenPreferenceKeys` (device identifier, custom feed and
  registry URLs, the managed configuration) or one naming a token, password,
  barcode, credential, cookie, patron, auth, secret, e-mail, UDID or serial is
  never exported.
- **Accounts** (`QAStateExport.accounts`): `signed_in` is a credential-presence
  check (`TPPUserAccount.hasCredentials`); no credential value is read.
  A library is signed in before its first loans sync writes `registry.json`,
  so the registry files alone cannot show sign-in; the reader allows
  deleting the app only when every row says `signed_in` false and no registry
  file remains.
- A registry or per-book file that is not a JSON object is left out, because
  identifiers in it could not be removed.

Credentials, tokens, barcodes, PINs and Adobe ids live in the keychain, which
the export does not read. `QAStateExportTests` plants canary values in the
places the app keeps identifiers and checks that none reaches the zip.

## Sign-out evidence

When sign-out releases an Adobe activation, the app writes the line
`Adobe activation released at sign-out for library "<name>"` with `Log.record`
(info level, kept in `palace_error.log`, not sent to crash reporting), so the
log in the export proves the release per library. It names the library and no
patron or Adobe identifier.

## Sharing

The zip is written with complete file protection into the app's temporary
folder, replacing any earlier export, and is removed when the share sheet
closes (`QAStateExportPresenter`).

## Not covered

- A credential written in a log line with no key name and no recognizable
  shape (for example a 4-digit PIN after the word "PIN") stays in the
  exported log text. `QAStateExportTests` pins this.
- A patron id inside JSON text in a log line, under a key that does not name
  a credential (for example a patron object's `"identifier"`), is not
  matched; no persisted line writes one today.
- A UUID-shaped Adobe device id whose last group holds letters matches no
  digit or UDID shape and is not removed from log text; no persisted line
  writes one today.

<!-- anchors
type: QAStateExport QAStateExportSources QAStateExportPresenter QAStateLogFilter StoredZipArchive PersistentLogger TPPBookContentMetadataFilesHelper
member: QAStateExport.accounts QAStateExport.sanitizeRecord QAStateExport.withoutPositionIdentifiers QAStateExport.isAllowedPreferenceKey QAStateExport.allowedPreferenceKeys QAStateExport.forbiddenPreferenceKeys
test: QAStateExportTests StoredZipArchiveTests SignOutPendingAdobeReleaseTests
-->
