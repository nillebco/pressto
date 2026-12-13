import XCTest

/// Tests the pure half of Pressto's MCP server: the JSON-RPC framing, the
/// snapshot id store, query resolution and secure-field redaction. No socket,
/// no live accessibility tree.
final class MCPTests: XCTestCase {

    // MARK: Framing

    private var calls: [(String, [String: Any])] = []

    private func server(result: MCPToolResult = MCPToolResult(text: "ok")) -> MCPServer {
        MCPServer(version: "1.2") { [unowned self] tool, arguments in
            calls.append((tool, arguments))
            return result
        }
    }

    private func decode(_ line: String?, file: StaticString = #filePath, line number: UInt = #line) throws -> [String: Any] {
        let line = try XCTUnwrap(line, "expected a response", file: file, line: number)
        XCTAssertFalse(line.contains("\n"), "one message per line", file: file, line: number)
        let object = try JSONSerialization.jsonObject(with: Data(line.utf8))
        return try XCTUnwrap(object as? [String: Any], file: file, line: number)
    }

    func testInitializeAnswersWithServerInfoAndToolsCapability() throws {
        let response = try decode(server().handle(line: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#))

        XCTAssertEqual(response["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(response["id"] as? Int, 1)
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-03-26")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
        let info = try XCTUnwrap(result["serverInfo"] as? [String: Any])
        XCTAssertEqual(info["name"] as? String, "pressto")
        XCTAssertEqual(info["version"] as? String, "1.2")
    }

    func testInitializeWithoutVersionOffersOurs() throws {
        let response = try decode(server().handle(line: #"{"jsonrpc":"2.0","id":"a","method":"initialize"}"#))
        XCTAssertEqual(response["id"] as? String, "a")
        XCTAssertEqual((response["result"] as? [String: Any])?["protocolVersion"] as? String, MCPServer.protocolVersion)
    }

    func testToolsListNamesTheFourTools() throws {
        let response = try decode(server().handle(line: #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#))
        let tools = try XCTUnwrap((response["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["list_elements", "press", "set_text", "point_at"])
        for tool in tools {
            XCTAssertEqual((tool["inputSchema"] as? [String: Any])?["type"] as? String, "object")
        }
    }

    func testToolsCallForwardsNameAndArguments() throws {
        let response = try decode(server().handle(line: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"press","arguments":{"query":"Save"}}}"#))

        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.0, "press")
        XCTAssertEqual(calls.first?.1["query"] as? String, "Save")

        let result = try XCTUnwrap(response["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, false)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["type"] as? String, "text")
        XCTAssertEqual(content.first?["text"] as? String, "ok")
    }

    func testToolErrorsAreToolResultsNotRPCErrors() throws {
        let response = try decode(server(result: .error("Pressto isn't running.")).handle(line: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list_elements"}}"#))

        XCTAssertNil(response["error"])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertEqual((result["content"] as? [[String: Any]])?.first?["text"] as? String, "Pressto isn't running.")
        XCTAssertEqual(calls.first?.1.count, 0, "missing arguments arrive as an empty object")
    }

    func testToolsCallWithoutNameIsInvalidParams() throws {
        let response = try decode(server().handle(line: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{}}"#))
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertTrue(calls.isEmpty)
    }

    func testUnknownMethodIsMethodNotFound() throws {
        let response = try decode(server().handle(line: #"{"jsonrpc":"2.0","id":6,"method":"resources/list"}"#))
        XCTAssertEqual(response["id"] as? Int, 6)
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32601)
    }

    func testParseErrorAnswersWithNullID() throws {
        let response = try decode(server().handle(line: "{not json"))
        XCTAssertTrue(response["id"] is NSNull)
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32700)
    }

    func testNonObjectIsInvalidRequest() throws {
        let response = try decode(server().handle(line: "[1,2]"))
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32600)
    }

    func testNotificationsBlankLinesAndClientResponsesGetNoAnswer() {
        let server = server()
        XCTAssertNil(server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        XCTAssertNil(server.handle(line: #"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"press"}}"#))
        XCTAssertNil(server.handle(line: "   "))
        XCTAssertNil(server.handle(line: #"{"jsonrpc":"2.0","id":9,"result":{}}"#))
        XCTAssertTrue(calls.isEmpty, "a notification never runs a tool")
    }

    func testPingAnswersEmptyResult() throws {
        let response = try decode(server().handle(line: #"{"jsonrpc":"2.0","id":7,"method":"ping"}"#))
        XCTAssertEqual((response["result"] as? [String: Any])?.count, 0)
    }

    // MARK: Snapshot store

    func testSnapshotIdsResolveWithinTheirSnapshot() throws {
        var store = MCPSnapshotStore<String>(capacity: 3)
        let first = store.insert(["Save", "Cancel"])
        let second = store.insert(["Back"])

        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try store.handle(snapshot: first, id: 1), "Cancel")
        XCTAssertEqual(try store.handle(snapshot: second, id: 0), "Back")
    }

    func testOldestSnapshotIsEvicted() throws {
        var store = MCPSnapshotStore<Int>(capacity: 2)
        let a = store.insert([1])
        let b = store.insert([2])
        let c = store.insert([3])

        XCTAssertThrowsError(try store.handle(snapshot: a, id: 0)) { error in
            XCTAssertTrue((error as? MCPError)?.message.contains("list_elements") == true)
        }
        XCTAssertEqual(try store.handle(snapshot: b, id: 0), 2)
        XCTAssertEqual(try store.handle(snapshot: c, id: 0), 3)
        XCTAssertEqual(store.snapshots.count, 2)
    }

    func testStaleIdIsAnError() {
        var store = MCPSnapshotStore<Int>()
        let snapshot = store.insert([1, 2])

        XCTAssertThrowsError(try store.handle(snapshot: snapshot, id: 2))
        XCTAssertThrowsError(try store.handle(snapshot: snapshot, id: -1))
        XCTAssertThrowsError(try store.handle(snapshot: snapshot + 1, id: 0))
    }

    // MARK: Query resolution

    func testTiedQueryReturnsCandidates() {
        let labels = ["Delete", "Delete", "Archive"]
        guard case .ambiguous(let candidates) = MCPQuery.resolve(labels, query: "delete", text: { $0 }) else {
            return XCTFail("two equal labels must not be guessed between")
        }
        XCTAssertEqual(candidates, ["Delete", "Delete"])
    }

    func testEqualFuzzyScoresReturnCandidates() {
        // "op" scores the same prefix match on both.
        guard case .ambiguous(let candidates) = MCPQuery.resolve(["Open", "Options"], query: "op", text: { $0 }) else {
            return XCTFail("a score tie must return candidates")
        }
        XCTAssertEqual(Set(candidates), ["Open", "Options"])
    }

    func testExactLabelWinsOverLongerMatches() {
        guard case .unique(let label) = MCPQuery.resolve(["Open in New Tab", "Open", "Reopen"], query: "open", text: { $0 }) else {
            return XCTFail("an exact label is not ambiguous")
        }
        XCTAssertEqual(label, "Open")
    }

    func testBestScoreWins() {
        guard case .unique(let label) = MCPQuery.resolve(["Send", "Settings"], query: "sett", text: { $0 }) else {
            return XCTFail("only one label matches")
        }
        XCTAssertEqual(label, "Settings")
    }

    func testNoMatchAndEmptyQueryResolveToNone() {
        guard case .none = MCPQuery.resolve(["Save"], query: "zzz", text: { $0 }) else {
            return XCTFail("nothing matches")
        }
        guard case .none = MCPQuery.resolve(["Save"], query: "  ", text: { $0 }) else {
            return XCTFail("an empty query presses nothing")
        }
    }

    // MARK: Element encoding

    func testSecureFieldNeverCarriesItsValue() {
        let password = MCPElementInfo(role: "AXTextField", subrole: "AXSecureTextField", label: "Password", value: "hunter2")
        let json = password.json(id: 0)

        XCTAssertTrue(password.isSecure)
        XCTAssertNil(json["value"])
        XCTAssertEqual(json["secure"] as? Bool, true)
        XCTAssertEqual(json["role"] as? String, "AXTextField")
        XCTAssertFalse(String(describing: json).contains("hunter2"))
    }

    func testSecureRoleIsAlsoRedacted() {
        let field = MCPElementInfo(role: "AXSecureTextField", label: "PIN", value: "1234")
        XCTAssertNil(field.json(id: 0)["value"])
    }

    func testPlainFieldValueIsTruncated() {
        let long = String(repeating: "a", count: MCPElementInfo.maximumValueLength + 50)
        let json = MCPElementInfo(role: "AXTextArea", label: "Notes", value: long).json(id: 3)

        let value = json["value"] as? String
        XCTAssertEqual(value?.count, MCPElementInfo.maximumValueLength + 1)
        XCTAssertTrue(value?.hasSuffix("…") == true)
        XCTAssertEqual(json["id"] as? Int, 3)
    }

    func testElementJSONCarriesFrameAndEnabled() {
        let json = MCPElementInfo(role: "AXButton", label: "Save", context: "button",
                                  frame: CGRect(x: 10.4, y: 20.6, width: 80, height: 24), enabled: false).json(id: 1)

        XCTAssertEqual(json["enabled"] as? Bool, false)
        XCTAssertEqual(json["context"] as? String, "button")
        let frame = json["frame"] as? [String: Int]
        XCTAssertEqual(frame?["x"], 10)
        XCTAssertEqual(frame?["y"], 21)
        XCTAssertEqual(frame?["width"], 80)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(json))
    }

    func testArgumentsAcceptNumbersAndNumericStrings() {
        XCTAssertEqual(MCPArguments.int(NSNumber(value: 4)), 4)
        XCTAssertEqual(MCPArguments.int("7"), 7)
        XCTAssertNil(MCPArguments.int("seven"))
        XCTAssertNil(MCPArguments.string("   "))
        XCTAssertEqual(MCPArguments.string(" Save "), "Save")
    }
}
