---
purpose: How support turns on enhanced error logging for one device from Remote Config, and what it records.
read_when: A patron's errors need more detail than the default logs, you change the enhanced-logging key or its consumers, or you add an identifier to a crash or analytics report.
related: [reset-account-stuck-state-workflow.md]
---

# Enhanced error logging for one device

Support can turn on extra error detail for a single patron's device from
Firebase Remote Config, with no app update. The switch is a Remote Config
parameter whose name holds that device's ID. This page says how to get the
exact name, what turns on, and when.

## Get the parameter name from the device

1. On the patron's device: **Settings → Advanced → Send Error Logs**. The row
   is always visible; no hidden gesture is needed.
2. The "Device Info" alert shows the **Device ID** and the **Firebase Key**.
3. Ask the patron to tap **Copy Firebase Key** and send it to support.

The Firebase Key is the parameter name. It is the prefix
`enhanced_error_logging_device_` plus the device ID **with the hyphens
removed**: 32 upper-case hex characters.

| Device ID (shown in the alert) | Parameter name |
|---|---|
| `12345678-90AB-CDEF-1234-567890ABCDEF` | `enhanced_error_logging_device_1234567890ABCDEF1234567890ABCDEF` |

A name that keeps the hyphens never matches. Copy the key from the alert
rather than typing it.

## Turn it on

1. Firebase Console → Remote Config → **Add parameter**.
2. Name: the Firebase Key from the patron. Type: Boolean. Value: `true`.
3. In the description, write the support ticket number and the date.
4. **Publish changes.**

The app fetches Remote Config at launch and each time it comes to the
foreground, at most once an hour in release builds. A fetched value applies at
once. So the change reaches the device on the next launch or foreground after
the hour has passed.

To turn it off, delete the parameter (or set it to `false`) and publish.

The global parameter `enhanced_error_logging_enabled` turns the same logging on
for every device. Its default is `false`. A per-device value wins over the
global one.

## What turns on

For each error the app records while the parameter is on:

- Firebase Analytics events `enhanced_error_logged`, `enhanced_download_failure`
  and `enhanced_network_error`, with the error domain and code, the context,
  and a `device_id` parameter (the device ID with hyphens, as the alert shows
  it).
- Crashlytics log lines with the context, the error description, a stack trace
  and the error's metadata, and the custom keys `enhanced_logging_enabled` and
  `device_id`.

It does not change the log level on the device. Crashlytics records only on
App Store builds, so on a TestFlight build only the Analytics events are sent.

## Find the results

- Analytics → Events → `enhanced_error_logged` (or the download and network
  events), filtered on the `device_id` parameter.
- Crashlytics → filter on the custom key `enhanced_logging_enabled = true`.

Without enrollment, reports carry no device ID, so a crash cannot be matched to
one patron's device. Use the issue's time window, app version, OS version and
library, or enroll the device and ask the patron to repeat the steps.

## Privacy

Palace keeps identifiers on the device. Enrollment is the only path that sends
the device ID to Firebase, and only for a device support enrolled. No report
carries the vendor ID (IDFV) as a key, an Adobe user or device ID, or a raw
response header. Breadcrumbs say whether an Adobe ID is present, not which one.
A login-error report keeps only the headers in
`TPPErrorLogger.loginErrorReportableHeaders` (never `Set-Cookie` or
`Authorization`). `scripts/check-opaque-blob-egress.py` fails a change that
interpolates one of these identifiers into a `Log`, Crashlytics or Analytics
call, sets one as a Crashlytics key or Analytics user property, or hands raw
response headers to a report. It also fails a request body decoded to text
next to a report sink. It does not see an identifier passed as a dictionary
value; review those by hand.

URLs in reports and log lines keep their scheme, host, path and query
parameter names; every query value reads `REDACTED`, because a query can carry
the FCM push token or a signed download token. `LogRedaction` (in the
PalaceLogging package) applies this to every `Log` line before it reaches the
device log, Crashlytics breadcrumbs or `palace_error.log`, and to the text,
URLs, responses and errors in each report `TPPErrorLogger` builds and
`FirebaseManager.logError` sends. Audiobook toolkit warnings and errors reach
Crashlytics through `Log`, so they are covered; toolkit lines printed only to
the device console are not. The request sent to the server keeps every value.

The device ID is a random UUID that Palace creates on first launch and keeps
in the app's UserDefaults. It is not the patron's name, card number or library
account, and a reinstall creates a new one. It is still a device identifier,
so remove the parameter when the investigation ends. Every device fetches the
whole Remote Config template, so the per-device parameter names are readable by
any install.

<!-- anchors
type: FirebaseManager DeviceSpecificErrorMonitor SceneActivationDuties AppAdvancedSettingsView
member: FirebaseManager.enhancedLoggingDeviceKey FirebaseManager.isEnhancedLoggingEnabled FirebaseManager.logEnhancedErrorEvent FirebaseManager.logError
member: FirebaseManager.fetchAndActivateRemoteConfig DeveloperSettingsViewModel.sendErrorLogs
test: RemoteFeatureFlagsTests.testEnhancedLoggingDeviceKey_StripsHyphensFromTheDeviceID
test: RemoteFeatureFlagsTests.testEnhancedErrorLogging_deviceOverrideOn_flagReadIsOn
member: TPPErrorLogger.loginErrorReportableHeaders FirebaseManager.loadOrCreateDeviceID
test: LoginErrorResponseMetadataTests.testLoginErrorResponseMetadata_DropsCookiesAndCredentials
test: AdobeIdentifierLoggingTests.testDRMActivationCompletionLogMessage_WithBothIDs_ReportsPresenceNotTheIDs
test: TokenQueryReportRedactionTests.testTokenExistsCheck_WhenProxyReturnsHTML502_ReportOmitsToken
test: URLRequestExtensionsTests.testLoggableString_RedactsEveryQueryValueAndKeepsNames
test: LogLineRedactionTests.testLogError_URLWithQuery_PersistsNamesWithoutValues
member: Log.persistentSink
-->
