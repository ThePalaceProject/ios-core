//
//  CarPlaySceneDelegateTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import CarPlay
import Combine
import XCTest
@testable import Palace

@MainActor
final class CarPlaySceneDelegateTests: XCTestCase {

    private let didConnectSelector =
        #selector(CPTemplateApplicationSceneDelegate.templateApplicationScene(_:didConnect:))
    private let didDisconnectSelector =
        #selector(CPTemplateApplicationSceneDelegate.templateApplicationScene(_:didDisconnectInterfaceController:))

    private final class NoTickScheduler: ActivityTickScheduling {
        func ticks(every interval: TimeInterval) -> AnyPublisher<Date, Never> {
            Empty().eraseToAnyPublisher()
        }
    }

    private func makePolicy() -> ActivityPolicy {
        ActivityPolicy(
            notificationCenter: NotificationCenter(),
            thermalState: { .nominal },
            isLowPowerModeEnabled: { false },
            scheduler: NoTickScheduler()
        )
    }

    /// CarPlay calls the SDK selectors; a method under any other selector is never called.
    func testLifecycleCallbacks_RespondToTheSDKSelectors() {
        XCTAssertTrue(CarPlaySceneDelegate.instancesRespond(to: didConnectSelector))
        XCTAssertTrue(CarPlaySceneDelegate.instancesRespond(to: didDisconnectSelector))
    }

    /// A disconnect sent the way CarPlay sends it stops the app counting as visible,
    /// so background work goes back to its background schedule.
    func testDidDisconnect_SentThroughTheSDKSelector_ClearsCarPlayConnected() {
        let policy = makePolicy()
        policy.setCarPlayConnected(true)
        policy.setScene(.background)
        let sut = CarPlaySceneDelegate(activityPolicy: policy)
        guard sut.responds(to: didDisconnectSelector) else {
            return XCTFail("CarPlaySceneDelegate does not implement the SDK disconnect selector")
        }

        // The callback reads neither argument, so nil stands in for objects CarPlay will not let a test create.
        _ = sut.perform(didDisconnectSelector, with: nil, with: nil)

        XCTAssertFalse(policy.state.carPlayConnected)
        XCTAssertEqual(policy.ambientSync(), .deferUntilVisible)
    }
}
