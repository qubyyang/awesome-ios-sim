import Foundation

public struct StatePlanner: Sendable {
    public init() {}

    public func makePlan(
        profile: SimulatorStateProfile,
        current: SimulatorSnapshot
    ) throws -> SimulatorStatePlan {
        let (document, drafts) = try reconcile(profile: profile, current: current)
        let operations = drafts.enumerated().map { index, draft in
            let ordinal = String(index + 1)
            let padding = String(repeating: "0", count: max(0, 3 - ordinal.utf8.count))
            return SimulatorOperation(
                id: "\(padding)\(ordinal)-\(draft.action.rawValue)",
                action: draft.action,
                targetUDID: document.targetUDID,
                arguments: draft.arguments,
                risk: draft.action.risk,
                requiresConfirmation: true,
                reason: draft.reason
            )
        }
        return SimulatorStatePlan(
            profileName: document.profileName,
            targetUDID: document.targetUDID,
            diff: document.diff,
            operations: operations,
            warnings: document.warnings
        )
    }

    package func makeDiff(profile: SimulatorStateProfile, current: SimulatorSnapshot) throws -> DiffDocument {
        try reconcile(profile: profile, current: current).document
    }

    private func reconcile(
        profile: SimulatorStateProfile,
        current: SimulatorSnapshot
    ) throws -> (document: DiffDocument, drafts: [OperationDraft]) {
        try profile.validate()
        try current.validate()
        guard profile.target.matches(current.device) else {
            throw StateCoreError.targetMismatch(
                "profile \(profile.metadata.name) does not match \(current.device.udid)"
            )
        }

        var diff: [StateDiffEntry] = []
        var warnings: [String] = []

        var baseline = current
        if profile.spec.eraseBeforeApply {
            // Erase invalidates all managed values, including previously matching ones.
            baseline = SimulatorSnapshot(
                generatedAt: current.generatedAt,
                device: current.device,
                state: .init(power: .shutdown),
                capabilities: current.capabilities
            )
        }

        var online: [OperationDraft] = []
        planApplications(profile, baseline, diff: &diff, drafts: &online, warnings: &warnings)
        planPreferences(profile, baseline, diff: &diff, drafts: &online, warnings: &warnings)
        planStatusBar(profile, baseline, diff: &diff, drafts: &online, warnings: &warnings)

        let drafts = planPower(profile.spec, current, online: online, diff: &diff, warnings: &warnings)
        let document = DiffDocument(
            profileName: profile.metadata.name,
            targetUDID: current.device.udid,
            diff: diff.sorted { $0.path < $1.path },
            warnings: warnings.sorted()
        )
        return (document, drafts)
    }

    private func planPower(
        _ spec: DesiredSimulatorState,
        _ current: SimulatorSnapshot,
        online: [OperationDraft],
        diff: inout [StateDiffEntry],
        warnings: inout [String]
    ) -> [OperationDraft] {
        let initiallyBooted = current.state.power == .booted
        let shouldEndBooted = spec.power == .booted || (spec.power == .unchanged && initiallyBooted)
        let bootedBeforeWork = initiallyBooted && !spec.eraseBeforeApply
        let needsBoot = !bootedBeforeWork && (shouldEndBooted || !online.isEmpty)
        let needsShutdown = initiallyBooted && (spec.eraseBeforeApply || !shouldEndBooted)
        if (needsBoot || needsShutdown) && !writable("power", current) {
            appendUnsupported("power", current, diff: &diff, warnings: &warnings)
            if spec.eraseBeforeApply {
                let note = "The erase workflow requires power control."
                diff.append(.init(path: "spec.eraseBeforeApply", kind: .unsupported, note: note))
                warnings.append("Skipped eraseBeforeApply: \(note)")
            }
            return bootedBeforeWork ? online : []
        }

        if shouldEndBooted != initiallyBooted {
            diff.append(.init(
                path: "spec.power",
                kind: .change,
                current: .string(current.state.power.rawValue),
                desired: .string(spec.power.rawValue)
            ))
        }
        var drafts: [OperationDraft] = []
        if spec.eraseBeforeApply {
            diff.append(.init(
                path: "spec.eraseBeforeApply",
                kind: .change,
                current: .bool(false),
                desired: .bool(true),
                note: "Erasing removes all simulator content and settings."
            ))
            if initiallyBooted {
                drafts.append(.init(
                    action: .shutdown,
                    reason: "The simulator must be shut down before it can be erased."
                ))
            }
            drafts.append(.init(
                action: .erase,
                reason: "Profile requests a clean simulator before reconciliation."
            ))
        }
        if needsBoot {
            drafts.append(.init(
                action: .boot,
                reason: online.isEmpty && spec.power == .unchanged
                    ? "Restore the simulator's original booted state."
                    : "The desired state requires a booted simulator."
            ))
        }
        drafts.append(contentsOf: online)
        if (bootedBeforeWork || needsBoot) && !shouldEndBooted {
            drafts.append(.init(
                action: .shutdown,
                reason: spec.power == .unchanged
                    ? "Restore the simulator's original shutdown state."
                    : "Profile requires the simulator to finish shut down."
            ))
        }
        return drafts
    }

    private func planApplications(
        _ profile: SimulatorStateProfile,
        _ current: SimulatorSnapshot,
        diff: inout [StateDiffEntry],
        drafts: inout [OperationDraft],
        warnings: inout [String]
    ) {
        guard !profile.spec.applications.isEmpty else { return }
        guard writable("applications", current) else {
            appendUnsupported("applications", current, diff: &diff, warnings: &warnings)
            return
        }

        let installed = Dictionary(uniqueKeysWithValues: current.state.applications.lazy.map {
            ($0.bundleIdentifier, $0)
        })
        let canDetermineAbsence = profile.spec.eraseBeforeApply || current.capabilities["applications"]?.readable == true

        for app in profile.spec.applications.sorted(by: { $0.bundleIdentifier < $1.bundleIdentifier }) {
            let path = "spec.applications[\(app.bundleIdentifier)]"
            let existing = installed[app.bundleIdentifier]
            switch app.presence {
            case .absent where existing != nil:
                diff.append(.init(path: path, kind: .remove, current: .string("present"), desired: .string("absent")))
                drafts.append(.init(
                    action: .uninstallApplication,
                    arguments: ["bundleIdentifier": .string(app.bundleIdentifier)],
                    reason: "Application must be absent."
                ))
            case .absent where !canDetermineAbsence:
                let note = "Cannot verify absence of \(app.bundleIdentifier): installed apps are unreadable."
                diff.append(.init(path: path, kind: .unsupported, desired: .string("absent"), note: note))
                warnings.append(note)
            case .present where existing == nil:
                diff.append(.init(
                    path: path,
                    kind: canDetermineAbsence ? .add : .change,
                    current: canDetermineAbsence ? .string("absent") : nil,
                    desired: .string("present"),
                    note: canDetermineAbsence ? nil : current.capabilities["applications"]?.note
                ))
                if let sourcePath = app.sourcePath {
                    drafts.append(.init(
                        action: .installApplication,
                        arguments: [
                            "bundleIdentifier": .string(app.bundleIdentifier),
                            "sourcePath": .string(sourcePath),
                        ],
                        reason: "Application must be installed."
                    ))
                } else {
                    warnings.append("Cannot install \(app.bundleIdentifier): sourcePath is missing.")
                }
            default:
                break
            }

            guard app.presence == .present, let running = app.running else { continue }
            if running && existing?.running != true && (existing != nil || app.sourcePath != nil) {
                diff.append(.init(
                    path: "\(path).running",
                    kind: .change,
                    current: existing?.running.map(JSONValue.bool),
                    desired: .bool(true)
                ))
                drafts.append(.init(
                    action: .launchApplication,
                    arguments: [
                        "bundleIdentifier": .string(app.bundleIdentifier),
                        "launchArguments": .array(app.launchArguments.map(JSONValue.string)),
                    ],
                    reason: "Application must be running."
                ))
            } else if !running && existing?.running == true {
                diff.append(.init(
                    path: "\(path).running",
                    kind: .change,
                    current: .bool(true),
                    desired: .bool(false)
                ))
                drafts.append(.init(
                    action: .terminateApplication,
                    arguments: ["bundleIdentifier": .string(app.bundleIdentifier)],
                    reason: "Application must not be running."
                ))
            } else if !running, let existing, existing.running == nil, current.state.power == .booted {
                let note = "Cannot verify whether \(app.bundleIdentifier) is stopped."
                diff.append(.init(path: "\(path).running", kind: .unsupported, desired: .bool(false), note: note))
                warnings.append(note)
            }
        }
    }

    private func planPreferences(
        _ profile: SimulatorStateProfile,
        _ current: SimulatorSnapshot,
        diff: inout [StateDiffEntry],
        drafts: inout [OperationDraft],
        warnings: inout [String]
    ) {
        guard !profile.spec.preferences.isEmpty else { return }
        guard writable("preferences", current) else {
            appendUnsupported("preferences", current, diff: &diff, warnings: &warnings)
            return
        }
        let existing = Dictionary(uniqueKeysWithValues: current.state.preferences.lazy.map { ($0.identity, $0.value) })
        let capability = current.capabilities["preferences"]
        // Best-effort reads cover only the keys requested by that profile.
        // An omitted key in such a snapshot may belong to another profile.
        let canDetermineAbsence = profile.spec.eraseBeforeApply
            || (capability?.support == .exact && capability?.readable == true)
        for preference in profile.spec.preferences.sorted(by: PreferenceValue.ordered) {
            let previousValue = existing[preference.identity]
            guard previousValue != preference.value else { continue }
            let deleting = preference.value == .null
            if deleting && previousValue == nil && canDetermineAbsence { continue }
            let adding = previousValue == nil || previousValue == .null
            let path = "spec.preferences[\(preference.domain).\(preference.key)]"
            diff.append(.init(
                path: path,
                kind: deleting ? .remove : (adding ? .add : .change),
                current: previousValue,
                desired: preference.value
            ))
            drafts.append(.init(
                action: .setPreference,
                arguments: [
                    "domain": .string(preference.domain),
                    "key": .string(preference.key),
                    "value": preference.value,
                ],
                reason: "Managed preference differs from the profile."
            ))
        }
    }

    private func planStatusBar(
        _ profile: SimulatorStateProfile,
        _ current: SimulatorSnapshot,
        diff: inout [StateDiffEntry],
        drafts: inout [OperationDraft],
        warnings: inout [String]
    ) {
        guard let desired = profile.spec.statusBar else { return }
        guard writable("statusBar", current) else {
            appendUnsupported("statusBar", current, diff: &diff, warnings: &warnings)
            return
        }
        guard !desired.allSatisfy({ current.state.statusBar?[$0.key] == $0.value }) else { return }
        diff.append(.init(
            path: "spec.statusBar",
            kind: current.state.statusBar == nil ? .add : .change,
            current: current.state.statusBar.map(JSONValue.object),
            desired: .object(desired),
            note: current.capabilities["statusBar"]?.note
        ))
        drafts.append(.init(
            action: .setStatusBar,
            arguments: desired,
            reason: "Status bar override differs or cannot be read back exactly."
        ))
    }

    private func writable(_ capability: String, _ snapshot: SimulatorSnapshot) -> Bool {
        snapshot.capabilities[capability]?.writable == true
            && snapshot.capabilities[capability]?.support != .unsupported
    }

    private func appendUnsupported(
        _ capability: String,
        _ snapshot: SimulatorSnapshot,
        diff: inout [StateDiffEntry],
        warnings: inout [String]
    ) {
        let note = snapshot.capabilities[capability]?.note ?? "Capability is not writable."
        diff.append(.init(path: "spec.\(capability)", kind: .unsupported, note: note))
        warnings.append("Skipped \(capability): \(note)")
    }
}

private struct OperationDraft {
    let action: SimulatorOperationAction
    var arguments: [String: JSONValue] = [:]
    let reason: String
}
