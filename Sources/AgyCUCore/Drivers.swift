import ApplicationServices
import Foundation

/// Composable driver plugin interface (inspired by `deepseek-ai/dsh` Cordis plugin runtime).
public protocol CUDriver: Sendable {
    var driverId: String { get }
    var kind: String { get }
    var capabilities: [String] { get }
    func isAvailable() -> Bool
    func describe() -> [String: Any]
}

extension CUDriver {
    public func describe() -> [String: Any] {
        [
            "id": driverId,
            "kind": kind,
            "available": isAvailable(),
            "capabilities": capabilities
        ]
    }
}

/// Native macOS Accessibility + ScreenCaptureKit + HID driver.
public struct NativeAXDriver: CUDriver {
    public let driverId = "native_ax"
    public let kind = "desktop"
    public let capabilities = ["ax_tree", "ax_diff", "menus", "sck_capture", "warm_stream", "ocr", "hid_watchdog"]

    public init() {}

    public func isAvailable() -> Bool {
        AXIsProcessTrusted()
    }
}

/// In-process compiled OSAKit Apple Events driver for Google Chrome.
public struct ChromeAppleEventDriver: CUDriver {
    public let driverId = "chrome_apple_events"
    public let kind = "browser"
    public let capabilities = ["tabs", "new_tab", "new_window", "navigate", "extract_page", "dom_snapshot", "eval", "upload_file"]

    private let osaCache: OSAScriptCache

    public init(osaCache: OSAScriptCache = OSAScriptCache()) {
        self.osaCache = osaCache
    }

    public func isAvailable() -> Bool {
        (ProcessInfo.processInfo.environment["AGY_CU_OSA_MODE"] ?? "inproc").lowercased() != "subprocess"
    }

    public func describe() -> [String: Any] {
        [
            "id": driverId,
            "kind": kind,
            "available": true,
            "mode": isAvailable() ? "inproc_osakit" : "subprocess_osascript",
            "cached_scripts": osaCache.cachedCount,
            "capabilities": capabilities
        ]
    }
}

/// Persistent loopback CDP WebSocket driver for Google Chrome.
public struct ChromeCDPDriver: CUDriver {
    public let driverId = "chrome_cdp"
    public let kind = "browser"
    public let capabilities = ["ws_eval", "dom_set_file_input_files", "console_errors", "network_errors", "dom_delta_tags"]

    private let cdpClient: ChromeCDPClient

    public init(cdpClient: ChromeCDPClient = ChromeCDPClient()) {
        self.cdpClient = cdpClient
    }

    public func isAvailable() -> Bool {
        ChromeCDPClient.isEnabled && cdpClient.isEndpointReachable()
    }

    public func describe() -> [String: Any] {
        [
            "id": driverId,
            "kind": kind,
            "available": isAvailable(),
            "enabled": ChromeCDPClient.isEnabled,
            "port": ChromeCDPClient.defaultPort,
            "capabilities": capabilities
        ]
    }
}

/// Thread-safe registry of active `CUDriver` plugins.
public final class DriverRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var drivers: [String: any CUDriver] = [:]

    public init(drivers: [any CUDriver] = []) {
        for d in drivers {
            self.drivers[d.driverId] = d
        }
    }

    public static func makeDefault(osaCache: OSAScriptCache, cdpClient: ChromeCDPClient) -> DriverRegistry {
        DriverRegistry(drivers: [
            NativeAXDriver(),
            ChromeAppleEventDriver(osaCache: osaCache),
            ChromeCDPDriver(cdpClient: cdpClient)
        ])
    }

    public func register(_ driver: any CUDriver) {
        lock.lock()
        drivers[driver.driverId] = driver
        lock.unlock()
    }

    public func driver(id: String) -> (any CUDriver)? {
        lock.lock()
        defer { lock.unlock() }
        return drivers[id]
    }

    public func list() -> [any CUDriver] {
        lock.lock()
        defer { lock.unlock() }
        return drivers.keys.sorted().compactMap { drivers[$0] }
    }

    public func statusSummary() -> [[String: Any]] {
        list().map { $0.describe() }
    }
}
