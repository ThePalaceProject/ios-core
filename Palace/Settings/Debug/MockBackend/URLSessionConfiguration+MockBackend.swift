//
//  URLSessionConfiguration+MockBackend.swift
//  Palace
//
//  Swizzles URLSessionConfiguration.protocolClasses to inject
//  MockBackendURLProtocol into ALL URLSession instances, including
//  those already created with custom configurations.
//
//  This is the standard approach used by HTTP mocking frameworks
//  (OHHTTPStubs, Mocker, etc.) because URLProtocol.registerClass()
//  only affects URLSession.shared and .default configs, not custom ones.
//

#if DEBUG

import Foundation
import os
import PalaceLogging

extension URLSessionConfiguration {

    // Swizzle state is only ever toggled from MockBackendService (main actor),
    // so it lives on the main actor rather than as free-floating global state.
    @MainActor private static var isSwizzled = false

    /// Whether the getter swap is in place, so a caller that installs it can
    /// tell whether it must also remove it.
    @MainActor static var mockBackend_isSwizzled: Bool { isSwizzled }

    private static let _injectedProtocolClasses = OSAllocatedUnfairLock<[AnyClass]>(initialState: [])

    /// Classes prepended to every configuration while the swizzle is in place,
    /// whatever the mock backend's state. Tests use it to observe sessions that
    /// production code builds for itself, which `URLProtocol.registerClass`
    /// does not reach.
    static var injectedProtocolClasses: [AnyClass] {
        get { _injectedProtocolClasses.withLock { $0 } }
        set { _injectedProtocolClasses.withLock { $0 = newValue } }
    }

    /// Swizzle the `protocolClasses` getter to prepend MockBackendURLProtocol.
    @MainActor static func mockBackend_swizzleProtocolClasses() {
        guard !isSwizzled else { return }

        let originalSelector = #selector(getter: protocolClasses)
        let swizzledSelector = #selector(getter: mockBackend_protocolClasses)

        guard let originalMethod = class_getInstanceMethod(self, originalSelector),
              let swizzledMethod = class_getInstanceMethod(self, swizzledSelector) else {
            Log.error(#file, "MockBackend: failed to swizzle URLSessionConfiguration.protocolClasses")
            return
        }

        method_exchangeImplementations(originalMethod, swizzledMethod)
        isSwizzled = true
        Log.info(#file, "MockBackend: swizzled URLSessionConfiguration.protocolClasses")
    }

    /// Undo the swizzle.
    @MainActor static func mockBackend_unswizzleProtocolClasses() {
        guard isSwizzled else { return }

        let originalSelector = #selector(getter: protocolClasses)
        let swizzledSelector = #selector(getter: mockBackend_protocolClasses)

        guard let originalMethod = class_getInstanceMethod(self, originalSelector),
              let swizzledMethod = class_getInstanceMethod(self, swizzledSelector) else {
            return
        }

        // Swapping again restores the original
        method_exchangeImplementations(originalMethod, swizzledMethod)
        isSwizzled = false
        Log.info(#file, "MockBackend: unswizzled URLSessionConfiguration.protocolClasses")
    }

    /// Swizzled getter that prepends MockBackendURLProtocol.
    @objc private var mockBackend_protocolClasses: [AnyClass]? {
        // This calls the ORIGINAL implementation (because we swapped them)
        var classes = self.mockBackend_protocolClasses ?? []

        // Only inject if the mock backend is active
        if MockBackendURLProtocol.activeScenario != nil {
            if !classes.contains(where: { $0 == MockBackendURLProtocol.self }) {
                classes.insert(MockBackendURLProtocol.self, at: 0)
            }
        }

        for injected in URLSessionConfiguration.injectedProtocolClasses.reversed()
        where !classes.contains(where: { $0 == injected }) {
            classes.insert(injected, at: 0)
        }

        return classes
    }
}

#endif
