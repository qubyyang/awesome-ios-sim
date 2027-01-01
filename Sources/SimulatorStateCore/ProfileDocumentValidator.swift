import Foundation

/// Inspect the keys on the same decoder used by the model. This keeps unknown
/// fields visible without parsing and materializing a second JSON value tree.
package struct ProfileDocument<Value: Decodable>: Decodable {
    package let value: Value

    package init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: DocumentKey.self)
        let isLayer = Value.self == SimulatorStateLayer.self
        try Self.validate(
            root,
            allowed: isLayer
                ? ["apiVersion", "kind", "metadata", "spec"]
                : ["apiVersion", "kind", "metadata", "target", "spec"],
            path: "$"
        )
        try Self.validate(
            root.nestedContainer(keyedBy: DocumentKey.self, forKey: "metadata"),
            allowed: ["name", "description"], path: "metadata"
        )
        if !isLayer {
            try Self.validate(
                root.nestedContainer(keyedBy: DocumentKey.self, forKey: "target"),
                allowed: ["udid", "name", "runtime"], path: "target"
            )
        }
        let spec = try root.nestedContainer(keyedBy: DocumentKey.self, forKey: "spec")
        try Self.validate(
            spec,
            allowed: ["power", "eraseBeforeApply", "applications", "preferences", "statusBar"],
            path: "spec"
        )

        if spec.contains("applications") {
            var applications = try spec.nestedUnkeyedContainer(forKey: "applications")
            while !applications.isAtEnd {
                let index = applications.currentIndex
                try Self.validate(
                    applications.nestedContainer(keyedBy: DocumentKey.self),
                    allowed: ["bundleIdentifier", "sourcePath", "presence", "running", "launchArguments"],
                    path: "spec.applications[\(index)]"
                )
            }
        }

        if spec.contains("preferences") {
            var preferences = try spec.nestedUnkeyedContainer(forKey: "preferences")
            while !preferences.isAtEnd {
                let index = preferences.currentIndex
                try Self.validate(
                    preferences.nestedContainer(keyedBy: DocumentKey.self),
                    allowed: ["domain", "key", "value"],
                    nullable: "value",
                    path: "spec.preferences[\(index)]"
                )
            }
        }
        value = try Value(from: decoder)
    }

    private static func validate(
        _ object: KeyedDecodingContainer<DocumentKey>,
        allowed: Set<String>,
        nullable: String? = nil,
        path: String
    ) throws {
        let keys = object.allKeys
        let unknown = keys.compactMap { allowed.contains($0.stringValue) ? nil : $0.stringValue }
        if !unknown.isEmpty {
            throw StateCoreError.invalidProfile(
                "unknown field\(unknown.count == 1 ? "" : "s") at \(path): \(unknown.sorted().joined(separator: ", "))"
            )
        }
        for key in keys where key.stringValue != nullable {
            if try object.decodeNil(forKey: key) {
                throw StateCoreError.invalidProfile("\(path).\(key.stringValue) must not be null")
            }
        }
    }
}

package struct DocumentKey: CodingKey, ExpressibleByStringLiteral {
    package let stringValue: String
    package var intValue: Int? { nil }

    package init(stringValue: String) { self.stringValue = stringValue }
    package init(stringLiteral value: String) { self.init(stringValue: value) }
    package init?(intValue: Int) { return nil }
}
