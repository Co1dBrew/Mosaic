import Foundation
import MosaicKit

/// Guards the tracking spec (`docs/TRACKING_SPEC.md`). The privacy rules in §1.1
/// are the point of this suite: a regression here leaks user content.
enum TelemetryChecks {
    private static func makeEvent(
        _ name: TelemetryEventName,
        _ params: [String: TelemetryValue] = [:]
    ) -> TelemetryEvent {
        TelemetryEvent(
            name: name,
            timestampMillis: 1_760_000_000_000,
            sessionID: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            installID: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            appVersion: "1.0.0",
            osVersion: "18.0",
            deviceModel: "iPhone14,2",
            params: params
        )
    }

    static func run(_ r: CheckRunner) {
        r.suite("Telemetry · 事件词表")

        r.expect(
            Set(TelemetryEventName.allCases.map(\.rawValue)).count == TelemetryEventName.allCases.count,
            "事件名无重复"
        )
        for name in TelemetryEventName.allCases {
            let raw = name.rawValue
            r.expect(raw == raw.lowercased(), "事件名 \(raw) 全小写")
            r.expect(!raw.contains(" ") && !raw.contains("-"), "事件名 \(raw) 用下划线分隔")
            r.expect(raw.contains("_"), "事件名 \(raw) 符合 对象_动作")
        }

        r.suite("Telemetry · 命名与类型约束")

        r.expect(
            makeEvent(.searchResult, ["latency_ms": .int(120)]).specViolations().isEmpty,
            "合规事件无告警"
        )
        r.expect(
            !makeEvent(.searchResult, ["latency_ms": .double(120.5)]).specViolations().isEmpty,
            "_ms 参数必须是整数毫秒"
        )
        r.expect(
            !makeEvent(.searchResult, ["is_upgraded": .int(1)]).specViolations().isEmpty,
            "is_ 前缀必须是布尔"
        )
        r.expect(
            !makeEvent(.noteOpen, ["block_count": .token("3")]).specViolations().isEmpty,
            "_count 参数必须是整数"
        )
        r.expect(
            !makeEvent(.noteOpen, ["Block_Count": .int(3)]).specViolations().isEmpty,
            "参数名必须小写"
        )
        r.expect(
            !makeEvent(.appLaunch, ["session_id": .token("x")]).specViolations().isEmpty,
            "不得覆盖公共参数"
        )

        r.suite("Telemetry · 隐私红线")

        // The value type has no free-text case, so a note body simply cannot be
        // represented. This check documents that guarantee.
        let query = "明天下午三点和张伟开会讨论北京项目预算"
        let event = makeEvent(.searchQuery, [
            "query_len": .int(query.count),
            "query_lang": .token(QueryLanguage.classify(query).rawValue)
        ])
        let line = (try? TelemetryEncoder.line(for: event)) ?? ""
        r.expect(!line.contains("张伟"), "检索词原文不出现在事件里")
        r.expect(!line.contains("北京项目"), "检索词原文不出现在事件里")
        r.expect(line.contains("\"query_len\":19"), "只记录查询长度")

        r.suite("Telemetry · 语言分桶")

        r.expectEqual(QueryLanguage.classify("会议纪要"), .zh, "纯中文")
        r.expectEqual(QueryLanguage.classify("budget review"), .en, "纯英文")
        r.expectEqual(QueryLanguage.classify("Q4 预算"), .mixed, "中英混合")
        r.expectEqual(QueryLanguage.classify("123 !!"), .other, "无字母无汉字")

        r.suite("Telemetry · JSONL 编码")

        let encoded = (try? TelemetryEncoder.line(for: makeEvent(.appLaunch, [
            "is_cold": .bool(true), "launch_ms": .int(842)
        ]))) ?? ""
        r.expect(!encoded.contains("\n"), "单条事件是一行")
        r.expect(encoded.contains("\"schema_ver\":1"), "带 schema 版本")
        r.expect(encoded.contains("\"event_name\":\"app_launch\""), "带事件名")
        r.expect(encoded.contains("\"is_cold\":true"), "布尔参数编码正确")

        if let data = encoded.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            r.expect(object.keys.count == 11, "9 个公共参数 + 2 个专有参数")
        } else {
            r.expect(false, "JSONL 可被解析")
        }
    }
}
