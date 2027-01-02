import Foundation
import Observation

@MainActor
@Observable
public final class SubscriptionHost {
    private(set) var status = "Not connected. Route A stays the default."
    private(set) var origin = ""
    private(set) var connected = false
    private(set) var busy = false
    private(set) var automatic = false
    @ObservationIgnored private var queueOffline = false
    private(set) var restoreFailed = false
    private(set) var removalFailed = false
    private let vault: any HostCredentialStore
    private let makeClient: (String, String) throws -> any SubscriptionQueue
    @ObservationIgnored private var client: (any SubscriptionQueue)?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private(set) var work: Task<Void, Never>?
    @ObservationIgnored private var checked: Set<SubscriptionTool> = []

    public convenience init() {
        self.init(vault: LoginKeychain(), makeClient: SubscriptionClient.init(origin:token:))
    }

    init(vault: any HostCredentialStore, makeClient: @escaping (String, String) throws -> any SubscriptionQueue) {
        self.vault = vault
        self.makeClient = makeClient
    }

    public func resume() {
        guard !removalFailed else { return }
        begin(nil)
    }

    func connect(origin: String, token: String, automatic: Bool) {
        begin(HostCredential(origin: origin, token: token, automatic: automatic))
    }

    private func begin(_ replacement: HostCredential?) {
        guard client == nil, !busy else { return }
        busy = true
        status = "Checking Keychain access…"
        work = Task {
            do {
                let credential: HostCredential
                if let replacement {
                    credential = replacement
                } else {
                    let data = try await vault.read()
                    try Task.checkCancellation()
                    guard let data else {
                        busy = false
                        restoreFailed = false
                        status = "Not connected. Route A stays the default."
                        return
                    }
                    credential = try JSONDecoder().decode(HostCredential.self, from: data)
                }
                try await open(credential, restoring: replacement == nil)
            } catch {
                guard !Task.isCancelled else { return }
                let problem = failure(error)
                if replacement == nil && problem == .unauthorized {
                    await disconnect()
                } else {
                    endSession()
                    if replacement == nil { restoreFailed = true }
                }
                if !removalFailed || replacement != nil { status = problem.message }
            }
        }
    }

    private func open(_ credential: HostCredential, restoring: Bool) async throws {
        let connection = try makeClient(credential.origin, credential.token)
        origin = credential.origin
        client = connection
        status = "Checking host authorization…"
        try await authorize(connection, retryOffline: restoring && credential.automatic)
        try Task.checkCancellation()
        if !restoring {
            try await vault.save(JSONEncoder().encode(credential))
            try Task.checkCancellation()
        }
        restoreFailed = false
        removalFailed = false
        automatic = credential.automatic
        connected = true
        busy = false
        status = "Connected. No job picked up yet."
        if automatic { startWatching() }
    }

    private func authorize(_ connection: any SubscriptionQueue, retryOffline: Bool) async throws {
        while true {
            do { return try await connection.connect() } catch is URLError where retryOffline {
                status = "Offline. Lucid will reconnect automatically."
                try await Task.sleep(for: .seconds(30))
            }
        }
    }

    func disconnect() async {
        restoreFailed = false
        endSession()
        busy = true
        status = "Removing saved token…"
        defer { busy = false }
        do {
            try await vault.remove()
            removalFailed = false
            status = "Disconnected. No further pickups on this Mac."
        } catch {
            removalFailed = true
            status = "The token is still saved. \(failure(error).message)"
        }
    }

    private func endSession() {
        watch?.cancel()
        work?.cancel()
        client?.disconnect()
        client = nil
        queueOffline = false
        origin = ""
        checked.removeAll()
        connected = false
        automatic = false
        busy = false
    }

    // Only completed Route B uploads appear in the queue, including uploads from another Mac.
    private func startWatching() {
        watch = Task {
            while !Task.isCancelled {
                if !busy { pickUp(manual: false) }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    func pickUp(manual: Bool = true) {
        guard connected, !busy, let client else { return }
        busy = true
        work = Task {
            defer { if !Task.isCancelled { busy = false } }
            await processNext(client, manual: manual) { tool, media in
                guard let command = SubscriptionCommand(tool) else { throw HostFailure.unsupported }
                return try await command.run(media)
            }
        }
    }

    typealias RunTool = (SubscriptionTool, SubscriptionMedia) async throws -> Data

    func processNext(_ jobs: any SubscriptionQueue, manual: Bool, run: RunTool) async {
        do {
            guard let job = try await jobs.nextJob() else {
                if !Task.isCancelled && (manual || queueOffline) { status = "No pending subscription jobs." }
                queueOffline = false
                return
            }
            try Task.checkCancellation()
            queueOffline = false
            try await process(job, jobs: jobs, run: run)
        } catch {
            guard !Task.isCancelled else { return }
            let problem = failure(error)
            if problem == .unauthorized {
                await disconnect()
                if removalFailed { return }
            }
            queueOffline = problem == .offline
            status =
                queueOffline && automatic ? "Offline. Lucid will check the queue again automatically." : problem.message
        }
    }

    private func failure(_ error: Error) -> HostFailure {
        if error is URLError { return .offline }
        return error as? HostFailure ?? .failed
    }

    private func prepare(_ tool: SubscriptionTool, jobs: any SubscriptionQueue, run: RunTool) async throws {
        guard !checked.contains(tool) else { return }
        status = "Checking speech and pictures with \(tool.name)…"
        let sample = try await jobs.samples()
        let reply = try await run(tool, sample)
        guard let answer = try? JSONDecoder().decode(SetupAnswer.self, from: reply) else {
            throw HostFailure.unsupported
        }
        try await jobs.check(tool, answer: answer)
        try Task.checkCancellation()
        checked.insert(tool)
    }

    private func process(_ job: String, jobs: any SubscriptionQueue, run: RunTool) async throws {
        var lease: JobLease?
        var problem = HostFailure.unsupported
        for tool in SubscriptionTool.allCases {
            try Task.checkCancellation()
            do {
                try await prepare(tool, jobs: jobs, run: run)
            } catch {
                try Task.checkCancellation()
                if error is URLError || failure(error) == .unauthorized { throw error }
                // Setup uses only the public samples. Even a silent or invalid reply can safely fall back.
                problem = failure(error)
                continue
            }
            if lease == nil { lease = try await jobs.claim(job, using: tool) }
            guard let lease else { throw HostFailure.rejected }
            do {
                let media = try await jobs.media(lease)
                try Task.checkCancellation()
                guard lease.canStartCommand else { throw HostFailure.rejected }
                status = "Processing with \(tool.name)…"
                let reply = try await run(tool, media)
                let answer = try SubscriptionAnswer.decode(reply)
                try await jobs.submit(answer, lease: lease, tool: tool)
                try Task.checkCancellation()
                let speech =
                    answer.transcript.segments.isEmpty ? "Silent recording. No speech detected." : "Transcript ready."
                status = "Done with \(tool.name). \(speech)"
                return
            } catch {
                try Task.checkCancellation()
                problem = failure(error)
                if error is URLError || [.unauthorized, .rejected, .uncertain].contains(problem) { throw error }
                if problem != .offline && problem != .unsupported { break }
                checked.remove(tool)
            }
        }
        // A failed setup must not keep spending the subscription on every queue check.
        watch?.cancel()
        automatic = false
        if let lease {
            try await jobs.stop(lease, reason: problem)
            try Task.checkCancellation()
            status = "\(problem.message) Job stopped. The owner must restart processing on the Worker."
        } else {
            status = "\(problem.message) Still pending. Use Pick Up Next Job to retry."
        }
    }
}
