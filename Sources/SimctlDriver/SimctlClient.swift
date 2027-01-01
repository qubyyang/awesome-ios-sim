import Foundation
import SimulatorStateCore

public enum SimctlDriverError: Error, Equatable, LocalizedError, Sendable {
    case processLaunch(String, String)
    case commandFailed(arguments: [String], exitCode: Int32, message: String)
    case malformedOutput(String)
    case deviceNotFound(String)
    case unsupportedPreferenceValue(String)
    case invalidStatusBarKey(String)
    case confirmationRequired
    case io(String)

    public var errorDescription: String? {
        switch self {
        case let .processLaunch(executable, message): "Could not launch \(executable): \(message)"
        case let .commandFailed(arguments, exitCode, message):
            "simctl \(arguments.joined(separator: " ")) failed (\(exitCode)): \(message)"
        case let .malformedOutput(message): "Malformed simctl output: \(message)"
        case let .deviceNotFound(udid): "Simulator not found: \(udid)"
        case let .unsupportedPreferenceValue(message): "Unsupported preference value: \(message)"
        case let .invalidStatusBarKey(key): "Invalid status bar key: \(key)"
        case .confirmationRequired: "Applying a state plan requires explicit confirmation"
        case let .io(message): "I/O error: \(message)"
        }
    }
}

public protocol SimulatorControlling: Sendable {
    func inventory() throws -> SimulatorInventory
    func snapshot(udid: String) throws -> SimulatorSnapshot
    func planningSnapshot(for profile: SimulatorStateProfile, udid: String?) throws -> SimulatorSnapshot
    func execute(_ operation: SimulatorOperation) throws -> OperationReceipt
}

public extension SimulatorControlling {
    func planningSnapshot(for profile: SimulatorStateProfile, udid: String?) throws -> SimulatorSnapshot {
        if let id = udid ?? profile.target.udid {
            return try snapshot(udid: id)
        }
        let device = try inventory().device(matching: profile.target)
        return try snapshot(udid: device.udid)
    }
}

private extension SimulatorInventory {
    func device(matching selector: SimulatorSelector, udid: String? = nil) throws -> SimulatorDevice {
        if let id = udid ?? selector.udid {
            guard let device = devices.first(where: { $0.udid == id }) else {
                throw SimctlDriverError.deviceNotFound(id)
            }
            guard selector.matches(device) else {
                throw StateCoreError.targetMismatch("profile selector does not match \(id)")
            }
            return device
        }
        let matches = devices.filter(selector.matches)
        guard let device = matches.first else {
            throw SimctlDriverError.deviceNotFound("no device matches profile selector")
        }
        guard matches.count == 1 else {
            let options = matches.map { "\($0.name) (\($0.udid))" }.joined(separator: ", ")
            throw StateCoreError.targetMismatch("multiple simulators match; specify a UDID from: \(options)")
        }
        return device
    }
}

public struct SimctlClient: SimulatorControlling {
    public static let xcrunPath = "/usr/bin/xcrun"

    private let executor: any CommandExecuting
    private let environment: [String: String]

    public init(
        executor: any CommandExecuting = FoundationCommandExecutor(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.executor = executor
        self.environment = environment
    }

    public func inventory() throws -> SimulatorInventory {
        let result = try run(["list", "--json"])
        guard result.succeeded else { throw commandError(result) }
        return try SimctlOutputParser.inventory(
            data: Data(result.standardOutput.utf8),
            developerDirectory: environment["DEVELOPER_DIR"]
        )
    }

    public func snapshot(udid: String) throws -> SimulatorSnapshot {
        let device = try inventory().device(matching: .init(udid: udid))
        return try snapshot(device: device, includeApplications: true)
    }

    public func planningSnapshot(for profile: SimulatorStateProfile, udid: String? = nil) throws -> SimulatorSnapshot {
        let device = try inventory().device(matching: profile.target, udid: udid)
        let erase = profile.spec.eraseBeforeApply
        return try snapshot(
            device: device,
            includeApplications: !erase && !profile.spec.applications.isEmpty,
            preferences: erase ? [] : profile.spec.preferences
        )
    }

    private func snapshot(
        device: SimulatorDevice,
        includeApplications: Bool,
        preferences: [PreferenceValue] = []
    ) throws -> SimulatorSnapshot {
        guard device.isAvailable, device.state == .booted || device.state == .shutdown else {
            throw StateCoreError.targetMismatch("simulator \(device.udid) is unavailable or still changing state")
        }
        var capabilities = SimulatorSnapshot.defaultCapabilities
        let applications = includeApplications ? try installedApplications(udid: device.udid) : nil
        if applications == nil {
            capabilities["applications"] = StateCapability(
                support: .bestEffort,
                readable: false,
                writable: true,
                note: includeApplications
                    ? "Installed apps could not be read; mutations remain available."
                    : "This plan does not require installed app discovery."
            )
        }

        var observed: [PreferenceValue] = []
        if device.state == .booted, !preferences.isEmpty {
            observed = readPreferences(preferences, udid: device.udid)
            capabilities["preferences"] = StateCapability(
                support: .bestEffort,
                readable: observed.count == preferences.count,
                writable: true,
                note: "Read \(observed.count) of \(preferences.count) requested preference keys."
            )
        }

        return SimulatorSnapshot(
            device: device,
            state: SimulatorManagedState(
                power: device.state == .booted ? .booted : .shutdown,
                applications: applications ?? [],
                preferences: observed
            ),
            capabilities: capabilities
        )
    }

    private func readPreferences(_ preferences: [PreferenceValue], udid: String) -> [PreferenceValue] {
        let domains = Dictionary(grouping: preferences, by: \.domain)
        var observed: [PreferenceValue] = []
        for (domain, requested) in domains.sorted(by: { $0.key < $1.key }) {
            guard !domain.utf8.contains(0), let values = try? readDomain(domain, udid: udid).values else { continue }
            for preference in requested {
                if let value = SimctlOutputParser.preference(preference.key, in: values) {
                    observed.append(.init(domain: domain, key: preference.key, value: value))
                }
            }
        }
        return observed
    }

    private func readDomain(_ domain: String, udid: String) throws -> (command: CommandResult, values: [String: Any]?) {
        let command = try run(["spawn", udid, "defaults", "export", domain, "-"])
        let values = command.succeeded ? SimctlOutputParser.preferenceDomain(command.standardOutput) : nil
        return (command, values)
    }

    private func installedApplications(udid: String) throws -> [InstalledApplication]? {
        for arguments in [["listapps", "--json", udid], ["listapps", udid]] {
            let result = try run(arguments)
            if result.succeeded,
               let apps = try? SimctlOutputParser.applications(data: Data(result.standardOutput.utf8)) {
                return apps
            }
        }
        return nil
    }

    public func execute(_ operation: SimulatorOperation) throws -> OperationReceipt {
        let arguments = try Self.commandArguments(for: operation)
        let startedAt = StateTimestamp.now()
        var commands: [[String]] = []
        var alreadyAbsent = false
        if operation.action == .setPreference, operation.arguments["value"] == .null {
            // defaults delete fails for a missing key. A saved or offline plan
            // can outlive the key, even when the initial snapshot was accurate.
            let domain = try Self.requiredString("domain", operation)
            let key = try Self.requiredString("key", operation)
            let (probe, values) = try readDomain(domain, udid: operation.targetUDID)
            // Keep the command in the receipt, never the entire preference domain.
            commands.append(["xcrun"] + probe.arguments)
            if let values { alreadyAbsent = values[key] == nil }
        }
        var results: [CommandResult] = []
        if !alreadyAbsent {
            let result = try run(arguments)
            results.append(result)
            if operation.action == .boot, result.succeeded {
                results.append(try run(["bootstatus", operation.targetUDID, "-b"]))
            }
        }
        return OperationReceipt(
            operationID: operation.id,
            action: operation.action,
            targetUDID: operation.targetUDID,
            commands: commands + results.map { ["xcrun"] + $0.arguments },
            exitCode: results.last?.exitCode ?? 0,
            standardOutput: alreadyAbsent
                ? "Preference already absent."
                : results.map(\.standardOutput).filter { !$0.isEmpty }.joined(separator: "\n"),
            standardError: results.map(\.standardError).filter { !$0.isEmpty }.joined(separator: "\n"),
            startedAt: startedAt,
            finishedAt: StateTimestamp.now()
        )
    }

    static func commandArguments(for operation: SimulatorOperation) throws -> [String] {
        let udid = operation.targetUDID
        guard SimulatorDevice.isConcreteID(udid) else {
            throw StateCoreError.invalidPlan("operation \(operation.id) must target one simulator")
        }
        func checkKeys(_ allowed: Set<String>) throws {
            let unknown = operation.arguments.keys.filter { !allowed.contains($0) }.sorted()
            guard unknown.isEmpty else {
                throw StateCoreError.invalidPlan("unknown arguments for \(operation.id): \(unknown.joined(separator: ", "))")
            }
        }

        let arguments: [String]
        switch operation.action {
        case .erase, .boot, .shutdown:
            try checkKeys([])
            arguments = [operation.action.rawValue, udid]
        case .installApplication:
            try checkKeys(["sourcePath", "bundleIdentifier"])
            if operation.arguments["bundleIdentifier"] != nil {
                _ = try requiredString("bundleIdentifier", operation)
            }
            arguments = ["install", udid, try requiredString("sourcePath", operation)]
        case .uninstallApplication, .terminateApplication:
            try checkKeys(["bundleIdentifier"])
            let command = operation.action == .uninstallApplication ? "uninstall" : "terminate"
            arguments = [command, udid, try requiredString("bundleIdentifier", operation)]
        case .launchApplication:
            try checkKeys(["bundleIdentifier", "launchArguments"])
            var result = ["launch", udid, try requiredString("bundleIdentifier", operation)]
            if let launchArguments = operation.arguments["launchArguments"] {
                guard case let .array(values) = launchArguments else {
                    throw StateCoreError.invalidPlan("launchArguments must be an array of strings")
                }
                for value in values {
                    guard case let .string(argument) = value else {
                        throw StateCoreError.invalidPlan("launchArguments must be an array of strings")
                    }
                    result.append(argument)
                }
            }
            arguments = result
        case .setPreference:
            try checkKeys(["domain", "key", "value"])
            let domain = try requiredString("domain", operation)
            let key = try requiredString("key", operation)
            guard let value = operation.arguments["value"] else {
                throw SimctlDriverError.unsupportedPreferenceValue("missing value")
            }
            arguments = ["spawn", udid, "defaults"] + (try preferenceArguments(domain: domain, key: key, value: value))
        case .setStatusBar:
            try SimulatorStateProfile.validateStatusBar(operation.arguments)
            var result = ["status_bar", udid, "override"]
            for (key, value) in operation.arguments.sorted(by: { $0.key < $1.key }) {
                result.append("--\(key)")
                result.append(try scalarString(value))
            }
            arguments = result
        }
        guard !arguments.contains(where: { $0.utf8.contains(0) }) else {
            throw StateCoreError.invalidPlan("operation \(operation.id) contains a null byte")
        }
        return arguments
    }

    private static func preferenceArguments(domain: String, key: String, value: JSONValue) throws -> [String] {
        if value == .null { return ["delete", domain, key] }
        var arguments = ["write", domain, key]
        if case let .array(values) = value {
            arguments.append("-array")
            for element in values {
                try appendScalar(element, to: &arguments)
            }
        } else {
            try appendScalar(value, to: &arguments)
        }
        return arguments
    }

    // defaults treats every untyped array element as a string.
    private static func appendScalar(_ value: JSONValue, to arguments: inout [String]) throws {
        switch value {
        case .bool: arguments.append("-bool")
        case .integer: arguments.append("-int")
        case let .number(number):
            guard number.isFinite else { throw SimctlDriverError.unsupportedPreferenceValue("non-finite number") }
            // defaults -float rounds to single precision. A plist real retains the Double.
            if Double(Float(number)) != number {
                arguments.append("<real>\(number)</real>")
                return
            }
            arguments.append("-float")
        case .string: arguments.append("-string")
        case .null, .array, .object:
            throw SimctlDriverError.unsupportedPreferenceValue("expected a scalar value")
        }
        arguments.append(try scalarString(value))
    }

    private static func scalarString(_ value: JSONValue) throws -> String {
        switch value {
        case let .bool(value): String(value)
        case let .integer(value): String(value)
        case let .number(value): String(value)
        case let .string(value): value
        case .null, .array, .object:
            throw SimctlDriverError.unsupportedPreferenceValue("expected a scalar value")
        }
    }

    private static func requiredString(_ key: String, _ operation: SimulatorOperation) throws -> String {
        guard let value = operation.arguments[key]?.stringValue, !value.isEmpty else {
            throw StateCoreError.invalidPlan("operation \(operation.id) is missing \(key)")
        }
        return value
    }

    private func run(_ simctlArguments: [String]) throws -> CommandResult {
        try executor.run(executable: Self.xcrunPath, arguments: ["simctl"] + simctlArguments)
    }

    private func commandError(_ result: CommandResult) -> SimctlDriverError {
        SimctlDriverError.commandFailed(
            arguments: Array(result.arguments.dropFirst()),
            exitCode: result.exitCode,
            message: result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
