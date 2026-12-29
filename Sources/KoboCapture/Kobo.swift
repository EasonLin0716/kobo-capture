import AppKit
import ApplicationServices
import IOKit.pwr_mgt
import ScreenCaptureKit

struct KoboFailure: LocalizedError {
    let code: Int32
    let errorDescription: String?

    init(_ code: Int32, _ message: String) {
        self.code = code
        self.errorDescription = message
    }
}

enum Preflight {
    static func checkPermissions() throws {
        var missing: [String] = []
        if !CGPreflightScreenCaptureAccess() {
            missing.append("螢幕錄製（螢幕與系統音訊錄製）")
        }
        if !AXIsProcessTrusted() {
            missing.append("輔助使用")
        }
        if !missing.isEmpty {
            throw KoboFailure(3, "請至「系統設定 → 隱私權與安全性」，在" +
                missing.joined(separator: "、") +
                "中允許執行此工具的終端機或宿主程式，重新開啟該程式後再執行。")
        }
    }
}

final class DisplayWakeLock {
    private var identifier = IOPMAssertionID(0)

    init() throws {
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Kobo 視窗擷取" as CFString,
            &identifier
        )
        guard result == kIOReturnSuccess else {
            throw KoboFailure(1, "無法防止螢幕休眠（IOKit \(result)）。")
        }
    }

    deinit {
        IOPMAssertionRelease(identifier)
    }
}

@MainActor protocol Capturer {
    func capture() async throws -> CGImage
}

@MainActor protocol PageTurner {
    func turn(left: Bool) async throws
}

@MainActor final class KoboWindow: Capturer, PageTurner {
    private let app: NSRunningApplication
    private let windowID: CGWindowID
    private let windowSize: CGSize
    private let filter: SCContentFilter
    private let configuration: SCStreamConfiguration

    static func find() async throws -> KoboWindow {
        // A command-line executable does not enter NSApplicationMain. Initialize
        // AppKit before ScreenCaptureKit requests the window's display geometry.
        guard CGSessionCopyCurrentDictionary() != nil else {
            throw KoboFailure(4, "無法連線到 macOS 圖形工作階段。請在已登入桌面的 Terminal 執行。")
        }
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else {
            throw KoboFailure(4, "找不到可用的顯示器。請確認桌面可見後再執行。")
        }
        let bundleID = "com.kobo.desktop.Kobo"
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard !apps.isEmpty else {
            throw KoboFailure(4, "請先啟動 Kobo 桌面版並開啟要測試的書。")
        }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch {
            try Preflight.checkPermissions()
            throw KoboFailure(4, "無法列出可擷取的視窗：\(error.localizedDescription)")
        }
        let candidates = content.windows.filter {
            $0.owningApplication?.bundleIdentifier == bundleID && $0.isOnScreen &&
                $0.windowLayer == 0 && !$0.frame.isEmpty
        }
        guard let window = candidates.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }), let app = apps.first(where: { $0.processIdentifier == window.owningApplication?.processID }) else {
            throw KoboFailure(4, "找不到可見的 Kobo 視窗，請取消最小化並顯示閱讀視窗。")
        }
        return KoboWindow(app: app, window: window)
    }

    private init(app: NSRunningApplication, window: SCWindow) {
        self.app = app
        windowID = window.windowID
        windowSize = window.frame.size
        filter = SCContentFilter(desktopIndependentWindow: window)
        configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = Int((filter.contentRect.width * scale).rounded())
        configuration.height = Int((filter.contentRect.height * scale).rounded())
        configuration.captureResolution = .best
        configuration.ignoreShadowsSingleWindow = true
        configuration.ignoreGlobalClipSingleWindow = true
        configuration.showsCursor = false
    }

    private func checkWindow() throws {
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]]
        guard !app.isTerminated, let row = info?.first,
              row[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = row[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else {
            throw KoboFailure(4, "Kobo 視窗已關閉或不可見。請顯示閱讀視窗後重新執行。")
        }
        guard rect.size == windowSize else {
            throw KoboFailure(4, "Kobo 視窗大小已改變。請在固定大小後重新執行。")
        }
    }

    func activate() async throws {
        try checkWindow()
        if app.isActive { return }
        guard app.activate(options: []) else {
            throw KoboFailure(4, "無法將 Kobo 切到前景。請先切到閱讀視窗。")
        }
        for _ in 0..<30 {
            if app.isActive { return }
            try await Task.sleep(for: .milliseconds(100))
            try checkWindow()
        }
        throw KoboFailure(4, "Kobo 未成為前景程式。請先切到閱讀視窗。")
    }

    func capture() async throws -> CGImage {
        try checkWindow()
        do {
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: configuration
            )
            try checkWindow()
            return image
        } catch let failure as KoboFailure {
            throw failure
        } catch {
            try Preflight.checkPermissions()
            throw KoboFailure(4, "無法擷取 Kobo 視窗：\(error.localizedDescription)")
        }
    }

    func turn(left: Bool) async throws {
        try checkWindow()
        if !app.isActive {
            print("翻頁已暫停，請切回 Kobo。")
        }
        while !app.isActive {
            try await Task.sleep(for: .milliseconds(150))
            try checkWindow()
        }
        let key = CGKeyCode(left ? 123 : 124)
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
            throw KoboFailure(1, "無法建立方向鍵事件。")
        }
        down.flags = []
        up.flags = []
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
    }
}

enum CapturedFrame {
    static func validate(_ image: CGImage) throws {
        let width = image.width
        let height = image.height
        guard let context = CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            let data = context.data else {
            throw KoboFailure(4, "無法檢查擷取畫面的像素。")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var hasLight = false
        var hasInk = false
        for i in stride(from: 0, to: width * height * 4, by: 4) {
            let alpha = bytes[i + 3]
            guard alpha > 0 else { continue }
            hasLight = hasLight || max(bytes[i], bytes[i + 1], bytes[i + 2]) > 0
            hasInk = hasInk || min(bytes[i], bytes[i + 1], bytes[i + 2]) < alpha
            if hasLight && hasInk { return }
        }
        throw KoboFailure(4, "擷取結果為全黑、全透明或全白。請檢查螢幕錄製權限及 Kobo 閱讀視窗。")
    }
}
