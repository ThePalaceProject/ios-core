import XCTest
import PalaceUtilities
@testable import Palace

/// The Add Library sheet has a visible Close button, so a patron can leave it
/// without adding a library; before, only a swipe closed it.
@MainActor
final class AddLibrarySheetTests: PalaceWiringTestCase {

    private func makeSheet(
        onClose: @escaping () -> Void,
        onSelect: @escaping (Account) -> Void
    ) -> UINavigationController {
        TPPAccountList.makeAddLibrarySheet(
            addedAccountUUIDs: [],
            accountsManager: makeFreshAccountsManager(defaults: Self.testUserDefaults()),
            featureFlags: MockFeatureFlagProvider(),
            onClose: onClose,
            onSelect: onSelect
        )
    }

    private func closeButton(in sheet: UINavigationController) -> UIBarButtonItem? {
        sheet.viewControllers.first?.navigationItem.leftBarButtonItem
    }

    func testAddLibrarySheet_hasCloseButtonNamedForVoiceOver() {
        let sheet = makeSheet(onClose: {}, onSelect: { _ in })

        let button = closeButton(in: sheet)

        XCTAssertEqual(button?.title, Strings.Generic.close)
        XCTAssertEqual(button?.accessibilityLabel, Strings.Generic.close)
        XCTAssertEqual(button?.accessibilityIdentifier, AccessibilityID.Libraries.addLibraryCloseButton)
    }

    func testAddLibrarySheet_tapClose_closesWithoutAddingALibrary() throws {
        var closeCount = 0
        var selected: [Account] = []
        let sheet = makeSheet(onClose: { closeCount += 1 }, onSelect: { selected.append($0) })
        let button = try XCTUnwrap(closeButton(in: sheet))
        let action = try XCTUnwrap(button.action)

        let handled = UIApplication.shared.sendAction(action, to: button.target, from: button, for: nil)

        XCTAssertTrue(handled)
        XCTAssertEqual(closeCount, 1)
        XCTAssertTrue(selected.isEmpty)
    }
}
