import Foundation
import SimulatorStateCore

enum SimctlOutputParser {
    static func inventory(data: Data, developerDirectory: String?) throws -> SimulatorInventory {
        let decoded: ListPayload
        do {
            decoded = try JSONDecoder().decode(ListPayload.self, from: data)
        } catch {
            throw SimctlDriverError.malformedOutput(error.localizedDescription)
        }

        let runtimes = decoded.runtimes.map {
            SimulatorRuntime(
                identifier: $0.identifier,
                name: $0.name,
                version: $0.version,
                isAvailable: $0.isAvailable ?? true
            )
        }.sorted { $0.identifier < $1.identifier }

        let devices = decoded.devices.flatMap { runtime, devices in
            devices.map {
                SimulatorDevice(
                    udid: $0.udid,
                    name: $0.name,
                    state: SimulatorDeviceState(rawValue: $0.state) ?? .unknown,
                    runtimeIdentifier: runtime,
                    isAvailable: $0.isAvailable ?? true,
                    dataPath: $0.dataPath
                )
            }
        }.sorted {
            ($0.runtimeIdentifier, $0.name, $0.udid) < ($1.runtimeIdentifier, $1.name, $1.udid)
        }

        return SimulatorInventory(
            developerDirectory: developerDirectory,
            runtimes: runtimes,
            devices: devices
        )
    }

    static func preferenceDomain(_ output: String) -> [String: Any]? {
        // defaults export to stdout produces XML. The OpenStep parser can
        // accept whitespace as an empty dictionary, hiding an unreadable key.
        var format = PropertyListSerialization.PropertyListFormat.xml
        let plist = try? PropertyListSerialization.propertyList(from: Data(output.utf8), format: &format)
        return format == .xml ? plist as? [String: Any] : nil
    }

    // A missing key is known to be absent. Other plist types (data, dates,
    // dictionaries) cannot be represented as managed preference values.
    static func preference(_ key: String, in values: [String: Any]) -> JSONValue? {
        guard let raw = values[key] else { return .null }
        if let array = raw as? [Any] {
            let elements = array.compactMap(preferenceScalar)
            return elements.count == array.count ? .array(elements) : nil
        }
        return preferenceScalar(raw)
    }

    private static func preferenceScalar(_ raw: Any) -> JSONValue? {
        if let string = raw as? String { return .string(string) }
        guard let number = raw as? NSNumber else { return nil }
        // NSNumber bridges both a boolean and an integer 0/1 to Swift Bool.
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
        if CFNumberIsFloatType(number) {
            return number.doubleValue.isFinite ? .number(number.doubleValue) : nil
        }
        return Int(exactly: number).map(JSONValue.integer)
    }

    static func applications(data: Data) throws -> [InstalledApplication] {
        guard data.contains(where: { $0 > 0x20 }) else {
            throw SimctlDriverError.malformedOutput("listapps returned no data")
        }
        let raw: Any
        if let json = try? JSONSerialization.jsonObject(with: data) {
            raw = json
        } else {
            do {
                raw = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            } catch {
                throw SimctlDriverError.malformedOutput("listapps is neither JSON nor a property list")
            }
        }

        guard let root = raw as? [String: Any] else {
            throw SimctlDriverError.malformedOutput("listapps root must be an object")
        }
        guard let applicationsObject = (root["apps"] ?? root) as? [String: Any] else {
            throw SimctlDriverError.malformedOutput("listapps apps must be an object")
        }
        var identifiers = Set<String>()
        return try applicationsObject.map { key, rawValue in
            guard let value = rawValue as? [String: Any] else {
                throw SimctlDriverError.malformedOutput("invalid listapps entry for \(key)")
            }
            let bundleIdentifier = value["CFBundleIdentifier"] as? String ?? key
            guard !bundleIdentifier.isEmpty, identifiers.insert(bundleIdentifier).inserted else {
                throw SimctlDriverError.malformedOutput("empty or duplicate listapps identifier: \(bundleIdentifier)")
            }
            let bundlePath = value["Bundle"] as? String
                ?? value["BundlePath"] as? String
                ?? value["Path"] as? String
            return InstalledApplication(bundleIdentifier: bundleIdentifier, bundlePath: bundlePath)
        }.sorted { $0.bundleIdentifier < $1.bundleIdentifier }
    }
}

private struct ListPayload: Decodable {
    let runtimes: [RuntimePayload]
    let devices: [String: [DevicePayload]]
}

private struct RuntimePayload: Decodable {
    let identifier: String
    let name: String
    let version: String?
    let isAvailable: Bool?
}

private struct DevicePayload: Decodable {
    let udid: String
    let name: String
    let state: String
    let isAvailable: Bool?
    let dataPath: String?
}

