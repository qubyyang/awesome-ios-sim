# Changelog

All notable changes to this project will be documented in this file. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and releases will use semantic versioning after the
initial alpha tag.

## [Unreleased]

### Added

- Target-independent `SimulatorStateLayer` documents with strict runtime and JSON Schema validation.
- Ordered profile composition in the CLI and MCP server, plus discoverable `booted`, `clean-status-bar`, and
  `shutdown` presets.
- Universal arm64/x86_64 distribution archives assembled from independently built native artifacts.
- Fail-closed Developer ID signing and Apple `notarytool` automation for tagged releases.
- Generated Homebrew Formula assets bound to the notarized archive checksum.

### Changed

- Manual release-candidate runs validate the universal packaging path without requiring or exposing signing secrets.
- Composition builds keyed collections once, and live planning reuses inventory and skips unnecessary app reads.
- MCP decodes tool arguments and encodes results directly, and advertises the preset result shape for each
  protocol version. JSON decoding errors identify the field path in CLI and MCP requests.
- Live planning on booted devices compares requested preferences once per domain when readback is available.

### Fixed

- Plans now restore managed state after erase and avoid temporary boots for matched or skipped changes.
- Duplicate snapshot entries produce validation errors. Preference identity, deletion, and mixed scalar arrays
  survive composition and execution.
- CLI and MCP validate plan targets and command arguments before execution. Confirmed plans check that install
  sources are readable before the first mutation. The CLI also checks the requested journal directory before
  execution. Unknown options, ambiguous live targets, and invalid confirmation values produce errors.
- The npm bundle includes all SwiftPM test targets. The DSH plugin falls back to SwiftPM when its cached
  binary is missing or lacks execute permission. Homebrew formulas support both archive staging layouts.

## [0.1.0] - 2026-08-22

### Added

- Versioned `v1alpha1` Simulator State as Code profile and snapshot models.
- Capability-aware diff and deterministic operation planning.
- Safe `simctl` driver and JSON CLI with dry-run-by-default apply.
- MCP stdio server for current stateless and legacy handshake tool clients.
- Installable DeepSeek Harness bundle backed by the existing MCP server.
- Opt-in isolated live integration suite for real Xcode Simulator runtimes.
- Tag-driven arm64 and x86_64 release archives with checksums and provenance attestations.
- English and Simplified Chinese documentation, schema, examples, and CI.

### Changed

- Profile decoding now rejects unknown fields, empty identifiers, and invalid public status bar override values
  instead of silently accepting inputs that differ from the published JSON Schema.
- CI uses current official GitHub actions and enforces synchronized Swift, npm, and lockfile versions.

[Unreleased]: https://github.com/qubyyang/awesome-ios-sim/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/qubyyang/awesome-ios-sim/releases/tag/v0.1.0
