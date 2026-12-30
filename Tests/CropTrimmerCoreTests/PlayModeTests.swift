import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import CropTrimmer
import CropTrimmerCore

/// A window that takes clicks without the test run stealing the owner's focus, and that stays off screen.
private final class ActiveWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// What is selected on the timeline is what plays: the original movie, every loop, or one loop.
final class PlayModeTests: XCTestCase {
    @MainActor
    private func waitUntil(_ condition: () -> Bool, timeout: Double = 10, _ what: String = "editor state") async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), "Timed out waiting for \(what)")
    }

    /// An editor on a 12-second movie holding one loop per range.
    @MainActor
    private func editor(_ ranges: [(Double, Double)]) async throws -> EditorModel {
        _ = NSApplication.shared
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: TestTools.ffmpeg))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CropTrimmer-modes-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Modes.mp4")
        let process = Process(); process.executableURL = URL(fileURLWithPath: TestTools.ffmpeg)
        process.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x120:rate=25", "-t", "12", "-c:v", "libx264", "-g", "25", "-pix_fmt", "yuv420p", url.path]
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        let model = EditorModel()
        model.open(url)
        try await waitUntil { !model.isBusy && model.player.currentItem?.status == .readyToPlay }
        for (start, end) in ranges {
            model.addLoop()
            var edit = try XCTUnwrap(model.loops.selected).settings; edit.start = start; edit.end = end
            XCTAssertNil(model.updateLoop(id: try XCTUnwrap(model.loops.selectedID), settings: edit))
        }
        return model
    }

    func testDuplicateAddBelowAndReorder() throws {
        var loops = MovieLoops(sourceDuration: 60, defaultLength: 5, colorIndex: 0)
        loops.add(length: 5)
        let first = loops.ranges[0].id, second = loops.ranges[1].id
        var edit = loops.ranges[0].settings; edit.speed = 0.5; edit.rotation = 90
        XCTAssertTrue(loops.update(id: first, settings: edit))

        XCTAssertTrue(loops.duplicate(first))
        let copy = try XCTUnwrap(loops.selected)
        XCTAssertEqual(loops.ranges.map(\.id), [first, copy.id, second], "The copy goes directly under its original")
        XCTAssertEqual(copy.settings, edit)
        XCTAssertNotEqual(copy.colorIndex, 0)

        XCTAssertTrue(loops.add(length: 5, below: first))
        let below = try XCTUnwrap(loops.selected)
        XCTAssertEqual(loops.ranges.map(\.id), [first, below.id, copy.id, second])
        XCTAssertEqual(below.start, 5, "It chains from the loop it was added under, not from the selected one")
        XCTAssertFalse(loops.add(length: 5, below: UUID()))

        XCTAssertTrue(loops.reorder(second, to: 0))
        XCTAssertEqual(loops.ranges.map(\.id), [second, first, below.id, copy.id])
        XCTAssertEqual(loops.selectedID, below.id, "Reordering leaves the selection alone")
        XCTAssertTrue(loops.reorder(second, to: 99))
        XCTAssertEqual(loops.ranges.last?.id, second)
        XCTAssertFalse(loops.reorder(second, to: 3), "Nothing moved")
        XCTAssertFalse(loops.reorder(UUID(), to: 0))
    }

    @MainActor
    func testSelectionChoosesWhatPlays() async throws {
        let model = try await editor([(1, 2), (4, 5), (8, 9)])
        defer { model.shutdown() }
        let ids = model.loops.ranges.map(\.id)
        XCTAssertEqual(model.playbackMode, .clip, "Adding a loop is working on that loop")
        model.setSpeed(0.5)

        model.clickLoop(ids[1], on: .lane, at: 100)
        XCTAssertEqual(model.playbackMode, .clip)
        XCTAssertEqual(ids.map(model.isHighlighted), [false, true, false])
        XCTAssertEqual(model.position, 4)
        XCTAssertFalse(model.isPlaying, "Selecting does not start playback")

        model.clickLoop(ids[1], on: .lane, at: 100.1)
        XCTAssertEqual(model.playbackMode, .sequence)
        XCTAssertEqual(ids.map(model.isHighlighted), [true, true, true])
        XCTAssertEqual(model.position, 1, "The sequence starts at its first loop")
        XCTAssertFalse(model.isPlaying)

        // Two quick clicks on different loops are two single clicks.
        model.clickLoop(ids[0], on: .lane, at: 200); model.clickLoop(ids[2], on: .lane, at: 200.1)
        XCTAssertEqual(model.playbackMode, .clip)
        // So are two on different controls of one loop.
        model.clickLoop(ids[2], on: .number, at: 300); model.clickLoop(ids[2], on: .queueTitle, at: 300.1)
        XCTAssertEqual(model.playbackMode, .clip, "Neither control was double-clicked")
        // And two with the original selected in between.
        model.clickLoop(ids[2], on: .number, at: 400); model.selectOriginal(); model.clickLoop(ids[2], on: .number, at: 400.2)
        XCTAssertEqual(model.playbackMode, .clip, "The original was selected between the clicks")
        XCTAssertEqual(model.speed, 0.5)

        model.settings.rotation = 90
        model.scrub(to: 6); model.endScrub()
        XCTAssertEqual(model.playbackMode, .original)
        XCTAssertEqual(ids.map(model.isHighlighted), [false, false, false])
        XCTAssertEqual(model.speed, 1, "The original ignores the loop's speed")
        XCTAssertEqual(model.viewedSettings.rotation, 0, "and its rotation")
        XCTAssertFalse(model.canRemoveSelectedLoop)
        // I still reaches the loop that was being worked on, and goes back to it.
        model.scrub(to: 8.5); model.endScrub(); model.setStart()
        XCTAssertEqual(model.loops.ranges[2].start, 8.5)
        XCTAssertEqual(model.playbackMode, .clip)
        XCTAssertEqual(model.viewedSettings.rotation, 90)
    }

    @MainActor
    func testScrubKeepsPlayingAndAnOpenCrop() async throws {
        let model = try await editor([(1, 3)])
        defer { model.shutdown() }
        model.togglePlayback()
        try await waitUntil { model.isPlaying }
        model.scrub(to: 5)
        XCTAssertFalse(model.isPlaying, "Held still while the mouse is down")
        model.scrub(to: 6); model.endScrub()
        try await waitUntil({ model.isPlaying && model.position > 6.1 }, "playback past the loop's B")
        XCTAssertEqual(model.playbackMode, .original)

        model.beginCrop()
        XCTAssertEqual(model.playbackMode, .clip)
        model.scrub(to: 2); model.endScrub()
        XCTAssertTrue(model.cropAdjusting)
        XCTAssertEqual(model.playbackMode, .clip)
        // Asking for the original by name does leave the crop.
        model.selectOriginal()
        XCTAssertFalse(model.cropAdjusting)
        XCTAssertEqual(model.playbackMode, .original)
        XCTAssertEqual(model.position, 2, accuracy: 0.05)
    }

    /// Queue order is play order, and the movie's last moments can now sit first in it.
    @MainActor
    func testSequencePlaysOnceInQueueOrderThenRestartsFromTheTop() async throws {
        let model = try await editor([(1, 1.5), (4, 4.5), (11.4, 12)])
        defer { model.shutdown() }
        let ids = model.loops.ranges.map(\.id)
        model.reorderLoop(ids[2], to: 0)
        let order = [ids[2], ids[0], ids[1]]
        model.repeats = false
        var visited: [UUID] = []
        let watch = model.$loops.sink { if let id = $0.selectedID, visited.last != id { visited.append(id) } }
        defer { watch.cancel() }
        model.selectAllLoops()
        visited = [try XCTUnwrap(model.loops.selectedID)]
        model.togglePlayback()
        try await waitUntil({ !model.isPlaying && model.loops.selectedID == order[2] && model.position >= 4.49 }, "the end of the sequence")
        XCTAssertEqual(visited, order)
        XCTAssertEqual(model.position, 4.5, accuracy: 0.05)
        model.togglePlayback()
        XCTAssertEqual(model.loops.selectedID, order[0], "Play after the end starts over")
        XCTAssertEqual(model.position, 11.4, accuracy: 0.05)
        model.pause()
    }

    /// A loop ending where the movie does is reported twice, by its B and by the end of the item.
    @MainActor
    func testALoopEndingWithTheMovieAdvancesTheSequenceOnce() async throws {
        let model = try await editor([(11, 12), (1, 1.5), (4, 4.5)])
        defer { model.shutdown() }
        let ids = model.loops.ranges.map(\.id)
        model.repeats = false
        model.selectAllLoops()
        model.togglePlayback()
        try await waitUntil({ model.isPlaying && model.position > 11.1 }, "the first loop to play")
        let item = try XCTUnwrap(model.player.currentItem)
        for _ in 0..<2 { NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item) }
        XCTAssertEqual(model.loops.selectedID, ids[1], "The second report must not skip a loop")
        try await waitUntil({ !model.isPlaying && model.loops.selectedID == ids[2] && model.position >= 4.49 }, "the rest of the sequence")
    }

    @MainActor
    func testAutoAdjustCorrectsTheLoopItSitsOn() async throws {
        let model = try await editor([(1, 2), (4, 5)])
        defer { model.shutdown() }
        let ids = model.loops.ranges.map(\.id)
        model.suggestAutomaticColorCorrection(for: ids[0])
        XCTAssertEqual(model.autoColorLoopID, ids[0])
        model.reorderLoop(ids[0], to: 1)
        try await waitUntil({ !model.isSuggestingColor }, "the correction")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.loops.ranges.map(\.id), [ids[1], ids[0]])
        XCTAssertTrue(model.status.hasPrefix("Loop 2:"), "It moved while it was being analyzed: \(model.status)")
        XCTAssertNotNil(model.loops.ranges[1].settings.color.baseLUT)
        XCTAssertNil(model.loops.ranges[0].settings.color.baseLUT, "The selected loop is not the one that was asked for")
        XCTAssertEqual(model.loops.selectedID, ids[1])
        XCTAssertNil(model.autoColorLoopID)
    }

    /// Real mouse events through the real window: click, double-click, scrub, and the reorder grip.
    @MainActor
    func testTimelineMouseGestures() async throws {
        let model = try await editor([(1, 3), (4, 6), (8, 10)])
        defer { model.shutdown() }
        let ids = model.loops.ranges.map(\.id)
        let size = CGSize(width: 1160, height: 820)
        let window = ActiveWindow(contentRect: CGRect(origin: CGPoint(x: -4000, y: -4000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = FirstMouseHostingView(rootView: EditorView(model: model).frame(width: size.width, height: size.height))
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(400))

        func send(_ type: NSEvent.EventType, _ point: CGPoint) async throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: point.x, y: size.height - point.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(30))
        }
        func click(_ point: CGPoint) async throws { try await send(.leftMouseDown, point); try await send(.leftMouseUp, point) }

        // Up from the bottom: status bar 33, padding 16, label row 15, gap 10, strip 62, gap 4, lanes 24 apart.
        let stripMiddle = size.height - 33 - 16 - 15 - 10 - 31
        func lane(_ index: Int) -> CGFloat { stripMiddle - 31 - 4 - 10 - CGFloat(2 - index) * 24 }
        let trackLeft: CGFloat = 16 + 92 + 10, trackWidth = size.width - 303 - 16 - trackLeft
        func x(_ seconds: Double) -> CGFloat { trackLeft + trackWidth * seconds / 12 }

        try await click(CGPoint(x: x(5), y: lane(1)))
        XCTAssertEqual(model.playbackMode, .clip); XCTAssertEqual(model.loops.selectedID, ids[1])
        try await click(CGPoint(x: x(5), y: lane(1)))
        XCTAssertEqual(model.playbackMode, .sequence, "Double-click selects them all")
        XCTAssertEqual(model.loops.selectedID, ids[0])
        try await click(CGPoint(x: x(7), y: stripMiddle))
        XCTAssertEqual(model.playbackMode, .original)
        XCTAssertEqual(model.position, 7, accuracy: 0.05)

        // The third lane's grip, dragged up past the first.
        let grip = CGPoint(x: 16 + 12, y: lane(2))
        try await send(.leftMouseDown, grip)
        for step in 1...8 { try await send(.leftMouseDragged, CGPoint(x: grip.x, y: grip.y - CGFloat(step) * 6)) }
        try await send(.leftMouseUp, CGPoint(x: grip.x, y: grip.y - 48))
        XCTAssertEqual(model.loops.ranges.map(\.id), [ids[2], ids[0], ids[1]])
        XCTAssertEqual(model.playbackMode, .original, "Reordering does not change what plays")

        // Its three buttons: duplicate, add below, delete.
        try await click(CGPoint(x: 16 + 36, y: lane(0)))
        XCTAssertEqual(model.loops.ranges.count, 4)
        XCTAssertEqual(model.loops.ranges[1].settings, model.loops.ranges[0].settings)
    }

    /// Not a test of behaviour: writes the editor in each play mode into the folder RENDER_MODES names,
    /// from RENDER_MOVIE. A window snapshot, unlike ImageRenderer, draws real symbols and controls; the
    /// player's picture is the one thing it leaves black.
    @MainActor
    func testRenderPlayModes() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let folder = environment["RENDER_MODES"], let movie = environment["RENDER_MOVIE"] else { throw XCTSkip("RENDER_MODES or RENDER_MOVIE not set") }
        _ = NSApplication.shared
        let model = EditorModel()
        defer { model.shutdown() }
        model.open(URL(fileURLWithPath: movie))
        try await waitUntil({ !model.isBusy && model.thumbnails.count == 12 }, timeout: 40, "the movie and its filmstrip")
        let length = try XCTUnwrap(model.source).duration
        for (range, color) in [((0.0, 0.10), 2), ((0.2, 0.42), 8), ((0.2, 0.26), 34), ((0.90, 0.96), 4)] {
            model.addLoop()
            let id = try XCTUnwrap(model.loops.selectedID)
            var edit = model.settings; edit.start = range.0 * length; edit.end = range.1 * length
            XCTAssertNil(model.updateLoop(id: id, settings: edit)); model.setLoopColor(id, to: color)
        }
        let size = CGSize(width: 1280, height: 860)
        let window = ActiveWindow(contentRect: CGRect(origin: CGPoint(x: -4000, y: -4000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = FirstMouseHostingView(rootView: EditorView(model: model).frame(width: size.width, height: size.height))
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        func shoot(_ name: String) async throws {
            try await Task.sleep(for: .milliseconds(900))
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        model.scrub(to: length * 0.6); model.endScrub(); try await shoot("original")
        model.selectAllLoops(); try await shoot("sequence")
        model.selectLoop(model.loops.ranges[1].id); try await shoot("clip")
    }
}
