import Foundation

/// What a tool call produced: a plain sentence or a JSON document, and whether
/// it is an error. Errors travel as tool results (`isError: true`), not as
/// JSON-RPC errors, so the agent reads them like any other answer.
struct MCPToolResult: Equatable, Sendable {

    var text: String

    var isError: Bool = false

    static func error(_ message: String) -> MCPToolResult {
        MCPToolResult(text: message, isError: true)
    }

    /// A successful result carrying `object` as pretty, key-sorted JSON.
    static func json(_ object: [String: Any]) -> MCPToolResult {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            return .error("Pressto could not encode its answer.")
        }
        return MCPToolResult(text: text)
    }
}

/// The MCP side of `Pressto --mcp`: JSON-RPC 2.0 over stdio, one message per
/// line. Pure — it turns a request line into a response line and hands tool
/// calls to `call` — so the framing is unit-tested without a socket.
///
/// Supported: `initialize`, `ping`, `tools/list`, `tools/call`.
/// Notifications (no `id`) and responses from the client are ignored.
struct MCPServer {

    static let protocolVersion = "2025-06-18"

    /// Versions whose semantics this server implements. A client asking for
    /// another one is offered ours, as MCP's version negotiation requires.
    static let supportedProtocolVersions: Set<String> = [protocolVersion]

    static func negotiatedVersion(_ requested: String?) -> String {
        guard let requested, supportedProtocolVersions.contains(requested) else {
            return protocolVersion
        }
        return requested
    }

    var name = "pressto"

    var version = "0"

    /// Runs one tool; blocking is fine (the relay has nothing else to do).
    let call: (_ tool: String, _ arguments: [String: Any]) -> MCPToolResult

    /// The response to `line`, or nil when nothing should be written back.
    func handle(line: String) -> String? {

        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty else {
            return nil
        }

        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return error(-32700, "Parse error", id: NSNull())
        }

        guard let message = object as? [String: Any] else {
            return error(-32600, "Invalid Request", id: NSNull())
        }

        guard let method = message["method"] as? String else {
            // A response to something we never send, or junk.
            if message["result"] != nil || message["error"] != nil {
                return nil
            }
            return error(-32600, "Invalid Request", id: message["id"] ?? NSNull())
        }

        guard let id = message["id"], !(id is NSNull) else {
            return nil // notification
        }

        let params = message["params"] as? [String: Any] ?? [:]

        switch method {

        case "initialize":
            return result([
                "protocolVersion": Self.negotiatedVersion(params["protocolVersion"] as? String),
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": name, "version": version],
                "instructions": "Pressto sees and presses the controls of the frontmost Mac app by name. Call list_elements first, then press, set_text or point_at with its snapshot_id and an element id.",
            ], id: id)

        case "ping":
            return result([String: Any](), id: id)

        case "tools/list":
            return result(["tools": MCPTools.definitions], id: id)

        case "tools/call":
            guard let tool = params["name"] as? String else {
                return error(-32602, "Invalid params: tools/call needs a name", id: id)
            }
            let outcome = call(tool, params["arguments"] as? [String: Any] ?? [:])
            return result([
                "content": [["type": "text", "text": outcome.text]],
                "isError": outcome.isError,
            ], id: id)

        default:
            return error(-32601, "Method not found: \(method)", id: id)
        }
    }

    private func result(_ result: [String: Any], id: Any) -> String {
        encode(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func error(_ code: Int, _ message: String, id: Any) -> String {
        let error: [String: Any] = ["code": code, "message": message]
        return encode(["jsonrpc": "2.0", "id": id, "error": error])
    }

    private func encode(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"error":{"code":-32603,"message":"Internal error"},"id":null,"jsonrpc":"2.0"}"#
        }
        return text
    }
}

/// The tools Pressto offers, as `tools/list` describes them.
enum MCPTools {

    static let listElements = "list_elements"
    static let press = "press"
    static let setText = "set_text"
    static let pointAt = "point_at"

    static var definitions: [[String: Any]] {
        let snapshot: [String: Any] = ["type": "integer", "description": "snapshot_id returned by list_elements."]
        let id: [String: Any] = ["type": "integer", "description": "Element id within that snapshot."]
        let app: [String: Any] = ["type": "string", "description": "Name or bundle id of a running app. Defaults to the frontmost app."]

        let limit: [String: Any] = ["type": "integer", "description": "Maximum number of elements (default 50)."]

        func string(_ description: String) -> [String: Any] {
            ["type": "string", "description": description]
        }

        func tool(_ name: String, _ description: String, _ properties: [String: [String: Any]], required: [String] = []) -> [String: Any] {
            var schema: [String: Any] = ["type": "object", "properties": properties]
            if !required.isEmpty {
                schema["required"] = required
            }
            return ["name": name, "description": description, "inputSchema": schema]
        }

        return [
            tool(listElements,
                 "List the named controls (buttons, links, fields, tabs, menu items) of an app's focused window. Returns a snapshot_id and elements with id, role, label, value, frame and enabled. Ids are valid only within their snapshot.",
                 ["app": app, "query": string("Fuzzy filter on the label and context."), "limit": limit]),
            tool(press,
                 "Press an element: by snapshot_id + id, or by query (a fresh walk; when several elements tie, the candidates are returned instead of pressing).",
                 ["snapshot_id": snapshot, "id": id, "query": string("Label of the element to press."), "app": app]),
            tool(setText,
                 "Replace the text of a text field or text area.",
                 ["snapshot_id": snapshot, "id": id, "text": string("The new text.")],
                 required: ["snapshot_id", "id", "text"]),
            tool(pointAt,
                 "Briefly draw a ring around an element so the user can see which one is meant, without pressing it.",
                 ["snapshot_id": snapshot, "id": id],
                 required: ["snapshot_id", "id"]),
        ]
    }
}
