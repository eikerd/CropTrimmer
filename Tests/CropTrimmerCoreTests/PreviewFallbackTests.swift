import AppKit
import AVFoundation
import XCTest
@testable import CropTrimmer
import CropTrimmerCore

/// Movies macOS cannot play open through a temporary stand-in, and still export from the original.
final class PreviewFallbackTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: TestTools.ffmpeg))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("CropTrimmer-fallback-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDown() { if let directory { try? FileManager.default.removeItem(at: directory) } }

    private func fixture(_ name: String, _ codec: [String], size: String = "160x120", seconds: Int = 6) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let process = Process(); process.executableURL = URL(fileURLWithPath: TestTools.ffmpeg)
        process.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=\(size):rate=25", "-f", "lavfi", "-i", "sine=frequency=440",
                             "-t", String(seconds), "-pix_fmt", "yuv420p"] + codec + [url.path]
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return url
    }

    @MainActor private func waitUntil(_ timeout: Double = 60, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), "Timed out waiting for editor state")
    }

    @MainActor private func viewedFile(_ model: EditorModel) throws -> URL {
        try XCTUnwrap(model.player.currentItem?.asset as? AVURLAsset).url
    }

    @MainActor
    func testUnplayableMovieOpensThroughAPreviewAndExportsFromTheOriginal() async throws {
        _ = NSApplication.shared
        let url = try fixture("Clip.wmv", ["-c:v", "wmv2", "-c:a", "wmav2"])
        let native = await NativeTimeline.isPlayable(url)
        XCTAssertFalse(native, "the fixture must be one macOS refuses")
        let before = try Data(contentsOf: url)
        let model = EditorModel()
        defer { model.shutdown() }
        model.open(url)
        try await waitUntil { !model.isBusy }
        let source = try XCTUnwrap(model.source, model.errorMessage ?? "open failed")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(source.url, url)
        XCTAssertEqual(source.videoCodec, "wmv2")
        let preview = try viewedFile(model)
        XCTAssertNotEqual(preview, url)
        let length = try await AVURLAsset(url: preview).load(.duration).seconds
        XCTAssertEqual(length, source.duration, accuracy: 0.15)
        try await waitUntil { model.player.currentItem?.status == .readyToPlay }
        try await waitUntil { model.thumbnails.count == 12 }

        // Renaming reloads the movie, but must not convert it a second time.
        XCTAssertTrue(model.renameSource(to: "Renamed"))
        try await waitUntil { !model.isBusy }
        XCTAssertEqual(try viewedFile(model), preview)

        model.addLoop(); model.settings.start = 1; model.settings.end = 3
        try await waitUntil { model.loops.selectedID.map { model.queuePlans[$0] != nil } ?? false }
        model.export()
        try await waitUntil { !model.isBusy }
        XCTAssertNil(model.errorMessage)
        let result = try XCTUnwrap(model.results.first)
        XCTAssertEqual(result.duration, 2, accuracy: 0.1)
        XCTAssertEqual(result.url.deletingLastPathComponent().path, directory.path)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("Renamed.wmv")), before, "the original is untouched")

        // The preview outlives a switch while an export still compares against it, and goes on quit.
        model.showReview = false
        model.open(try fixture("Other.mp4", ["-c:v", "libx264", "-c:a", "aac"]))
        try await waitUntil { !model.isBusy && model.source?.videoCodec == "h264" }
        XCTAssertEqual(try viewedFile(model).lastPathComponent, "Other.mp4", "a playable movie is viewed directly")
        XCTAssertTrue(FileManager.default.fileExists(atPath: preview.path))

        // Going back to the exported movie reuses its preview and drops the unexported one's.
        model.open(try fixture("Third.avi", ["-c:v", "mpeg4", "-c:a", "mp3"], seconds: 2))
        try await waitUntil { !model.isBusy }
        let third = try viewedFile(model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: third.path))
        model.open(directory.appendingPathComponent("Renamed.wmv"))
        try await waitUntil { !model.isBusy }
        XCTAssertEqual(try viewedFile(model), preview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: third.path))
        model.shutdown()
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.deletingLastPathComponent().path))
    }

    @MainActor
    func testAnUnneededPreviewIsDeletedWhenAnotherMovieOpens() async throws {
        _ = NSApplication.shared
        let model = EditorModel()
        defer { model.shutdown() }
        model.open(try fixture("One.avi", ["-c:v", "mpeg4", "-c:a", "mp3"], seconds: 2))
        try await waitUntil { !model.isBusy }
        let preview = try viewedFile(model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: preview.path))
        model.open(try fixture("Two.mp4", ["-c:v", "libx264", "-c:a", "aac"], seconds: 2))
        try await waitUntil { !model.isBusy }
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.path))
    }

    @MainActor
    func testCancellingAReopenDeletesThePreviewNothingUses() async throws {
        _ = NSApplication.shared
        let url = try fixture("One.avi", ["-c:v", "mpeg4", "-c:a", "mp3"], seconds: 2)
        let model = EditorModel()
        defer { model.shutdown() }
        model.open(url)
        try await waitUntil { !model.isBusy }
        let preview = try viewedFile(model)
        model.open(url); model.cancel()
        try await waitUntil { !model.isBusy }
        XCTAssertNil(model.source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.path))
    }

    @MainActor
    func testOriginalDetailsDescribeTheOriginalNotItsPreview() async throws {
        _ = NSApplication.shared
        let url = try fixture("Odd.avi", ["-c:v", "ffv1", "-vf", "format=yuv444p,scale=161:121", "-pix_fmt", "yuv444p"], seconds: 1)
        let model = EditorModel()
        defer { model.shutdown() }
        model.open(url)
        try await waitUntil { !model.isBusy }
        XCTAssertNotEqual(try viewedFile(model), url)
        let details = try await model.originalDetails(for: url)
        XCTAssertTrue(details.contains("161 × 121"), details)
    }

    /// Matroska reports where its content ends, not how long it is: 5 s for a 4 s picture starting at 1 s.
    @MainActor
    func testALateStartingMatroskaEndsWithItsPicture() async throws {
        _ = NSApplication.shared
        let url = try fixture("Late.mkv", ["-c:v", "libx264", "-c:a", "aac", "-output_ts_offset", "1"], seconds: 4)
        let model = EditorModel()
        defer { model.shutdown() }
        model.open(url)
        try await waitUntil { !model.isBusy }
        let source = try XCTUnwrap(model.source, model.errorMessage ?? "open failed")
        XCTAssertEqual(source.duration, 4, accuracy: 0.05)
        let details = try await model.originalDetails(for: url)
        XCTAssertTrue(details.hasPrefix(timeLabel(source.duration)), "The Exports sheet and the editor give one length: \(details)")
        model.addLoop(); model.resetRange()
        try await waitUntil { model.loops.selectedID.map { model.queuePlans[$0] != nil } ?? false }
        model.export()
        try await waitUntil { !model.isBusy }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try XCTUnwrap(model.results.first).duration, 4, accuracy: 0.1)
    }

    func testAPreviewThatWouldOutgrowItsLimitIsRefusedAndRemoved() async throws {
        let engine = MediaEngine()
        let source = try await engine.inspect(fixture("Big.avi", ["-c:v", "mpeg4", "-c:a", "mp3"], seconds: 6))
        let folder = directory.appendingPathComponent("previews")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            _ = try await engine.makePreview(of: source, in: folder, sizeLimit: 50_000) { _, _ in }
            XCTFail("a cut-short preview must not be accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("disk space"), error.localizedDescription) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testOnlyPreviewsOfDeadProcessesAreReclaimed() throws {
        let finished = Process(); finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try finished.run(); finished.waitUntilExit()
        let id = UUID().uuidString
        let names = ["CropTrimmer-preview-\(finished.processIdentifier)-\(id)", "CropTrimmer-preview-\(getpid())-\(id)", "CropTrimmer-preview-notes"]
        for name in names { try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true) }
        EditorModel.removeAbandonedPreviews(in: directory)
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)), Set(names.dropFirst()))
    }

    func testAFailedPreviewSaysWhy() async throws {
        let engine = MediaEngine()
        let source = try await engine.inspect(fixture("One.avi", ["-c:v", "mpeg4", "-c:a", "mp3"], seconds: 1))
        do {
            _ = try await engine.makePreview(of: source, in: directory.appendingPathComponent("missing")) { _, _ in }
            XCTFail("a preview cannot be written into a missing folder")
        } catch { XCTAssertTrue(error.localizedDescription.contains("No such file or directory"), error.localizedDescription) }
    }

    @MainActor
    func testCancellingAConversionLeavesNothingOpenAndNoError() async throws {
        _ = NSApplication.shared
        let url = try fixture("Long.avi", ["-c:v", "mpeg4", "-c:a", "mp3"], size: "1280x720", seconds: 240)
        let model = EditorModel()
        defer { model.shutdown() }
        model.open(url)
        try await waitUntil { model.status.contains("Preparing a preview") }
        model.cancel()
        try await waitUntil { !model.isBusy }
        XCTAssertNil(model.source)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.status, "Opening cancelled")
    }

    /// H.264 in a container macOS does not read keeps its picture bit for bit; only the package changes.
    func testForeignContainerIsRepackagedAndOddSizesStillConvert() async throws {
        let engine = MediaEngine()
        let packaged = try await engine.inspect(fixture("Packed.mkv", ["-c:v", "libx264", "-bf", "2", "-c:a", "ac3"], seconds: 2))
        let copy = try await engine.inspect(engine.makePreview(of: packaged, in: directory) { _, _ in })
        XCTAssertEqual(copy.duration, packaged.duration, accuracy: 0.1)
        XCTAssertEqual(try videoHash(copy.url), try videoHash(packaged.url))

        let odd = try await engine.inspect(fixture("Odd.avi", ["-c:v", "ffv1", "-vf", "format=yuv444p,scale=161:121", "-pix_fmt", "yuv444p"], size: "161x121", seconds: 1))
        let even = try await engine.inspect(engine.makePreview(of: odd, in: directory) { _, _ in })
        XCTAssertEqual([even.width, even.height], [162, 122])
    }

    private func videoHash(_ url: URL) throws -> String {
        let process = Process(), pipe = Pipe(); process.executableURL = URL(fileURLWithPath: TestTools.ffmpeg)
        process.arguments = ["-v", "error", "-i", url.path, "-map", "0:v:0", "-fps_mode", "passthrough", "-f", "md5", "-"]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
