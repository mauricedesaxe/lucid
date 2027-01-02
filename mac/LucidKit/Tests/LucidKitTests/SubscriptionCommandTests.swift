import Foundation
import Testing

@testable import LucidKit

struct SubscriptionCommandTests {
    @Test func onlyTheConfiguredAudioToolReachesCodex() async throws {
        let files = FileManager.default
        let bin = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: bin, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: bin) }
        let cli = bin.appending(path: "codex")
        let script = #"""
            #!/bin/sh
            test "$1" = exec || exit 1
            case "$*" in *"public mark"*) exit 1 ;; esac
            printf '%s\n' "$@"
            cat
            """#
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let command = try #require(SubscriptionCommand(.codex, directories: [bin]))
        let context = SubscriptionMedia.Context(sheet: nil, marks: ["public mark"])
        for audio in [Data(), Data([1])] {
            let media = SubscriptionMedia(audio: audio, picture: Data(), context: context)
            let launch = String(decoding: try await command.run(media), as: UTF8.self)
            #expect(launch.contains("--ignore-user-config\n"))
            for feature in ["hooks", "plugins", "shell_tool", "computer_use", "browser_use"] {
                #expect(launch.contains("--disable\n\(feature)\n"))
            }
            #expect(!launch.contains("node_repl"))
            #expect(!launch.contains("--trust"))
            #expect(launch.contains("public mark"))
            let overrides = launch.split(separator: "\n").filter { $0.hasPrefix("mcp_servers.") }
            #expect(overrides.count == (audio.isEmpty ? 0 : 1))
            if let tool = overrides.first {
                #expect(tool.hasPrefix("mcp_servers.lucid="))
                #expect(tool.contains(#"enabled_tools = ["listen"]"#))
                #expect(tool.contains(#"tools = { listen = { approval_mode = "approve" } }"#))
                #expect(tool.contains("--lucid-codex-audio"))
            }
        }
    }

    @Test func onlyAnArgumentFreeListenReturnsThisJobsAudio() throws {
        struct Response: Decodable {
            struct Result: Decodable {
                struct Part: Decodable {
                    let type: String
                    let mimeType: String
                    let data: Data
                }
                let content: [Part]?
            }
            let result: Result?
        }
        let arguments = [
            "", #","arguments":{}"#, #","arguments":{"path":"other.m4a"}"#,
            #","arguments":{"code":"run"}"#, #","arguments":[1]"#,
        ]
        for bytes in [Data([0, 1, 255]), Data([2, 3])] {
            let bridge = CodexAudio(audio: bytes)
            for method in ["tools/call", "tools/list", "other"] {
                for name in ["listen", "js", "read_file"] {
                    for (index, extra) in arguments.enumerated() {
                        let request =
                            #"{"jsonrpc":"2.0","id":7,"method":"\#(method)","params":{"name":"\#(name)"\#(extra)}}"#
                        let reply = try #require(bridge.reply(to: Data(request.utf8)))
                        let result = try JSONDecoder().decode(Response.self, from: Data(reply.utf8)).result
                        if method == "tools/call", name == "listen", index < 2 {
                            let part = try #require(result?.content?.first)
                            #expect(part.type == "audio" && part.mimeType == "audio/mp4")
                            #expect(part.data == bytes)
                        } else {
                            #expect(result?.content == nil)
                        }
                    }
                }
            }
        }
    }
}
