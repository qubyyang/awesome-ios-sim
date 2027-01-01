import Foundation
import Testing
import SimctlDriver
import SimulatorStateCore
@testable import SimulatorMCP

@Test func currentDiscoveryIsStatelessAndAdvertisesTools() throws {
    let server = MCPServer(toolHandler: NoopToolHandler())
    let response = try send(server, method: "server/discover", params: currentParams())
    let result = try object(response["result"])

    #expect(result["resultType"] == .string("complete"))
    #expect(result["supportedVersions"] == .array([.string("2026-07-28")]))
    #expect(try object(result["capabilities"])["tools"] != nil)
    #expect(try object(result["_meta"])["io.modelcontextprotocol/serverInfo"] != nil)
}

@Test func currentToolsListWorksWithoutInitialize() throws {
    let server = MCPServer(toolHandler: NoopToolHandler())
    let response = try send(server, method: "tools/list", params: currentParams())
    let result = try object(response["result"])
    let tools = try array(result["tools"])

    #expect(result["resultType"] == .string("complete"))
    #expect(tools.count == 1)
    #expect(try object(tools[0])["name"] == .string("test_tool"))
}

@Test func currentRequestsRejectMissingMetadata() throws {
    let server = MCPServer(toolHandler: NoopToolHandler())
    let response = try send(server, method: "tools/list", params: [:])
    let error = try object(response["error"])

    #expect(error["code"] == .integer(-32602))
}

@Test func clientInfoIsOptionalAndValidatedWhenProvided() throws {
    let server = MCPServer(toolHandler: NoopToolHandler())
    var meta: [String: JSONValue] = [
        "io.modelcontextprotocol/protocolVersion": .string(MCPServer.currentVersion),
        "io.modelcontextprotocol/clientCapabilities": .object([:]),
    ]
    let valid = try send(server, method: "tools/list", params: ["_meta": .object(meta)])
    #expect(valid["result"] != nil)
    meta["io.modelcontextprotocol/clientInfo"] = .object(["name": .string("test")])
    let invalid = try send(server, method: "tools/list", params: ["_meta": .object(meta)])
    #expect(try object(invalid["error"])["code"] == .integer(-32602))
}

@Test func distinguishesParseErrorsInvalidRequestsAndNotifications() throws {
    let server = MCPServer(toolHandler: NoopToolHandler())
    let cases: [(String, Int, JSONValue?)] = [
        ("{", -32700, nil),
        (#"{"jsonrpc":"2.0","id":1}"#, -32600, .integer(1)),
        (#"{"method":"ping","id":"invalid"}"#, -32600, .string("invalid")),
        (#"{"jsonrpc":"2.0","method":"ping","id":null}"#, -32600, nil),
        (#"{"jsonrpc":"2.0","method":"ping","id":true}"#, -32600, nil),
        (#"{"jsonrpc":"2.0","method":"ping","id":1,"params":[]}"#, -32602, .integer(1)),
    ]
    for (line, code, id) in cases {
        let data = try #require(server.handle(line: Data(line.utf8)))
        let response = try JSONDecoder().decode([String: JSONValue].self, from: data)
        #expect(response["id"] == id)
        #expect(try object(response["error"])["code"] == .integer(code))
    }
    let notification = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
    #expect(server.handle(line: Data(notification.utf8)) == nil)
    let ping = try send(server, method: "ping", params: currentParams(), id: .string("next"))
    #expect(ping["id"] == .string("next"))
    #expect(try object(ping["result"])["resultType"] == .string("complete"))
}

@Test func versionMismatchIncludesRequestedAndSupportedVersions() throws {
    let server = MCPServer(toolHandler: NoopToolHandler())
    let response = try send(server, method: "ping", params: ["_meta": .object([
        "io.modelcontextprotocol/protocolVersion": .string("unknown"),
        "io.modelcontextprotocol/clientCapabilities": .object([:]),
    ])])
    let error = try object(response["error"])
    let data = try object(error["data"])
    #expect(error["code"] == .integer(-32022))
    #expect(data["requested"] == .string("unknown"))
    #expect(try array(data["supported"]).contains(.string(MCPServer.currentVersion)))
}

@Test func presetOutputMatchesTheAdvertisedSchemaAcrossProtocolVersions() throws {
    let server = MCPServer(toolHandler: SimulatorToolService(controller: MCPStubController()))
    let expected = try encodedValue(SimulatorStatePresetCatalog.descriptors)
    for version in [MCPServer.currentVersion] + MCPServer.legacyVersions {
        let modern = version == MCPServer.currentVersion
        if !modern {
            _ = try send(server, method: "initialize", params: ["protocolVersion": .string(version)])
        }
        var params = modern ? currentParams() : ["_meta": .object(["progressToken": .integer(1)])]
        let list = try send(server, method: "tools/list", params: params)
        let tools = try array(object(list["result"])["tools"]).map { try object($0) }
        let definition = try #require(tools.first { $0["name"] == .string("simulator_presets") })
        #expect(try object(definition["outputSchema"])["type"] == .string(modern ? "array" : "object"))
        params["name"] = .string("simulator_presets")
        let response = try send(server, method: "tools/call", params: params)
        let result = try object(response["result"])
        let structured = modern ? expected : JSONValue.object(["result": expected])
        #expect(result["structuredContent"] == structured)
        if version == "2024-11-05" {
            let content = try array(result["content"])
            let text = try #require(try object(content.last)["text"]?.stringValue)
            #expect(try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) == structured)
        }
        params["arguments"] = .object(["typo": .bool(true)])
        let invalid = try send(server, method: "tools/call", params: params)
        let failure = try object(invalid["result"])
        #expect(failure["isError"] == .bool(true))
        #expect(failure["structuredContent"] == nil)
        #expect(try object(array(failure["content"]).first)["text"]?.stringValue?.contains("typo") == true)
    }
}

@Test func legacyInitializeEnablesHandshakeEraRequests() throws {
    let server = MCPServer(toolHandler: NoopToolHandler())
    let initialize = try send(server, method: "initialize", params: [
        "protocolVersion": .string("2025-11-25"),
        "capabilities": .object([:]),
        "clientInfo": .object(["name": .string("test"), "version": .string("1")]),
    ])
    #expect(try object(initialize["result"])["protocolVersion"] == .string("2025-11-25"))

    let list = try send(server, method: "tools/list", params: [:], id: .integer(2))
    let result = try object(list["result"])
    #expect(result["tools"] != nil)
    #expect(result["resultType"] == nil)
}

@Test func simulatorApplyDefaultsToDryRunAndRequiresExplicitTrue() throws {
    let controller = MCPStubController()
    let service = SimulatorToolService(controller: controller)
    let server = MCPServer(toolHandler: service)
    let operation = SimulatorOperation(
        id: "001-boot",
        action: .boot,
        targetUDID: "DEVICE",
        risk: .reversible,
        requiresConfirmation: true,
        reason: "test"
    )
    let plan = SimulatorStatePlan(
        profileName: "test",
        targetUDID: "DEVICE",
        diff: [],
        operations: [operation]
    )
    let planValue = try encodedValue(plan)

    let dryRunParams = currentParams(merging: [
        "name": .string("simulator_apply"),
        "arguments": .object(["plan": planValue]),
    ])
    let dryRun = try send(server, method: "tools/call", params: dryRunParams)
    let dryRunResult = try object(dryRun["result"])
    #expect(dryRunResult["isError"] == .bool(false))
    #expect(try object(dryRunResult["structuredContent"])["status"] == .string("dryRun"))
    #expect(controller.executionCount == 0)

    for args: [String: JSONValue] in [
        ["plan": planValue, "confirm": .bool(true), "extra": .bool(true)],
        ["plan": planValue, "confirm": .string("true")],
        ["plan": planValue, "confirm": .integer(1)],
        ["plan": planValue, "confirm": .null],
    ] {
        let response = try send(server, method: "tools/call", params: currentParams(merging: [
            "name": .string("simulator_apply"), "arguments": .object(args),
        ]))
        #expect(try object(response["result"])["isError"] == .bool(true))
        #expect(controller.executionCount == 0)
    }

    let applyParams = currentParams(merging: [
        "name": .string("simulator_apply"),
        "arguments": .object(["plan": planValue, "confirm": .bool(true)]),
    ])
    let applied = try send(server, method: "tools/call", params: applyParams, id: .integer(2))
    let appliedResult = try object(applied["result"])
    #expect(try object(appliedResult["structuredContent"])["status"] == .string("succeeded"))
    #expect(controller.executionCount == 1)
}

@Test func malformedSnapshotIsAToolErrorAndServerRemainsUsable() throws {
    let server = MCPServer(toolHandler: SimulatorToolService(controller: MCPStubController()))
    let app = InstalledApplication(bundleIdentifier: "com.example")
    let snapshot = SimulatorSnapshot(
        device: .init(udid: "DEVICE", name: "Test", state: .shutdown, runtimeIdentifier: "ios"),
        state: .init(power: .shutdown, applications: [app, app])
    )
    let profile = SimulatorStateProfile(
        metadata: .init(name: "duplicate"), target: .init(udid: "DEVICE"),
        spec: .init(applications: [.init(bundleIdentifier: app.bundleIdentifier)])
    )
    let arguments = try ["profile": encodedValue(profile), "snapshot": encodedValue(snapshot)]
    let response = try send(server, method: "tools/call", params: currentParams(merging: [
        "name": .string("simulator_plan"), "arguments": .object(arguments),
    ]))
    let result = try object(response["result"])
    #expect(result["isError"] == .bool(true))
    #expect(try object(result["structuredContent"])["error"]?.stringValue?.contains("duplicate") == true)
    let ping = try send(server, method: "ping", params: currentParams())
    #expect(ping["result"] != nil)
}

@Test func simulatorPlanReportsInvalidNestedFieldsWithoutReadingLiveState() throws {
    let controller = MCPStubController()
    let server = MCPServer(toolHandler: SimulatorToolService(controller: controller))
    let profile = SimulatorStateProfile(
        metadata: .init(name: "typed"), target: .init(udid: "DEVICE"), spec: .init()
    )
    let invalid: [([String: JSONValue], String)] = [
        (["snapshot": .null], "params.arguments.snapshot"),
        (["snapshot": .object([:]), "udid": .string("DEVICE")], "either snapshot or udid"),
        (["overlays": .array([.object(["preset": .integer(1)])])], "overlays[0].preset"),
        (["overlays": .null], "params.arguments.overlays"),
    ]
    for (options, field) in invalid {
        var arguments = options
        arguments["profile"] = try encodedValue(profile)
        let response = try send(server, method: "tools/call", params: currentParams(merging: [
            "name": .string("simulator_plan"), "arguments": .object(arguments),
        ]))
        let result = try object(response["result"])
        #expect(result["isError"] == .bool(true))
        #expect(try object(result["structuredContent"])["error"]?.stringValue?.contains(field) == true)
    }
    #expect(controller.readCount == 0)
}

@Test func simulatorPlanRejectsUnknownProfileFieldsBeforeLiveRead() throws {
    let controller = MCPStubController()
    let server = MCPServer(toolHandler: SimulatorToolService(controller: controller))
    let profile: JSONValue = .object([
        "apiVersion": .string("awesome-ios-sim/v1alpha1"),
        "kind": .string("SimulatorState"),
        "metadata": .object(["name": .string("strict")]),
        "target": .object(["udid": .string("DEVICE")]),
        "spec": .object(["unknown": .bool(true)]),
    ])
    let response = try send(server, method: "tools/call", params: currentParams(merging: [
        "name": .string("simulator_plan"),
        "arguments": .object(["profile": profile]),
    ]))
    let result = try object(response["result"])

    #expect(result["isError"] == .bool(true))
    #expect(try object(result["structuredContent"])["error"]?.stringValue?.contains("unknown field") == true)
    #expect(controller.readCount == 0)
}

@Test func simulatorComposeAppliesOrderedOverlaysWithoutLiveReads() throws {
    let controller = MCPStubController()
    let service = SimulatorToolService(controller: controller)
    #expect(service.tools.map(\.name).contains("simulator_compose"))
    #expect(service.tools.map(\.name).contains("simulator_presets"))

    let server = MCPServer(toolHandler: service)
    let profile: JSONValue = .object([
        "apiVersion": .string("awesome-ios-sim/v1alpha1"),
        "kind": .string("SimulatorState"),
        "metadata": .object(["name": .string("composed")]),
        "target": .object(["udid": .string("DEVICE")]),
        "spec": .object(["power": .string("unchanged")]),
    ])
    let layer: JSONValue = .object([
        "apiVersion": .string("awesome-ios-sim/v1alpha1"),
        "kind": .string("SimulatorStateLayer"),
        "metadata": .object(["name": .string("boot")]),
        "spec": .object(["power": .string("booted")]),
    ])
    let response = try send(server, method: "tools/call", params: currentParams(merging: [
        "name": .string("simulator_compose"),
        "arguments": .object([
            "profile": profile,
            "overlays": .array([
                .object(["preset": .string("shutdown")]),
                .object(["layer": layer]),
            ]),
        ]),
    ]))
    let result = try object(response["result"])
    #expect(result["isError"] == .bool(false))
    let composed = try object(result["structuredContent"])
    let spec = try object(composed["spec"])
    #expect(spec["power"] == .string("booted"))
}

@Test func simulatorComposeRejectsAmbiguousOverlayEntries() throws {
    let controller = MCPStubController()
    let server = MCPServer(toolHandler: SimulatorToolService(controller: controller))
    let profile: JSONValue = .object([
        "apiVersion": .string("awesome-ios-sim/v1alpha1"),
        "kind": .string("SimulatorState"),
        "metadata": .object(["name": .string("strict")]),
        "target": .object(["udid": .string("DEVICE")]),
        "spec": .object([:]),
    ])
    let response = try send(server, method: "tools/call", params: currentParams(merging: [
        "name": .string("simulator_compose"),
        "arguments": .object([
            "profile": profile,
            "overlays": .array([.object([
                "preset": .string("booted"),
                "layer": .object([:]),
            ])]),
        ]),
    ]))
    let result = try object(response["result"])
    #expect(result["isError"] == .bool(true))
    #expect(try object(result["structuredContent"])["error"]?.stringValue?.contains("exactly one") == true)
}

private func currentParams(
    merging values: [String: JSONValue] = [:]
) -> [String: JSONValue] {
    var result = values
    result["_meta"] = .object([
        "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"),
        "io.modelcontextprotocol/clientInfo": .object([
            "name": .string("tests"),
            "version": .string("1.0"),
        ]),
        "io.modelcontextprotocol/clientCapabilities": .object([:]),
    ])
    return result
}

private func send(
    _ server: MCPServer,
    method: String,
    params: [String: JSONValue],
    id: JSONValue = .integer(1)
) throws -> [String: JSONValue] {
    let request: JSONValue = .object([
        "jsonrpc": .string("2.0"),
        "id": id,
        "method": .string(method),
        "params": .object(params),
    ])
    let data = try StateCodec.encode(request, pretty: false)
    let responseData = try #require(server.handle(line: data))
    return try object(try JSONDecoder().decode(JSONValue.self, from: responseData))
}

private func object(_ value: JSONValue?) throws -> [String: JSONValue] {
    guard case let .object(object)? = value else {
        throw MCPProtocolError.invalidParams("Expected object in test response")
    }
    return object
}

private func array(_ value: JSONValue?) throws -> [JSONValue] {
    guard case let .array(array)? = value else {
        throw MCPProtocolError.invalidParams("Expected array in test response")
    }
    return array
}

private func encodedValue<T: Encodable>(_ value: T) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: StateCodec.encode(value, pretty: false))
}

private struct NoopToolHandler: MCPToolHandling {
    let tools: [MCPToolDefinition] = [
        .init(
            name: "test_tool",
            title: "Test",
            description: "Test tool",
            inputSchema: .object(["type": .string("object")]),
            outputSchema: .object(["type": .string("object")]),
            annotations: .object(["readOnlyHint": .bool(true)])
        ),
    ]

    func call(name: String, arguments: SimulatorToolArguments) -> MCPToolInvocationResult {
        .init(text: "ok", structuredContent: JSONValue.object(["ok": .bool(true)]), isError: false)
    }
}

private final class MCPStubController: SimulatorControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var reads = 0

    var executionCount: Int { lock.withLock { count } }
    var readCount: Int { lock.withLock { reads } }

    func inventory() throws -> SimulatorInventory {
        lock.withLock { reads += 1 }
        return SimulatorInventory(runtimes: [], devices: [])
    }

    func snapshot(udid: String) throws -> SimulatorSnapshot {
        lock.withLock { reads += 1 }
        throw SimctlDriverError.deviceNotFound(udid)
    }

    func execute(_ operation: SimulatorOperation) throws -> OperationReceipt {
        lock.withLock { count += 1 }
        return OperationReceipt(
            operationID: operation.id,
            action: operation.action,
            targetUDID: operation.targetUDID,
            commands: [],
            exitCode: 0,
            standardOutput: "",
            standardError: "",
            startedAt: "start",
            finishedAt: "finish"
        )
    }
}
