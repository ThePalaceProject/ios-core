//
//  MockFeatureFlagProvider.swift
//  PalaceTests
//
//  Test double for the consolidated FeatureFlagProviding seam
//  (PalaceFeatureFlags). Lets tests control which flag branches
//  consumers exercise without reaching RemoteFeatureFlags.shared.
//

import Foundation
import PalaceFeatureFlags

/// Flags are written while a test arranges and read wherever the code under
/// test runs, which can be a background queue, so every value sits behind a
/// lock (`FeatureFlagProviding` is `Sendable`).
final class MockFeatureFlagProvider: FeatureFlagProviding, @unchecked Sendable {
    @MockFlagLocked var isOPDS2Enabled: Bool
    @MockFlagLocked var isCarPlayEnabled = false
    @MockFlagLocked var isCarPlayEnabledCached = false
    @MockFlagLocked var isTriageBotEnabled = false
    @MockFlagLocked var isTriageBotTicketSubmissionEnabled = false
    @MockFlagLocked var isTriageBotAIFallbackEnabled = false
    @MockFlagLocked var isInAppPlaybackNavEnabled = false
    @MockFlagLocked var isContinuationCardsEnabled = false
    @MockFlagLocked var isSideLoadingEnabled = false
    @MockFlagLocked var isAppRatingPromptEnabled = false
    @MockFlagLocked var isAppRatingForceEligible = false
    @MockFlagLocked var isChapterScrubberEnabled = false
    @MockFlagLocked var isManagedLibraryConfigurationEnabled = false
    @MockFlagLocked var isManagedLibraryConfigurationValueSettled = false

    /// Per-flag overrides for the raw read; absent flags fall back to the
    /// flag's declared default (mirrors the no-Firebase production fallback).
    @MockFlagLocked var rawFlagOverrides: [PalaceFeatureFlag: Bool] = [:]

    func isFeatureEnabled(_ feature: PalaceFeatureFlag) -> Bool {
        rawFlagOverrides[feature] ?? feature.defaultValue
    }

    init(isOPDS2Enabled: Bool = false) {
        self._isOPDS2Enabled = MockFlagLocked(wrappedValue: isOPDS2Enabled)
    }
}

/// One mock value read and written under its own lock.
@propertyWrapper
final class MockFlagLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(wrappedValue: Value) {
        value = wrappedValue
    }

    var wrappedValue: Value {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
