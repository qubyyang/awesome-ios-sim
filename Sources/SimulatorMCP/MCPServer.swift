import Foundation
import SimulatorStateCore

// Keep large tool results typed until the entire JSON-RPC response is serialized.
private struct ResultField: Encodable {
    let value: any Encodable

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
    }
}

private struct SuccessResponse: Encodable {
    let jsonrpc = "2.0"
    let id: JSONValue
    let result: [String: ResultField]
}

final class MCPServer {
    static let currentVersion = "2026-07-28"
    static let legacyVersions = ["2025-11-25", "2025-06-18", "2024-11-05"]
    static let serverName = "awesome-ios-sim"

    private let toolHandler: any MCPToolHandling
    private var legacyNegotiatedVersion: String?

    init(toolHandler: any MCPToolHandling) {
        self.toolHandler = toolHandler
    }

    func handle(line: Data) -> Data? {
        let request: JSONRPCRequest
        do {
            request = try JSONDecoder().decode(JSONRPCRequest.self, from: line)
        } catch {
            if (try? JSONSerialization.jsonObject(with: line, options: .fragmentsAllowed)) != nil {
                return invalidRequest()
            }
            return encode(errorResponse(id: nil, code: -32700, message: "Parse error", data: nil))
        }

        guard request.jsonrpc == "2.0", let method = request.method else {
            return invalidRequest(id: request.validID)
        }
        guard request.id != nil else { return nil } // Notification
        guard let id = request.validID else { return invalidRequest() }
        if let message = request.paramsError {
            return encode(errorResponse(id: id, code: -32602, message: message, data: nil))
        }

        do {
            let result = try dispatch(method, request: request)
            return try StateCodec.encode(SuccessResponse(id: id, result: result), pretty: false)
        } catch let error as MCPProtocolError {
            return encode(errorResponse(
                id: id,
                code: error.code,
                message: error.message,
                data: error.data
            ))
        } catch {
            return encode(errorResponse(
                id: id,
                code: -32603,
                message: "Internal error",
                data: .string(error.localizedDescription)
            ))
        }
    }

    private func dispatch(_ method: String, request: JSONRPCRequest) throws -> [String: ResultField] {
        if method == "initialize" {
            return try initialize(request)
        }

        let era = try protocolEra(for: request)
        switch method {
        case "server/discover":
            guard era == .current else { throw MCPProtocolError.methodNotFound(method) }
            return discoverResult()
        case "ping":
            return complete([:], era: era)
        case "tools/list":
            return toolsListResult(era: era)
        case "tools/call":
            return try toolsCallResult(request: request, era: era)
        default:
            throw MCPProtocolError.methodNotFound(method)
        }
    }

    private func initialize(_ request: JSONRPCRequest) throws -> [String: ResultField] {
        guard let requested = request.protocolVersion else {
            throw MCPProtocolError.invalidParams("initialize requires protocolVersion")
        }
        let negotiated = Self.legacyVersions.contains(requested)
            ? requested
            : Self.legacyVersions[0]
        legacyNegotiatedVersion = negotiated
        return complete([
            "protocolVersion": .string(negotiated),
            "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
            "serverInfo": serverInfo,
            "instructions": .string(instructions),
        ], era: .legacy(negotiated))
    }

    private func protocolEra(for request: JSONRPCRequest) throws -> MCPProtocolEra {
        if let metadata = request.metadata {
            guard case let .object(meta) = metadata else {
                throw MCPProtocolError.invalidParams("_meta must be an object")
            }
            if let version = legacyNegotiatedVersion,
               meta["io.modelcontextprotocol/protocolVersion"] == nil,
               meta["io.modelcontextprotocol/clientCapabilities"] == nil,
               meta["io.modelcontextprotocol/clientInfo"] == nil {
                return .legacy(version)
            }
            guard let version = meta["io.modelcontextprotocol/protocolVersion"]?.stringValue else {
                throw MCPProtocolError.invalidParams("_meta is missing io.modelcontextprotocol/protocolVersion")
            }
            guard version == Self.currentVersion else {
                let supported = JSONValue.array(([Self.currentVersion] + Self.legacyVersions).map(JSONValue.string))
                throw MCPProtocolError(
                    code: -32022,
                    message: "Unsupported protocol version: \(version)",
                    data: .object([
                        "supported": supported,
                        "requested": .string(version),
                        "supportedVersions": supported,
                    ])
                )
            }
            guard case .object? = meta["io.modelcontextprotocol/clientCapabilities"] else {
                throw MCPProtocolError.invalidParams(
                    "_meta is missing io.modelcontextprotocol/clientCapabilities"
                )
            }
            if let info = meta["io.modelcontextprotocol/clientInfo"] {
                guard case let .object(client) = info,
                      client["name"]?.stringValue != nil, client["version"]?.stringValue != nil else {
                    throw MCPProtocolError.invalidParams("clientInfo requires a string name and version")
                }
            }
            return .current
        }
        if let version = legacyNegotiatedVersion {
            return .legacy(version)
        }
        throw MCPProtocolError.invalidParams(
            "Current requests require per-request _meta; legacy clients must initialize first"
        )
    }

    private func discoverResult() -> [String: ResultField] {
        complete([
            "supportedVersions": .array([.string(Self.currentVersion)]),
            "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
            "instructions": .string(instructions),
            "ttlMs": .integer(3_600_000),
            "cacheScope": .string("public"),
        ], era: .current)
    }

    private func toolsListResult(era: MCPProtocolEra) -> [String: ResultField] {
        let tools = toolHandler.tools.map { $0.definition(for: era) }
        var fields: [String: JSONValue] = ["tools": .array(tools)]
        if era == .current {
            fields["ttlMs"] = .integer(300_000)
            fields["cacheScope"] = .string("public")
        }
        return complete(fields, era: era)
    }

    private func toolsCallResult(request: JSONRPCRequest, era: MCPProtocolEra) throws -> [String: ResultField] {
        guard let name = request.toolName else {
            throw MCPProtocolError.invalidParams("tools/call requires name")
        }
        guard let definition = toolHandler.tools.first(where: { $0.name == name }) else {
            throw MCPProtocolError.invalidParams("Unknown tool: \(name)")
        }

        let invocation: MCPToolInvocationResult
        do {
            let arguments = try request.toolArguments.get()
            try definition.validateArgumentNames(arguments.names)
            invocation = try toolHandler.call(name: name, arguments: arguments)
        } catch {
            let message = StateCodec.errorMessage(error)
            invocation = .init(
                text: message,
                structuredContent: JSONValue.object(["error": .string(message), "tool": .string(name)]),
                isError: true
            )
        }
        var content: [JSONValue] = [.object([
            "type": .string("text"), "text": .string(invocation.text),
        ])]
        // Validation errors have no array payload matching the advertised schema.
        if invocation.isError && definition.returnsArray {
            return complete(["content": .array(content), "isError": .bool(true)], era: era)
        }
        var structured = ResultField(value: invocation.structuredContent)
        if era != .current && definition.returnsArray {
            structured = ResultField(value: ["result": structured])
        }
        if era == .legacy("2024-11-05") {
            let data = try StateCodec.encode(structured, pretty: false)
            content.append(.object([
                "type": .string("text"), "text": .string(String(decoding: data, as: UTF8.self)),
            ]))
        }
        var result = complete([
            "content": .array(content),
            "isError": .bool(invocation.isError),
        ], era: era)
        result["structuredContent"] = structured
        return result
    }

    private func complete(_ fields: [String: JSONValue], era: MCPProtocolEra) -> [String: ResultField] {
        var result = fields
        if era == .current {
            result["resultType"] = .string("complete")
            result["_meta"] = .object([
                "io.modelcontextprotocol/serverInfo": serverInfo,
            ])
        }
        return result.mapValues { ResultField(value: $0) }
    }

    private func invalidRequest(id: JSONValue? = nil) -> Data? {
        encode(errorResponse(id: id, code: -32600, message: "Invalid Request", data: nil))
    }

    private var serverInfo: JSONValue {
        .object([
            "name": .string(Self.serverName),
            "version": .string(AwesomeIOSSim.version),
        ])
    }

    private var instructions: String {
        "Inspect inventory and snapshots first. Generate a plan before applying it. "
            + "simulator_apply is a dry run unless confirm is explicitly true."
    }

    private func errorResponse(
        id: JSONValue?,
        code: Int,
        message: String,
        data: JSONValue?
    ) -> JSONValue {
        var error: [String: JSONValue] = [
            "code": .integer(code),
            "message": .string(message),
        ]
        if let data { error["data"] = data }
        var response: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "error": .object(error),
        ]
        response["id"] = id
        return .object(response)
    }

    private func encode(_ value: JSONValue) -> Data? {
        try? StateCodec.encode(value, pretty: false)
    }
}

