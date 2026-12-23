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
        /// How often this language was asked for in a row.
        var count = 1

        static func next(_ language: String, after previous: Attempt?, now: Date) -> Attempt {
            let continues = previous.map { $0.isRecent(at: now) && UILanguageLaunchPolicy.same($0.language, language) } ?? false
            return Attempt(language: language, date: now, count: continues ? (previous?.count ?? 0) + 1 : 1)
        }

        func isRecent(at now: Date) -> Bool { abs(now.timeIntervalSince(date)) < UILanguageLaunchPolicy.attemptLifetime }
    }

    enum Decision: Equatable {
        case proceed
        /// Start a new instance in this language; nil follows the system.
        case relaunch(String?)
    }

    /// Long enough for a slow first launch, short enough that starting the app again later gets a new try.
    static let attemptLifetime: TimeInterval = 60

    /// Two, because a process without the language argument is either our own child that lost it, which must not go on
    /// forever, or a manager the user started while the lock was free for our child, which still needs its language.
    static let maximumAttempts = 2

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
        let recent = lastAttempt.flatMap { $0.isRecent(at: now) ? $0 : nil }

        if let requested {
            // Started in a language already. If that was not the last thing we asked for, somebody passed it on purpose.
            // If it was, the only reason to start over is that the user picked another language in the meantime.
            guard let recent, same(requested, recent.language), !same(requested, wanted) else { return .proceed }
            return .relaunch(wanted)
        }
        guard let wanted, !same(wanted, active) else { return .proceed }
        if let recent, same(wanted, recent.language), recent.count >= maximumAttempts { return .proceed }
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
/// the new instance survived, and neither is the lock, which it takes before it has an interface: the old one leaves only
/// after another manager has reported that it is ready. In every other case (launch failed, new instance died or hangs,
/// nothing happened in time) it takes the lock back and stays.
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
        /// Another process that owns the lock and has finished starting, read without touching the lock.
        var readyManager: () -> Int32?
        var isAlive: (Int32) -> Bool
        var lastAttempt: () -> UILanguageLaunchPolicy.Attempt?
        var recordAttempt: (UILanguageLaunchPolicy.Attempt?) -> Void
        /// Starts the new instance under this identifier and returns a way to ask how far it got.
        var open: (_ language: String?, _ id: String) -> () -> LaunchState
        /// Makes the instance with this identifier exit by itself, however late it shows up.
        var revoke: (_ id: String) -> Void
        /// Politely, or by force when that did not help.
        var terminate: (_ pid: Int32, _ force: Bool) -> Void
        var now: () -> Date
    }

    /// Covers a slow first launch (Gatekeeper scan); after this the user gets the old window back.
    static let handoverTimeout: TimeInterval = 30
    /// How long a new instance that hangs may take to exit before it is killed.
    static let terminationGrace: TimeInterval = 2
    /// Not even killing it helped. This manager goes on without the lock rather than leave the user with a hung one.
    static let terminationTimeout: TimeInterval = 10

    private struct Launch {
        let id: String
        let state: () -> LaunchState
        let deadline: Date
        /// False when the lock is unusable; then "the app was opened" has to do.
        let watchesLock: Bool
        /// Set once the new instance has been told to exit because it hangs.
        var stoppingSince: Date?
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
        // Before opening: the new process reads this record as soon as it runs.
        environment.recordAttempt(language.map { .next($0, after: environment.lastAttempt(), now: environment.now()) })
        environment.releaseLock()
        // An instance that replaces itself passes its identifier on, so that revoking it reaches the last one.
        let id = UILanguage.relaunchID ?? UUID().uuidString
        launch = Launch(
            id: id,
            state: environment.open(language, id),
            deadline: environment.now().addingTimeInterval(Self.handoverTimeout),
            watchesLock: watchesLock
        )
    }

    /// Call repeatedly until the result is not `.waiting`.
    func poll() -> Outcome {
        guard let launch else { return .failed }
        let state = launch.state()
        if let since = launch.stoppingSince, case .running(let pid) = state, environment.isAlive(pid) {
            let elapsed = environment.now().timeIntervalSince(since)
            if elapsed >= Self.terminationTimeout { return stay() }
            if elapsed >= Self.terminationGrace { environment.terminate(pid, true) }
            return .waiting
        }
        if launch.watchesLock {
            // Any other process will do: the instance we started may itself have been replaced
            // because the user switched the language once more.
            if let manager = environment.readyManager(), environment.isAlive(manager) { return finish(.handedOver) }
        } else if case .running = state {
            return finish(.handedOver)
        }

        switch state {
        case .failed:
            return giveUp(launch)
        case .running(let pid) where !environment.isAlive(pid):
            return giveUp(launch)
        case .pending, .running:
            return environment.now() < launch.deadline ? .waiting : giveUp(launch)
        }
    }

    /// The user quits: the new instance must not come up after that.
    func cancel() {
        guard let launch else { return }
        self.launch = nil
        environment.revoke(launch.id)
        environment.recordAttempt(nil)
        if case .running(let pid) = launch.state(), environment.isAlive(pid) { environment.terminate(pid, false) }
    }

    /// The choice may have changed while a relaunch that then failed was under way.
    func choiceChanged(since language: String?) -> Bool {
        !UILanguageLaunchPolicy.same(environment.wantedLanguage(), language)
    }

    private func giveUp(_ launch: Launch) -> Outcome {
        // Somebody else holds the lock after all: a manager that is starting and may still fail.
        guard environment.reclaimLock() else {
            guard environment.now() >= launch.deadline else { return .waiting }
            // Not ours to stop: the user started it, or our instance replaced itself and watches over its successor.
            guard case .running(let pid) = launch.state(), environment.isAlive(pid), environment.lockOwner() == pid else {
                return finish(.handedOver)
            }
            environment.terminate(pid, false)
            self.launch?.stoppingSince = environment.now()
            return .waiting
        }
        return stay()
    }

    private func stay() -> Outcome {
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
            readyManager: {
                let pid = ManagerLock.readyPID(in: workspace.locksDirectory)
                return pid == getpid() ? nil : pid
            },
            isAlive: { kill($0, 0) == 0 || errno == EPERM },
            lastAttempt: { UILanguage.lastAttempt() },
            recordAttempt: { UILanguage.recordAttempt($0) },
            open: { language, id in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                configuration.arguments = UILanguage.launchArguments(for: language)
                configuration.activates = true
                var variables = ManagerLauncher.forwardedEnvironment(ProcessInfo.processInfo.environment)
                variables[UILanguage.relaunchIDKey] = id
                configuration.environment = variables
                let box = LaunchStateBox()
                NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { @Sendable app, error in
                    if let app, error == nil {
                        box.set(.running(pid: app.processIdentifier))
                    } else {
                        box.set(.failed)
                    }
                }
                return {
                    let state = box.get()
                    if state == .pending, let pid = UILanguage.announcedInstance(id) { return .running(pid: pid) }
                    return state
                }
            },
            revoke: { UILanguage.revokeRelaunch($0) },
            terminate: { pid, force in kill(pid, force ? SIGKILL : SIGTERM) },
            now: { Date() }
        )
    }
}
