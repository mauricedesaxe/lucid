import Foundation

/// Private stdio MCP transport for one Codex invocation. No caller-supplied path or code.
public struct CodexAudio {
    public static let flag = "--lucid-codex-audio"
    let audio: Data

    static func registration(in folder: URL) throws -> String {
        guard let app = Bundle.main.executableURL else { throw HostFailure.unsupported }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        func quoted(_ value: String) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
        return """
            mcp_servers.lucid={ command = \(try quoted(app.path)), args = ["\(flag)"], cwd = \(try quoted(folder.path)), \
            enabled_tools = ["listen"], tools = { listen = { approval_mode = "approve" } } }
            """
    }

    public static func serve() throws {
        let file = URL.currentDirectory().appending(path: "audio.m4a")
        let bridge = try CodexAudio(audio: Data(contentsOf: file))
        while let line = readLine() {
            if let reply = bridge.reply(to: Data(line.utf8)) {
                try FileHandle.standardOutput.write(contentsOf: Data((reply + "\n").utf8))
            }
        }
    }

    private struct Request: Decodable {
        let jsonrpc: String
        let id: Int
        let method: String
    }

    private struct Call: Decodable {
        struct Parameters: Decodable {
            let name: String
            let arguments: [String: String]?
        }
        let params: Parameters
    }

    func reply(to line: Data) -> String? {
        let decoder = JSONDecoder()
        guard let request = try? decoder.decode(Request.self, from: line), request.jsonrpc == "2.0" else { return nil }
        let prefix = #"{"jsonrpc":"2.0","id":\#(request.id),"#
        let result: String
        switch request.method {
        case "initialize":
            result =
                #"{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"Lucid","version":"1"}}"#
        case "ping":
            result = "{}"
        case "tools/list":
            result = #"""
                {"tools":[{"name":"listen","description":"Hear this recording.",
                "inputSchema":{"type":"object","properties":{},"additionalProperties":false},
                "annotations":{"readOnlyHint":true,"openWorldHint":false}}]}
                """#.replacingOccurrences(of: "\n", with: "")
        case "tools/call":
            guard let call = try? decoder.decode(Call.self, from: line), call.params.name == "listen",
                call.params.arguments?.isEmpty != false
            else { return prefix + #""error":{"code":-32602,"message":"Expected listen without arguments"}}"# }
            result = #"{"content":[{"type":"audio","mimeType":"audio/mp4","data":"\#(audio.base64EncodedString())"}]}"#
        default:
            return prefix + #""error":{"code":-32601,"message":"Method not found"}}"#
        }
        return prefix + #""result":\#(result)}"#
    }
}
