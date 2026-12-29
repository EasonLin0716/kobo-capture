import CoreGraphics

/// Identifies the library toolbar above the book covers. The reading view also has
/// a red active-tab underline, but its toolbar has no filter and sort fields.
enum LibraryDetector {
    static func isLibrary(_ image: CGImage) throws -> Bool {
        let width = image.width
        let height = min(256, image.height)
        guard let top = image.cropping(to: CGRect(x: 0, y: 0, width: width, height: height)),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = context.data else {
            throw KoboFailure(4, "無法檢查 Kobo 導覽列，請確認視窗大小後再試。")
        }
        context.draw(top, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt8.self)

        // Use the first tab underline as an anchor, so page artwork further
        // down the window cannot match. Its thickness scales with display DPI.
        var underline: (row: Int, column: Int)?
        for row in 0..<min(160, height) {
            let colors = pixels.advanced(by: row * width * 4)
            func isRed(_ x: Int) -> Bool {
                let red = Int(colors[4 * x])
                return red > 150 && red - Int(colors[4 * x + 1]) > 80 &&
                    red - Int(colors[4 * x + 2]) > 80
            }
            if let anchor = underline {
                if isRed(anchor.column) { continue }
                let thickness = row - anchor.row
                guard (2...12).contains(thickness) else { return false }
                let searchEnd = min(height, row + 5 * thickness)
                for y in row..<searchEnd {
                    let edges = fieldEdges(pixels, width: width, row: y, scale: thickness)
                    guard edges.count >= 2 else { continue }
                    // The two equal-width dropdown fields and adjacent search
                    // field have aligned top and bottom borders.
                    let bottomStart = min(height, y + 3 * thickness)
                    let bottomEnd = min(height, y + 8 * thickness)
                    for bottom in bottomStart..<bottomEnd {
                        let lower = fieldEdges(pixels, width: width, row: bottom, scale: thickness)
                        if lower.count >= 2, max(edges.count, lower.count) >= 3,
                           zip(edges.prefix(2), lower.prefix(2)).allSatisfy({ top, bottom in
                               abs(top.lowerBound - bottom.lowerBound) <= thickness &&
                                   abs(top.upperBound - bottom.upperBound) <= thickness
                           }) {
                            return true
                        }
                    }
                }
                return false
            }
            var run = 0
            for x in 0..<width {
                run = isRed(x) ? run + 1 : 0
                if run >= 16 {
                    underline = (row, x - run / 2)
                    break
                }
            }
        }
        return false
    }

    private static func fieldEdges(_ pixels: UnsafePointer<UInt8>, width: Int, row: Int,
                                   scale: Int) -> [Range<Int>] {
        let values = pixels.advanced(by: row * width * 4)
        var fields = [Range<Int>]()
        var start = 0
        for x in 0...width {
            if x < width {
                let index = x * 4
                let red = Int(values[index])
                if red < 220 && abs(red - Int(values[index + 1])) < 18 &&
                    abs(red - Int(values[index + 2])) < 18 { continue }
            }
            if (10 * scale...80 * scale).contains(x - start) {
                fields.append(start..<x)
            }
            start = x + 1
        }
        guard fields.count >= 2, abs(fields[0].count - fields[1].count) <= scale,
              fields[1].lowerBound - fields[0].upperBound <= 6 * scale else { return [] }
        if fields.count > 2 && fields[2].lowerBound - fields[1].upperBound > 12 * scale {
            return Array(fields.prefix(2))
        }
        return fields
    }
}
