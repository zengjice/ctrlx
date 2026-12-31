import Foundation

// MARK: - OTLP/JSON wire models (issue #597)
//
// Minimal `Decodable` shapes for the slices of OTLP/JSON we consume from Claude
// Code's OpenTelemetry export — metrics (`POST /v1/metrics`) and logs
// (`POST /v1/logs`). We deliberately decode only the fields we need and ignore
// the rest, so schema growth on the producer side never breaks ingestion.
//
// A note on numbers: the proto3 → JSON mapping serializes int64/uint64/fixed64
// as JSON **strings** (e.g. `"asInt": "1234"`), but some exporters emit them as
// JSON numbers. `OTLPScalar` accepts either, so both forms decode.

// MARK: Metrics

package struct OTLPMetricsRequest: Decodable {
    package let resourceMetrics: [OTLPResourceMetrics]?
}

package struct OTLPResourceMetrics: Decodable {
    package let scopeMetrics: [OTLPScopeMetrics]?
}

package struct OTLPScopeMetrics: Decodable {
    package let metrics: [OTLPMetric]?
}

package struct OTLPMetric: Decodable {
    package let name: String?
    package let sum: OTLPSum?
    package let gauge: OTLPGauge?
}

package struct OTLPSum: Decodable {
    package let dataPoints: [OTLPNumberDataPoint]?
}

package struct OTLPGauge: Decodable {
    package let dataPoints: [OTLPNumberDataPoint]?
}

package struct OTLPNumberDataPoint: Decodable {
    package let attributes: [OTLPKeyValue]?
    package let asInt: OTLPScalar?
    package let asDouble: OTLPScalar?

    /// The numeric value of this data point regardless of int/double encoding.
    package var value: Double {
        asDouble?.doubleValue ?? asInt?.doubleValue ?? 0
    }
}

// MARK: Logs

package struct OTLPLogsRequest: Decodable {
    package let resourceLogs: [OTLPResourceLogs]?
}

package struct OTLPResourceLogs: Decodable {
    package let scopeLogs: [OTLPScopeLogs]?
}

package struct OTLPScopeLogs: Decodable {
    package let logRecords: [OTLPLogRecord]?
}

package struct OTLPLogRecord: Decodable {
    /// The OTLP `eventName` field (newer SDKs). Falls back to the `event.name`
    /// attribute or the string body via ``eventName(attributesByKey:)``.
    package let eventName: String?
    package let body: OTLPAnyValue?
    package let attributes: [OTLPKeyValue]?
}

// MARK: Attributes

package struct OTLPKeyValue: Decodable {
    package let key: String
    package let value: OTLPAnyValue?
}

/// An OTLP `AnyValue`. Only the variants we read are modeled; everything else
/// (arrays, kvlists, bytes) decodes to `nil` and is ignored.
package struct OTLPAnyValue: Decodable {
    package let stringValue: String?
    package let intValue: Int?
    package let doubleValue: Double?
    package let boolValue: Bool?

    private enum CodingKeys: String, CodingKey {
        case stringValue
        case intValue
        case doubleValue
        case boolValue
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.stringValue = try container.decodeIfPresent(String.self, forKey: .stringValue)
        self.boolValue = try container.decodeIfPresent(Bool.self, forKey: .boolValue)
        self.intValue = (try? container.decodeIfPresent(OTLPScalar.self, forKey: .intValue))??.intValue
        self.doubleValue = (try? container.decodeIfPresent(OTLPScalar.self, forKey: .doubleValue))??.doubleValue
    }

    /// Convenience: the numeric value (int or double), if either is present.
    package var numeric: Double? {
        doubleValue ?? intValue.map(Double.init)
    }
}

/// A JSON scalar that may arrive as a number or a numeric string (the proto3
/// JSON int64 encoding). Decodes from either form.
package struct OTLPScalar: Decodable {
    package let doubleValue: Double

    package var intValue: Int {
        Int(doubleValue)
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let asDouble = try? container.decode(Double.self) {
            self.doubleValue = asDouble
        } else if let asString = try? container.decode(String.self), let parsed = Double(asString) {
            self.doubleValue = parsed
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "OTLP scalar is neither a number nor a numeric string"
            )
        }
    }
}

// MARK: - Attribute lookup helpers

extension Array where Element == OTLPKeyValue {
    /// Returns the `AnyValue` for `key`, if present.
    package func value(for key: String) -> OTLPAnyValue? {
        first(where: { $0.key == key })?.value
    }

    package func string(for key: String) -> String? {
        value(for: key)?.stringValue
    }

    package func int(for key: String) -> Int? {
        guard let value = value(for: key) else { return nil }
        if let intValue = value.intValue { return intValue }
        if let doubleValue = value.doubleValue { return Int(doubleValue) }
        // Codex encodes some integer telemetry — notably `input_token_count` and
        // `output_token_count` — as an OTLP *stringValue* holding a decimal string
        // rather than `intValue` (inconsistently: `cached_token_count` arrives as
        // `intValue`). Parse a numeric stringValue too, or the token meter reads 0
        // while the (stringValue) model still shows (issue #602).
        if let stringValue = value.stringValue, let parsed = Int(stringValue) { return parsed }
        return nil
    }

    package func double(for key: String) -> Double? {
        value(for: key)?.numeric
    }
}

extension OTLPLogRecord {
    /// Candidate event-name strings for this record, in the order to try when
    /// classifying it. Exporters disagree on where the event name lives, so every
    /// source is returned and the caller uses the first that it recognizes:
    ///
    /// 1. the `event.name` **attribute** — the reliable form, set by both Claude
    ///    Code's exporter (bare `api_request`) and Codex (`codex.sse_event`);
    /// 2. the top-level `eventName` field (newer OTLP convention). **Codex misuses
    ///    this for a Rust source location** (e.g. `"event otel/src/.../
    ///    session_telemetry.rs:925"`), not the event name, so it must not shadow
    ///    the attribute (issue #602) — it's tried only as a fallback;
    ///    3. a string `body` — Claude Code's fully-qualified `claude_code.api_request`.
    package func eventNameCandidates() -> [String] {
        var names: [String] = []
        if let attributeName = attributes?.string(for: "event.name"), !attributeName.isEmpty {
            names.append(attributeName)
        }
        if let eventName, !eventName.isEmpty { names.append(eventName) }
        if let bodyString = body?.stringValue, !bodyString.isEmpty { names.append(bodyString) }
        return names
    }
}
