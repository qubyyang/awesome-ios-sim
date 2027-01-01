import Foundation

extension KeyedDecodingContainer {
    // Unlike decodeIfPresent, an explicit null is passed to the value's decoder.
    package func decodeIfIncluded<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
        contains(key) ? try decode(type, forKey: key) : nil
    }
}

public enum StateCodec {
    public static func decodeProfile(from data: Data) throws -> SimulatorStateProfile {
        let profile = try decoder().decode(ProfileDocument<SimulatorStateProfile>.self, from: data).value
        try profile.validate()
        return profile
    }

    public static func decodeLayer(from data: Data) throws -> SimulatorStateLayer {
        let layer = try decoder().decode(ProfileDocument<SimulatorStateLayer>.self, from: data).value
        try layer.validate()
        return layer
    }

    public static func decodeSnapshot(from data: Data) throws -> SimulatorSnapshot {
        let snapshot = try decoder().decode(SimulatorSnapshot.self, from: data)
        try snapshot.validate()
        return snapshot
    }

    public static func decodePlan(from data: Data) throws -> SimulatorStatePlan {
        let plan = try decoder().decode(SimulatorStatePlan.self, from: data)
        try plan.validate()
        return plan
    }

    public static func encode<T: Encodable>(_ value: T, pretty: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys]
        return try encoder.encode(value)
    }

    package static func errorMessage(_ error: Error) -> String {
        let context: DecodingError.Context
        switch error {
        case let DecodingError.keyNotFound(_, details), let DecodingError.typeMismatch(_, details),
             let DecodingError.valueNotFound(_, details), let DecodingError.dataCorrupted(details):
            context = details
        default:
            return error.localizedDescription
        }
        var path = "$"
        for key in context.codingPath {
            if let index = key.intValue {
                path += "[\(index)]"
            } else {
                path += ".\(key.stringValue)"
            }
        }
        return "Invalid JSON at \(path): \(context.debugDescription)"
    }

    private static func decoder() -> JSONDecoder {
        JSONDecoder()
    }
}
