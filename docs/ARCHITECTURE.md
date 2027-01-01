# Architecture

## Design goals

`awesome-ios-sim` separates deterministic state reasoning from host mutations. The pure layer must remain
usable in tests and CI without a simulator runtime. The host layer must be narrow, auditable, and replaceable.

## Modules

| Module | Responsibility | Host dependency |
| --- | --- | --- |
| `SimulatorStateCore` | Profile/layer/snapshot models, composition, presets, validation, diff, deterministic planning | Foundation only |
| `SimctlDriver` | Process execution, `simctl` parsing, operation mapping, serialized apply reports | Xcode for live operations |
| `SimulatorCLI` | File-oriented human and CI interface | Driver for live operations |
| `SimulatorMCP` | MCP stdio framing, protocol compatibility, JSON Schema tools | Driver for live operations |

## Reconciliation

Planning uses a projected power state rather than treating boot and shutdown as independent commands:

1. Validate the base profile, every target-independent layer, and each preset name.
2. Compose ordered overlays into one complete profile using keyed, deterministic merge rules.
3. Validate the composed profile and target selector.
4. Check the snapshot version, device ID, observed power, and unique app and preference identities.
5. Compute app, preference, and status-bar changes in stable order. An erase resets the comparison baseline.
6. Check power support for the required transitions. Schedule shutdown before erasing a booted device.
7. Boot for pending online operations or a requested booted final state.
8. Execute the planned changes and restore the requested or original final power state.

Operation IDs are derived from their final order. Diff entries and warning lists are sorted separately so
serialized output remains stable across runs with the same inputs.

## Process boundary

Live planning resolves the target from one inventory call. App discovery is needed only when the profile
manages applications and the plan will retain existing data. Standalone snapshots always attempt app discovery.

On booted devices, live planning runs `simctl spawn <UDID> defaults export <domain> -` once per requested
domain unless the plan will erase the device. Only managed keys enter the planning snapshot. A known missing
key has a `null` value. Failed exports or unsupported plist values leave the corresponding keys unknown, so
the planner retains the requested writes. Readback stays `bestEffort`. Confirmed deletions check the key again
and skip `defaults delete` when absence is verified. Receipts omit the exported plist.

`FoundationCommandExecutor` never invokes a shell. It launches `/usr/bin/xcrun` with a separate argument
array and captures stdout/stderr through temporary files to avoid pipe-buffer deadlocks. Temporary output is
removed after each command.

The driver treats non-zero exit codes as data and returns them in `OperationReceipt`. The applier stops on the
first unsuccessful receipt and retains every earlier receipt. A boot operation also runs `simctl bootstatus -b`
before it is considered successful.

## Concurrency

Each `SimulatorPlanApplier` serializes apply calls with a lock, and operations inside a plan are always serial.
The current CLI and stdio MCP server are single-process tools. Cross-process coordination is not yet provided;
users should not run multiple confirmed applies against the same UDID concurrently.

## Capability semantics

- `exact`: the driver can read and write enough state to compare convergence accurately.
- `bestEffort`: Apple exposes mutation but incomplete or runtime-dependent readback.
- `unsupported`: the operation is skipped and represented as an unsupported diff plus warning.

No private CoreSimulator framework is used to turn a best-effort capability into a misleading exact claim.

## Trust boundaries

- Profiles, layers, snapshots, and plans are untrusted input and decoded into narrow types.
- The CLI and MCP server share plan validation. Each plan names a single device, every operation targets it,
  and operation IDs are unique. The applier checks all command arguments and, on confirmed applies, checks
  install source readability before the first mutation.
- Mutation requires confirmation at the apply boundary, independent of per-operation annotations.
- MCP tool annotations are descriptive only; server-side confirmation enforcement is authoritative.

## Deferred decisions

- Cross-process device locks and resumable journals.
- YAML parsing. The MVP accepts JSON only.
- Streamable HTTP transport and its authorization model.
- Direct filesystem indexing and orphan-directory cleanup.
- Native SwiftUI presentation.
