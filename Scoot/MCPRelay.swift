import Foundation

/// `Pressto.app/Contents/MacOS/Pressto --mcp`: an MCP server on stdio that
/// starts no UI and touches no accessibility API. It forwards each tool call
/// to the running app over `MCPSocket`, because only the app holds the
/// Accessibility grant (TCC grants it per binary, per launch context).
enum MCPRelay {

    static let flag = "--mcp"

    static func run() -> Never {

        signal(SIGPIPE, SIG_IGN)

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

        let server = MCPServer(version: version) { tool, arguments in
            MCPSocket.call(tool: tool, arguments: arguments)
        }

        while let line = readLine(strippingNewline: true) {
            guard let response = server.handle(line: line) else {
                continue
            }
            FileHandle.standardOutput.write(Data((response + "\n").utf8))
        }

        exit(0)
    }
}
