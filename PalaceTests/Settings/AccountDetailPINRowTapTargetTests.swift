//
//  AccountDetailPINRowTapTargetTests.swift
//  PalaceTests
//
//  A tap on the sign-in form's PIN row, outside the Show button, must not run
//  the show/hide action: with a typed PIN that action asks for Face ID or the
//  device passcode.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import SwiftUI
import UIKit
import PalaceCatalog
import PalacePreferences
@testable import Palace

@MainActor
final class AccountDetailPINRowTapTargetTests: PalaceTestCase {

    private var host: AccessibilityAuditHost?
    private var restoreAccounts: (() -> Void)?

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func tearDown() {
        host?.tearDown()
        host = nil
        restoreAccounts?()
        restoreAccounts = nil
        super.tearDown()
    }

    private let basicAuthJSON = """
    {"type": "http://opds-spec.org/auth/basic", "description": "Library Barcode",
     "labels": {"login": "Barcode", "password": "PIN"},
     "inputs": {"login": {"keyboard": "Number pad"}, "password": {"keyboard": "Number pad"}}}
    """

    private func makeSignedOutViewModel() async throws -> (AccountDetailViewModel, AppContainer) {
        let appContainer = makeTestAppContainer()
        let uuid = "urn:uuid:pin-row-\(UUID().uuidString)"
        let json = """
        {"id": "\(uuid)", "title": "PIN Row Library", "links": [], "authentication": [\(basicAuthJSON)]}
        """
        let metadata = OPDS2Publication.Metadata(id: uuid, title: "PIN Row Library")
        let account = Account(publication: OPDS2Publication(links: [], metadata: metadata, images: nil),
                              imageCache: MockImageCache())
        account.authenticationDocument = try OPDS2AuthenticationDocument
            .fromData(try XCTUnwrap(json.data(using: .utf8)))
        account._setState(.detailsLoaded(try XCTUnwrap(account.details)))
        restoreAccounts = appContainer.accountsManager._seedAccountForTesting(account)

        let signedOut = TPPUserAccount.CredentialSnapshot(
            hasCredentials: false, hasAuthToken: false, authState: .loggedOut,
            barcode: nil, pin: nil, authToken: nil, authDefinition: nil, cookies: nil)
        let viewModel = AccountDetailViewModel(
            libraryAccountID: uuid,
            accountsManager: appContainer.accountsManager,
            bookRegistry: appContainer.bookRegistry,
            downloadCenter: appContainer.downloadCenter,
            settings: appContainer.settings,
            userAccountPublisher: appContainer.userAccountPublisher,
            drmAuthorizerProvider: { nil },
            credentialSnapshotProvider: { _ in signedOut },
            appNetwork: SignInAppNetworkSpy()
        )
        for _ in 0..<20 { await Task.yield() }
        viewModel.refreshSignInState()
        return (viewModel, appContainer)
    }

    /// Hosts the production view with the Show button present, as on a device
    /// that can confirm its owner, and returns the list's collection view.
    private func hostForm(_ viewModel: AccountDetailViewModel, settings: TPPSettings) throws -> UICollectionView {
        let view = AccountDetailView(viewModel: viewModel, settings: settings, forceReauthMode: false,
                                     onSignInCompleted: nil, canConfirmDeviceOwner: { true })
        let host = AccessibilityAuditHost(UIHostingController(rootView: NavigationStack { view }),
                                          size: CGSize(width: 375, height: 667))
        self.host = host

        var list: UICollectionView?
        let deadline = Date().addingTimeInterval(5)
        while list == nil, Date() < deadline {
            host.settle(0.05)
            list = Self.firstSubview(of: UICollectionView.self, in: host.window)
                .flatMap { Self.pinRowIndexPath(in: $0) == nil ? nil : $0 }
        }
        return try XCTUnwrap(list, "The sign-in form's list never rendered a PIN row")
    }

    private static func firstSubview<T: UIView>(of type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        for subview in view.subviews {
            if let match = firstSubview(of: type, in: subview) { return match }
        }
        return nil
    }

    private static func containsSecureField(_ view: UIView) -> Bool {
        if let field = view as? UITextField, field.isSecureTextEntry { return true }
        return view.subviews.contains(where: containsSecureField)
    }

    private static func pinRowIndexPath(in collectionView: UICollectionView) -> IndexPath? {
        collectionView.visibleCells
            .first(where: containsSecureField)
            .flatMap { collectionView.indexPath(for: $0) }
    }

    /// A tap on the row outside its controls reaches the list the way UIKit
    /// delivers it: highlight, then selection if allowed, then the row's
    /// primary action, which is where a list row's default-style button runs.
    private func tapRow(at indexPath: IndexPath, in collectionView: UICollectionView) {
        guard let delegate = collectionView.delegate,
              delegate.collectionView?(collectionView, shouldHighlightItemAt: indexPath) ?? true else { return }
        if delegate.collectionView?(collectionView, shouldSelectItemAt: indexPath) ?? true {
            collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
            delegate.collectionView?(collectionView, didSelectItemAt: indexPath)
        }
        delegate.collectionView?(collectionView, performPrimaryActionForItemAt: indexPath)
        host?.settle(0.1)
    }

    func testPINRowTap_OutsideShowButton_DoesNotRunShowHideAction() async throws {
        let (viewModel, appContainer) = try await makeSignedOutViewModel()
        let list = try hostForm(viewModel, settings: appContainer.settings)
        let pinRow = try XCTUnwrap(Self.pinRowIndexPath(in: list))

        tapRow(at: pinRow, in: list)

        XCTAssertTrue(viewModel.isPINHidden,
                      "A row tap ran the Show button; with a typed PIN that asks for Face ID or the passcode")
    }

    /// The Show button keeps a 44-point-wide target once it no longer takes
    /// taps on the whole row.
    func testShowButton_TapTarget_IsAtLeast44PointsWide() async throws {
        let (viewModel, appContainer) = try await makeSignedOutViewModel()
        _ = try hostForm(viewModel, settings: appContainer.settings)
        let window = try XCTUnwrap(host?.window)
        let elements = AccessibilityTraversalAudit.traverse(window)
        let show = try XCTUnwrap(elements.first { $0.label == Strings.Settings.show },
                                 "No Show element in:\n\(elements.map(\.displayName).joined(separator: "\n"))")

        XCTAssertGreaterThanOrEqual(show.frame.width, 44, "Show is narrower than 44 pt: \(show.frame)")
    }

    /// Enlarging the Show target must not make the PIN row taller than the
    /// barcode row above it.
    func testPINRow_WithShowButton_KeepsBarcodeRowHeight() async throws {
        let (viewModel, appContainer) = try await makeSignedOutViewModel()
        let list = try hostForm(viewModel, settings: appContainer.settings)
        let pinRow = try XCTUnwrap(list.visibleCells.first(where: Self.containsSecureField))
        let barcodeRow = try XCTUnwrap(list.visibleCells.first { cell in
            !Self.containsSecureField(cell) && Self.firstSubview(of: UITextField.self, in: cell) != nil
        }, "No barcode row")

        XCTAssertEqual(pinRow.frame.height, barcodeRow.frame.height, accuracy: 1,
                       "PIN row \(pinRow.frame.height) pt vs barcode row \(barcodeRow.frame.height) pt")
    }

    /// VoiceOver reads the PIN field and Show as two elements, and a double-tap
    /// on Show still reveals the PIN (no device check while the PIN is empty).
    func testShowButton_WhenActivated_RevealsPIN() async throws {
        let (viewModel, appContainer) = try await makeSignedOutViewModel()
        _ = try hostForm(viewModel, settings: appContainer.settings)
        let window = try XCTUnwrap(host?.window)
        let elements = AccessibilityTraversalAudit.traverse(window)
        let tree = elements.map(\.displayName).joined(separator: "\n")
        XCTAssertNotNil(elements.first { $0.label == "PIN" }, "No PIN field element in:\n\(tree)")
        let show = try XCTUnwrap(elements.first { $0.label == Strings.Settings.show },
                                 "No Show element in:\n\(tree)")

        let result = AccessibilityTraversalAudit.activate(show, in: window)
        host?.settle(0.1)

        XCTAssertTrue(result.succeeded, "Show did not activate: \(result)")
        XCTAssertFalse(viewModel.isPINHidden, "Activating Show must reveal the PIN")
    }
}
