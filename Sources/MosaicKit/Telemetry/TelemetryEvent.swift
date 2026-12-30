import Foundation

/// Local-only product analytics for Mosaic (see `docs/TRACKING_SPEC.md`).
///
/// This file is the platform-agnostic half: the event vocabulary, the parameter
/// value type, and JSONL encoding. It deliberately knows nothing about the file
/// system, UIKit, or SwiftData so it can be exercised by `mosaic-checks`.
///
/// Privacy (TRACKING_SPEC §1.1) is enforced structurally: `TelemetryValue` can
/// only hold numbers, bools, and *enumerated* strings. There is no free-text
/// case, so note bodies, titles, raw queries, file names and URLs cannot be
/// encoded into an event even by mistake.

// MARK: - Event names

/// Every event Mosaic is allowed to emit. Adding a case requires a spec update
/// and review (TRACKING_SPEC §6).
public enum TelemetryEventName: String, Codable, Sendable, CaseIterable {
    // Lifecycle
    case appLaunch = "app_launch"
    case appBackground = "app_background"

    // Notes & blocks
    case folderCreate = "folder_create"
    case noteCreate = "note_create"
    case noteOpen = "note_open"
    case noteDelete = "note_delete"
    case blockAdd = "block_add"
    case blockDelete = "block_delete"
    case tagAdd = "tag_add"

    // AI summary
    case summaryGenerate = "summary_generate"
    case summaryResult = "summary_result"
    case summaryView = "summary_view"
    case summaryClear = "summary_clear"

    // Search
    case searchOpen = "search_open"
    case searchQuery = "search_query"
    case searchResult = "search_result"
    case searchNoResult = "search_no_result"
    case searchResultClick = "search_result_click"
    case searchAbandon = "search_abandon"
    case searchRetrySemantic = "search_retry_semantic"

    // Settings & export
    case providerConfig = "provider_config"
    case noteExport = "note_export"
    case trackingOptOut = "tracking_opt_out"
}

// MARK: - Parameter values

/// The only shapes a telemetry parameter may take.
///
/// There is intentionally **no** `case text(String)`. Enumerated strings go
/// through `.token`, which is reserved for values that come from a Swift enum's
/// `rawValue` (`BlockKind`, `RetrievalMode`, …) — never from user input.
public enum TelemetryValue: Sendable, Equatable {
    case int(Int)
    case double(Double)
    case bool(Bool)
    /// A value drawn from a fixed, code-defined vocabulary.
    case token(String)

    var encodable: Encodable {
        switch self {
        case .int(let v): return v
        case .double(let v): return v
        case .bool(let v): return v
        case .token(let v): return v
        }
    }
}

// MARK: - Query language bucket

/// Coarse language bucket for a search query. Derived from the query, never
/// storing it (TRACKING_SPEC §1.1).
public enum QueryLanguage: String, Codable, Sendable, CaseIterable {
    case zh, en, mixed, other

    public static func classify(_ query: String) -> QueryLanguage {
        var hasHan = false
        var hasLatin = false
        for scalar in query.unicodeScalars {
            switch scalar.value {
            case 0x4E00...0x9FFF, 0x3400...0x4DBF: hasHan = true
            case 0x41...0x5A, 0x61...0x7A: hasLatin = true
            default: continue
            }
            if hasHan && hasLatin { return .mixed }
        }
        if hasHan { return .zh }
        if hasLatin { return .en }
        return .other
    }
}

// MARK: - Event

/// One immutable analytics record. Common parameters (TRACKING_SPEC §3) are
/// first-class fields; event-specific ones live in `params`.
public struct TelemetryEvent: Sendable, Equatable {
    public static let schemaVersion = 1

    public let eventID: UUID
    public let name: TelemetryEventName
    public let timestampMillis: Int64
    public let sessionID: UUID
    public let installID: UUID
    public let appVersion: String
    public let osVersion: String
    public let deviceModel: String
    public let params: [String: TelemetryValue]

    public init(
        eventID: UUID = UUID(),
        name: TelemetryEventName,
        timestampMillis: Int64,
        sessionID: UUID,
        installID: UUID,
        appVersion: String,
        osVersion: String,
        deviceModel: String,
        params: [String: TelemetryValue] = [:]
    ) {
        self.eventID = eventID
        self.name = name
        self.timestampMillis = timestampMillis
        self.sessionID = sessionID
        self.installID = installID
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.deviceModel = deviceModel
        self.params = params
    }

    /// Parameter names reserved by the common-parameter block; an event-specific
    /// parameter may not shadow one of these.
    public static let reservedKeys: Set<String> = [
        "event_id", "event_name", "ts", "session_id", "install_id",
        "app_ver", "os_ver", "device_model", "schema_ver"
    ]

    /// Spec conformance check (TRACKING_SPEC §2.2 / §7). Returns the problems
    /// found, empty when the event is well-formed.
    public func specViolations() -> [String] {
        var problems: [String] = []
        for key in params.keys {
            if Self.reservedKeys.contains(key) {
                problems.append("参数 \(key) 与公共参数重名")
            }
            if key != key.lowercased() || key.contains(" ") || key.contains("-") {
                problems.append("参数 \(key) 不符合小写下划线命名")
            }
            if key.hasSuffix("_ms"), case .int = params[key] {} else if key.hasSuffix("_ms") {
                problems.append("耗时参数 \(key) 必须为整数毫秒")
            }
            if key.hasPrefix("is_") || key.hasPrefix("has_") {
                if case .bool = params[key] {} else {
                    problems.append("参数 \(key) 必须为布尔")
                }
            }
            if key.hasSuffix("_count") {
                if case .int = params[key] {} else {
                    problems.append("参数 \(key) 必须为整数")
                }
            }
        }
        return problems
    }
}

// MARK: - JSONL encoding

public enum TelemetryEncoder {
    /// Encodes one event as a single JSON line (no trailing newline).
    ///
    /// JSONL keeps the sink append-only and crash-tolerant, and loads directly
    /// into pandas / Quick BI without a schema migration step.
    public static func line(for event: TelemetryEvent) throws -> String {
        var object: [String: Any] = [
            "event_id": event.eventID.uuidString,
            "event_name": event.name.rawValue,
            "ts": event.timestampMillis,
            "session_id": event.sessionID.uuidString,
            "install_id": event.installID.uuidString,
            "app_ver": event.appVersion,
            "os_ver": event.osVersion,
            "device_model": event.deviceModel,
            "schema_ver": TelemetryEvent.schemaVersion
        ]
        for (key, value) in event.params {
            switch value {
            case .int(let v): object[key] = v
            case .double(let v): object[key] = v
            case .bool(let v): object[key] = v
            case .token(let v): object[key] = v
            }
        }
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        guard let string = String(data: data, encoding: .utf8) else {
            throw TelemetryError.encodingFailed
        }
        return string
    }
}

public enum TelemetryError: Error, Sendable {
    case encodingFailed
}
