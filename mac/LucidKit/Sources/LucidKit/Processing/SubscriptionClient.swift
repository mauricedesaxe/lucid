import Foundation

private final class NoProcessingRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct RPCRequest<Params: Encodable>: Encodable {
    let jsonrpc = "2.0"
    let id: Int?
    let method: String
    let params: Params
}

private struct RPCReply<Value: Decodable>: Decodable {
    let jsonrpc: String
    let id: Int
    let result: Value?
}

private struct ToolCall<Arguments: Encodable>: Encodable {
    let name: String
    let arguments: Arguments
}

private struct ToolResult<Value: Decodable>: Decodable {
    let isError: Bool?
    let structuredContent: Value?
}

private struct Empty: Codable {}

struct SubscriptionClient: Sendable {
    private static let version = "2025-11-25"
    private let endpoint: URL
    private let token: String
    private let session = URLSession(configuration: .ephemeral, delegate: NoProcessingRedirect(), delegateQueue: nil)

    init(origin: String, token: String) throws {
        guard let url = URL(string: origin, encodingInvalidCharacters: false), url.scheme == "https",
            url.host != nil, url.user == nil, url.password == nil, url.fragment == nil, url.query == nil,
            url.path.isEmpty || url.path == "/", token.wholeMatch(of: /[a-zA-Z0-9_-]{43}/) != nil
        else { throw HostFailure.unauthorized }
        endpoint = url.appending(path: "mcp")
        self.token = token
    }

    func disconnect() { session.invalidateAndCancel() }

    private func send<Params>(_ message: RPCRequest<Params>) async throws -> Data {
        var request = URLRequest(url: endpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(Self.version, forHTTPHeaderField: "MCP-Protocol-Version")
        request.httpBody = try JSONEncoder().encode(message)
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw HostFailure.failed }
        switch response.statusCode {
        case 200, 202: return data
        case 401, 403: throw HostFailure.unauthorized
        case 500...599: throw URLError(.cannotConnectToHost)
        default: throw HostFailure.failed
        }
    }

    private func request<Params: Encodable, Reply: Decodable>(_ method: String, _ params: Params) async throws -> Reply
    {
        let data = try await send(RPCRequest(id: 1, method: method, params: params))
        let reply = try JSONDecoder().decode(RPCReply<Reply>.self, from: data)
        guard reply.jsonrpc == "2.0", reply.id == 1, let result = reply.result else { throw HostFailure.failed }
        return result
    }

    private func call<Arguments: Encodable, Value: Decodable>(_ name: String, _ arguments: Arguments) async throws
        -> Value
    {
        let result: ToolResult<Value> = try await request("tools/call", ToolCall(name: name, arguments: arguments))
        guard result.isError != true, let value = result.structuredContent else { throw HostFailure.rejected }
        return value
    }

    func connect() async throws {
        struct Initialize: Encodable {
            let protocolVersion = SubscriptionClient.version
            let clientInfo = ["name": "Lucid", "version": "1"]
            let capabilities = Empty()
        }
        struct Server: Decodable {
            struct Capabilities: Decodable { let tools: Empty }
            let capabilities: Capabilities
            let protocolVersion: String
        }
        let server: Server = try await request("initialize", Initialize())
        guard server.protocolVersion == Self.version else { throw HostFailure.unsupported }
        _ = try await send(RPCRequest(id: nil, method: "notifications/initialized", params: Empty()))
    }

    func nextJob() async throws -> String? {
        struct List: Decodable {
            struct Job: Decodable { let jobId: String }
            let jobs: [Job]
        }
        let list: List = try await call("list_pending", Empty())
        return list.jobs.first?.jobId
    }

    func samples() async throws -> SubscriptionMedia {
        struct Samples: Decodable {
            let audio: Data
            let picture: Data
        }
        let samples: Samples = try await call("setup_samples", Empty())
        return SubscriptionMedia(audio: samples.audio, picture: samples.picture, context: nil)
    }

    func check(_ tool: SubscriptionTool, answer: SetupAnswer) async throws {
        struct Check: Decodable { let passed: Bool }
        let args = ["model": tool.rawValue, "speech": answer.speech, "image": answer.image]
        do {
            let reply: Check = try await call("check_model", args)
            if !reply.passed { throw HostFailure.unsupported }
        } catch HostFailure.rejected { throw HostFailure.unsupported }
    }

    func claim(_ job: String, using tool: SubscriptionTool) async throws -> JobLease {
        let lease: JobLease = try await call("claim_job", ["jobId": job, "model": tool.rawValue])
        guard lease.jobId == job, lease.canStartCommand else { throw HostFailure.rejected }
        return lease
    }

    private struct Input: Encodable {
        let jobId: String
        let jobToken: String
        let input: String
        let offset: Int
    }

    private func file(_ input: String, lease: JobLease) async throws -> Data {
        struct Chunk: Decodable {
            let size: Int
            let data: Data
        }
        var bytes = Data()
        var size: Int?
        repeat {
            let args = Input(jobId: lease.jobId, jobToken: lease.jobToken, input: input, offset: bytes.count)
            let chunk: Chunk = try await call("read_input", args)
            guard (size ?? chunk.size) == chunk.size, (0...64 * 1024 * 1024).contains(chunk.size),
                chunk.size == 0 || !chunk.data.isEmpty, chunk.data.count <= chunk.size - bytes.count
            else { throw HostFailure.unsupported }
            size = chunk.size
            bytes.append(chunk.data)
        } while bytes.count != size
        return bytes
    }

    func media(_ lease: JobLease) async throws -> SubscriptionMedia {
        let audio = try await file("audio", lease: lease)
        let picture = try await file("keyframes", lease: lease)
        guard !audio.isEmpty || !picture.isEmpty else { throw HostFailure.unsupported }
        let args = Input(jobId: lease.jobId, jobToken: lease.jobToken, input: "context", offset: 0)
        let context: SubscriptionMedia.Context = try await call("read_input", args)
        return SubscriptionMedia(audio: audio, picture: picture, context: context)
    }

    func submit(_ answer: SubscriptionAnswer, lease: JobLease, tool: SubscriptionTool) async throws {
        struct Submission: Encodable {
            let jobId: String
            let jobToken: String
            let model: SubscriptionTool
            let transcript: SubscriptionAnswer.Transcript
            let images: SubscriptionAnswer.Images
            let summary: SubscriptionAnswer.Summary
        }
        let args = Submission(
            jobId: lease.jobId, jobToken: lease.jobToken, model: tool,
            transcript: answer.transcript, images: answer.images, summary: answer.summary)
        struct Receipt: Decodable { let state: String }
        do {
            let receipt: Receipt = try await call("submit_results", args)
            guard receipt.state == "done" else { throw HostFailure.uncertain }
        } catch HostFailure.rejected { throw HostFailure.failed } catch { throw HostFailure.uncertain }
    }

    func stop(_ lease: JobLease, reason: HostFailure) async throws {
        let args = ["jobId": lease.jobId, "jobToken": lease.jobToken, "state": reason.rawValue]
        let _: Empty = try await call("stop_job", args)
    }
}

@MainActor
protocol SubscriptionQueue {
    func connect() async throws
    func disconnect()
    func nextJob() async throws -> String?
    func samples() async throws -> SubscriptionMedia
    func check(_ tool: SubscriptionTool, answer: SetupAnswer) async throws
    func claim(_ job: String, using tool: SubscriptionTool) async throws -> JobLease
    func media(_ lease: JobLease) async throws -> SubscriptionMedia
    func submit(_ answer: SubscriptionAnswer, lease: JobLease, tool: SubscriptionTool) async throws
    func stop(_ lease: JobLease, reason: HostFailure) async throws
}

extension SubscriptionClient: SubscriptionQueue {}
