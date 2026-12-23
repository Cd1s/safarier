import AppKit
import Foundation
import SafarierCore

/// Whether a starting manager has to replace itself to get the interface language the user chose.
/// Pure: everything it depends on is passed in, so no app has to be launched to test it.
enum UILanguageLaunchPolicy {
    /// The last relaunch we asked for. Kept in the user defaults because the new process is the one that needs it.
    struct Attempt: Equatable {
        var language: String
        var date: Date
    }

    enum Decision: Equatable {
        case proceed
        /// Start a new instance in this language; nil follows the system.
        case relaunch(String?)
    }

    /// Long enough for a slow first launch, short enough that starting the app again later gets a new try.
    static let attemptLifetime: TimeInterval = 60

    /// The saved choice as a language we ship. An update can drop a table; asking for a missing one would
    /// silently give the user the development language (Chinese), so such a choice counts as "follow system".
    static func effectiveLanguage(stored: String?, shipped: [String]) -> String? {
        guard let stored else { return nil }
        let wanted = normalized(stored)
        return shipped.first { normalized($0) == wanted }
    }

    /// The language given as `-AppleLanguages (xx, …)`, nil when the process was started without it.
    static func requestedLanguage(in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: "-AppleLanguages"), index + 1 < arguments.count else { return nil }
        let first = arguments[index + 1].split(separator: ",").first ?? ""
        let language = first.trimmingCharacters(in: CharacterSet(charactersIn: "()\"' \n\t"))
        return language.isEmpty ? nil : language
    }

    /// - Parameters:
    ///   - active: the localization this process really uses.
    ///   - requested: the language this process was started with.
    static func decision(
        stored: String?,
        shipped: [String],
        active: String?,
        requested: String?,
        lastAttempt: Attempt?,
        now: Date
    ) -> Decision {
        let wanted = effectiveLanguage(stored: stored, shipped: shipped)
        let recent = lastAttempt.flatMap { abs(now.timeIntervalSince($0.date)) < attemptLifetime ? $0.language : nil }

        if let requested {
            // Started in a language already. If that was not the last thing we asked for, somebody passed it on purpose.
            // If it was, the only reason to start over is that the user picked another language in the meantime.
            guard let recent, same(requested, recent), !same(requested, wanted) else { return .proceed }
            return .relaunch(wanted)
        }
        // A recent attempt for this language without its argument means the argument does not reach the new process.
        // Another attempt would end the same way, forever.
        guard let wanted, !same(wanted, active), !same(wanted, recent) else { return .proceed }
        return .relaunch(wanted)
    }

    /// Whether choosing `wanted` in the menu changes anything for the running process.
    static func needsRelaunch(wanted: String?, active: String?, requested: String?) -> Bool {
        guard let wanted else { return requested != nil }
        return !same(wanted, active)
    }

    static func same(_ lhs: String?, _ rhs: String?) -> Bool {
        lhs.map(normalized) == rhs.map(normalized)
    }

    private static func normalized(_ language: String) -> String {
        language.replacingOccurrences(of: "_", with: "-").lowercased()
    }
}

/// Replaces the running manager with a new instance without ever leaving the user with none.
///
/// The new instance needs `manager.lock`, so the old one lets go of it first. "The app was opened" is not proof that
/// the new instance survived: the old one leaves only after another process owns the lock, and in every other case
/// (launch failed, new instance died, nothing happened in time) takes the lock back and stays.
/// A new instance that shows up after that finds the lock taken, brings this one to the front and exits.
@MainActor
final class UILanguageRelauncher {
    enum LaunchState: Equatable, Sendable {
        case pending
        case running(pid: Int32)
        case failed
    }

    enum Outcome: Equatable {
        case waiting
        /// Another process is the manager now: this one has to exit.
        case handedOver
        /// This process is still the manager.
        case failed
    }

    struct Environment {
        /// The saved choice, already limited to shipped languages.
        var wantedLanguage: () -> String?
        /// False when the lock could not be created at all (broken file system); then it cannot prove anything.
        var ownsLock: () -> Bool
        var releaseLock: () -> Void
        /// False when another process has taken the lock in the meantime.
        var reclaimLock: () -> Bool
        /// The process that took the lock last, read without touching the lock.
        var lockOwner: () -> Int32?
        var isAlive: (Int32) -> Bool
        var recordAttempt: (UILanguageLaunchPolicy.Attempt?) -> Void
        /// Starts the new instance and returns a way to ask how far it got.
        var open: (String?) -> () -> LaunchState
        var now: () -> Date
    }

    /// Covers a slow first launch (Gatekeeper scan); after this the user gets the old window back.
    static let handoverTimeout: TimeInterval = 15

    private struct Launch {
        let language: String?
        let state: () -> LaunchState
        let deadline: Date
        /// False when the lock is unusable; then "the app was opened" has to do.
        let watchesLock: Bool
        let previousOwner: Int32?
    }

    private let environment: Environment
    private var launch: Launch?

    init(environment: Environment) {
        self.environment = environment
    }

    var isBusy: Bool { launch != nil }

    /// Does nothing while a relaunch is under way: two new instances would compete for the lock.
    func begin(language: String?) {
        guard launch == nil else { return }
        let watchesLock = environment.ownsLock()
        let previousOwner = environment.lockOwner()
        // Before opening: the new process reads this record as soon as it runs.
        environment.recordAttempt(language.map { .init(language: $0, date: environment.now()) })
        environment.releaseLock()
        launch = Launch(
            language: language,
            state: environment.open(language),
            deadline: environment.now().addingTimeInterval(Self.handoverTimeout),
            watchesLock: watchesLock,
            previousOwner: previousOwner
        )
    }

    /// Call repeatedly until the result is not `.waiting`.
    func poll() -> Outcome {
        guard let launch else { return .failed }
        let state = launch.state()
        if launch.watchesLock {
            // Any other process will do: the instance we started may itself have been replaced
            // because the user switched the language once more.
            if let owner = environment.lockOwner(), owner != launch.previousOwner, environment.isAlive(owner) {
                return finish(.handedOver)
            }
        } else if case .running = state {
            return finish(.handedOver)
        }

        switch state {
        case .failed:
            return giveUp()
        case .running(let pid) where !environment.isAlive(pid):
            return giveUp()
        case .pending, .running:
            return environment.now() < launch.deadline ? .waiting : giveUp()
        }
    }

    /// The choice may have changed while a relaunch that then failed was under way.
    func choiceChanged(since language: String?) -> Bool {
        !UILanguageLaunchPolicy.same(environment.wantedLanguage(), language)
    }

    private func giveUp() -> Outcome {
        // Losing this race means somebody else became the manager after all.
        guard environment.reclaimLock() else { return finish(.handedOver) }
        // The attempt did not get as far as a wrong language, so it says nothing about loops: allow the next one.
        environment.recordAttempt(nil)
        return finish(.failed)
    }

    private func finish(_ outcome: Outcome) -> Outcome {
        launch = nil
        return outcome
    }
}

extension UILanguageRelauncher {
    /// Written on LaunchServices' queue and read on the main thread. Going through the main queue instead would not
    /// work at launch, where nothing serves it yet.
    private final class LaunchStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var state = LaunchState.pending

        func set(_ newValue: LaunchState) {
            lock.lock()
            defer { lock.unlock() }
            state = newValue
        }

        func get() -> LaunchState {
            lock.lock()
            defer { lock.unlock() }
            return state
        }
    }

    static func liveEnvironment(workspace: SafarierWorkspace, bundle: URL) -> Environment {
        Environment(
            wantedLanguage: { UILanguage.effective() },
            ownsLock: { ManagerGUI.managerLock != nil },
            releaseLock: { ManagerGUI.releaseManagerLock() },
            reclaimLock: { ManagerGUI.acquireManagerLock(for: workspace) },
            lockOwner: { ManagerLock.lastOwnerPID(in: workspace.locksDirectory) },
            isAlive: { kill($0, 0) == 0 || errno == EPERM },
            recordAttempt: { UILanguage.recordAttempt($0) },
            open: { language in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                configuration.arguments = UILanguage.launchArguments(for: language)
                configuration.activates = true
                if let home = ProcessInfo.processInfo.environment["SAFARIER_HOME"], !home.isEmpty {
                    configuration.environment = ["SAFARIER_HOME": home]
                }
                let box = LaunchStateBox()
                NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { @Sendable app, error in
                    if let app, error == nil {
                        box.set(.running(pid: app.processIdentifier))
                    } else {
                        box.set(.failed)
                    }
                }
                return { box.get() }
            },
            now: { Date() }
        )
    }
}
