import CoreGraphics
import Foundation

enum CaptureStop {
    case endOfBook
    case pageLimit
}

private struct Sample {
    let image: CGImage
    let thumbnail: Thumbnail
    let time: ContinuousClock.Instant

    func differs(from other: Sample) -> Bool {
        thumbnail.difference(from: other.thumbnail).mean > 4.0
    }
}

@MainActor
enum CaptureSession {
    static func run(
        maxPages: Int,
        turnTimeout: Double,
        cadence: Duration = .milliseconds(150),
        stabilityTimeout: Duration = .seconds(10),
        capture: () async throws -> CGImage,
        turn: () async throws -> Void,
        isLibrary: (CGImage) async throws -> Bool,
        save: (CGImage, Int) async throws -> Void
    ) async throws -> CaptureStop {
        let clock = ContinuousClock()
        var dimensions: (Int, Int)?

        func sample() async throws -> Sample {
            try Task.checkCancellation()
            let start = clock.now
            let image = try await capture()
            let size = (image.width, image.height)
            if let dimensions, size != dimensions {
                throw KoboFailure(4, "擷取期間視窗的圖片尺寸已改變，已停止。")
            }
            dimensions = size
            return try Sample(image: image, thumbnail: Thumbnail(image), time: start)
        }

        func stabilized(from initial: Sample) async throws -> Sample {
            let deadline = initial.time + stabilityTimeout
            var anchor = initial
            var latest = initial
            var count = 1
            while count < 3 {
                try await clock.sleep(until: min(latest.time + cadence, deadline))
                let previous = latest
                latest = try await sample()
                guard clock.now <= deadline else {
                    throw KoboFailure(1, "畫面未在穩定等待期限內連續三張相同，已停止。")
                }
                if latest.differs(from: previous) || (count > 1 && latest.differs(from: anchor)) {
                    anchor = latest
                    count = 1
                } else {
                    count += 1
                }
            }
            return latest
        }

        func nextPage(after current: Sample) async throws -> Sample? {
            for _ in 0..<3 {
                try Task.checkCancellation()
                try await turn()
                let keyTime = clock.now
                func remainingTime() -> Double {
                    let elapsed = (clock.now - keyTime).components
                    return turnTimeout - Double(elapsed.seconds) - Double(elapsed.attoseconds) / 1e18
                }
                while remainingTime() > 0 {
                    let frame = try await sample()
                    guard remainingTime() >= 0 else { break }
                    if frame.differs(from: current) {
                        let candidate = try await stabilized(from: frame)
                        if candidate.differs(from: current) { return candidate }
                        // A transient overlay can settle back on the original page.
                        // Continue observing until this key's deadline before retrying.
                    }
                    let remaining = remainingTime()
                    if remaining <= 0 { break }
                    // Limit Double-to-Duration conversion to a single sampling interval.
                    let interval = cadence.components
                    let intervalSeconds = Double(interval.seconds) + Double(interval.attoseconds) / 1e18
                    let delay = Duration.seconds(min(remaining, intervalSeconds))
                    try await clock.sleep(until: min(frame.time + cadence, clock.now + delay))
                }
            }
            return nil
        }

        var page = try await stabilized(from: sample())
        guard try await !isLibrary(page.image) else {
            throw KoboFailure(4, "目前顯示 Kobo 書庫，請開啟書籍並翻到起始頁後再執行。")
        }
        var saved = 0
        while true {
            try Task.checkCancellation()
            try await save(page.image, saved)
            saved += 1
            try Task.checkCancellation()
            if saved >= maxPages { return .pageLimit }
            guard let next = try await nextPage(after: page) else { return .endOfBook }
            if try await isLibrary(next.image) { return .endOfBook }
            page = next
        }
    }
}
