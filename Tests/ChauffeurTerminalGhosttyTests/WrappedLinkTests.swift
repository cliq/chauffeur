import AppKit
import Foundation
import GhosttyKit
import Testing
@testable import ChauffeurTerminalGhostty

@MainActor
struct WrappedLinkSurfaceTests {
    @Test func clickingAnyRowOfAWrappedURLFindsAllOfIt() throws {
        let adapter = GhosttyTerminalAdapter()
        let view = adapter.makeView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        view.frame = window.contentView!.bounds
        guard let surfaceView = view as? GhosttySurfaceView, surfaceView.surface != nil else {
            Issue.record("No Ghostty surface in a test window"); return
        }
        let columns = Int(ghostty_surface_size(try #require(surfaceView.surface)).columns)
        let head = "  https://example.com/"
        let first = head + String(repeating: "a", count: columns - head.count)
        adapter.feed(Data("\u{1b}[H\u{1b}[2J\(first)\r\n  bcd/e and more\r\n".utf8))
        adapter.waitForPendingOutput()
        let expected = "https://example.com/" + String(repeating: "a", count: columns - head.count) + "bcd/e"
        #expect(surfaceView.wrappedLink(at: point(surfaceView, column: 5, row: 0)) == expected)
        #expect(surfaceView.wrappedLink(at: point(surfaceView, column: 4, row: 1)) == expected)
        #expect(surfaceView.wrappedLink(at: point(surfaceView, column: 10, row: 1)) == nil)
        adapter.dispose()
    }

    /// The centre of a cell, in view coordinates.
    private func point(_ view: GhosttySurfaceView, column: Int, row: Int) -> NSPoint {
        let size = ghostty_surface_size(view.surface!)
        let scale = Double(size.width_px) / view.bounds.width
        let padX = (Double(size.width_px) - Double(size.columns) * Double(size.cell_width_px)) / 2
        let padY = (Double(size.height_px) - Double(size.rows) * Double(size.cell_height_px)) / 2
        let x = (padX + (Double(column) + 0.5) * Double(size.cell_width_px)) / scale
        let y = (padY + (Double(row) + 0.5) * Double(size.cell_height_px)) / scale
        return NSPoint(x: x, y: view.bounds.height - y)
    }
}
