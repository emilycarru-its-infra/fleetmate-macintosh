import AppKit
import SwiftUI
import XCTest
@testable import FleetMateApp
@testable import FleetMateCore

/// Draws a made-up comment through the real view at two widths in both
/// appearances and writes PNGs, so the layout can be looked at without
/// launching the app. Runs only when RENDER_OUTPUT_DIR names a folder.
@MainActor
final class RichFeedBodyRenderTests: XCTestCase {

    static let sample = """
    <h2>Rollout summary</h2>
    <p><strong>Status:</strong> the <code>sync-agent</code> change is ready, targeting <code>release-2</code>.</p>
    <p>This is a normal paragraph with <strong>bold phrases</strong> inside the sentence, some <em>emphasis</em>, and a
    <a href="https://docs.example.org/guide">link to the guide</a> for anyone who wants the details.</p>
    <h3>Expected impact</h3>
    <table>
      <thead><tr><th>Area</th><th>Expected impact</th></tr></thead>
      <tbody>
        <tr><td><strong>Sign-in</strong></td><td>About <code>2s</code> faster on the <em>first</em> launch after an update, including machines that were asleep for a long time and had to re-read their cached settings.</td></tr>
        <tr><td><strong>Search</strong></td><td>No visible change for most people, though results for very short queries may arrive a little sooner than before.</td></tr>
        <tr><td><strong>Sync</strong></td><td>Runs <strong>hourly</strong> instead of daily, using <code>sync --quiet</code> so nothing is shown unless it fails.</td></tr>
        <tr><td><strong>Reports</strong></td><td>Adds a <strong>new</strong> column to the weekly summary and keeps the old one for one more release.</td></tr>
        <tr><td><strong>Prompts</strong></td><td>Fewer interruptions, because the two confirmation dialogs are combined into one.</td></tr>
        <tr><td><strong>Logs</strong></td><td>Kept for 30 days, then removed by the nightly cleanup task.</td></tr>
        <tr><td><strong>Updates</strong></td><td>Staged overnight and applied at the next restart, with a reminder the day before.</td></tr>
      </tbody>
    </table>
    <p>After the table, a short closing line.</p>
    <table>
      <tr><td><strong>Name</strong></td><td><strong>Value</strong></td></tr>
      <tr><td>alpha</td><td>1</td></tr>
    </table>
    """

    func testRenderSampleComment() throws {
        guard let dir = ProcessInfo.processInfo.environment["RENDER_OUTPUT_DIR"] else {
            throw XCTSkip("RENDER_OUTPUT_DIR not set")
        }
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let body = try XCTUnwrap(TdxRichBody.parse(Self.sample, webRoot: nil))
        let service = TdxService(config: FleetMateConfig())

        for width in [1000.0, 520.0] {
            for dark in [false, true] {
                let view = RichFeedBodyView(blocks: body.blocks, isReply: false, tdxBase: nil,
                                            allowExternal: false, service: service)
                    .padding(16)
                    .frame(width: width, alignment: .topLeading)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .fixedSize(horizontal: false, vertical: true)
                let host = NSHostingView(rootView: view)
                host.frame = NSRect(x: 0, y: 0, width: width, height: 2000)
                let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                for _ in 0..<6 {
                    host.layoutSubtreeIfNeeded()
                    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                }
                let height = ceil(host.fittingSize.height)
                host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                window.setContentSize(host.frame.size)
                for _ in 0..<4 {
                    host.layoutSubtreeIfNeeded()
                    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                }
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try png.write(to: folder.appendingPathComponent("comment-\(Int(width))-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
