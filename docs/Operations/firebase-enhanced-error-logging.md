---
purpose: What enhanced error logging records for one enrolled device, and the privacy rules for identifiers in reports.
read_when: You change the enhanced-logging key or its consumers, or you add an identifier to a crash or analytics report.
related: [reset-account-stuck-state-workflow.md]
---

# Enhanced error logging for one device

Engineering can turn on extra error detail for a single patron's device with a
per-device Remote Config flag, with no app update. The key is
`FirebaseManager.enhancedLoggingDeviceKey` for that device's ID, which the patron sees
in **Settings → Advanced → Send Error Logs**. The steps to enroll a device are in the
Palace Project's internal support wiki. This page says what the flag records and how
reports keep identifiers private.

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
