import Foundation

enum SubscriptionTool: String, Codable, CaseIterable, Sendable {
    case codex = "gpt-6.3-astra"
    case gemini = "gemini-4-carbon-medium"

    var name: String { self == .codex ? "Codex" : "Antigravity Gemini" }

}

enum HostFailure: String, Error, Sendable {
    case offline, unsupported, silent, failed, unauthorized, rejected, uncertain, storage, locked, accessDenied

    var message: String {
        switch self {
        case .offline: "Offline. Check your connection and subscription sign-in."
        case .unsupported: "Unsupported. Install or update Codex or Antigravity. It must hear speech and read images."
        case .silent: "Silent tool. No answer came back. Check the command-line tool."
        case .failed: "Failed. The command or its answer was invalid. Check the tool."
        case .locked: "Unlock your login Keychain and retry. Pickup is off."
        case .accessDenied:
            "Keychain access denied. Allow this version of Lucid to access the Keychain. A new token needs the same permission."
        case .storage: "Keychain unavailable. Check your login Keychain and retry. Pickup is off."
        case .unauthorized: "Not authorized. Connect with a current host token for this Worker."
        case .rejected: "The job or lease changed. Check the revision and pick up again."
        case .uncertain: "Submission not confirmed. Check processing on the Worker before retrying."
        }
    }
}

struct SubscriptionAnswer: Codable, Sendable {
    struct Transcript: Codable {
        struct Segment: Codable {
            let start: Double
            let end: Double
            let text: String
        }
        let language: String
        let segments: [Segment]
    }
    struct Images: Codable {
        struct Frame: Codable {
            let tile: Int
            let description: String
            let visibleText: String
        }
        let frames: [Frame]
    }
    struct Summary: Codable {
        struct Highlight: Codable {
            let start: Double
            let text: String
        }
        let summary: String
        let highlights: [Highlight]
    }
    let transcript: Transcript
    let images: Images
    let summary: Summary

    static func decode(_ data: Data) throws -> Self {
        guard !data.allSatisfy({ $0.isASCIIWhitespace }) else { throw HostFailure.silent }
        guard let answer = try? JSONDecoder().decode(Self.self, from: data) else { throw HostFailure.failed }
        return answer
    }
}

private extension UInt8 {
    var isASCIIWhitespace: Bool { self == 32 || (9...13).contains(self) }
}

struct SetupAnswer: Decodable, Sendable {
    let speech: String
    let image: String
}

struct SubscriptionMedia: Sendable {
    struct Context: Codable {
        struct Sheet: Codable {
            let columns: Int
            let tileWidth: Int
            let tileHeight: Int
            let times: [Double]
        }
        let sheet: Sheet?
        let marks: [String]
    }
    let audio: Data
    let picture: Data
    let context: Context?
}

struct JobLease: Decodable, Sendable {
    let jobId: String
    let jobToken: String
    let expiresAt: Int

    var canStartCommand: Bool {
        let submissionMargin: TimeInterval = 60
        return Double(expiresAt) - Date().timeIntervalSince1970 >= SubscriptionCommand.timeoutSeconds + submissionMargin
    }
}
