import ArgumentParser
import Foundation

enum Direction: String, ExpressibleByArgument { case left, right }

struct Options: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "kobo-capture",
        abstract: "階段 1：擷取 Kobo 翻頁前後的視窗並量測變化。")

    @Flag(help: "擷取兩張圖，中間送出一次方向鍵。") var probe = false
    @Option(help: "PNG 輸出資料夾。") var output: String
    @Option(help: "翻頁方向鍵。") var direction: Direction = .right
    @Option(help: "第一張圖的編號。") var startIndex = 1
    @Option(help: "上、右、下、左裁切像素。") var crop = "0,0,0,0"
    @Option(help: "等待畫面改變的秒數。") var turnTimeout: Double = 5
    @Option(help: "開始前的倒數秒數。") var countdown = 3

    var cropPixels: [Int] {
        crop.split(separator: ",", omittingEmptySubsequences: false).compactMap { Int($0) }
    }

    func validate() throws {
        guard probe else { throw ValidationError("請指定 --probe。") }
        guard !output.isEmpty, startIndex > 0, startIndex <= Int.max - 2,
              countdown >= 0, turnTimeout.isFinite, turnTimeout > 0,
              crop.components(separatedBy: ",").count == 4, cropPixels.count == 4,
              cropPixels.allSatisfy({ $0 >= 0 }) else {
            throw ValidationError("請檢查輸出路徑、編號、秒數與裁切參數。")
        }
    }
}

@main
struct CLI {
    @MainActor static func main() async {
        let options: Options
        do { options = try Options.parse() }
        catch {
            let code = Options.exitCode(for: error)
            if code == .success { Options.exit(withError: error) }
            fail(Options.fullMessage(for: error), 2)
        }
        let directory = URL(fileURLWithPath: options.output, isDirectory: true)
        let writer: ImageWriter
        do { writer = try ImageWriter(output: directory, startIndex: options.startIndex, crop: options.cropPixels) }
        catch { fail(error.localizedDescription, 2) }

        var saved = 0
        func summary() -> String {
            let last = saved == 0 ? "無" : String(format: "%04ld.png", options.startIndex + saved - 1)
            return "已儲存 \(saved) 張，最後檔名 \(last)，位置 \(directory.path)，接續編號 --start-index \(options.startIndex + saved)"
        }
        do {
            try Preflight.checkPermissions()
            let window = try await KoboWindow.find()
            let trial = try await window.capture()
            try CapturedFrame.validate(trial)
            do { try writer.validateCrop(for: trial) }
            catch { fail(error.localizedDescription, 2) }
            let wakeLock = try DisplayWakeLock()
            defer { withExtendedLifetime(wakeLock) {} }
            try await window.activate()
            for remaining in (0..<options.countdown).reversed() {
                print("倒數 \(remaining + 1)")
                try await Task.sleep(for: .seconds(1))
            }
            _ = try await ProbeMeasurement.run(turnTimeout: options.turnTimeout, capture: {
                try await window.capture()
            }, turn: {
                try await window.turn(left: options.direction == .left)
            }, save: { image, offset in
                try CapturedFrame.validate(image)
                let url = try writer.save(image, index: options.startIndex + offset)
                saved += 1
                print("已儲存 \(url.lastPathComponent)（累計 \(saved) 張）")
            })
            print("Probe 完成。\(summary())")
        } catch {
            fail("\(error.localizedDescription)\n\(summary())", (error as? KoboFailure)?.code ?? 1)
        }
    }

    static func fail(_ message: String, _ code: Int32) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        Foundation.exit(code)
    }
}
