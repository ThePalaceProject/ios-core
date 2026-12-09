//
//  The Palace Project
//  Copyright © 2020 NYPL Labs. All rights reserved.
//

import CFNetwork
import Foundation
import PalaceUtilities
#if canImport(FirebaseCore)
import FirebaseCore
#endif
#if canImport(FirebaseCrashlytics)
import FirebaseCrashlytics
import PalaceLogging
import PalaceCatalog
#endif

private let nullString = "null"

/// Classifies the origin of an error for Crashlytics filtering.
/// This lets us separate client bugs from server errors, network conditions,
/// and vendor (DRM) issues in the dashboard.
@objc enum TPPErrorOrigin: Int {
    /// Error originated in client code (app logic, parsing, state)
    case client = 0
    /// Server returned an error response (4xx, 5xx, problem document)
    case server = 1
    /// Network-level failure (timeout, connection lost, DNS, no internet)
    case network = 2
    /// DRM vendor error (Adobe RMSDK, LCP, Overdrive)
    case vendor = 3
    /// Origin could not be determined
    case unknown = 4

    var stringValue: String {
        switch self {
        case .client: return "client"
        case .server: return "server"
        case .network: return "network"
        case .vendor: return "vendor"
        case .unknown: return "unknown"
        }
    }

    /// Auto-classifies origin from an error code and optional HTTP response.
    static func classify(code: TPPErrorCode, error: Error? = nil, response: URLResponse? = nil) -> TPPErrorOrigin {
        // Network-level errors
        if let nsErr = error as NSError? {
            if nsErr.domain == NSURLErrorDomain || nsErr.domain == (kCFErrorDomainCFNetwork as String) {
                switch nsErr.code {
                case NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost,
                     NSURLErrorNotConnectedToInternet, NSURLErrorInternationalRoamingOff,
                     NSURLErrorCallIsActive, NSURLErrorDataNotAllowed,
                     NSURLErrorDNSLookupFailed, NSURLErrorCannotFindHost,
                     NSURLErrorCannotConnectToHost, NSURLErrorSecureConnectionFailed:
                    return .network
                case NSURLErrorCancelled, NSURLErrorUserCancelledAuthentication:
                    return .client
                default:
                    break
                }
            }
        }

        // Server errors (HTTP status code based)
        if let http = response as? HTTPURLResponse {
            if (400...599).contains(http.statusCode) {
                return .server
            }
        }

        // DRM/vendor errors
        switch code {
        case .adobeDRMFulfillmentFail, .lcpDRMFulfillmentFail,
             .lcpPassphraseAuthorizationFail, .lcpPassphraseRetrievalFail,
             .epubDecodingError, .overdriveFulfillResponseParseFail:
            return .vendor
        default:
            break
        }

        // Server-originated errors (problem documents, auth failures from server)
        switch code {
        case .problemDocAvailable, .parseProblemDocFail, .remoteLoginError,
             .loginErrorWithProblemDoc, .apiCall, .authDocLoadFail,
             .userProfileDocFail, .registrySyncFailure:
            return .server
        default:
            break
        }

        // Network-level codes
        switch code {
        case .clientSideTransientError, .noURL, .invalidURLSession,
             .malformedURL, .invalidOrNoHTTPResponse:
            return .network
        case .clientSideUserInterruption:
            return .client
        default:
            break
        }

        // Everything else is client-side
        if code != .ignore {
            return .client
        }

        return .unknown
    }
}

@objc enum TPPSeverity: NSInteger {
    case error, warning, info

    func stringValue() -> String {
        switch self {
        case .error: return "error"
        case .warning: return "warning"
        case .info: return "info"
        }
    }
}

/// Detailed error codes that span across different error reports.
/// E.g. you could have a `invalidURLSession` for a number of different api
/// calls, happening in catalog loading, sign-in, etc. So the `summary` of
/// the error will be different, but the code will be the same. Sometimes it
/// is useful in fact to search all possible instances of a given code.
@objc enum TPPErrorCode: Int {
    case ignore = 0

    // generic app related
    case appLaunch = 100
    case appLogicInconsistency = 101
    case genericErrorMsgDisplayed = 103

    // book registry / My books
    case unknownBookState = 203
    case registrySyncFailure = 204
    case bookStateInconsistency = 205

    // sign in/out/up
    case invalidLicensor = 300
    case invalidCredentials = 301
    case barcodeException = 302
    case remoteLoginError = 303
    case userProfileDocFail = 305
    case nilSignUpURL = 306
    case adeptAuthFail = 307
    case noAuthorizationIdentifier = 308
    case noLicensorToken = 309
    case loginErrorWithProblemDoc = 310
    case missingParentBarcodeForJuvenile = 311
    case cardCreatorCredentialsDecodeFail = 312
    case oauthPatronInfoDecodeFail = 313
    case unrecognizedUniversalLink = 314
    case validationWithoutAuthToken = 315

    // audiobooks
    case audiobookCorrupted = 401
    case audiobookExternalError = 402
    /// HelpSpot 17865 — NowPlayingCoordinator dry while `isPlaying` was true
    /// across a background → foreground transition. Indicates the toolkit
    /// timer or position publisher has regressed.
    case audiobookNowPlayingDry = 403
    /// Position saves went quiet while the playback clock showed
    /// audio still running. Carries the dry duration and the app state, never
    /// book or patron identity.
    case audiobookPositionSaveDry = 404
    /// The position restored on open sits behind the last position
    /// the playback clock observed, or the recorded position could not be
    /// located in the loaded manifest.
    case audiobookPositionRestoreGap = 405
    /// The playback tick stream itself went quiet, so the instrument
    /// cannot say whether saves kept up. Its own code rather than a silent
    /// `.saving`: a gap has two causes (the patron paused, or playback
    /// continued while main-queue delivery was suppressed) and the second is
    /// the hypothesis under test. Carries the gap duration, never book or
    /// patron identity.
    case audiobookPositionTickGap = 406
    /// The device clock moved backwards under a session, so the
    /// intervals the trace measured for it cannot be trusted. Its own code so
    /// those sessions can be excluded from the aggregate rather than quietly
    /// diluting it.
    ///
    /// EXCLUDE ON THIS CODE, not on `clockRegressionCount`. The count can be
    /// zero on a genuine regression: if the clock steps back between the last
    /// tick and the foreground check, no tick ever observes a negative gap, so
    /// the policy reports the regression while nothing incremented. The count
    /// is corroborating detail about how choppy the session was; this code is
    /// the key.
    case audiobookPositionClockRegressed = 407
    /// An audiobook open was still running when the router released
    /// its open lock. iOS reports no hang, so this is the only count of opens
    /// that never finish. It does not count a session parked at `.loading`
    /// between opens.
    case audiobookOpenStalled = 408

    // ereader
    case nilCFI = 500
    case bookmarkReadError = 501

    // Parse failure
    case parseProfileDataCorrupted = 600
    case parseProfileTypeMismatch = 601
    case parseProfileValueNotFound = 602
    case parseProfileKeyNotFound = 603
    case feedParseFail = 604
    case opdsFeedParseFail = 605
    case invalidXML = 606
    case authDocParseFail = 607
    case parseProblemDocFail = 608
    case overdriveFulfillResponseParseFail = 609
    case authDataParseFail = 610

    // account management
    case authDocLoadFail = 700
    case libraryListLoadFail = 701

    // feeds
    case opdsFeedNoData = 800
    case invalidFeedType = 801
    case noAgeGateElement = 802

    // networking, generic
    case noURL = 900
    case invalidURLSession = 901 // used to be 101 up to 3.4.0
    case apiCall = 902 // used to be 102 up to 3.4.0
    case invalidResponseMimeType = 903
    case unexpectedHTTPCodeWarning = 904
    case problemDocMessageDisplayed = 905
    case unableToMakeVCAfterLoading = 906
    case noTaskInfoAvailable = 907
    case downloadFail = 908
    case responseFail = 909
    case clientSideTransientError = 910
    case clientSideUserInterruption = 911
    case problemDocAvailable = 912
    case malformedURL = 913
    case invalidOrNoHTTPResponse = 914
    /// A response body exceeded `TPPNetworkResponder.maxResponseBodyBytes` and
    /// was refused before buffering the whole payload into a single `Data`
    /// (crash 898c0776 — `__DataStorage.init` OOM under memory
    /// pressure). The task is cancelled and its completion fails cleanly.
    case responseTooLarge = 915
    /// A write handed to the offline retry queue was NOT persisted — the
    /// database connection was unavailable, or the insert threw. Reported
    /// because `TPPAnnotations` deliberately stops reporting a write once it
    /// is queued; if the queue then drops it, the loss would be
    /// completely silent. Queueing only earns that silence if it actually
    /// took the write.
    case offlineQueueWriteFailed = 916

    // DRM
    case epubDecodingError = 1000
    case adobeDRMFulfillmentFail = 1001
    case lcpDRMFulfillmentFail = 1002
    case lcpPassphraseAuthorizationFail = 1003
    case lcpPassphraseRetrievalFail = 1004

    // wrong content
    case unknownRightsManagement = 1100
    case unexpectedFormat = 1101

    // low-level / system related
    case missingSystemPaths = 1200
    case fileMoveFail = 1201
    case directoryURLCreateFail = 1202
    case missingExpectedObject = 1203

    // keychain
    case keychainItemAddFail = 1300

    // localization
    case locationAccessDenied = 1400
    case failedToGetLocation = 1401
    case unknownLocationError = 1402

    // image loading
    case imageHostFailure = 1500
    case imageDecodeFail = 1501
}

/// Facility to report error situations to a remote logging system such as
/// Crashlytics.
///
/// Please refer to the following page for guidelines on how to file an
/// effective error report:
/// https://github.com/NYPL-Simplified/Simplified/wiki/Error-reporting-on-iOS
@objcMembers class TPPErrorLogger: NSObject {

    static let clientDomain = "org.thepalaceproject.palace"

    // ----------------------------------------------------------------------------
    // MARK: - Configuration

    // ----------------------------------------------------------------------------
    // MARK: - Generic methods for error logging

    /// Reports an error.
    /// - Parameters:
    ///   - error: Any originating error that occurred.
    ///   - summary: This will be the top line (searchable) in Crashlytics UI.
    ///   - metadata: Any additional metadata to be logged.
    class func logError(_ error: Error?,
                        summary: String,
                        metadata: [String: Any]? = nil) {
        logError(error,
                 code: .ignore,
                 summary: summary,
                 metadata: metadata)
    }

    /// Reports an error situation.
    /// - Parameters:
    ///   - code: A code identifying the error situation. Searchable in
    ///   Crashlytics UI.
    ///   - summary: This will be the top line (searchable) in Crashlytics UI.
    ///   - metadata: Any additional metadata to be logged.
    class func logError(withCode code: TPPErrorCode,
                        summary: String,
                        metadata: [String: Any]? = nil) {
        logError(nil,
                 code: code,
                 summary: summary,
                 metadata: metadata)
    }

    /// Use this function for logging low-level errors occurring in api execution
    /// when there's no other more relevant context available, or when it's more
    /// relevant to log request and response objects.
    /// - Parameters:
    ///   - originalError: Any originating error that occurred. This will be
    ///   wrapped under `NSUnderlyingErrorKey` in Crashlytics.
    ///   - code: Client-provided code to identify errors more easily.
    ///   Searchable in Crashlytics.
    ///   - summary: Client-provided context to identify errors more easily.
    ///   Searchable in Crashlytics.
    ///   - request: Only the output of `loggableString` will be attached to the
    ///   report, to ensure privacy.
    ///   - response: Useful to understand if the error originated on the server.
    ///   - metadata: Free-form dictionary for additional metadata to be logged.
    class func logNetworkError(_ originalError: Error? = nil,
                               code: TPPErrorCode = .ignore,
                               summary: String?,
                               request: URLRequest?,
                               response: URLResponse? = nil,
                               metadata: [String: Any]? = nil) {
        logError(originalError,
                 code: (code != .ignore ? code : TPPErrorCode.apiCall),
                 summary: summary ?? "Network error",
                 request: request,
                 response: response,
                 metadata: metadata)
    }

    // ----------------------------------------------------------------------------
    // MARK: - Sign up/in/out errors

    /// Report when there's an error logging in to an account.
    /// - Parameters:
    ///   - error: The error returned, if any.
    ///   - library: The library the user is trying to sign in into.
    ///   - response: The response that returned the error.
    ///   - problemDocument: A structured error description returned by the server.
    ///   - metadata: Free-form dictionary for additional metadata to be logged.
    class func logLoginError(_ error: NSError?,
                             library: Account?,
                             response: URLResponse?,
                             problemDocument: TPPProblemDocument?,
                             metadata: [String: Any]?) {
        var metadata = metadata ?? [String: Any]()
        if let error = error {
            metadata[NSUnderlyingErrorKey] = error
        }
        if let response = response as? HTTPURLResponse {
            metadata.merge(loginErrorResponseMetadata(response)) { _, new in new }
        }
        if let library = library {
            metadata["libraryUUID"] = library.uuid
            metadata["libraryName"] = library.name
        }
        let errorCode: Int
        if let problemDocument = problemDocument {
            metadata["problemDocument"] = problemDocument.dictionaryValue
            errorCode = TPPErrorCode.loginErrorWithProblemDoc.rawValue
        } else {
            errorCode = TPPErrorCode.remoteLoginError.rawValue
        }
        addAccountInfoToMetadata(&metadata)

        let userInfo = additionalInfo(severity: .error, metadata: metadata)
        let err = NSError(domain: "SignIn error: problem document available",
                          code: errorCode,
                          userInfo: userInfo)

        record(error: err)
    }

    /// Response headers a login-error report may carry. Everything else
    /// (Set-Cookie, Authorization, custom patron headers) stays on the device.
    static let loginErrorReportableHeaders: Set<String> = [
        "content-type", "content-length", "content-language", "date",
        "retry-after", "cache-control", "www-authenticate",
        "x-request-id", "x-amzn-requestid", "x-amzn-trace-id"
    ]

    /// What a login-error report says about the server's response.
    static func loginErrorResponseMetadata(_ response: HTTPURLResponse) -> [String: Any] {
        var headers: [String: String] = [:]
        for case let (name as String, value) in response.allHeaderFields
        where loginErrorReportableHeaders.contains(name.lowercased()) {
            headers[name] = "\(value)"
        }
        return [
            "responseStatusCode": response.statusCode,
            "responseMime": response.mimeType ?? nullString,
            "responseHeaders": headers
        ]
    }

    /**
     Report when there's an error logging in to an account locally
     @param error related error
     @param libraryName name of the library
     @return
     */
    class func logLocalAuthFailed(error: NSError?,
                                  library: Account?,
                                  metadata: [String: Any]?) {
        var metadata = metadata ?? [String: Any]()
        if let library = library {
            metadata["libraryUUID"] = library.uuid
            metadata["libraryName"] = library.name
        }
        metadata["errorDescription"] = error?.localizedDescription ?? nullString
        if let error = error {
            metadata[NSUnderlyingErrorKey] = error
        }
        addAccountInfoToMetadata(&metadata)

        let userInfo = additionalInfo(severity: .info,
                                      message: "Local Login Failed With Error",
                                      metadata: metadata)
        let err = NSError(domain: "SignIn error: Adobe activation",
                          code: TPPErrorCode.adeptAuthFail.rawValue,
                          userInfo: userInfo)

        record(error: err)
    }

    /**
     Report when there's missing licensor data during deauthorization
     - Parameter accountId: id of the library account.
     */
    class func logInvalidLicensor(withAccountID accountId: String?) {
        var metadata = [String: Any]()
        metadata["accountTypeID"] = accountId ?? nullString
        addAccountInfoToMetadata(&metadata)

        let userInfo = additionalInfo(
            severity: .warning,
            message: "No Valid Licensor available to deauthorize device. Signing out TPPAccount credentials anyway with no message to the user.",
            metadata: metadata)
        let err = NSError(domain: "SignOut deauthorization error: no licensor",
                          code: TPPErrorCode.invalidLicensor.rawValue,
                          userInfo: userInfo)

        record(error: err)
    }

    /// Report when there's an issue parsing a user profile document obtained
    /// from the server during sign in / up / out process.
    /// - Parameters:
    ///   - error: The parse error.
    ///   - summary: This will be the top line (searchable) in Crashlytics UI.
    class func logUserProfileDocumentAuthError(_ error: NSError?,
                                               summary: String,
                                               metadata: [String: Any]? = nil) {
        var userInfo = metadata ?? [String: Any]()
        addAccountInfoToMetadata(&userInfo)
        userInfo = additionalInfo(severity: .error, metadata: userInfo)
        if let originalError = error {
            userInfo[NSUnderlyingErrorKey] = originalError
        }

        let err = NSError(domain: summary,
                          code: TPPErrorCode.userProfileDocFail.rawValue,
                          userInfo: userInfo)

        record(error: err)
    }

    // ----------------------------------------------------------------------------
    // MARK: - Misc

    /**
     Report when user launches the app.
     */
    @MainActor
    class func logNewAppLaunch() {
        var metadata = [String: Any]()
        addAccountInfoToMetadata(&metadata)

        #if DEBUG
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        Log.debug(#file, "App launched - iOS \(UIDevice.current.systemVersion), build \(version)")
        #endif

        // Log to Crashlytics as breadcrumb via FirebaseManager (thread-safe)
        let launchInfo = "App Launch - iOS \(UIDevice.current.systemVersion), account: \(metadata["currentAccountUUID"] ?? "nil")"
        FirebaseManager.shared.logBreadcrumb(launchInfo)
    }

    /**
     Report when there's an issue with barcode image encoding
     @param exception the related exception
     @param library library for which the barcode is being created
     @return
     */
    class func logBarcodeException(_ exception: NSException?, library: String?) {
        var metadata: [String: Any] = [
            "Library": library ?? nullString,
            "ExceptionName": exception?.name ?? nullString,
            "ExceptionReason": exception?.reason ?? nullString
        ]

        addAccountInfoToMetadata(&metadata)
        let userInfo = additionalInfo(severity: .info, metadata: metadata)

        let err = NSError(domain: "SignIn error: BarcodeScanner exception",
                          code: TPPErrorCode.barcodeException.rawValue,
                          userInfo: userInfo)

        record(error: err)
    }

    // ----------------------------------------------------------------------------
    // MARK: - Image Loading Errors

    /// Lock-backed holder for the per-key image-error throttle timestamps.
    /// Replaces the previous bare `static var lastImageErrorReport` +
    /// `imageErrorReportLock` pair (a Swift 6 nonisolated-global-mutable-state
    /// error) with an encapsulated `NSLock`-guarded store. The lock preserves
    /// the exact throttle semantics of the prior inline critical section, so
    /// `@unchecked Sendable` is sound (all mutation is serialized by `lock`).
    private final class ImageErrorThrottle: @unchecked Sendable {
        private let lock = NSLock()
        private var lastReport: [String: Date] = [:]

        func shouldReport(key: String, interval: TimeInterval, now: Date) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if let last = lastReport[key], now.timeIntervalSince(last) < interval {
                return false
            }
            lastReport[key] = now
            return true
        }
    }

    /// Throttle state: tracks the last time a non-fatal was recorded per key
    /// to avoid flooding Crashlytics during mass failure events (e.g., a dead
    /// image host affecting every book in a swimlane).
    private static let imageErrorThrottle = ImageErrorThrottle()
    private static let imageErrorReportInterval: TimeInterval = 60

    /// Records a host-level image loading failure as a non-fatal error in
    /// Crashlytics. Throttled to one report per host per minute.
    class func logImageHostFailure(host: String, error: Error, url: URL) {
        guard shouldReportImageError(key: "host:\(host)") else { return }

        var metadata: [String: Any] = [
            "failingHost": host,
            "url": url.absoluteString,
            "errorDescription": error.localizedDescription,
            "errorCode": (error as NSError).code
        ]
        addAccountInfoToMetadata(&metadata)

        logError(error,
                 code: .imageHostFailure,
                 summary: "Image host failure: \(host)",
                 metadata: metadata)
    }

    /// Records an image decode failure as a non-fatal error in Crashlytics.
    /// Throttled to one report per URL per minute.
    class func logImageDecodeFail(url: URL) {
        guard shouldReportImageError(key: "decode:\(url.absoluteString)") else { return }

        var metadata: [String: Any] = [
            "url": url.absoluteString,
            "host": url.host ?? "unknown"
        ]
        addAccountInfoToMetadata(&metadata)

        logError(withCode: .imageDecodeFail,
                 summary: "Image decode failure",
                 metadata: metadata)
    }

    private class func shouldReportImageError(key: String) -> Bool {
        imageErrorThrottle.shouldReport(key: key, interval: imageErrorReportInterval, now: Date())
    }

    // ----------------------------------------------------------------------------
    // MARK: - Catalog Errors

    class func logCatalogInitError(withCode code: TPPErrorCode,
                                   response: URLResponse?,
                                   metadata: [String: Any]?) {
        var metadata = metadata ?? [String: Any]()
        if let response = response {
            metadata["response"] = response
        }
        logError(withCode: code,
                 summary: "Catalog VC Initialization",
                 metadata: metadata)
    }

    /**
     Report when there's an issue parsing a problem document.
     - parameter originalError: the parsing error.
     - parameter url: the url the problem document is being fetched from.
     - parameter summary: This will be the top line (searchable) in Crashlytics UI.
     - parameter metadata: Any additional metadata to be logged for more context.
     */
    class func logProblemDocumentParseError(_ originalError: NSError,
                                            problemDocumentData: Data?,
                                            url: URL?,
                                            summary: String,
                                            metadata: [String: Any]? = nil) {
        var metadata = metadata ?? [String: Any]()
        addAccountInfoToMetadata(&metadata)
        metadata["url"] = url ?? nullString
        metadata["errorDescription"] = originalError.localizedDescription
        metadata[NSUnderlyingErrorKey] = originalError
        if let problemDocumentData = problemDocumentData {
            if let problemDocString = String(data: problemDocumentData, encoding: .utf8) {
                metadata["receivedProblemDocumentData"] = problemDocString
            }
        }

        let userInfo = additionalInfo(
            severity: .error,
            metadata: metadata)

        let err = NSError(domain: summary,
                          code: TPPErrorCode.parseProblemDocFail.rawValue,
                          userInfo: userInfo)

        record(error: err)
    }

    // ----------------------------------------------------------------------------
    // MARK: - Private helpers

    /// Called with every report after redaction, before it is sent. Tests use
    /// it to read what would reach Crashlytics.
    private static let reportObservers = ReportObservers()

    @discardableResult
    static func addReportObserver(_ observer: @escaping @Sendable (NSError) -> Void) -> UUID {
        reportObservers.add(observer)
    }

    static func removeReportObserver(_ id: UUID) {
        reportObservers.remove(id)
    }

    private class func record(error unredacted: NSError, origin: TPPErrorOrigin = .unknown) {
        // Every report path ends here, so the redaction covers request URLs in
        // responses, failing-URL keys and nested errors wherever they came from.
        let error = LogRedaction.redact(unredacted)
        reportObservers.notify(error)

        // Set error origin as a Crashlytics custom key for dashboard filtering.
        // This lets us separate client bugs from server/network/vendor errors.
        FirebaseManager.shared.setCrashlyticsKey("error_origin", value: origin.stringValue)

        // Also include the origin in the error userInfo for the individual event
        if error.userInfo["error_origin"] == nil {
            var userInfo = error.userInfo
            userInfo["error_origin"] = origin.stringValue
            let taggedError = NSError(domain: error.domain, code: error.code, userInfo: userInfo)

            // Check if enhanced logging is enabled (synchronous, thread-safe via FirebaseManager)
            let isEnhanced = FirebaseManager.shared.isEnhancedLoggingEnabled()

            if isEnhanced {
                Log.info(#file, "ENHANCED error logging active")
                FirebaseManager.shared.logEnhancedErrorEvent(
                    error: taggedError,
                    context: taggedError.domain,
                    metadata: taggedError.userInfo
                )
            }

            FirebaseManager.shared.logError(taggedError)
        } else {
            let isEnhanced = FirebaseManager.shared.isEnhancedLoggingEnabled()

            if isEnhanced {
                Log.info(#file, "ENHANCED error logging active")
                FirebaseManager.shared.logEnhancedErrorEvent(
                    error: error,
                    context: error.domain,
                    metadata: error.userInfo
                )
            }

            FirebaseManager.shared.logError(error)
        }
    }

    /// Helper to log a generic error to Crashlytics.
    /// - Parameters:
    ///   - originalError: Any originating error that occurred, if available.
    ///   - code: A code identifying the error situation.
    ///   - summary: Operating context to help identify where the error occurred.
    ///   - request: The request that returned the error.
    ///   - response: The response that returned the error.
    ///   - metadata: Any additional metadata to be logged.
    private class func logError(_ originalError: Error?,
                                code: TPPErrorCode = .ignore,
                                summary: String,
                                request: URLRequest? = nil,
                                response: URLResponse? = nil,
                                metadata: [String: Any]? = nil) {
        // compute metadata
        var metadata = metadata ?? [String: Any]()
        addAccountInfoToMetadata(&metadata)
        if let request = request {
            Log.error(#file, "Request \(request.loggableString) failed.")
            metadata["request"] = request.loggableString
        }
        if let response = response {
            metadata["response"] = response
        }
        if let originalError = originalError {
            Log.error(#file, "Error: \(LogRedaction.redact(String(describing: originalError)))")
            metadata[NSUnderlyingErrorKey] = originalError
        }

        // compute final summary and code, plus severity
        let (finalSummary, finalCode, severity) = fixUpSummary(summary,
                                                               code: code,
                                                               with: originalError)

        // Auto-classify error origin from code, error, and response
        let origin = TPPErrorOrigin.classify(code: code, error: originalError, response: response)
        metadata["error_origin"] = origin.stringValue

        // build error report
        let userInfo = additionalInfo(severity: severity,
                                      metadata: metadata)
        let err = NSError(domain: finalSummary,
                          code: finalCode,
                          userInfo: userInfo)
        record(error: err, origin: origin)
    }

    /// Fixes up summary and code inspecting the domain and code of a given
    /// error, isolating error reasons that are user-dependent, such as
    /// no internet connection or other device limitations.
    /// - Parameters:
    ///   - summary: The currently proposed summary for the Crashlytics report.
    ///   - code: The currently proposed code for the Crashlytics report.
    ///   - err: The error to inspect.
    /// - Returns: A tuple with the final suggested summary and code to use
    /// to file a report on Crashlytics.
    private class func fixUpSummary(_ summary: String,
                                    code: TPPErrorCode,
                                    with err: Error?) -> (summary: String, code: Int, severity: TPPSeverity) {
        if let nserr = err as NSError? {
            if let (finalSummary, finalCode) = customSummaryAndCode(from: nserr) {
                return (summary: finalSummary, code: finalCode.rawValue, severity: .warning)
            }
        }

        let finalCode: Int
        if code != .ignore {
            finalCode = code.rawValue
        } else if let nserr = err as NSError? {
            finalCode = nserr.code
        } else {
            finalCode = TPPErrorCode.ignore.rawValue
        }

        return (summary: summary, code: finalCode, severity: .error)
    }

    /// Derive a custom summary and code to categorize certain error that are
    /// related to particular user conditions for which there's not much we can
    /// do, such as lack of internet connection or timeouts.
    /// - Parameter err: The error that was reported.
    /// - Returns: A tuple with a custom summary and code that will group these
    /// errors together on Crashlytics, separating them from the rest of "actual"
    /// errors.
    private class func customSummaryAndCode(from err: NSError) -> (summary: String, code: TPPErrorCode)? {
        let cfErrorDomainNetwork = (kCFErrorDomainCFNetwork as String)

        switch err.domain {

        case NSURLErrorDomain:
            switch err.code {
            case NSURLErrorUserCancelledAuthentication:
                return (summary: "User Cancelled Authentication", code: .clientSideUserInterruption)
            case NSURLErrorCancelled:
                return (summary: "Request Cancelled", code: .clientSideUserInterruption)
            case NSURLErrorTimedOut:
                return (summary: "Request Timeout", code: .clientSideTransientError)
            case NSURLErrorNetworkConnectionLost:
                return (summary: "Connection Lost/Severed", code: .clientSideTransientError)
            case NSURLErrorInternationalRoamingOff:
                fallthrough
            case NSURLErrorNotConnectedToInternet:
                return (summary: "No Internet Connection", code: .clientSideTransientError)
            case NSURLErrorCallIsActive:
                fallthrough
            case NSURLErrorDataNotAllowed:
                return (summary: "User Device Cannot Connect", code: .clientSideTransientError)
            default:
                break
            }

        case cfErrorDomainNetwork:
            let code = err.code

            if code == CFNetworkErrors.cfurlErrorUserCancelledAuthentication.rawValue {
                return (summary: "User Cancelled Authentication",
                        code: .clientSideUserInterruption)

            } else if code == CFNetworkErrors.cfurlErrorCancelled.rawValue
                        || code == CFNetworkErrors.cfNetServiceErrorCancel.rawValue {
                return (summary: "Request Cancelled",
                        code: .clientSideUserInterruption)

            } else if code == CFNetworkErrors.cfurlErrorTimedOut.rawValue
                        || code == CFNetworkErrors.cfNetServiceErrorTimeout.rawValue {
                return (summary: "Request Timeout",
                        code: .clientSideTransientError)

            } else if code == CFNetworkErrors.cfurlErrorNetworkConnectionLost.rawValue {
                return (summary: "Connection Lost/Severed",
                        code: .clientSideTransientError)

            } else if code == CFNetworkErrors.cfurlErrorNotConnectedToInternet.rawValue
                        || code == CFNetworkErrors.cfurlErrorInternationalRoamingOff.rawValue {
                return (summary: "No Internet Connection",
                        code: .clientSideTransientError)

            } else if code == CFNetworkErrors.cfurlErrorCallIsActive.rawValue
                        || code == CFNetworkErrors.cfurlErrorDataNotAllowed.rawValue {
                return (summary: "User Device Cannot Connect", code: .clientSideTransientError)
            }

        default:
            break
        }

        return nil
    }

    /**
     Helper method for other logging functions that adds relevant library
     account info to our crash reports.
     - parameter metadata: report metadata dictionary
     */
    private class func addAccountInfoToMetadata(_ metadata: inout [String: Any], accountsManager: AccountsManager = AppContainer.production().accountsManager) {
        let currentLibrary = accountsManager.currentAccount
        metadata["currentAccountName"] = currentLibrary?.name ?? nullString
        metadata["currentAccountUUID"] = currentLibrary?.uuid ?? nullString
        metadata["currentAccountId (from UserDefaults)"] = accountsManager.currentAccountId ?? nullString
        metadata["currentAccountCatalogURL"] = currentLibrary?.catalogUrl ?? nullString
        metadata["currentAccountAuthDocURL"] = currentLibrary?.authenticationDocumentUrl ?? nullString
        metadata["currentAccountLoansURL"] = currentLibrary?.loansUrl ?? nullString
        metadata["currentAccountDetails"] = currentLibrary?.details?.debugDescription ?? nullString
        metadata["numAccounts"] = accountsManager.accounts().count
    }

    /// Creates a dictionary with information to be logged in relation to an event.
    /// - Parameters:
    ///   - severity: How severe the event is.
    ///   - message: An optional message.
    ///   - metadata: Any additional metadata.
    private class func additionalInfo(severity: TPPSeverity,
                                      message: String? = nil,
                                      metadata: [String: Any]? = nil) -> [String: Any] {
        var dict = metadata ?? [:]

        dict["severity"] = severity.stringValue()
        if let message = message {
            Log.error(#file, LogRedaction.redact(message))
            dict["message"] = message
        }

        return dict
    }
}

/// Lock-guarded observer list; reports are filed from any queue.
private final class ReportObservers: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [UUID: @Sendable (NSError) -> Void] = [:]

    func add(_ observer: @escaping @Sendable (NSError) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = observer }
        return id
    }

    func remove(_ id: UUID) {
        lock.withLock { _ = observers.removeValue(forKey: id) }
    }

    func notify(_ error: NSError) {
        let current = lock.withLock { Array(observers.values) }
        current.forEach { $0(error) }
    }
}
