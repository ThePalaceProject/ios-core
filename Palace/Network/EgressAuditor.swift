//
//  EgressAuditor.swift
//  Palace
//
//  DEBUG-only check of every outgoing request against `EgressPolicy`
//  (PP-5639). `EgressAuditURLProtocol` sees each request and never takes it.
//  Enabled by the `-PalaceEgressAudit` launch argument, and always in the
//  unit-test host.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

#if DEBUG

import Foundation
import os
import PalaceLogging

/// One rule an observed request broke. The path has no query and no header
/// value is kept, so a record cannot hold a token.
struct EgressAuditRecord: Hashable, Sendable {
    let method: String
    let host: String
    let path: String
    let hostRole: EgressHostRole
    let violation: EgressViolation

    var summary: String {
        "\(violation.rawValue) \(method) \(hostRole.rawValue) \(host)\(path)"
    }
}

/// Counts and keeps `EgressPolicy` violations seen at runtime.
///
/// It checks the User-Agent and third-party credential rules only. Whether an
/// operation acts for a signed-in patron is not visible on the wire (catalog
/// and authentication documents on a library host are public), so
/// `missingAuthorization` would report false positives here; the conformance
/// suite, which knows each operation, checks that rule.
final class EgressAuditor: Sendable {
    struct Counts: Equatable, Sendable {
        /// HTTP requests checked, with or without a violation.
        var observed = 0
        var total = 0
        var allowed = 0
        var unlisted = 0
        /// Unlisted violations the warn-only rule took out of `unlisted`.
        var warned = 0
        /// Unlisted violations counted before `beginRun()`.
        var unlistedBeforeRun = 0
    }

    private struct LogKey: Hashable {
        let violation: EgressViolation
        let host: String
        let path: String
    }

    private struct State: Sendable {
        var counts = Counts()
        var unlisted: [EgressAuditRecord] = []
        var beforeRun: [EgressAuditRecord] = []
        var warnedRecords: [EgressAuditRecord] = []
        var warnedSeen: Set<EgressAuditRecord> = []
        var isWarnOnly: @Sendable (EgressAuditRecord) -> Bool = { _ in false }
        /// How many counted violations each kept record stands for.
        var occurrences: [EgressAuditRecord: Int] = [:]
        var isAllowed: @Sendable (EgressAuditRecord) -> Bool
        var logged: Set<LogKey> = []
        var accounts: [Account]
        var roles: [String: EgressHostRole] = [:]
        var epoch = 0
        var refreshedAt: Date
        var refreshing = false
    }

    /// Distinct unlisted records kept; later ones are still counted.
    let maxRecords: Int
    /// Distinct (rule, host, path) keys logged; later ones are still counted.
    let maxLoggedKeys: Int
    /// Distinct hosts whose role is cached between account refreshes.
    let maxCachedHosts: Int

    private let knownAccounts: @Sendable () -> [Account]
    private let refreshInterval: TimeInterval
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let refreshQueue = DispatchQueue(label: "org.thepalaceproject.egress-audit", qos: .utility)
    private let state: OSAllocatedUnfairLock<State>

    /// `knownAccounts` is read here and then on `refreshQueue` once the
    /// accounts are `refreshInterval` old, never on the thread sending a request.
    init(knownAccounts: @escaping @Sendable () -> [Account],
         isAllowed: @escaping @Sendable (EgressAuditRecord) -> Bool = { _ in false },
         maxRecords: Int = 200,
         maxLoggedKeys: Int = 500,
         maxCachedHosts: Int = 256,
         refreshInterval: TimeInterval = 30,
         now: @escaping @Sendable () -> Date = { Date() },
         log: @escaping @Sendable (String) -> Void = { Log.error(#file, $0) }) {
        self.knownAccounts = knownAccounts
        self.maxRecords = maxRecords
        self.maxLoggedKeys = maxLoggedKeys
        self.maxCachedHosts = maxCachedHosts
        self.refreshInterval = refreshInterval
        self.now = now
        self.log = log
        // No accounts yet (the app has not loaded them) makes the first
        // request schedule a refresh instead of waiting a full interval.
        let accounts = knownAccounts()
        state = OSAllocatedUnfairLock(initialState: State(isAllowed: isAllowed, accounts: accounts,
                                                         refreshedAt: accounts.isEmpty ? .distantPast : now()))
    }

    var counts: Counts { state.withLock { $0.counts } }

    var unlistedRecords: [EgressAuditRecord] { state.withLock { $0.unlisted } }

    /// Unlisted records kept before `beginRun()`.
    var beforeRunRecords: [EgressAuditRecord] { state.withLock { $0.beforeRun } }

    /// Distinct warn-only records kept, up to `maxRecords`.
    var warnedRecords: [EgressAuditRecord] { state.withLock { $0.warnedRecords } }

    /// Sets apart what was counted so far, such as the host app's launch
    /// requests, which depend on the device's signed-in state rather than on
    /// the run that follows.
    func beginRun() {
        state.withLock { s in
            s.counts.unlistedBeforeRun += s.counts.unlisted
            s.counts.unlisted = 0
            s.beforeRun += s.unlisted
            s.unlisted.removeAll()
            s.occurrences.removeAll()
        }
    }

    /// Hosts whose role is cached now; bounded by `maxCachedHosts`.
    var cachedHostCount: Int { state.withLock { $0.roles.count } }

    /// Checks one outgoing request and returns the rules it breaks.
    @discardableResult
    func observe(_ request: URLRequest) -> [EgressAuditRecord] {
        let url = request.url
        // Only HTTP leaves the device; file and data URLs carry no headers to a server.
        guard let scheme = url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return [] }
        state.withLock { $0.counts.observed += 1 }
        let host = url?.host?.lowercased() ?? ""
        let role = role(forHost: host, url: url)
        let violations = EgressPolicy.violations(for: request, hostRole: role, authenticated: false)
        guard !violations.isEmpty else { return [] }

        let method = request.httpMethod ?? "GET"
        let path = url?.path ?? ""
        let records = violations.map {
            EgressAuditRecord(method: method, host: host, path: path, hostRole: role, violation: $0)
        }
        let (isAllowed, isWarnOnly) = state.withLock { ($0.isAllowed, $0.isWarnOnly) }
        let verdicts = records.map { ($0, isAllowed($0), isWarnOnly($0)) }
        let toLog = state.withLock { s -> [EgressAuditRecord] in
            var newKeys: [EgressAuditRecord] = []
            for (record, allowed, warnOnly) in verdicts {
                s.counts.total += 1
                if allowed {
                    s.counts.allowed += 1
                } else if warnOnly {
                    s.counts.warned += 1
                    if s.warnedRecords.count < maxRecords, s.warnedSeen.insert(record).inserted {
                        s.warnedRecords.append(record)
                    }
                } else {
                    s.counts.unlisted += 1
                    if let seen = s.occurrences[record] {
                        s.occurrences[record] = seen + 1
                    } else if s.unlisted.count < maxRecords {
                        s.unlisted.append(record)
                        s.occurrences[record] = 1
                    }
                }
                let key = LogKey(violation: record.violation, host: host, path: path)
                if s.logged.count < maxLoggedKeys, s.logged.insert(key).inserted {
                    newKeys.append(record)
                }
            }
            return newKeys
        }
        for record in toLog {
            log("Egress policy violation: \(record.summary)")
        }
        return records
    }

    /// Replaces the allowlist and moves kept records it now allows, with every
    /// occurrence, from unlisted to allowed. Occurrences of records past
    /// `maxRecords` were not kept, so they stay unlisted. `isWarnOnly` decides,
    /// for later unlisted violations, which are only reported.
    func setAllowance(_ isAllowed: @escaping @Sendable (EgressAuditRecord) -> Bool,
                      isWarnOnly: @escaping @Sendable (EgressAuditRecord) -> Bool = { _ in false }) {
        let kept = state.withLock { s -> [EgressAuditRecord] in
            s.isAllowed = isAllowed
            s.isWarnOnly = isWarnOnly
            return s.unlisted
        }
        let nowAllowed = Set(kept.filter(isAllowed))
        state.withLock { s in
            for record in nowAllowed {
                guard let count = s.occurrences.removeValue(forKey: record) else { continue }
                s.counts.unlisted -= count
                s.counts.allowed += count
            }
            s.unlisted.removeAll { nowAllowed.contains($0) }
        }
    }

    /// Reloads the known accounts and drops the cached host roles.
    func refreshKnownAccounts() {
        let accounts = knownAccounts()
        let refreshedAt = now()
        state.withLock { s in
            s.accounts = accounts
            s.roles.removeAll()
            s.epoch += 1
            s.refreshedAt = refreshedAt
            s.refreshing = false
        }
    }

    /// Blocks until a refresh already scheduled has run.
    func waitForScheduledRefresh() {
        refreshQueue.sync {}
    }

    /// Cached per host, so a request costs one dictionary lookup; a miss runs
    /// the production classifier over the accounts read at the last refresh.
    private func role(forHost host: String, url: URL?) -> EgressHostRole {
        let current = now()
        let lookup = state.withLock { s -> (role: EgressHostRole?, accounts: [Account], epoch: Int, stale: Bool) in
            let stale = !s.refreshing && current.timeIntervalSince(s.refreshedAt) >= refreshInterval
            if stale { s.refreshing = true }
            let cached = s.roles[host]
            return (cached, cached == nil ? s.accounts : [], s.epoch, stale)
        }
        if lookup.stale {
            refreshQueue.async { [self] in refreshKnownAccounts() }
        }
        if let role = lookup.role { return role }

        let accounts = lookup.accounts
        let role = EgressHostClassifier.production(knownAccounts: { accounts }).role(for: url)
        state.withLock { s in
            guard s.epoch == lookup.epoch else { return }
            if s.roles.count >= maxCachedHosts { s.roles.removeAll() }
            s.roles[host] = role
        }
        return role
    }
}

/// Shows every request to the installed auditor and declines to load it, so
/// the protocol after it in `protocolClasses` handles the request unchanged.
final class EgressAuditURLProtocol: URLProtocol {
    private static let installed = OSAllocatedUnfairLock<EgressAuditor?>(initialState: nil)

    static var auditor: EgressAuditor? {
        get { installed.withLock { $0 } }
        set { installed.withLock { $0 = newValue } }
    }

    /// The URL last shown to the auditor for a task. `canInit` can run more
    /// than once for one request; a redirect brings a new URL on the same task.
    nonisolated(unsafe) private static let seenKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

    override class func canInit(with task: URLSessionTask) -> Bool {
        if let auditor, let request = task.currentRequest, isFirstSighting(of: request, on: task) {
            auditor.observe(request)
        }
        return false
    }

    override class func canInit(with request: URLRequest) -> Bool { false }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    /// Not reached while `canInit` declines every request; if it is, the
    /// request fails at once rather than waiting for an answer that never comes.
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
    }

    override func stopLoading() {}

    static func isFirstSighting(of request: URLRequest, on task: URLSessionTask) -> Bool {
        let url = request.url?.absoluteString ?? ""
        if objc_getAssociatedObject(task, seenKey) as? String == url { return false }
        objc_setAssociatedObject(task, seenKey, url, .OBJC_ASSOCIATION_RETAIN)
        return true
    }
}

enum EgressAuditing {
    static let launchArgument = "-PalaceEgressAudit"

    /// The current container's accounts, read when the auditor refreshes. A
    /// container rebuilt after launch is picked up, and one still being built
    /// is waited for rather than built a second time from here.
    static func currentKnownAccounts() -> [Account] {
        guard let container = AppContainer.cachedIfBuilt() else { return [] }
        let manager = container.accountsManager
        return knownAccounts(catalog: manager.accounts(),
                             current: manager.currentAccount,
                             addedLibraryIDs: container.settings.settingsAccountIdsList,
                             account: { manager.account($0) },
                             hasCredentials: { manager.userAccount(for: $0).hasCredentials() })
    }

    /// The catalog's accounts plus the current library and every added library
    /// holding credentials, which the catalog may not list yet.
    static func knownAccounts(catalog: [Account],
                              current: Account?,
                              addedLibraryIDs: [String],
                              account: (String) -> Account?,
                              hasCredentials: (String) -> Bool) -> [Account] {
        var known = catalog
        var seen = Set(catalog.map(\.uuid))
        let credentialed = addedLibraryIDs.filter(hasCredentials).compactMap(account)
        for candidate in [current].compactMap({ $0 }) + credentialed where seen.insert(candidate.uuid).inserted {
            known.append(candidate)
        }
        return known
    }

    /// The unit-test host is always audited, from app launch on; XCTest
    /// sets `XCTestConfigurationFilePath` in the host's environment.
    static func isRequested(by arguments: [String], environment: [String: String]) -> Bool {
        arguments.contains(launchArgument) || environment["XCTestConfigurationFilePath"] != nil
    }

    /// Puts the auditor in front of every session's protocol classes and keeps
    /// the `protocolClasses` swizzle in place while it is installed.
    @MainActor static func install(_ auditor: EgressAuditor) {
        EgressAuditURLProtocol.auditor = auditor
        URLSessionConfiguration.mockBackend_holdSwizzle()
    }

    @MainActor static func uninstall() {
        EgressAuditURLProtocol.auditor = nil
        URLSessionConfiguration.mockBackend_releaseSwizzleHold()
    }
}

#endif
