import Foundation
import Security
import Testing

@testable import LucidKit

struct SubscriptionTests {
    @MainActor
    @Test func onlyCheckedToolsOnAnAuthorizedLeaseReceiveMedia() async {
        let flags = [false, true]
        for authorized in flags {
            for enoughTime in flags {
                for codex in flags {
                    for gemini in flags {
                        let jobs = TestQueue()
                        jobs.authorized = authorized
                        jobs.enoughTime = enoughTime
                        let host = SubscriptionHost(vault: TestVault()) { _, _ in jobs }
                        var received: [SubscriptionTool] = []
                        await host.processNext(jobs, manual: true) { tool, media in
                            if media.context == nil {
                                if tool == .codex && !codex { throw HostFailure.silent }
                                if tool == .gemini && !gemini { throw HostFailure.failed }
                                return Self.setup
                            }
                            received.append(tool)
                            return Self.answer
                        }
                        if !authorized || !enoughTime || !(codex || gemini) {
                            #expect(received.isEmpty)
                            #expect(jobs.submissions.isEmpty)
                        } else {
                            let expected: [SubscriptionTool] = codex ? [.codex] : [.gemini]
                            #expect(received == expected)
                            #expect(jobs.submissions == expected)
                        }
                    }
                }
            }
        }
    }

    @MainActor
    @Test func pendingAndStoppedJobsHaveDifferentRecovery() async {
        let jobs = TestQueue()
        let host = SubscriptionHost(vault: TestVault()) { _, _ in jobs }
        await host.processNext(jobs, manual: false) { _, _ in throw HostFailure.failed }
        #expect(host.status.contains("Pick Up Next Job"))
        #expect(jobs.stopped == nil)
        await host.processNext(jobs, manual: true) { tool, media in
            if tool == .codex { throw HostFailure.failed }
            if media.context == nil { return Self.setup }
            throw HostFailure.silent
        }
        #expect(host.status.contains("owner"))
        #expect(jobs.stopped == .silent)
    }

    @MainActor
    @Test func rememberedHostRequiresFreshAuthorizationAndForgetsOnDisconnect() async throws {
        let origin = "https://lucid.test"
        let token = String(repeating: "t", count: 43)
        for automatic in [false, true] {
            for revoked in [false, true] {
                let vault = TestVault()
                let jobs = TestQueue()
                jobs.empty = true
                let host = SubscriptionHost(vault: vault) { _, _ in jobs }
                host.connect(origin: origin, token: token, automatic: automatic)
                await host.work?.value
                let saved = try #require(vault.data)
                await host.disconnect()
                #expect(vault.data == nil)

                vault.data = saved
                jobs.authorized = !revoked
                let reopened = SubscriptionHost(vault: vault) { address, bearer in
                    #expect(address == origin)
                    #expect(bearer == token)
                    return jobs
                }
                reopened.resume()
                await reopened.work?.value
                #expect(reopened.connected == !revoked)
                #expect(reopened.automatic == (automatic && !revoked))
                #expect((vault.data == nil) == revoked)
                #expect(jobs.connections == 2)
                await reopened.disconnect()
                reopened.resume()
                await reopened.work?.value
                #expect(!reopened.connected)
                #expect(jobs.connections == 2)
                #expect(vault.data == nil)
            }
        }
    }

    @MainActor
    @Test func aLockedKeychainDoesNotLoseControlOfTheSavedGrant() async throws {
        let vault = TestVault()
        let jobs = TestQueue()
        let host = SubscriptionHost(vault: vault) { _, _ in jobs }
        vault.data = try JSONEncoder().encode(
            HostCredential(origin: "https://lucid.test", token: String(repeating: "t", count: 43), automatic: false))
        vault.refusal = errSecDatabaseLocked
        host.resume()
        await host.work?.value
        #expect(host.restoreFailed && host.status.contains("Unlock"))
        #expect(jobs.connections == 0)
        vault.refusal = nil
        host.resume()
        await host.work?.value
        #expect(host.connected)
        vault.refusal = errSecDatabaseLocked
        await host.disconnect()
        #expect(!host.connected && host.removalFailed)
        vault.refusal = nil
        await host.disconnect()
        #expect(!host.removalFailed && vault.data == nil)
    }

    @MainActor
    @Test func aNewBuildNeedsKeychainAccessToRetryOrReplaceAGrant() async throws {
        let origin = "https://lucid.test"
        let old = HostCredential(origin: origin, token: String(repeating: "a", count: 43), automatic: true)
        for refusal in [errSecUserCanceled, errSecAuthFailed] {
            let vault = TestVault()
            vault.data = try JSONEncoder().encode(old)
            vault.refusal = refusal
            let jobs = TestQueue()
            jobs.empty = true
            let host = SubscriptionHost(vault: vault) { _, _ in jobs }
            host.resume()
            await host.work?.value
            #expect(jobs.connections == 0 && !host.automatic)
            #expect(host.status.contains("access") && !host.status.contains("Unlock"))
            if refusal == errSecUserCanceled {
                vault.refusal = nil
                host.resume()
                await host.work?.value
                #expect(host.connected && host.automatic && jobs.connections == 1)
            } else {
                await host.disconnect()
                #expect(host.removalFailed && !host.status.contains("Unlock"))
                let original = try #require(vault.data)
                let replacement = String(repeating: "b", count: 43)
                host.connect(origin: origin, token: replacement, automatic: true)
                await host.work?.value
                #expect(!host.connected && !host.automatic && host.removalFailed)
                #expect(host.status == HostFailure.accessDenied.message)
                #expect(vault.data == original)

                vault.refusal = nil
                host.connect(origin: origin, token: replacement, automatic: false)
                await host.work?.value
                #expect(host.connected && !host.automatic && !host.removalFailed)
                let saved = try JSONDecoder().decode(HostCredential.self, from: #require(vault.data))
                #expect(saved.token == replacement)
            }
            await host.disconnect()
        }
    }

    private static let setup = Data(#"{"speech":"Eagle landed","image":"Orchid 58"}"#.utf8)
    private static let answer = Data(
        #"{"transcript":{"language":"und","segments":[]},"images":{"frames":[]},"summary":{"summary":"No speech.","highlights":[]}}"#
            .utf8)

    @Test func distinguishesAnEmptyReplyFromASilentRecordingAndAnInvalidAnswer() throws {
        #expect(throws: HostFailure.silent) { try SubscriptionAnswer.decode(Data(" \n".utf8)) }
        #expect(throws: HostFailure.failed) { try SubscriptionAnswer.decode(Data("{}".utf8)) }
        let silent = try SubscriptionAnswer.decode(Self.answer)
        #expect(silent.transcript.segments.isEmpty)
    }
}

@MainActor
private final class TestQueue: SubscriptionQueue {
    var connections = 0
    var empty = false
    var authorized = true
    var enoughTime = true
    var submissions: [SubscriptionTool] = []
    var stopped: HostFailure?

    func connect() throws {
        connections += 1
        if !authorized { throw HostFailure.unauthorized }
    }
    func disconnect() {}

    func nextJob() throws -> String? {
        guard authorized else { throw HostFailure.unauthorized }
        return empty ? nil : "job"
    }

    func samples() -> SubscriptionMedia { SubscriptionMedia(audio: Data(), picture: Data(), context: nil) }

    func check(_ tool: SubscriptionTool, answer: SetupAnswer) throws {
        guard answer.speech == "Eagle landed", answer.image == "Orchid 58" else { throw HostFailure.unsupported }
    }

    func claim(_ job: String, using tool: SubscriptionTool) -> JobLease {
        JobLease(jobId: job, jobToken: "lease", expiresAt: Int(Date().timeIntervalSince1970) + (enoughTime ? 1800 : 60))
    }

    func media(_ lease: JobLease) -> SubscriptionMedia {
        SubscriptionMedia(audio: Data([1]), picture: Data(), context: .init(sheet: nil, marks: []))
    }

    func submit(_ answer: SubscriptionAnswer, lease: JobLease, tool: SubscriptionTool) { submissions.append(tool) }
    func stop(_ lease: JobLease, reason: HostFailure) { stopped = reason }
}

@MainActor
private final class TestVault: HostCredentialStore {
    var data: Data?
    var refusal: OSStatus?
    func read() throws -> Data? {
        if let refusal { try LoginKeychain.check(refusal) }
        return data
    }
    func save(_ credential: Data) throws {
        if let refusal { try LoginKeychain.check(refusal) }
        data = credential
    }
    func remove() throws {
        if let refusal { try LoginKeychain.check(refusal) }
        data = nil
    }
}
