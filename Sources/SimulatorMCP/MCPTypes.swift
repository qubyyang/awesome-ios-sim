import Foundation
import SimulatorStateCore

struct JSONRPCRequest: Decodable {
    let jsonrpc: String?
    let id: JSONValue?
    let method: String?
    let metadata: JSONValue?
    let protocolVersion: String?
    let toolName: String?
    let toolArguments: Result<SimulatorToolArguments, Error>
    let paramsError: String?

    var validID: JSONValue? {
        switch id {
        case .integer, .string: id
        default: nil
        }
    }

    private enum CodingKeys: String, CodingKey { case jsonrpc, id, method, params }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        // Preserve a readable ID even if another envelope field is malformed.
        jsonrpc = try? fields.decode(String.self, forKey: .jsonrpc)
        method = try? fields.decode(String.self, forKey: .method)
        id = try fields.decodeIfIncluded(JSONValue.self, forKey: .id)

        let params = try? fields.nestedContainer(keyedBy: DocumentKey.self, forKey: .params)
        metadata = try params?.decodeIfIncluded(JSONValue.self, forKey: "_meta")
        protocolVersion = try? params?.decode(String.self, forKey: "protocolVersion")
        toolName = try? params?.decode(String.self, forKey: "name")
        let arguments = try? params?.nestedContainer(keyedBy: DocumentKey.self, forKey: "arguments")
        if fields.contains(.params) && params == nil {
            paramsError = "params must be an object"
        } else if method == "tools/call", params?.contains("arguments") == true, arguments == nil {
            paramsError = "tools/call arguments must be an object"
        } else {
            paramsError = nil
        }
        // Validation failures inside a tool's arguments belong to the tool result, not the RPC envelope.
        toolArguments = Result { try SimulatorToolArguments(arguments) }
    }
}

struct MCPToolDefinition: Equatable, Sendable {
    let name: String
    let title: String
    let description: String
    let inputSchema: JSONValue
    let outputSchema: JSONValue
    let annotations: JSONValue

    func validateArgumentNames(_ names: [String]) throws {
        guard case let .object(schema) = inputSchema, schema["additionalProperties"] == .bool(false) else { return }
        guard case let .object(properties) = schema["properties"] ?? .object([:]) else {
            throw MCPProtocolError.invalidParams("Invalid argument schema for \(name)")
        }
        let unknown = names.filter { properties[$0] == nil }.sorted()
        guard unknown.isEmpty else {
            throw MCPProtocolError.invalidParams("Unknown arguments for \(name): \(unknown.joined(separator: ", "))")
        }
    }

    var returnsArray: Bool {
        guard case let .object(fields) = outputSchema else { return false }
        return fields["type"] == .string("array")
    }

    func definition(for era: MCPProtocolEra) -> JSONValue {
        var schema = outputSchema
        if era != .current && returnsArray {
            schema = .object([
                "type": .string("object"),
                "properties": .object(["result": outputSchema]),
                "required": .array([.string("result")]),
            ])
        }
        return .object([
            "name": .string(name), "title": .string(title), "description": .string(description),
            "inputSchema": inputSchema, "outputSchema": schema, "annotations": annotations,
        ])
    }
}

struct MCPToolInvocationResult: Sendable {
    let text: String
    let structuredContent: any Encodable & Sendable
    let isError: Bool
}

protocol MCPToolHandling: Sendable {
    var tools: [MCPToolDefinition] { get }
    func call(name: String, arguments: SimulatorToolArguments) throws -> MCPToolInvocationResult
}

struct MCPProtocolError: Error, LocalizedError, Sendable {
    let code: Int
    let message: String
    let data: JSONValue?

    static func invalidParams(_ message: String) -> MCPProtocolError {
        .init(code: -32602, message: message, data: nil)
    }

    static func methodNotFound(_ method: String) -> MCPProtocolError {
        .init(code: -32601, message: "Method not found: \(method)", data: nil)
    }

    var errorDescription: String? { message }
}

enum MCPProtocolEra: Equatable {
    case current
    case legacy(String)
}
