import CoreGraphics
import Foundation
import XCTest
@testable import KoboCapture

private func page(_ shade: CGFloat) throws -> CGImage {
    let context = try XCTUnwrap(CGContext(
        data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 256,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
    ))
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
    context.setFillColor(gray: shade, alpha: 1)
    context.fill(CGRect(x: 48, y: 32, width: 48, height: 64))
    return try XCTUnwrap(context.makeImage())
}

// Each keypress starts a sequence of frames. Once exhausted, the display holds
// the last frame, as Kobo does after an animation or an ignored keypress.
@MainActor
private final class Reader {
    var current: CGImage
    var turns = 0
    var saved: [CGImage] = []
    var offsets: [Int] = []
    private let responses: [[CGImage]]
    private let library: CGImage?
    private var pending: ArraySlice<CGImage> = []

    init(start: CGImage, responses: [[CGImage]], library: CGImage? = nil) {
        current = start
        self.responses = responses
        self.library = library
    }

    func run(limit: Int = 10) async throws -> CaptureStop {
        try await CaptureSession.run(maxPages: limit, turnTimeout: 0.25,
                                     cadence: .milliseconds(2), capture: {
            if let frame = self.pending.popFirst() { self.current = frame }
            return self.current
        }, turn: {
            if self.turns < self.responses.count {
                self.pending = self.responses[self.turns][...]
            }
            self.turns += 1
        }, isLibrary: { image in
            image === self.library
        }, save: { image, offset in
            self.saved.append(image)
            self.offsets.append(offset)
        })
    }
}

final class CaptureSessionTests: XCTestCase {
    @MainActor func testNormalTurnStopsAtLimitBeforeAnotherKeypress() async throws {
        let first = try page(0), second = try page(0.7)
        let reader = Reader(start: first, responses: [[second]])
        let result = try await reader.run(limit: 2)
        XCTAssertEqual(result, .pageLimit)
        XCTAssertEqual(reader.turns, 1)
        XCTAssertEqual(reader.offsets, [0, 1])
        XCTAssertTrue(reader.saved.first === first)
        XCTAssertTrue(reader.saved.last === second)
    }

    @MainActor func testAnimationFramesAreNotSaved() async throws {
        let first = try page(0), middle = try page(0.35), last = try page(0.75)
        let reader = Reader(start: first, responses: [[first, middle, middle, last]])
        _ = try await reader.run(limit: 2)
        XCTAssertEqual(reader.saved.count, 2)
        XCTAssertTrue(reader.saved.last === last)
        XCTAssertEqual(reader.turns, 1)
    }

    @MainActor func testIgnoredKeypressRetriesAndSavesOnce() async throws {
        let first = try page(0), second = try page(0.7)
        let reader = Reader(start: first, responses: [[], [second]])
        let result = try await reader.run(limit: 2)
        XCTAssertEqual(result, .pageLimit)
        XCTAssertEqual(reader.turns, 2)
        XCTAssertEqual(reader.offsets, [0, 1])
        XCTAssertTrue(reader.saved.last === second)
    }

    @MainActor func testThreeUnchangedTurnsEndOnLastSavedPage() async throws {
        let reader = Reader(start: try page(0), responses: [])
        let result = try await reader.run()
        XCTAssertEqual(result, .endOfBook)
        XCTAssertEqual(reader.turns, 3)
        XCTAssertEqual(reader.saved.count, 1)
    }

    @MainActor func testLibraryAfterLastPageIsExcluded() async throws {
        let last = try page(0), library = try page(0.6)
        let reader = Reader(start: last, responses: [[library]], library: library)
        let result = try await reader.run()
        XCTAssertEqual(result, .endOfBook)
        XCTAssertEqual(reader.turns, 1)
        XCTAssertEqual(reader.saved.count, 1)
        XCTAssertTrue(reader.saved.first === last)
    }

    @MainActor func testStartingInLibraryFailsWithoutTurningOrSaving() async throws {
        let library = try page(0.6)
        let reader = Reader(start: library, responses: [], library: library)
        do {
            _ = try await reader.run()
            XCTFail("Starting capture in the library should fail")
        } catch {
            XCTAssertTrue(reader.saved.isEmpty)
            XCTAssertEqual(reader.turns, 0)
        }
    }

    func testOutputConflictsAtStartupAndDuringWritePreserveOriginal() throws {
        let manager = FileManager.default
        let output = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: output) }
        let writer = try ImageWriter(output: output, startIndex: 3)
        let destination = output.appendingPathComponent("0005.png")
        let original = Data("existing".utf8)
        try original.write(to: destination)
        XCTAssertThrowsError(try ImageWriter(output: output, startIndex: 3))
        let image = try page(0)
        XCTAssertThrowsError(try writer.save(image, index: 5))
        XCTAssertEqual(try Data(contentsOf: destination), original)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: output.path), ["0005.png"])
        let resumed = try ImageWriter(output: output, startIndex: 6)
        XCTAssertEqual(try resumed.save(image, index: 6).lastPathComponent, "0006.png")
    }
}
