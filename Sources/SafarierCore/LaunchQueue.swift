import Darwin
import Foundation

/// What starting another environment depends on.
public struct SystemLoad: Equatable, Sendable {
    public var physicalMemory: UInt64
    /// Memory that is free or can be freed without compressing or swapping.
    public var availableMemory: UInt64
    /// macOS itself reports a shortage of memory.
    public var isUnderPressure: Bool
    /// Processes of this user, and how many macOS allows.
    public var processCount: Int
    public var processLimit: Int

    public init(physicalMemory: UInt64, availableMemory: UInt64, isUnderPressure: Bool, processCount: Int, processLimit: Int) {
        self.physicalMemory = physicalMemory
        self.availableMemory = availableMemory
        self.isUnderPressure = isUnderPressure
        self.processCount = processCount
        self.processLimit = processLimit
    }

    private static let host = mach_host_self()

    /// A value that cannot be read counts as "enough": the pause between starts still applies.
    public static func current() -> SystemLoad {
        let physical = ProcessInfo.processInfo.physicalMemory
        return SystemLoad(
            physicalMemory: physical,
            availableMemory: availableMemory(physical: physical) ?? physical,
            isUnderPressure: (sysctlValue("kern.memorystatus_vm_pressure_level") ?? 1) > 1,
            processCount: userProcessCount(),
            processLimit: sysctlValue("kern.maxprocperuid").map(Int.init) ?? .max
        )
    }

    private static func availableMemory(physical: UInt64) -> UInt64? {
        var statistics = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize: vm_size_t = 0
        guard result == KERN_SUCCESS, host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        // The "memory used" of Activity Monitor: memory of apps, wired and compressed. The rest is file cache or free.
        let internalPages = UInt64(statistics.internal_page_count)
        let apps = internalPages - min(internalPages, UInt64(statistics.purgeable_count))
        let used = (apps + UInt64(statistics.wire_count) + UInt64(statistics.compressor_page_count)) * UInt64(pageSize)
        return physical - min(physical, used)
    }

    private static func userProcessCount() -> Int {
        let type = UInt32(PROC_UID_ONLY)
        let needed = proc_listpids(type, getuid(), nil, 0)
        guard needed > 0 else { return 0 }
        var pids = [pid_t](repeating: 0, count: Int(needed) / MemoryLayout<pid_t>.size + 16)
        let written = proc_listpids(type, getuid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return max(0, Int(written)) / MemoryLayout<pid_t>.size
    }

    private static func sysctlValue(_ name: String) -> Int32? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
    }
}

/// When the next of many environments may start.
public struct LaunchPacing: Equatable, Sendable {
    public enum WaitReason: Equatable, Sendable {
        /// The ones before it are still starting.
        case previousLaunches
        case memory
        case processes
    }

    /// Environments that start at the same time.
    public var maxInFlight = 3
    /// The lock says that an environment is up, but its pages only begin to load then.
    public var settleTime: TimeInterval = 5
    /// A window with one ordinary page: the Runner and the WebKit processes for page, network and graphics.
    public var memoryPerLaunch: UInt64 = 400 << 20
    /// The same processes, sing-box, and a few more for further tabs and extensions.
    public var processesPerLaunch = 8
    /// Left to everything else this user runs.
    public var spareProcesses = 100

    public init() {}

    /// nil: start now. `inFlight` are the environments that started a moment ago and do not use all their memory yet.
    public func waitReason(load: SystemLoad, inFlight: Int) -> WaitReason? {
        guard inFlight < maxInFlight else { return .previousLaunches }
        let launches = inFlight + 1
        guard load.processLimit - load.processCount >= launches * processesPerLaunch + spareProcesses else { return .processes }
        let reserve = load.physicalMemory / 16
        guard !load.isUnderPressure, load.availableMemory >= UInt64(launches) * memoryPerLaunch + reserve else { return .memory }
        return nil
    }
}

/// Environments that were started together and wait for their turn. It has no clock and starts nothing itself.
public struct LaunchQueue: Equatable, Sendable {
    public private(set) var pending: [UUID] = []
    /// Everything that was queued since the queue was empty, for "3 of 12".
    public private(set) var total = 0
    public private(set) var waitReason: LaunchPacing.WaitReason?
    private var recent: [UUID: Date] = [:]

    public init() {}

    public var isEmpty: Bool { pending.isEmpty }
    public var startedCount: Int { total - pending.count }

    public mutating func enqueue(_ ids: [UUID]) {
        if pending.isEmpty { total = 0 }
        let known = Set(pending)
        let new = ids.filter { !known.contains($0) }
        pending += new
        total += new.count
    }

    public mutating func remove(_ ids: Set<UUID>) {
        let count = pending.count
        pending.removeAll(where: ids.contains)
        total -= count - pending.count
        if pending.isEmpty { waitReason = nil }
    }

    public mutating func removeAll() { remove(Set(pending)) }

    /// Takes the next environment out of the queue if it may start now. `starting`: environments that are not up yet.
    /// `force` skips the wait, for a user who knows better.
    public mutating func next(load: SystemLoad, starting: Set<UUID>, now: Date, pacing: LaunchPacing = LaunchPacing(), force: Bool = false) -> UUID? {
        // A clock that was set back must not keep an entry forever.
        recent = recent.filter { abs(now.timeIntervalSince($0.value)) < pacing.settleTime }
        guard let id = pending.first else { return nil }
        let inFlight = starting.subtracting(pending).union(recent.keys).count
        // The first one is what a single click would start, and nobody asks for permission there.
        let isFirst = startedCount == 0 && inFlight == 0
        waitReason = force || isFirst ? nil : pacing.waitReason(load: load, inFlight: inFlight)
        guard waitReason == nil else { return nil }
        pending.removeFirst()
        recent[id] = now
        return id
    }
}
