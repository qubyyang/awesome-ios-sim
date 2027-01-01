import Darwin
import Foundation
import SimctlDriver
import SimulatorStateCore

private enum CLIError: Error, LocalizedError {
    case usage(String)
    case file(String)

    var errorDescription: String? {
        switch self {
        case let .usage(message): message
        case let .file(message): message
        }
    }
}

private enum Command: String {
    case inventory, snapshot, presets, compose, diff, plan, apply
}

private struct Arguments {
    private(set) var values: [String: String] = [:]
    private(set) var confirmed = false
    private(set) var pretty = true
    private var overlayOptions: [(option: String, value: String)] = []

    init(command: Command, options: ArraySlice<String>) throws {
        let allowed: Set<String>
        switch command {
        case .inventory, .presets: allowed = []
        case .snapshot: allowed = ["--device"]
        case .compose: allowed = ["--profile", "--layer", "--preset"]
        case .diff, .plan: allowed = ["--profile", "--layer", "--preset", "--snapshot", "--device"]
        case .apply: allowed = ["--plan", "--confirm", "--journal"]
        }

        var iterator = options.makeIterator()
        while let option = iterator.next() {
            if option == "--compact" {
                pretty = false
                continue
            }
            guard allowed.contains(option) else {
                throw CLIError.usage("Unexpected argument for \(command.rawValue): \(option)")
            }
            if option == "--confirm" {
                confirmed = true
                continue
            }
            guard let value = iterator.next(), !value.isEmpty, !value.hasPrefix("--") else {
                throw CLIError.usage("\(option) requires a value")
            }
            if option == "--layer" || option == "--preset" {
                overlayOptions.append((option, value))
            } else {
                guard values[option] == nil else { throw CLIError.usage("Duplicate option \(option)") }
                values[option] = value
            }
        }
        if values["--device"] != nil && values["--snapshot"] != nil {
            throw CLIError.usage("Specify either --snapshot or --device")
        }
    }

    func requiredValue(_ option: String) throws -> String {
        guard let value = values[option] else {
            throw CLIError.usage("Missing required option \(option)")
        }
        return value
    }

    func overlays() throws -> [SimulatorStateOverlay] {
        try overlayOptions.map { option, value in
            if option == "--preset" { return .preset(value) }
            return .layer(try StateCodec.decodeLayer(from: readData(path: value)))
        }
    }
}

private let help = """
awesome-ios-sim — Simulator State as Code

USAGE
  ios-sim-state inventory
  ios-sim-state snapshot --device <UDID>
  ios-sim-state presets
  ios-sim-state compose --profile <profile.json> [--layer <layer.json> | --preset <name>]...
  ios-sim-state diff --profile <profile.json> [overlays] [--snapshot <snapshot.json> | --device <UDID>]
  ios-sim-state plan --profile <profile.json> [overlays] [--snapshot <snapshot.json> | --device <UDID>]
  ios-sim-state apply --plan <plan.json> [--confirm] [--journal <report.json>]

OVERLAYS
  --layer <file>   Merge a reusable SimulatorStateLayer document.
  --preset <name>  Merge a built-in preset. Repeat either option; order is preserved.

SAFETY
  `plan` and `diff` never mutate a simulator.
  `apply` is a dry run unless --confirm is explicitly present.
  Execution stops on the first failed operation and emits an auditable report.

OPTIONS
  --compact     Emit compact JSON instead of pretty JSON.
  --version     Print the current version.
  --help        Show this help.
"""

private func readData(path: String) throws -> Data {
    let url = URL(fileURLWithPath: path)
    do {
        return try Data(contentsOf: url)
    } catch {
        throw CLIError.file("Could not read \(url.path): \(error.localizedDescription)")
    }
}

private func emit<T: Encodable>(_ value: T, pretty: Bool) throws {
    let data = try StateCodec.encode(value, pretty: pretty)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

private func checkJournalDestination(_ url: URL) throws {
    guard !url.hasDirectoryPath else {
        throw CLIError.file("Expected a journal file, got a directory: \(url.path)")
    }
    // Test the same atomic write in the destination directory without touching a previous report.
    let probe = url.deletingLastPathComponent().appendingPathComponent(".ios-sim-state-\(UUID().uuidString)")
    do {
        try Data().write(to: probe, options: .atomic)
        try FileManager.default.removeItem(at: probe)
    } catch {
        throw CLIError.file("Could not prepare journal \(url.path): \(error.localizedDescription)")
    }
}

private func writeJournal(_ report: PlanExecutionReport, to url: URL) throws {
    do {
        try StateCodec.encode(report).write(to: url, options: .atomic)
    } catch {
        throw CLIError.file("Could not write journal \(url.path): \(error.localizedDescription)")
    }
}

private func resolveSnapshot(
    arguments: Arguments,
    profile: SimulatorStateProfile,
    client: SimctlClient
) throws -> SimulatorSnapshot {
    if let path = arguments.values["--snapshot"] {
        return try StateCodec.decodeSnapshot(from: readData(path: path))
    }
    return try client.planningSnapshot(for: profile, udid: arguments.values["--device"])
}

private func run() throws {
    let input = CommandLine.arguments.dropFirst()
    guard let name = input.first, !input.contains("--help"), name != "help" else {
        print(help)
        return
    }
    if input.contains("--version") || name == "version" {
        print(AwesomeIOSSim.version)
        return
    }

    guard let command = Command(rawValue: name) else {
        throw CLIError.usage("Unknown command: \(name)\n\n\(help)")
    }
    let arguments = try Arguments(command: command, options: input.dropFirst())
    let pretty = arguments.pretty
    let client = SimctlClient()
    switch command {
    case .inventory:
        try emit(client.inventory(), pretty: pretty)

    case .snapshot:
        let udid = try arguments.requiredValue("--device")
        try emit(client.snapshot(udid: udid), pretty: pretty)

    case .presets:
        try emit(SimulatorStatePresetCatalog.descriptors, pretty: pretty)

    case .compose, .diff, .plan:
        let profilePath = try arguments.requiredValue("--profile")
        let baseProfile = try StateCodec.decodeProfile(from: readData(path: profilePath))
        let profile = try SimulatorStateComposer().compose(
            profile: baseProfile,
            overlays: arguments.overlays()
        )
        if command == .compose {
            try emit(profile, pretty: pretty)
            return
        }
        let snapshot = try resolveSnapshot(arguments: arguments, profile: profile, client: client)
        let planner = StatePlanner()
        if command == .diff {
            try emit(planner.makeDiff(profile: profile, current: snapshot), pretty: pretty)
        } else {
            try emit(planner.makePlan(profile: profile, current: snapshot), pretty: pretty)
        }

    case .apply:
        let planPath = try arguments.requiredValue("--plan")
        let plan = try StateCodec.decodePlan(from: readData(path: planPath))
        let journal = arguments.values["--journal"].map { URL(fileURLWithPath: $0) }
        if arguments.confirmed, let journal {
            try checkJournalDestination(journal)
        }
        let report = try SimulatorPlanApplier(controller: client).apply(
            plan,
            confirmed: arguments.confirmed
        )
        // Save before writing to a pipe, but still emit the report if the final write fails.
        let saved = Result {
            if let journal { try writeJournal(report, to: journal) }
        }
        try emit(report, pretty: pretty)
        try saved.get()
        if report.status == .failed { exit(2) }
    }
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("error: \(StateCodec.errorMessage(error))\n".utf8))
    exit(1)
}
