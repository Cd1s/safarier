import Foundation

/// JSON without a fixed shape. Used where a record has to be handled field by field: to rewrite IDs, to keep only fields
/// known to be harmless, and to notice fields of a later version.
enum JSONTree: Codable, Equatable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([JSONTree])
    case object([String: JSONTree])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int64.self) { self = .integer(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONTree].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONTree].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    init<T: Encodable>(encoding value: T) throws {
        self = try JSONDecoder().decode(JSONTree.self, from: JSONEncoder().encode(value))
    }

    func decoded<T: Decodable>(as type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }

    subscript(key: String) -> JSONTree? {
        guard case .object(let object) = self else { return nil }
        return object[key]
    }

    var text: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var items: [JSONTree]? {
        if case .array(let value) = self { return value }
        return nil
    }

    /// Only these keys of an object.
    func keeping(_ keys: Set<String>) -> JSONTree {
        guard case .object(let object) = self else { return .null }
        return .object(object.filter { keys.contains($0.key) })
    }

    /// Changes one value of an object, if it is there.
    func mapping(_ key: String, _ transform: (JSONTree) -> JSONTree) -> JSONTree {
        guard case .object(var object) = self, let value = object[key], value != .null else { return self }
        object[key] = transform(value)
        return .object(object)
    }

    /// Names of fields that `known`, the same record after a round trip through this version, does not have.
    func fields(missingIn known: JSONTree) -> Set<String> {
        switch (self, known) {
        case (.object(let mine), .object(let theirs)):
            var result = Set<String>()
            for (key, value) in mine where value != .null {
                if let other = theirs[key] { result.formUnion(value.fields(missingIn: other)) } else { result.insert(key) }
            }
            return result
        case (.array(let mine), .array(let theirs)) where mine.count == theirs.count:
            return zip(mine, theirs).reduce(into: []) { $0.formUnion($1.0.fields(missingIn: $1.1)) }
        default:
            return []
        }
    }
}
