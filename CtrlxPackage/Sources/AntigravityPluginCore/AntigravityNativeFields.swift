import Foundation

/// Bounded reader for the protobuf wire types used by native agy records.
struct AntigravityNativeFields {
    var values: [Int: [Data]] = [:]
    var integers: [Int: [UInt64]] = [:]
    var fieldCount = 0

    init?(_ data: Data) {
        guard data.count <= 4_194_304 else { return nil }
        let bytes = Array(data)
        var index = 0
        func varint() -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard index < bytes.count else { return nil }
                let byte = bytes[index]
                index += 1
                guard shift < 63 || byte <= 1 else { return nil }
                value |= UInt64(byte & 127) << shift
                if byte < 128 {
                    return value
                }
            }
            return nil
        }
        while index < bytes.count {
            guard let tag = varint(), tag >> 3 > 0, tag >> 3 <= 536_870_911 else { return nil }
            let field = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                guard let value = varint() else { return nil }
                integers[field, default: []].append(value)
                fieldCount += 1
            case 2:
                guard let count = varint(), count <= UInt64(bytes.count - index) else { return nil }
                let end = index + Int(count)
                values[field, default: []].append(Data(bytes[index..<end]))
                index = end
                fieldCount += 1
            case 1,
                 5:
                let count = tag & 7 == 1 ? 8 : 4
                guard count <= bytes.count - index else { return nil }
                index += count
                fieldCount += 1
            default: return nil
            }
        }
    }

    func single(_ field: Int) -> Data? {
        guard let values = values[field], values.count == 1 else { return nil }
        return values[0]
    }

    func integer(_ field: Int) -> UInt64? {
        guard let values = integers[field], values.count == 1 else { return nil }
        return values[0]
    }

    func message(_ field: Int) -> Self? {
        single(field).flatMap(Self.init)
    }

    func text(_ field: Int) -> String? {
        single(field).flatMap { String(data: $0, encoding: .utf8) }
    }
}
