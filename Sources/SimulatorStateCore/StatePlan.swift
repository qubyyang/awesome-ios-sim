import Foundation

public enum StateDiffKind: String, Codable, Sendable {
    case add
    case change
    case remove
    case unsupported
}

package struct DiffDocument: Encodable, Sendable {
    let profileName: String
    let targetUDID: String
    let hasChanges: Bool
    package let diff: [StateDiffEntry]
    package let warnings: [String]

    init(profileName: String, targetUDID: String, diff: [StateDiffEntry], warnings: [String]) {
        self.profileName = profileName
        self.targetUDID = targetUDID
        hasChanges = !diff.isEmpty
        self.diff = diff
        self.warnings = warnings
    }
}

public struct StateDiffEntry: Codable, Equatable, Sendable {
    public let path: String
    public let kind: StateDiffKind
    public let current: JSONValue?
    public let desired: JSONValue?
    public let note: String?

    public init(
        path: String,
        kind: StateDiffKind,
        current: JSONValue? = nil,
        desired: JSONValue? = nil,
        note: String? = nil
    ) {
        self.path = path
        self.kind = kind
        self.current = current
        self.desired = desired
        self.note = note
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        path = try fields.decode(String.self, forKey: .path)
        kind = try fields.decode(StateDiffKind.self, forKey: .kind)
        // An explicit JSON null means deletion. An omitted value means unknown.
        current = try fields.decodeIfIncluded(JSONValue.self, forKey: .current)
        desired = try fields.decodeIfIncluded(JSONValue.self, forKey: .desired)
        note = try fields.decodeIfPresent(String.self, forKey: .note)
    }
}

public enum SimulatorOperationAction: String, Codable, Sendable {
    case erase
    case boot
    case shutdown
    case installApplication
    case uninstallApplication
    case launchApplication
    case terminateApplication
    case setPreference
    case setStatusBar

    var risk: OperationRisk {
        switch self {
        case .erase, .uninstallApplication: .destructive
        case .boot, .shutdown, .installApplication, .launchApplication,
             .terminateApplication, .setPreference, .setStatusBar: .reversible
        }
    }
}

public enum OperationRisk: String, Codable, Comparable, Sendable {
    case readOnly
    case reversible
    case destructive

    private var rank: Int {
        switch self {
        case .readOnly: 0
        case .reversible: 1
        case .destructive: 2
        }
    }

    public static func < (lhs: OperationRisk, rhs: OperationRisk) -> Bool {
        lhs.rank < rhs.rank
    }
}

public struct SimulatorOperation: Codable, Equatable, Sendable {
    public let id: String
    public let action: SimulatorOperationAction
    public let targetUDID: String
    public let arguments: [String: JSONValue]
    public let risk: OperationRisk
    public let requiresConfirmation: Bool
    public let reason: String

    public init(
        id: String,
        action: SimulatorOperationAction,
        targetUDID: String,
        arguments: [String: JSONValue] = [:],
        risk: OperationRisk,
        requiresConfirmation: Bool,
        reason: String
    ) {
        self.id = id
        self.action = action
        self.targetUDID = targetUDID
        self.arguments = arguments
        self.risk = risk
        self.requiresConfirmation = requiresConfirmation
        self.reason = reason
    }
}

public struct SimulatorStatePlan: Codable, Equatable, Sendable {
    public let profileName: String
    public let targetUDID: String
    public let generatedAt: String
    public let diff: [StateDiffEntry]
    public let operations: [SimulatorOperation]
    public let warnings: [String]

    public init(
        profileName: String,
        targetUDID: String,
        generatedAt: String = StateTimestamp.now(),
        diff: [StateDiffEntry],
        operations: [SimulatorOperation],
        warnings: [String] = []
    ) {
        self.profileName = profileName
        self.targetUDID = targetUDID
        self.generatedAt = generatedAt
        self.diff = diff
        self.operations = operations
        self.warnings = warnings
    }

    public var hasChanges: Bool { !diff.isEmpty }
    public var requiresConfirmation: Bool { operations.contains { $0.requiresConfirmation } }
    public var maximumRisk: OperationRisk { operations.lazy.map(\.risk).max() ?? .readOnly }

    public func validate() throws {
        guard SimulatorDevice.isConcreteID(targetUDID) else {
            throw StateCoreError.invalidPlan("targetUDID must identify one simulator")
        }
        var ids = Set<String>()
        for operation in operations {
            guard operation.targetUDID == targetUDID else {
                throw StateCoreError.invalidPlan("every operation must target plan.targetUDID")
            }
            guard !operation.id.isEmpty, ids.insert(operation.id).inserted else {
                throw StateCoreError.invalidPlan("operation IDs must be non-empty and unique")
            }
            guard operation.requiresConfirmation, operation.risk >= operation.action.risk else {
                throw StateCoreError.invalidPlan("operation \(operation.id) understates its risk or confirmation requirement")
            }
        }
    }
}
