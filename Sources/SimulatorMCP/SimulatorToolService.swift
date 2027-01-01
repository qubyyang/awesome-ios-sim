import Foundation
import SimctlDriver
import SimulatorStateCore

struct SimulatorToolService: MCPToolHandling {
    let tools: [MCPToolDefinition] = SimulatorToolService.definitions

    private let controller: any SimulatorControlling
    private let applier: any PlanApplying

    init(controller: any SimulatorControlling) {
        self.controller = controller
        self.applier = SimulatorPlanApplier(controller: controller)
    }

    init(controller: any SimulatorControlling, applier: any PlanApplying) {
        self.controller = controller
        self.applier = applier
    }

    func call(name: String, arguments: SimulatorToolArguments) throws -> MCPToolInvocationResult {
        switch name {
        case "simulator_inventory":
            let inventory = try controller.inventory()
            return success(
                "Found \(inventory.devices.count) simulators across \(inventory.runtimes.count) runtimes.",
                inventory
            )
        case "simulator_snapshot":
            guard let udid = arguments.udid else { throw MCPProtocolError.invalidParams("udid is required") }
            let snapshot = try controller.snapshot(udid: udid)
            return success("Captured state for \(snapshot.device.name) (\(udid)).", snapshot)
        case "simulator_presets":
            return success(
                "Found \(SimulatorStatePresetCatalog.descriptors.count) built-in presets.",
                SimulatorStatePresetCatalog.descriptors
            )
        case "simulator_compose":
            let profile = try arguments.composedProfile()
            return success("Composed profile \(profile.metadata.name).", profile)
        case "simulator_diff", "simulator_plan":
            let profile = try arguments.composedProfile()
            let snapshot = try arguments.snapshot ?? controller.planningSnapshot(for: profile, udid: arguments.udid)
            let planner = StatePlanner()
            if name == "simulator_diff" {
                let document = try planner.makeDiff(profile: profile, current: snapshot)
                return success(
                    "Diff contains \(document.diff.count) entries and \(document.warnings.count) warnings.",
                    document
                )
            }
            let plan = try planner.makePlan(profile: profile, current: snapshot)
            return success(
                "Plan contains \(plan.operations.count) operations; maximum risk is \(plan.maximumRisk.rawValue).",
                plan
            )
        case "simulator_apply":
            guard let plan = arguments.plan else { throw MCPProtocolError.invalidParams("plan is required") }
            try plan.validate()
            let report = try applier.apply(plan, confirmed: arguments.confirm)
            let text = switch report.status {
            case .dryRun: "Dry run only. Pass confirm: true to execute \(plan.operations.count) operations."
            case .succeeded: "Applied \(report.receipts.count) operations successfully."
            case .failed: "Apply stopped after \(report.receipts.count) operations: \(report.failure ?? "unknown failure")"
            }
            return .init(text: text, structuredContent: report, isError: report.status == .failed)
        default:
            throw MCPProtocolError.invalidParams("Unknown tool: \(name)")
        }
    }

    private func success(_ text: String, _ value: some Encodable & Sendable) -> MCPToolInvocationResult {
        .init(text: text, structuredContent: value, isError: false)
    }
}

// Read documents directly from the request decoder. Missing fields and explicit null are distinct.
struct SimulatorToolArguments {
    let names: [String]
    let udid: String?
    let snapshot: SimulatorSnapshot?
    let plan: SimulatorStatePlan?
    let confirm: Bool
    private let profile: SimulatorStateProfile?
    private let overlays: [SimulatorStateOverlay]

    init(_ fields: KeyedDecodingContainer<DocumentKey>?) throws {
        names = fields?.allKeys.map(\.stringValue) ?? []
        udid = try fields?.decodeIfIncluded(String.self, forKey: "udid")
        guard udid?.isEmpty != true else { throw MCPProtocolError.invalidParams("udid must not be empty") }
        guard udid == nil || fields?.contains("snapshot") != true else {
            throw MCPProtocolError.invalidParams("Specify either snapshot or udid")
        }
        confirm = try fields?.decodeIfIncluded(Bool.self, forKey: "confirm") ?? false
        plan = try fields?.decodeIfIncluded(SimulatorStatePlan.self, forKey: "plan")
        snapshot = try fields?.decodeIfIncluded(SimulatorSnapshot.self, forKey: "snapshot")
        profile = try fields?.decodeIfIncluded(ProfileDocument<SimulatorStateProfile>.self, forKey: "profile")?.value
        overlays = try fields?.decodeIfIncluded([Overlay].self, forKey: "overlays")?.map(\.value) ?? []
    }

    func composedProfile() throws -> SimulatorStateProfile {
        guard let profile else { throw MCPProtocolError.invalidParams("profile is required") }
        return try SimulatorStateComposer().compose(profile: profile, overlays: overlays)
    }

    private struct Overlay: Decodable {
        let value: SimulatorStateOverlay

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: DocumentKey.self)
            guard fields.allKeys.count == 1, fields.contains("preset") || fields.contains("layer") else {
                let index = decoder.codingPath.last?.intValue ?? 0
                throw MCPProtocolError.invalidParams("overlays[\(index)] must contain exactly one of preset or layer")
            }
            if fields.contains("preset") {
                value = .preset(try fields.decode(String.self, forKey: "preset"))
            } else {
                value = .layer(try fields.decode(ProfileDocument<SimulatorStateLayer>.self, forKey: "layer").value)
            }
        }
    }
}

private extension SimulatorToolService {
    static let objectSchema: JSONValue = .object([
        "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
        "type": .string("object"),
    ])

    static let definitions: [MCPToolDefinition] = [
        .init(
            name: "simulator_inventory",
            title: "List iOS Simulators",
            description: "Read the available iOS Simulator runtimes and devices as deterministic JSON.",
            inputSchema: .object([
                "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
                "type": .string("object"),
                "additionalProperties": .bool(false),
            ]),
            outputSchema: objectSchema,
            annotations: .object([
                "readOnlyHint": .bool(true),
                "destructiveHint": .bool(false),
                "idempotentHint": .bool(true),
                "openWorldHint": .bool(false),
            ])
        ),
        .init(
            name: "simulator_snapshot",
            title: "Capture Simulator State",
            description: "Capture the managed state and capability metadata for one simulator.",
            inputSchema: .object([
                "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
                "type": .string("object"),
                "properties": .object([
                    "udid": .object([
                        "type": .string("string"), "minLength": .integer(1), "description": .string("Simulator UDID"),
                    ]),
                ]),
                "required": .array([.string("udid")]),
                "additionalProperties": .bool(false),
            ]),
            outputSchema: objectSchema,
            annotations: .object([
                "readOnlyHint": .bool(true),
                "destructiveHint": .bool(false),
                "idempotentHint": .bool(true),
                "openWorldHint": .bool(false),
            ])
        ),
        .init(
            name: "simulator_presets",
            title: "List Simulator State Presets",
            description: "List the built-in reusable state presets accepted by profile composition.",
            inputSchema: .object([
                "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
                "type": .string("object"),
                "additionalProperties": .bool(false),
            ]),
            outputSchema: .object([
                "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
                "type": .string("array"),
                "items": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "name": .object(["type": .string("string")]),
                        "description": .object(["type": .string("string")]),
                    ]),
                    "required": .array([.string("name"), .string("description")]),
                ]),
            ]),
            annotations: .object([
                "readOnlyHint": .bool(true),
                "destructiveHint": .bool(false),
                "idempotentHint": .bool(true),
                "openWorldHint": .bool(false),
            ])
        ),
        .init(
            name: "simulator_compose",
            title: "Compose Simulator State",
            description: "Compose a base profile with ordered layer documents and built-in presets. Never reads or mutates a simulator.",
            inputSchema: composeInputSchema,
            outputSchema: objectSchema,
            annotations: .object([
                "readOnlyHint": .bool(true),
                "destructiveHint": .bool(false),
                "idempotentHint": .bool(true),
                "openWorldHint": .bool(false),
            ])
        ),
        .init(
            name: "simulator_diff",
            title: "Diff Simulator State",
            description: "Compare a declarative profile with a supplied snapshot or a live simulator. Never mutates state.",
            inputSchema: planInputSchema,
            outputSchema: objectSchema,
            annotations: .object([
                "readOnlyHint": .bool(true),
                "destructiveHint": .bool(false),
                "idempotentHint": .bool(true),
                "openWorldHint": .bool(false),
            ])
        ),
        .init(
            name: "simulator_plan",
            title: "Plan Simulator State",
            description: "Generate an ordered, reviewable operation plan from a profile. Never mutates state.",
            inputSchema: planInputSchema,
            outputSchema: objectSchema,
            annotations: .object([
                "readOnlyHint": .bool(true),
                "destructiveHint": .bool(false),
                "idempotentHint": .bool(true),
                "openWorldHint": .bool(false),
            ])
        ),
        .init(
            name: "simulator_apply",
            title: "Apply Simulator State Plan",
            description: "Apply a reviewed plan. Defaults to dry-run; mutations occur only when confirm is exactly true.",
            inputSchema: .object([
                "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
                "type": .string("object"),
                "properties": .object([
                    "plan": .object(["type": .string("object"), "description": .string("Plan returned by simulator_plan")]),
                    "confirm": .object([
                        "type": .string("boolean"),
                        "default": .bool(false),
                        "description": .string("Must be true to mutate the simulator"),
                    ]),
                ]),
                "required": .array([.string("plan")]),
                "additionalProperties": .bool(false),
            ]),
            outputSchema: objectSchema,
            annotations: .object([
                "readOnlyHint": .bool(false),
                "destructiveHint": .bool(true),
                "idempotentHint": .bool(false),
                "openWorldHint": .bool(false),
            ])
        ),
    ]

    static let planInputSchema: JSONValue = .object([
        "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
        "type": .string("object"),
        "properties": .object([
            "profile": .object([
                "type": .string("object"),
                "description": .string("awesome-ios-sim/v1alpha1 profile object"),
            ]),
            "snapshot": .object([
                "type": .string("object"),
                "description": .string("Optional snapshot; live state is read when omitted"),
            ]),
            "udid": .object([
                "type": .string("string"),
                "minLength": .integer(1),
                "description": .string("Optional explicit live simulator target"),
            ]),
            "overlays": overlayArraySchema,
        ]),
        "required": .array([.string("profile")]),
        "not": .object([
            "properties": .object(["snapshot": .bool(true), "udid": .bool(true)]),
            "required": .array([.string("snapshot"), .string("udid")]),
        ]),
        "additionalProperties": .bool(false),
    ])

    static let composeInputSchema: JSONValue = .object([
        "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
        "type": .string("object"),
        "properties": .object([
            "profile": .object([
                "type": .string("object"),
                "description": .string("awesome-ios-sim/v1alpha1 base profile object"),
            ]),
            "overlays": overlayArraySchema,
        ]),
        "required": .array([.string("profile")]),
        "additionalProperties": .bool(false),
    ])

    static let overlayArraySchema: JSONValue = .object([
        "type": .string("array"),
        "description": .string("Ordered presets and layer documents; later entries win."),
        "items": .object([
            "oneOf": .array([
                .object([
                    "type": .string("object"),
                    "properties": .object([
                        "preset": .object([
                            "type": .string("string"),
                            "enum": .array(SimulatorStatePresetCatalog.names.map(JSONValue.string)),
                        ]),
                    ]),
                    "required": .array([.string("preset")]),
                    "additionalProperties": .bool(false),
                ]),
                .object([
                    "type": .string("object"),
                    "properties": .object([
                        "layer": .object([
                            "type": .string("object"),
                            "description": .string("awesome-ios-sim/v1alpha1 SimulatorStateLayer object"),
                        ]),
                    ]),
                    "required": .array([.string("layer")]),
                    "additionalProperties": .bool(false),
                ]),
            ]),
        ]),
        "default": .array([]),
    ])
}
