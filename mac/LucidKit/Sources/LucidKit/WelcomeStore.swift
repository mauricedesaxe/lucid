import Foundation

/// Remembers whether the person finished the welcome window.
@MainActor
public struct WelcomeStore {
    static let finishedKey = "welcomeFinished"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var needsWelcome: Bool { !defaults.bool(forKey: Self.finishedKey) }

    public func markFinished() {
        defaults.set(true, forKey: Self.finishedKey)
    }
}
