import Foundation

/// Something the manager does to several environments at once.
public enum BulkAction: Equatable, Sendable {
    case start
    case stop
    /// nil takes the environments out of their groups.
    case move(to: UUID?)
    case pin
    case unpin
    case assignProxy(UUID)
    case assignNode(subscriptionID: UUID, nodeName: String)
    case duplicate
    case delete

    /// The environment after the action, for the actions that only change its settings.
    public func applied(to profile: Profile) -> Profile {
        var profile = profile
        switch self {
        case .start, .stop, .duplicate, .delete: break
        // Pinned environments stay pinned: this files them, it does not move them on the screen.
        case .move(let id): profile.groupID = id
        case .pin: profile.isPinned = true
        case .unpin: profile.isPinned = false
        case .assignProxy(let id): profile.assign(.proxy(id))
        case .assignNode(let id, let name): profile.assign(.subscriptionNode(subscriptionID: id, nodeName: name))
        }
        return profile
    }

    /// Changes settings only, so it can be undone.
    public var isUndoable: Bool {
        switch self {
        case .move, .pin, .unpin, .assignProxy, .assignNode: return true
        case .start, .stop, .duplicate, .delete: return false
        }
    }
}

private extension Profile {
    /// Like the editor and the command line: WebRTC would reveal the real address of an environment that gets its first proxy.
    mutating func assign(_ outbound: Outbound) {
        if !hasOutboundProxy { spi.insert(.disableWebRTC) }
        setOutbound(outbound)
    }
}

public enum BulkSkipReason: Hashable, Sendable, CaseIterable {
    case running
    case starting
    case notRunning
    /// Its website data is being deleted.
    case purging
    /// The form of the environment has changes that are not saved. What they mean for the action is unknown.
    case unsavedChanges
    /// Its proxy, subscription or node no longer exists, so it would only fail.
    case brokenOutbound
    case unchanged
}

/// What the environments are doing right now.
public struct ProfileActivity: Equatable, Sendable {
    public var running: Set<UUID>
    /// The process exists, but the environment is not up yet.
    public var starting: Set<UUID>
    /// Waiting in the `LaunchQueue`.
    public var queued: Set<UUID>
    public var purging: Set<UUID>
    public var unsaved: Set<UUID>
    public var brokenOutbound: Set<UUID>

    public init(running: Set<UUID> = [], starting: Set<UUID> = [], queued: Set<UUID> = [], purging: Set<UUID> = [],
                unsaved: Set<UUID> = [], brokenOutbound: Set<UUID> = []) {
        self.running = running
        self.starting = starting
        self.queued = queued
        self.purging = purging
        self.unsaved = unsaved
        self.brokenOutbound = brokenOutbound
    }
}

/// Which of the selected environments an action applies to, and why it skips the others. Shown before the action runs, and
/// computed again when it does.
public struct BulkPlan: Equatable, Sendable {
    public struct Skipped: Equatable, Sendable {
        public let profile: Profile
        public let reason: BulkSkipReason
    }

    public let action: BulkAction
    public private(set) var affected: [Profile] = []
    public private(set) var skipped: [Skipped] = []

    /// `profiles` in the order in which they are listed; the plan keeps it.
    public init(_ action: BulkAction, selection: Set<UUID>, profiles: [Profile], activity: ProfileActivity) {
        self.action = action
        for profile in profiles where selection.contains(profile.id) {
            if let reason = Self.skipReason(for: profile, action: action, activity: activity) {
                skipped.append(Skipped(profile: profile, reason: reason))
            } else {
                affected.append(profile)
            }
        }
    }

    /// In a fixed order, without the reasons that do not occur.
    public var skippedByReason: [(reason: BulkSkipReason, profiles: [Profile])] {
        BulkSkipReason.allCases.compactMap { reason in
            let profiles = skipped.filter { $0.reason == reason }.map(\.profile)
            return profiles.isEmpty ? nil : (reason, profiles)
        }
    }

    private static func skipReason(for profile: Profile, action: BulkAction, activity: ProfileActivity) -> BulkSkipReason? {
        let id = profile.id
        var busy: BulkSkipReason? {
            if activity.running.contains(id) { return .running }
            if activity.starting.contains(id) || activity.queued.contains(id) { return .starting }
            return activity.purging.contains(id) ? .purging : nil
        }
        let unsaved = activity.unsaved.contains(id) ? BulkSkipReason.unsavedChanges : nil
        switch action {
        case .start:
            return busy ?? unsaved ?? (activity.brokenOutbound.contains(id) ? .brokenOutbound : nil)
        case .stop:
            // One that is still waiting for its turn is taken out of the queue.
            if activity.running.contains(id) || activity.queued.contains(id) { return nil }
            return activity.starting.contains(id) ? .starting : .notRunning
        case .move, .pin, .unpin:
            return action.applied(to: profile) == profile ? .unchanged : nil
        case .assignProxy, .assignNode:
            // A running environment would go on with the old exit while the list shows the new one.
            return busy ?? unsaved ?? (action.applied(to: profile).outbound == profile.outbound ? .unchanged : nil)
        case .duplicate:
            return unsaved
        case .delete:
            return busy
        }
    }
}
