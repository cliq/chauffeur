import SwiftUI
import UIKit
import XCTest
@testable import Chauffeur

/// Checks UIKit's own navigation stack, which can keep screens that `path` no longer has.
@MainActor
final class LaunchNavigationTests: XCTestCase {
    func testLaunchingFromAProjectSearchLeavesNoScreensUnderTheTerminal() async throws {
        let model = MobileAppModel.preview()
        let target = try XCTUnwrap(model.liveSessions.last)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: RootView(model: model))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await settle()

        model.path.append(.newSession)
        try await settle()
        let field = try XCTUnwrap(Self.searchField(in: window))
        XCTAssertTrue(field.becomeFirstResponder())
        try await settle()
        model.path.append(.launch(model.location(of: target)))
        try await settle()
        let navigation = try XCTUnwrap(Self.navigationController(in: window.rootViewController))
        XCTAssertEqual(navigation.viewControllers.count, 4)

        model.openSession(target.id)
        try await settle()

        XCTAssertEqual(model.path, [.sessions, .terminal])
        XCTAssertEqual(navigation.viewControllers.count, 3, "Connect, the session list and the terminal")
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(900))
    }

    private static func searchField(in view: UIView) -> UISearchTextField? {
        (view as? UISearchTextField) ?? view.subviews.lazy.compactMap { searchField(in: $0) }.first
    }

    private static func navigationController(in controller: UIViewController?) -> UINavigationController? {
        guard let controller else { return nil }
        return (controller as? UINavigationController) ?? controller.children.lazy.compactMap { navigationController(in: $0) }.first
    }
}
