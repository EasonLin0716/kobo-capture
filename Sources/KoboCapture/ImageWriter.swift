import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

private struct ImageWriterError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct ImageWriter {
    let output: URL
    private let crop: [Int]

    init(output: URL, startIndex: Int, crop: [Int] = [0, 0, 0, 0]) throws {
        guard startIndex > 0, startIndex < Int.max - 1,
              crop.count == 4, crop.allSatisfy({ $0 >= 0 }) else {
            throw ImageWriterError("起始編號必須為正數且可供兩張圖編號，裁切量須為上、右、下、左四個非負整數。")
        }
        self.output = output.standardizedFileURL
        self.crop = crop
        let fm = FileManager.default
        try fm.createDirectory(at: self.output, withIntermediateDirectories: true)
        // Check later indices too, including names larger than Int.max.
        let first = String(startIndex)
        for name in try fm.contentsOfDirectory(atPath: self.output.path) {
            guard name.lowercased().hasSuffix(".png") else { continue }
            let digits = name.dropLast(4).utf8
            guard !digits.isEmpty, digits.allSatisfy({ (48...57).contains($0) }) else { continue }
            let significant = String(decoding: digits.drop(while: { $0 == 48 }), as: UTF8.self)
            if significant.count > first.count ||
                (significant.count == first.count && significant >= first) {
                throw ImageWriterError("輸出資料夾已有 \(name)，請改用新的資料夾或較大的 --start-index。")
            }
        }
        let temporary = try makeTemporaryFile()
        try fm.removeItem(at: temporary)
    }

    func validateCrop(for image: CGImage) throws {
        guard crop[0] < image.height, crop[2] < image.height - crop[0],
              crop[3] < image.width, crop[1] < image.width - crop[3] else {
            throw ImageWriterError("裁切量超過影像大小 \(image.width) × \(image.height)。")
        }
    }

    private func makeTemporaryFile() throws -> URL {
        var path = Array(output.appendingPathComponent(".kobo-XXXXXX").path.utf8CString)
        let descriptor = mkstemp(&path)
        guard descriptor >= 0 else { throw posixError("無法在輸出資料夾建立暫存檔") }
        let url = URL(fileURLWithPath: String(cString: path))
        guard close(descriptor) == 0 else {
            let error = posixError("無法關閉暫存檔")
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return url
    }

    private func posixError(_ operation: String) -> ImageWriterError {
        ImageWriterError("\(operation)：\(String(cString: strerror(errno)))")
    }

    @discardableResult
    func save(_ image: CGImage, index: Int) throws -> URL {
        try validateCrop(for: image)
        let bounds = CGRect(x: crop[3], y: crop[0], width: image.width - crop[3] - crop[1],
                            height: image.height - crop[0] - crop[2])
        guard let cropped = image.cropping(to: bounds) else {
            throw ImageWriterError("無法裁切影像。")
        }
        let number = String(index)
        let name = String(repeating: "0", count: max(0, 4 - number.count)) + number + ".png"
        let final = output.appendingPathComponent(name)
        let temporary = try makeTemporaryFile()
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let destination = CGImageDestinationCreateWithURL(
            temporary as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else { throw ImageWriterError("無法建立 PNG。") }
        CGImageDestinationAddImage(destination, cropped, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ImageWriterError("無法寫入 PNG，請檢查磁碟空間。")
        }
        guard renamex_np(temporary.path, final.path, UInt32(RENAME_EXCL)) == 0 else {
            throw posixError("無法儲存 \(name)")
        }
        return final
    }
}
