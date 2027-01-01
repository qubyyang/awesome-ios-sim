import Foundation
import Testing
import SimulatorStateCore
@testable import SimctlDriver

private let listFixture = #"""
{
  "runtimes": [{
    "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-0",
    "name": "iOS 27.0",
    "version": "27.0",
    "isAvailable": true
  }],
  "devices": {
    "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [{
      "udid": "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
      "name": "iPhone 17 Pro",
      "state": "Shutdown",
      "isAvailable": true,
      "dataPath": "/tmp/device"
    }]
  }
}
"""#

private let appsFixture = #"""
{
  "com.example.app": {
    "CFBundleIdentifier": "com.example.app",
    "BundlePath": "/tmp/Example.app"
  }
}
"""#

@Test func parsesInventoryAndApplications() throws {
    let executor = StubExecutor { arguments in
        if arguments == ["simctl", "list", "--json"] {
            return .success(arguments, listFixture)
        }
        if arguments == ["simctl", "listapps", "--json", "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"] {
            return .success(arguments, appsFixture)
        }
        return .failure(arguments, "unexpected command")
    }
    let client = SimctlClient(executor: executor, environment: ["DEVELOPER_DIR": "/Applications/Xcode.app"])

    let inventory = try client.inventory()
    #expect(inventory.devices.count == 1)
    #expect(inventory.devices[0].runtimeIdentifier == "com.apple.CoreSimulator.SimRuntime.iOS-27-0")
    #expect(inventory.developerDirectory == "/Applications/Xcode.app")

    let snapshot = try client.snapshot(udid: inventory.devices[0].udid)
    #expect(snapshot.state.applications.map(\.bundleIdentifier) == ["com.example.app"])
    #expect(snapshot.state.power == .shutdown)
}

@Test func planningReadsInventoryOnceAndSkipsUnneededAppDiscovery() throws {
    let executor = StubExecutor { arguments in
        .success(arguments, arguments[1] == "list" ? listFixture : appsFixture)
    }
    let client: any SimulatorControlling = SimctlClient(executor: executor)
    let target = SimulatorSelector(name: "iPhone 17 Pro")
    let app = ApplicationSpec(bundleIdentifier: "com.example.app")
    for spec in [DesiredSimulatorState(power: .booted), .init(eraseBeforeApply: true, applications: [app])] {
        let profile = SimulatorStateProfile(metadata: .init(name: "skip"), target: target, spec: spec)
        let snapshot = try client.planningSnapshot(for: profile, udid: nil)
        #expect(snapshot.capabilities["applications"]?.readable == false)
    }
    let profile = SimulatorStateProfile(
        metadata: .init(name: "apps"), target: target, spec: .init(applications: [app])
    )
    let snapshot = try client.planningSnapshot(for: profile, udid: nil)
    let plan = try StatePlanner().makePlan(profile: profile, current: snapshot)
    #expect(plan.operations.isEmpty)
    let inventoryCommand = ["simctl", "list", "--json"]
    #expect(executor.commands == [
        inventoryCommand, inventoryCommand, inventoryCommand,
        ["simctl", "listapps", "--json", snapshot.device.udid],
    ])
}

@Test func planningResolvesOneAvailableDeviceBeforeProbingIt() throws {
    let devices = #"""
    {"runtimes":[],"devices":{"iOS":[
        {"udid":"A","name":"Shared","state":"Booted"},
        {"udid":"B","name":"Shared","state":"Shutdown"},
        {"udid":"C","name":"Other","state":"Booted"},
        {"udid":"D","name":"Shared","state":"Shutdown","isAvailable":false},
        {"udid":"E","name":"Shared","state":"Creating"}
    ]}}
    """#
    let list = ["simctl", "list", "--json"]
    let executor = StubExecutor { .success($0, $0 == list ? devices : appsFixture) }
    let client = SimctlClient(executor: executor)
    let profile = SimulatorStateProfile(
        metadata: .init(name: "selection"), target: .init(name: "Shared"),
        spec: .init(applications: [.init(bundleIdentifier: "com.example.app")])
    )
    let rejected: [String?] = [nil, "C", "D", "E"]
    for id in rejected {
        #expect(throws: StateCoreError.self) { try client.planningSnapshot(for: profile, udid: id) }
    }
    #expect(executor.commands == Array(repeating: list, count: rejected.count))
    let snapshot = try client.planningSnapshot(for: profile, udid: "B")
    #expect(snapshot.device.udid == "B")
    #expect(executor.commands.last == ["simctl", "listapps", "--json", "B"])
}

@Test func appReadbackFallsBackToPlistAndReportsMalformedOutput() throws {
    #expect(throws: SimctlDriverError.self) {
        try SimctlOutputParser.applications(data: Data(" \n\t".utf8))
    }
    let udid = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
    let duplicate = #"{"a":{"CFBundleIdentifier":"app"},"b":{"CFBundleIdentifier":"app"}}"#
    let executor = StubExecutor { arguments in
        if arguments[1] == "list" { return .success(arguments, listFixture) }
        if arguments.contains("--json") { return .success(arguments, duplicate) }
        return .success(arguments, #"{"com.example.a" = {Bundle = "/App.app";};}"#)
    }
    let snapshot = try SimctlClient(executor: executor).snapshot(udid: udid)
    #expect(snapshot.state.applications == [.init(bundleIdentifier: "com.example.a", bundlePath: "/App.app")])
    #expect(executor.commands.last == ["simctl", "listapps", udid])

    let unreadable = StubExecutor { arguments in
        .success(arguments, arguments[1] == "list" ? listFixture : #"{"apps":[]}"#)
    }
    let fallback = try SimctlClient(executor: unreadable).snapshot(udid: udid)
    #expect(fallback.capabilities["applications"]?.readable == false)
    #expect(fallback.capabilities["applications"]?.writable == true)
}

private let preferencesFixture = """
<plist version="1.0"><dict>
    <key>switch</key><true/>
    <key>types</key><array><integer>1</integer><false/><real>0.1</real><string>true</string></array>
    <key>unmanaged</key><string>do not include this value</string>
    <key>blob</key><data>YWJj</data>
</dict></plist>
"""

@Test func planningReadsOnlyManagedPreferencesOncePerDomainWhenBooted() throws {
    let booted = listFixture.replacingOccurrences(of: "Shutdown", with: "Booted")
    let executor = StubExecutor { arguments in
        .success(arguments, arguments[1] == "list" ? booted : preferencesFixture)
    }
    let preferences: [PreferenceValue] = [
        .init(domain: "example", key: "switch", value: .bool(true)),
        .init(domain: "example", key: "types", value: .array([.integer(1), .bool(false), .number(0.1), .string("true")])),
        .init(domain: "example", key: "missing", value: .null),
    ]
    let target = SimulatorSelector(name: "iPhone 17 Pro")
    let profile = SimulatorStateProfile(
        metadata: .init(name: "matching"), target: target, spec: .init(preferences: preferences)
    )
    let client = SimctlClient(executor: executor)
    let snapshot = try client.planningSnapshot(for: profile)
    #expect(snapshot.state.preferences == preferences)
    #expect(snapshot.capabilities["preferences"]?.support == .bestEffort)
    #expect(snapshot.capabilities["preferences"]?.readable == true)
    #expect(try StatePlanner().makePlan(profile: profile, current: snapshot).operations.isEmpty)

    let erase = SimulatorStateProfile(
        metadata: .init(name: "erase"), target: target, spec: .init(eraseBeforeApply: true, preferences: preferences)
    )
    #expect(try client.planningSnapshot(for: erase).state.preferences.isEmpty)
    #expect(executor.commands == [
        ["simctl", "list", "--json"],
        ["simctl", "spawn", snapshot.device.udid, "defaults", "export", "example", "-"],
        ["simctl", "list", "--json"],
    ])

    let offline = StubExecutor { .success($0, listFixture) }
    #expect(try SimctlClient(executor: offline).planningSnapshot(for: profile).state.preferences.isEmpty)
    #expect(offline.commands.count == 1)
}

@Test func unreadablePreferencesAreDistinctFromConfirmedMissingKeys() throws {
    #expect(SimctlOutputParser.preferenceDomain(" \n\t") == nil)
    #expect(SimctlOutputParser.preference("overflow", in: ["overflow": NSNumber(value: UInt64.max)]) == nil)
    let booted = listFixture.replacingOccurrences(of: "Shutdown", with: "Booted")
    let executor = StubExecutor { arguments in
        if arguments[1] == "list" { return .success(arguments, booted) }
        if arguments.contains("malformed") { return .success(arguments, "not a plist") }
        if arguments.contains("failed") { return .failure(arguments, "unavailable") }
        return .success(arguments, preferencesFixture)
    }
    let profile = SimulatorStateProfile(
        metadata: .init(name: "partial"), target: .init(name: "iPhone 17 Pro"),
        spec: .init(preferences: [
            .init(domain: "example", key: "missing", value: .null),
            .init(domain: "example", key: "blob", value: .null),
            .init(domain: "example", key: "switch", value: .integer(1)),
            .init(domain: "malformed", key: "key", value: .null),
            .init(domain: "failed", key: "key", value: .bool(true)),
        ])
    )
    let snapshot = try SimctlClient(executor: executor).planningSnapshot(for: profile)
    #expect(snapshot.capabilities["preferences"]?.readable == false)
    #expect(snapshot.state.preferences.count == 2)
    #expect(executor.commands.count == 4)
    let plan = try StatePlanner().makePlan(profile: profile, current: snapshot)
    #expect(plan.diff.map(\.path) == [
        "spec.preferences[example.blob]", "spec.preferences[example.switch]",
        "spec.preferences[failed.key]", "spec.preferences[malformed.key]",
    ])
    #expect(plan.operations.count == 4)
}

@Test func deletingAPreferenceIsIdempotentAndDoesNotLogOtherPreferences() throws {
    for key in ["missing", "switch", "unreadable"] {
        let executor = StubExecutor { arguments in
            if key == "unreadable" { return .failure(arguments, "unavailable") }
            return .success(arguments, arguments.contains("export") ? preferencesFixture : "")
        }
        let operation = SimulatorOperation(
            id: "reset", action: .setPreference, targetUDID: "DEVICE",
            arguments: ["domain": .string("example"), "key": .string(key), "value": .null],
            risk: .reversible, requiresConfirmation: true, reason: "fixture"
        )
        let receipt = try SimctlClient(executor: executor).execute(operation)
        #expect(receipt.succeeded == (key != "unreadable"))
        #expect(receipt.commands == executor.commands.map { ["xcrun"] + $0 })
        #expect(!receipt.standardOutput.contains("unmanaged"))
        #expect(executor.commands.count == (key == "missing" ? 1 : 2))
        if key != "missing" {
            #expect(executor.commands.last == ["simctl", "spawn", "DEVICE", "defaults", "delete", "example", key])
        }
    }
}

@Test func mapsPreferenceWithoutShellInterpolation() throws {
    let executor = StubExecutor { arguments in .success(arguments) }
    let client = SimctlClient(executor: executor)
    let operation = SimulatorOperation(
        id: "001-setPreference",
        action: .setPreference,
        targetUDID: "DEVICE",
        arguments: [
            "domain": .string("com.example.app"),
            "key": .string("greeting"),
            "value": .string("hello; rm -rf /"),
        ],
        risk: .reversible,
        requiresConfirmation: true,
        reason: "test"
    )

    let receipt = try client.execute(operation)
    #expect(receipt.commands == [[
        "xcrun", "simctl", "spawn", "DEVICE", "defaults", "write",
        "com.example.app", "greeting", "-string", "hello; rm -rf /",
    ]])
}

@Test func preferenceArraysPreserveScalarTypesAndLiteralFlags() throws {
    let values: [JSONValue] = [.bool(true), .integer(2), .number(1.5), .number(0.1), .string("true"), .string("-bool")]
    let operation = SimulatorOperation(
        id: "mixed", action: .setPreference, targetUDID: "DEVICE",
        arguments: ["domain": .string("example"), "key": .string("values"), "value": .array(values)],
        risk: .reversible, requiresConfirmation: true, reason: "fixture"
    )
    #expect(try SimctlClient.commandArguments(for: operation) == [
        "spawn", "DEVICE", "defaults", "write", "example", "values", "-array",
        "-bool", "true", "-int", "2", "-float", "1.5", "<real>0.1</real>", "-string", "true", "-string", "-bool",
    ])
}

@Test func executorCapturesOutputLargerThanAPipeBuffer() throws {
    let result = try FoundationCommandExecutor().run(executable: "/usr/bin/printf", arguments: ["%0131072d", "1"])
    #expect(result.succeeded)
    #expect(result.standardOutput.utf8.count == 131_072)
    #expect(result.standardOutput.hasSuffix("01"))
    #expect(result.standardError.isEmpty)
}

@Test func bootWaitsUntilSimulatorIsReady() throws {
    let executor = StubExecutor { arguments in .success(arguments) }
    let client = SimctlClient(executor: executor)
    let operation = SimulatorOperation(
        id: "001-boot",
        action: .boot,
        targetUDID: "DEVICE",
        risk: .reversible,
        requiresConfirmation: true,
        reason: "test"
    )

    let receipt = try client.execute(operation)
    #expect(receipt.commands == [
        ["xcrun", "simctl", "boot", "DEVICE"],
        ["xcrun", "simctl", "bootstatus", "DEVICE", "-b"],
    ])
}

@Test func applicationPlanPreservesTargetsArgumentsAndUninstallRisk() throws {
    let profile = SimulatorStateProfile(
        metadata: .init(name: "apps"), target: .init(udid: "DEVICE"),
        spec: .init(applications: [
            .init(bundleIdentifier: "old", presence: .absent),
            .init(bundleIdentifier: "active", running: false),
            .init(bundleIdentifier: "new", sourcePath: "/tmp/New App.app", running: true,
                  launchArguments: ["--title", "two words"]),
        ])
    )
    let current = SimulatorSnapshot(
        device: .init(udid: "DEVICE", name: "Phone", state: .booted, runtimeIdentifier: "iOS"),
        state: .init(power: .booted, applications: [
            .init(bundleIdentifier: "active", running: true), .init(bundleIdentifier: "old"),
        ])
    )
    let plan = try StatePlanner().makePlan(profile: profile, current: current)
    try plan.validate()
    #expect(plan.operations.map(\.risk) == [.reversible, .reversible, .reversible, .destructive])
    #expect(try plan.operations.map(SimctlClient.commandArguments) == [
        ["terminate", "DEVICE", "active"],
        ["install", "DEVICE", "/tmp/New App.app"],
        ["launch", "DEVICE", "new", "--title", "two words"],
        ["uninstall", "DEVICE", "old"],
    ])
}

@Test func applyDefaultsToDryRunAndStopsOnFailure() throws {
    let controller = StubController(exitCodes: [0, 7, 0])
    let applier = SimulatorPlanApplier(controller: controller)
    let operations = (1...3).map { index in
        SimulatorOperation(
            id: "00\(index)-boot",
            action: .boot,
            targetUDID: "DEVICE",
            risk: .reversible,
            requiresConfirmation: true,
            reason: "test"
        )
    }
    let plan = SimulatorStatePlan(
        profileName: "test",
        targetUDID: "DEVICE",
        diff: [],
        operations: operations
    )

    let dryRun = try applier.apply(plan, confirmed: false)
    #expect(dryRun.status == .dryRun)
    #expect(controller.executionCount == 0)

    let applied = try applier.apply(plan, confirmed: true)
    #expect(applied.status == .failed)
    #expect(applied.receipts.count == 2)
    #expect(controller.executionCount == 2)
}

@Test func missingInstallSourceStopsConfirmedApplyBeforeErase() throws {
    let source = FileManager.default.temporaryDirectory
        .appendingPathComponent("Example \(UUID().uuidString).app", isDirectory: true)
    let controller = StubController(exitCodes: [0, 0])
    let applier = SimulatorPlanApplier(controller: controller)
    let plan = SimulatorStatePlan(profileName: "reinstall", targetUDID: "DEVICE", diff: [], operations: [
        .init(id: "erase", action: .erase, targetUDID: "DEVICE", risk: .destructive,
              requiresConfirmation: true, reason: "fixture"),
        .init(id: "install", action: .installApplication, targetUDID: "DEVICE",
              arguments: ["sourcePath": .string(source.path)], risk: .reversible,
              requiresConfirmation: true, reason: "fixture"),
    ])

    #expect(try applier.apply(plan, confirmed: false).status == .dryRun)
    let report = try applier.apply(plan, confirmed: true)
    #expect(report.status == .failed)
    #expect(report.receipts.isEmpty)
    #expect(report.failure?.contains(source.path) == true)
    #expect(controller.executionCount == 0)

    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: source) }
    #expect(try applier.apply(plan, confirmed: true).status == .succeeded)
    #expect(controller.executionCount == 2)
}

@Test func invalidPlanFailsBeforeAnyCommandEvenWhenConfirmed() throws {
    let controller = StubController(exitCodes: [0, 0])
    let applier = SimulatorPlanApplier(controller: controller)
    func operation(
        _ action: SimulatorOperationAction,
        _ args: [String: JSONValue] = [:],
        id: String = "second",
        target: String = "DEVICE",
        risk: OperationRisk = .reversible
    ) -> SimulatorOperation {
        .init(id: id, action: action, targetUDID: target, arguments: args,
              risk: risk, requiresConfirmation: true, reason: "fixture")
    }
    let first = operation(.erase, id: "first", risk: .destructive)
    let invalid = [
        operation(.boot, id: "first"),
        operation(.boot, target: "OTHER"),
        operation(.erase),
        operation(.installApplication),
        operation(.boot, ["extra": .bool(true)]),
        operation(.launchApplication, ["bundleIdentifier": .string("app"), "launchArguments": .array([.integer(0)])]),
        operation(.terminateApplication, ["bundleIdentifier": .string("a\0b")]),
        operation(.setStatusBar, ["batteryLevel": .integer(101)]),
        operation(.setStatusBar, ["unknown": .integer(1)]),
        operation(.setPreference, ["domain": .string("x"), "key": .string("y"), "value": .array([.null])]),
    ]
    for second in invalid {
        let plan = SimulatorStatePlan(profileName: "preflight", targetUDID: "DEVICE", diff: [], operations: [first, second])
        for confirmed in [false, true] {
            #expect(throws: Error.self) { try applier.apply(plan, confirmed: confirmed) }
        }
    }
    for id in ["", "all", "booted", "--help", " "] {
        let plan = SimulatorStatePlan(profileName: "single", targetUDID: id, diff: [], operations: [
            operation(.erase, target: id, risk: .destructive),
        ])
        #expect(throws: StateCoreError.self) { try applier.apply(plan, confirmed: true) }
    }
    #expect(controller.executionCount == 0)
}

private final class StubExecutor: CommandExecuting, @unchecked Sendable {
    private let handler: ([String]) -> CommandResult
    private let lock = NSLock()
    private var history: [[String]] = []

    var commands: [[String]] { lock.withLock { history } }

    init(handler: @escaping ([String]) -> CommandResult) {
        self.handler = handler
    }

    func run(executable: String, arguments: [String]) throws -> CommandResult {
        lock.withLock { history.append(arguments) }
        return handler(arguments)
    }
}

private extension CommandResult {
    static func success(_ arguments: [String], _ output: String = "") -> CommandResult {
        CommandResult(executable: SimctlClient.xcrunPath, arguments: arguments, exitCode: 0, standardOutput: output)
    }

    static func failure(_ arguments: [String], _ error: String) -> CommandResult {
        CommandResult(executable: SimctlClient.xcrunPath, arguments: arguments, exitCode: 1, standardError: error)
    }
}

private final class StubController: SimulatorControlling, @unchecked Sendable {
    private let exitCodes: [Int32]
    private let lock = NSLock()
    private var count = 0

    init(exitCodes: [Int32]) {
        self.exitCodes = exitCodes
    }

    var executionCount: Int {
        lock.withLock { count }
    }

    func inventory() throws -> SimulatorInventory {
        SimulatorInventory(runtimes: [], devices: [])
    }

    func snapshot(udid: String) throws -> SimulatorSnapshot {
        throw SimctlDriverError.deviceNotFound(udid)
    }

    func execute(_ operation: SimulatorOperation) throws -> OperationReceipt {
        let code = lock.withLock { () -> Int32 in
            let code = exitCodes[count]
            count += 1
            return code
        }
        return OperationReceipt(
            operationID: operation.id,
            action: operation.action,
            targetUDID: operation.targetUDID,
            commands: [],
            exitCode: code,
            standardOutput: "",
            standardError: code == 0 ? "" : "failed",
            startedAt: "start",
            finishedAt: "finish"
        )
    }
}
