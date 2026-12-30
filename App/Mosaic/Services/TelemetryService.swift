import Foundation
import UIKit
import MosaicKit

/// The iOS sink for local product analytics (see `docs/TRACKING_SPEC.md`).
///
/// Events are appended as JSONL to a file under Application Support, physically
/// separate from the note store. Nothing leaves the device: there is no network
/// code in this file, and export is a user-initiated share sheet only
/// (TRACKING_SPEC §1.1).
///
/// Call sites should use the small `log*` helpers at the bottom rather than
/// constructing `TelemetryEvent` by hand, so parameter names stay spec-conformant.
@MainActor
final class TelemetryService {
    static let shared = TelemetryService()

    private enum Keys {
        static let optOut = "telemetry.optOut"
        static let installID = "telemetry.installID"
    }

    private let defaults: UserDefaults
    private let fileManager: FileManager
    private let queue = DispatchQueue(label: "com.mosaic.telemetry", qos: .utility)

    private var sessionID = UUID()
    private var sessionStart = Date()
    private var lastBackgrounded: Date?

    /// Backgrounding for at least this long starts a new session (TRACKING_SPEC §3).
    private let sessionGap: TimeInterval = 30 * 60

    init(defaults: UserDefaults = .standard, fileManager: FileManager = .default) {
        self.defaults = defaults
        self.fileManager = fileManager
    }

    // MARK: - Opt-out

    /// Users can turn tracking off in Settings; doing so stops writes immediately.
    var isEnabled: Bool {
        get { !defaults.bool(forKey: Keys.optOut) }
        set {
            if newValue == false { log(.trackingOptOut) }  // record the last event before going quiet
            defaults.set(!newValue, forKey: Keys.optOut)
        }
    }

    private var installID: UUID {
        if let raw = defaults.string(forKey: Keys.installID), let id = UUID(uuidString: raw) {
            return id
        }
        let id = UUID()
        defaults.set(id.uuidString, forKey: Keys.installID)
        return id
    }

    // MARK: - Session

    func beginSession(isColdLaunch: Bool, launchMillis: Int) {
        if let last = lastBackgrounded, Date().timeIntervalSince(last) >= sessionGap {
            sessionID = UUID()
        }
        sessionStart = Date()
        log(.appLaunch, ["is_cold": .bool(isColdLaunch), "launch_ms": .int(launchMillis)])
    }

    func endSession() {
        let elapsed = Int(Date().timeIntervalSince(sessionStart) * 1000)
        log(.appBackground, ["session_ms": .int(elapsed)])
        lastBackgrounded = Date()
    }

    // MARK: - Logging

    func log(_ name: TelemetryEventName, _ params: [String: TelemetryValue] = [:]) {
        guard isEnabled else { return }
        let event = TelemetryEvent(
            name: name,
            timestampMillis: Int64(Date().timeIntervalSince1970 * 1000),
            sessionID: sessionID,
            installID: installID,
            appVersion: Self.appVersion,
            osVersion: UIDevice.current.systemVersion,
            deviceModel: Self.deviceModel,
            params: params
        )

        #if DEBUG
        let violations = event.specViolations()
        assert(violations.isEmpty, "埋点不合规 [\(name.rawValue)]: \(violations.joined(separator: "; "))")
        #endif

        guard let line = try? TelemetryEncoder.line(for: event) else { return }
        let url = Self.logURL(fileManager: fileManager)
        queue.async { Self.append(line: line, to: url) }
    }

    // MARK: - Export & purge

    /// Absolute path of the JSONL log, for the Settings export sheet.
    var logFileURL: URL { Self.logURL(fileManager: fileManager) }

    var eventCount: Int {
        guard let text = try? String(contentsOf: logFileURL, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").count
    }

    func purge() {
        try? fileManager.removeItem(at: logFileURL)
    }

    // MARK: - Plumbing

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    private static var deviceModel: String {
        var info = utsname()
        uname(&info)
        let raw = withUnsafePointer(to: &info.machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 1) { String(validatingUTF8: $0) }
        }
        return raw ?? "unknown"
    }

    private static func logURL(fileManager: FileManager) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Telemetry", isDirectory: true)
        if !fileManager.fileExists(atPath: base.path) {
            try? fileManager.createDirectory(at: base, withIntermediateDirectories: true)
        }
        return base.appendingPathComponent("events.jsonl")
    }

    private static func append(line: String, to url: URL) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Typed call-site helpers
//
// One helper per event keeps parameter names in a single place. Add a helper
// here rather than calling `log(_:_:)` with a literal dictionary at a view.

extension TelemetryService {
    func logNoteCreate(folderNoteCount: Int) {
        log(.noteCreate, ["folder_note_count": .int(folderNoteCount)])
    }

    func logNoteOpen(blockCount: Int, ageDays: Int) {
        log(.noteOpen, ["block_count": .int(blockCount), "age_days": .int(ageDays)])
    }

    func logNoteDelete(blockCount: Int, ageDays: Int) {
        log(.noteDelete, ["block_count": .int(blockCount), "age_days": .int(ageDays)])
    }

    /// `charLen` / `durationMillis` / `fileExt` are optional and only supplied
    /// for the block kinds they apply to.
    func logBlockAdd(
        kind: BlockKind,
        imageSource: ImageSource? = nil,
        charLen: Int? = nil,
        durationMillis: Int? = nil,
        fileExt: String? = nil
    ) {
        var params: [String: TelemetryValue] = ["block_kind": .token(kind.rawValue)]
        if let imageSource { params["image_source"] = .token(imageSource.rawValue) }
        if let charLen { params["char_len"] = .int(charLen) }
        if let durationMillis { params["duration_ms"] = .int(durationMillis) }
        if let fileExt { params["file_ext"] = .token(fileExt.lowercased()) }
        log(.blockAdd, params)
    }

    func logBlockDelete(kind: BlockKind) {
        log(.blockDelete, ["block_kind": .token(kind.rawValue)])
    }

    func logSummaryGenerate(kind: String, provider: String, inputCharLen: Int, imageCount: Int) {
        log(.summaryGenerate, [
            "kind": .token(kind),
            "provider": .token(provider),
            "input_char_len": .int(inputCharLen),
            "image_count": .int(imageCount)
        ])
    }

    func logSummaryResult(isSuccess: Bool, latencyMillis: Int, errorCode: String? = nil, outputCharLen: Int? = nil) {
        var params: [String: TelemetryValue] = [
            "is_success": .bool(isSuccess),
            "latency_ms": .int(latencyMillis)
        ]
        if let errorCode { params["error_code"] = .token(errorCode) }
        if let outputCharLen { params["output_char_len"] = .int(outputCharLen) }
        log(.summaryResult, params)
    }

    func logSummaryView(kind: String, updateLogCount: Int) {
        log(.summaryView, ["kind": .token(kind), "update_log_count": .int(updateLogCount)])
    }

    /// Takes the raw query only to derive its length and language bucket; the
    /// text itself is never stored (TRACKING_SPEC §1.1).
    func logSearchQuery(query: String, mode: RetrievalMode, hasScope: Bool) {
        log(.searchQuery, [
            "query_len": .int(query.count),
            "query_lang": .token(QueryLanguage.classify(query).rawValue),
            "retrieval_mode": .token(mode.rawValue),
            "has_scope": .bool(hasScope)
        ])
    }

    func logSearchResult(resultCount: Int, latencyMillis: Int, mode: RetrievalMode, isUpgraded: Bool) {
        log(.searchResult, [
            "result_count": .int(resultCount),
            "latency_ms": .int(latencyMillis),
            "retrieval_mode": .token(mode.rawValue),
            "is_upgraded": .bool(isUpgraded)
        ])
    }

    func logSearchNoResult(query: String) {
        log(.searchNoResult, [
            "query_len": .int(query.count),
            "query_lang": .token(QueryLanguage.classify(query).rawValue)
        ])
    }

    /// `rank` is 1-based — the online proxy for offline Recall@1.
    func logSearchResultClick(rank: Int, timeToClickMillis: Int) {
        log(.searchResultClick, ["rank": .int(rank), "time_to_click_ms": .int(timeToClickMillis)])
    }

    func logSearchAbandon(queryCount: Int, dwellMillis: Int) {
        log(.searchAbandon, ["query_count": .int(queryCount), "dwell_ms": .int(dwellMillis)])
    }
}
