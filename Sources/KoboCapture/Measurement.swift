import CoreGraphics
import Foundation

private enum MeasurementError: String, LocalizedError {
    case bitmap = "無法建立量測用的灰階縮圖。"
    case resized = "量測期間視窗的圖片尺寸改變，已停止。"
    case unstable = "畫面在 10 秒內未連續三張穩定，已停止。"
    case unchanged = "已儲存兩張探測圖，但在等待時間內未觀察到超過靜置差異的翻頁變化。"

    var errorDescription: String? { rawValue }
}

private struct Thumbnail {
    // 探測用的候選設定。實際採用的參數由實機量測決定。
    static let side = 256
    static let tile = 16
    let pixels: [UInt8]

    init(_ image: CGImage) throws {
        let side = Self.side
        var samples = [UInt8](repeating: 0, count: side * side)
        try samples.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { throw MeasurementError.bitmap }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        pixels = samples
    }

    func difference(from other: Thumbnail) -> (mean: Double, tile: Int) {
        let columns = Self.side / Self.tile
        var sums = [Int](repeating: 0, count: columns * columns)
        for y in 0..<Self.side {
            let row = y * Self.side
            let tileRow = y / Self.tile * columns
            for x in 0..<Self.side {
                sums[tileRow + x / Self.tile] += abs(Int(pixels[row + x]) - Int(other.pixels[row + x]))
            }
        }
        let strongest = sums.indices.max { sums[$0] < sums[$1] } ?? 0
        return (Double(sums[strongest]) / Double(Self.tile * Self.tile), strongest)
    }
}

@MainActor
enum ProbeMeasurement {
    static func run(
        turnTimeout: Double,
        capture: () async throws -> CGImage,
        turn: () async throws -> Void,
        save: (CGImage, Int) async throws -> Void
    ) async throws {
        let clock = ContinuousClock()
        let cadence = Duration.milliseconds(150)
        let firstImage = try await capture()
        let initial = try Thumbnail(firstImage)

        func sample() async throws -> (CGImage, Thumbnail) {
            let image = try await capture()
            guard image.width == firstImage.width, image.height == firstImage.height else {
                throw MeasurementError.resized
            }
            return (image, try Thumbnail(image))
        }

        var before = firstImage
        var baseline = initial
        var previous = initial
        var idlePeak = 0.0
        var idleTiles = Set<Int>()
        var steadyCount = 1
        let idleStart = clock.now
        var nextSample = idleStart + cadence
        while clock.now - idleStart < .seconds(3) || steadyCount < 3 {
            try await clock.sleep(until: nextSample)
            nextSample = clock.now + cadence
            let (image, frame) = try await sample()
            guard clock.now - idleStart <= .seconds(10) else { throw MeasurementError.unstable }
            let adjacent = frame.difference(from: previous)
            steadyCount = adjacent.mean == 0 ? steadyCount + 1 : 1
            let drift = frame.difference(from: initial)
            idlePeak = max(idlePeak, drift.mean, adjacent.mean)
            if adjacent.mean > 0 { idleTiles.insert(adjacent.tile) }
            previous = frame
            baseline = frame
            before = image
        }
        print("灰階縮圖 256×256，區塊 16×16，差異單位為區塊平均灰階差（0–255）。")
        let strongestTiles = idleTiles.sorted().map { "(\($0 % 16),\($0 / 16))" }.joined(separator: " ")
        print("靜置 \(clock.now - idleStart)，最大差異 \(idlePeak)，有變動時差異最大的區塊（左上為原點）：\(strongestTiles.isEmpty ? "無" : strongestTiles)")
        try await save(before, 0)
        try await turn()
        let keyTime = clock.now
        var firstChange: ContinuousClock.Instant?
        var steadySince = keyTime
        steadyCount = 0
        previous = baseline
        while true {
            let start = clock.now
            let (image, frame) = try await sample()
            let now = clock.now
            let pageDelta = frame.difference(from: baseline).mean
            let adjacent = frame.difference(from: previous).mean
            print(String(format: "按鍵後 %.3f 秒：相對原頁 %.4f，相對上一張 %.4f",
                         seconds(now - keyTime), pageDelta, adjacent))
            if pageDelta > idlePeak && firstChange == nil && seconds(now - keyTime) <= turnTimeout {
                firstChange = now
                steadyCount = 0
            }
            if adjacent > idlePeak || steadyCount == 0 {
                steadyCount = 1
                steadySince = now
            } else {
                steadyCount += 1
            }
            if let firstChange {
                guard now - firstChange <= .seconds(10) else { throw MeasurementError.unstable }
                if steadyCount >= 3 && pageDelta > idlePeak {
                    try await save(image, 1)
                    print(String(format: "首見變化 %.3f 秒，穩定序列首張 %.3f 秒，確認穩定 %.3f 秒（從按鍵送出後計時）。",
                                 seconds(firstChange - keyTime), seconds(steadySince - keyTime), seconds(now - keyTime)))
                    return
                }
                if steadyCount >= 3 && pageDelta <= idlePeak && seconds(now - keyTime) >= turnTimeout {
                    try await save(image, 1)
                    throw MeasurementError.unchanged
                }
            } else if seconds(now - keyTime) >= turnTimeout && steadyCount >= 3 {
                try await save(image, 1)
                throw MeasurementError.unchanged
            } else if seconds(now - keyTime) > turnTimeout + 10 {
                throw MeasurementError.unstable
            }
            previous = frame
            try await clock.sleep(until: start + cadence)
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
