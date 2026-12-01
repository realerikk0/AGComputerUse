import Foundation

/// Pure Swift 6 `Sendable` JSON value representation for JSON-RPC 2.0 envelopes.
public enum JSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            try container.encode(d)
        case .string(let s):
            try container.encode(s)
        case .array(let arr):
            try container.encode(arr)
        case .object(let obj):
            try container.encode(obj)
        }
    }

    public static func fromEncodable<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    public func string(_ key: String) -> String? {
        guard case .object(let dict) = self, let val = dict[key] else { return nil }
        if case .string(let s) = val { return s }
        return nil
    }

    public func bool(_ key: String) -> Bool? {
        guard case .object(let dict) = self, let val = dict[key] else { return nil }
        if case .bool(let b) = val { return b }
        return nil
    }

    public func int(_ key: String) -> Int? {
        guard case .object(let dict) = self, let val = dict[key] else { return nil }
        switch val {
        case .int(let i): return Int(i)
        case .double(let d): return Int(exactly: d)
        default: return nil
        }
    }

    public func uint32(_ key: String) -> UInt32? {
        guard let i = int(key), i >= 0, i <= Int(UInt32.max) else { return nil }
        return UInt32(i)
    }

    public func double(_ key: String) -> Double? {
        guard case .object(let dict) = self, let val = dict[key] else { return nil }
        switch val {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public func stringArray(_ key: String) -> [String]? {
        guard case .object(let dict) = self, let val = dict[key], case .array(let arr) = val else {
            return nil
        }
        return arr.compactMap { item in
            if case .string(let s) = item { return s }
            return nil
        }
    }
}

public enum JsonRpcId: Sendable, Equatable, Codable {
    case string(String)
    case int(Int64)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid JSON-RPC id")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        case .null: try container.encodeNil()
        }
    }
}

public struct JsonRpcRequest: Sendable, Codable {
    public let jsonrpc: String
    public let id: JsonRpcId?
    public let method: String
    public let params: JSONValue?

    public init(jsonrpc: String = "2.0", id: JsonRpcId?, method: String, params: JSONValue? = nil) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct JsonRpcErrorData: Sendable, Codable {
    public let error_code: String
    public let bundle_id: String?
    public let tier: String?
    public let recoverable: Bool
    public let hint: String?

    public init(
        errorCode: String,
        bundleId: String? = nil,
        tier: String? = nil,
        recoverable: Bool = false,
        hint: String? = nil
    ) {
        self.error_code = errorCode
        self.bundle_id = bundleId
        self.tier = tier
        self.recoverable = recoverable
        self.hint = hint
    }
}

public struct JsonRpcErrorObject: Sendable, Codable {
    public let code: Int
    public let message: String
    public let data: JsonRpcErrorData?

    public init(code: Int, message: String, data: JsonRpcErrorData? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct JsonRpcResponse: Sendable, Codable {
    public let jsonrpc: String
    public let id: JsonRpcId
    public let result: JSONValue?
    public let error: JsonRpcErrorObject?

    public static func success(id: JsonRpcId, result: JSONValue) -> JsonRpcResponse {
        JsonRpcResponse(jsonrpc: "2.0", id: id, result: result, error: nil)
    }

    public static func failure(id: JsonRpcId, error: JsonRpcErrorObject) -> JsonRpcResponse {
        JsonRpcResponse(jsonrpc: "2.0", id: id, result: nil, error: error)
    }
}

public struct DaemonRpcError: Error, Sendable {
    public let rpcError: JsonRpcErrorObject

    public init(code: Int, errorCode: String, message: String, bundleId: String? = nil, tier: String? = nil, recoverable: Bool = false, hint: String? = nil) {
        self.rpcError = JsonRpcErrorObject(
            code: code,
            message: message,
            data: JsonRpcErrorData(
                errorCode: errorCode,
                bundleId: bundleId,
                tier: tier,
                recoverable: recoverable,
                hint: hint
            )
        )
    }

    public static func parseError(_ msg: String) -> DaemonRpcError {
        DaemonRpcError(code: -32700, errorCode: "PARSE_ERROR", message: msg)
    }

    public static func invalidRequest(_ msg: String) -> DaemonRpcError {
        DaemonRpcError(code: -32600, errorCode: "INVALID_REQUEST", message: msg)
    }

    public static func methodNotFound(_ method: String) -> DaemonRpcError {
        DaemonRpcError(code: -32601, errorCode: "METHOD_NOT_FOUND", message: "Unknown RPC method '\(method)'")
    }

    public static func invalidParams(_ msg: String, hint: String? = nil) -> DaemonRpcError {
        DaemonRpcError(code: -32602, errorCode: "INVALID_PARAMS", message: msg, recoverable: true, hint: hint)
    }

    public static func accessibilityMissing() -> DaemonRpcError {
        DaemonRpcError(
            code: -32001,
            errorCode: "TCC_ACCESSIBILITY_MISSING",
            message: "Accessibility permission is not granted to AGComputerUseDaemon.app.",
            recoverable: true,
            hint: "Enable AGComputerUseDaemon in System Settings > Privacy & Security > Accessibility."
        )
    }

    public static func screenCaptureMissing(detail: String? = nil) -> DaemonRpcError {
        let suffix = detail.map { " (\($0))" } ?? ""
        return DaemonRpcError(
            code: -32002,
            errorCode: "TCC_SCREEN_CAPTURE_MISSING",
            message: "Screen Recording permission is not granted to AGComputerUseDaemon.app.\(suffix)",
            recoverable: true,
            hint: "Enable AGComputerUseDaemon in System Settings > Privacy & Security > Screen & System Audio Recording, or use screenshot_mode: 'none'."
        )
    }

    public static func automationPaused() -> DaemonRpcError {
        DaemonRpcError(
            code: -32003,
            errorCode: "AUTOMATION_PAUSED",
            message: "Automation is currently paused via the AGComputerUse Menu Bar switch.",
            recoverable: true,
            hint: "Click 'Resume Automation' in the AG·CU Menu Bar item to continue."
        )
    }

    public static func policyDenied(bundleId: String, tier: PolicyTier, message: String) -> DaemonRpcError {
        DaemonRpcError(
            code: -32004,
            errorCode: "POLICY_DENIED",
            message: message,
            bundleId: bundleId,
            tier: tier.rawValue,
            recoverable: false,
            hint: "Check ~/.gemini/config/ag-computer-use-policy.json if this app should be permitted."
        )
    }

    public static func windowNotFound(_ windowId: UInt32) -> DaemonRpcError {
        DaemonRpcError(
            code: -32005,
            errorCode: "WINDOW_NOT_FOUND",
            message: "Window ID \(windowId) does not exist or its owning application has closed.",
            recoverable: true,
            hint: "Call list_windows to refresh open window IDs."
        )
    }

    public static func windowMinimizedOrOffscreen(_ windowId: UInt32, detail: String? = nil) -> DaemonRpcError {
        let suffix = detail.map { " (\($0))" } ?? ""
        return DaemonRpcError(
            code: -32006,
            errorCode: "WINDOW_MINIMIZED_OR_OFFSCREEN",
            message: "Window ID \(windowId) is minimized or off-screen and cannot be captured by ScreenCaptureKit.\(suffix)",
            recoverable: true,
            hint: "Use screenshot_mode: 'none' or unminimize the window via manage_window first."
        )
    }

    public static func elementHandleStale(_ refId: String, reason: String) -> DaemonRpcError {
        DaemonRpcError(
            code: -32007,
            errorCode: "ELEMENT_HANDLE_STALE",
            message: "Element handle '\(refId)' is stale or expired: \(reason)",
            recoverable: true,
            hint: "Call get_window_state again to obtain fresh ref_id handles."
        )
    }

    public static func foregroundRequired(bundleId: String, detail: String) -> DaemonRpcError {
        DaemonRpcError(
            code: -32008,
            errorCode: "FOREGROUND_REQUIRED",
            message: "Background execution (Tier 1 & Tier 2) could not complete the action: \(detail)",
            bundleId: bundleId,
            recoverable: true,
            hint: "Retry with allow_foreground: true only if brief foreground focus/cursor borrow is acceptable."
        )
    }

    public static func axTimeout(bundleId: String) -> DaemonRpcError {
        DaemonRpcError(
            code: -32009,
            errorCode: "AX_TIMEOUT",
            message: "Target application (\(bundleId)) did not respond to Accessibility IPC within 1.5s.",
            bundleId: bundleId,
            recoverable: true
        )
    }

    public static func internalError(_ msg: String) -> DaemonRpcError {
        DaemonRpcError(code: -32010, errorCode: "INTERNAL_ERROR", message: msg)
    }
}
