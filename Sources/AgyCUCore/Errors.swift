import Foundation

/// Canonical error codes returned by `agy-cu` MCP tools.
public enum CUErrorCode: String, Sendable {
    case needsPermission = "NEEDS_PERMISSION"
    case deniedApp = "DENIED_APP"
    case outOfScope = "OUT_OF_SCOPE"
    case staleRef = "STALE_REF"
    case staleImage = "STALE_IMAGE"
    case outOfBounds = "OUT_OF_BOUNDS"
    case secretFieldBlocked = "SECRET_FIELD_BLOCKED"
    case needsHuman = "NEEDS_HUMAN"
    case confirmRequired = "CONFIRM_REQUIRED"
    case userTookOver = "USER_TOOK_OVER"
    case focusEscapedToDeniedApp = "FOCUS_ESCAPED_TO_DENIED_APP"
    case predicateFailed = "PREDICATE_FAILED"
    case ambiguousTarget = "AMBIGUOUS_TARGET"
    case sessionReleased = "SESSION_RELEASED"
    case invalidParams = "INVALID_PARAMS"
    case modalSheetOpen = "MODAL_SHEET_OPEN"
    case windowChanged = "WINDOW_CHANGED"
    case windowOccluded = "WINDOW_OCCLUDED"
    case stateMismatch = "STATE_MISMATCH"
    case idempotencyConflict = "IDEMPOTENCY_CONFLICT"
    case approvalInvalid = "APPROVAL_INVALID"
    case captureBusy = "CAPTURE_BUSY"
    case scriptError = "SCRIPT_ERROR"
    case scriptTimeout = "SCRIPT_TIMEOUT"
    case stuckLoop = "STUCK_LOOP"
    case cancelled = "CANCELLED"
    case actionFailed = "ACTION_FAILED"
}

/// Structured error carried across all `agy-cu` subsystems and serialized cleanly to MCP JSON.
public struct CUError: Error {
    public let code: CUErrorCode
    public let message: String
    public let details: [String: Any]

    public init(_ code: CUErrorCode, _ message: String, details: [String: Any] = [:]) {
        self.code = code
        self.message = message
        self.details = details
    }

    public func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "ok": false,
            "error_code": code.rawValue,
            "message": message
        ]
        if !details.isEmpty {
            dict["details"] = details
        }
        return dict
    }

    public func toJSONString() -> String {
        JSONCodec.stringify(toDictionary())
    }
}

/// Deterministic JSON serialization helpers for MCP text payloads.
public enum JSONCodec {
    public static func stringify(_ value: Any, pretty: Bool = false) -> String {
        let options: JSONSerialization.WritingOptions = pretty
            ? [.prettyPrinted, .sortedKeys]
            : [.sortedKeys]
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: options),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error_code\":\"ACTION_FAILED\",\"message\":\"JSON serialization failed\"}"
        }
        return str
    }

    public static func parseObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
