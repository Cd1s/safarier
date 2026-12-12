import Foundation
import Darwin
import SystemConfiguration

extension LocalNetworkInterfaceResolver {
    /// 从 macOS `SCDynamicStore` 与 `getifaddrs` 采集实时网络状态快照（含配置态离线物理网卡与活跃虚拟隧道检测）。
    public static func captureCurrentSnapshot() -> NetworkStateSnapshot {
        guard let store = SCDynamicStoreCreate(nil, "SafarierLocalDirect" as CFString, nil, nil) else {
            return NetworkStateSnapshot()
        }
        let globalIPv4 = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        let setupIPv4 = SCDynamicStoreCopyValue(store, "Setup:/Network/Global/IPv4" as CFString) as? [String: Any]
        let primaryInterface = globalIPv4?[kSCDynamicStorePropNetPrimaryInterface as String] as? String
        let primaryServiceID = globalIPv4?[kSCDynamicStorePropNetPrimaryService as String] as? String
        let serviceOrder = setupIPv4?[kSCPropNetServiceOrder as String] as? [String] ?? []

        // 1. 采集 Setup:/Network/Service/<id>（包含已断开但仍配置在系统中的物理网卡及展示名/硬件类型/隐藏/停用标志）
        struct SetupInfo {
            var displayName: String?
            var deviceName: String?
            var hardware: String?
            var type: String?
            var isHidden: Bool
            var isInactive: Bool
        }
        var setupByID: [String: SetupInfo] = [:]
        let setupKeys = (SCDynamicStoreCopyKeyList(store, "Setup:/Network/Service/[^/]+$" as CFString) as? [String]) ?? []
        for key in setupKeys {
            let parts = key.split(separator: "/")
            guard parts.count == 4 else { continue }
            let serviceID = String(parts[3])
            let serviceDict = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
            let ifDict = SCDynamicStoreCopyValue(store, "\(key)/Interface" as CFString) as? [String: Any]
            let userName = (serviceDict?[kSCPropUserDefinedName as String] as? String)
                ?? (ifDict?[kSCPropUserDefinedName as String] as? String)
            let deviceName = ifDict?[kSCPropNetInterfaceDeviceName as String] as? String
            let hardware = ifDict?[kSCPropNetInterfaceHardware as String] as? String
            let type = ifDict?[kSCPropNetInterfaceType as String] as? String
            let isHidden = boolFlag(ifDict?["HiddenConfiguration"]) || boolFlag(serviceDict?["HiddenConfiguration"])
            let isInactive = boolFlag(serviceDict?[kSCResvInactive as String]) || boolFlag(serviceDict?["Inactive"])
            setupByID[serviceID] = SetupInfo(
                displayName: userName,
                deviceName: deviceName,
                hardware: hardware,
                type: type,
                isHidden: isHidden,
                isInactive: isInactive
            )
        }

        // 2. 采集 State:/Network/Service/<id>/IPv4 与 DNS（运行态在线服务）
        var servicesByID: [String: NetworkServiceState] = [:]
        var tunnelDetected = primaryInterface.map(isTunnelInterface) ?? false

        let stateKeys = (SCDynamicStoreCopyKeyList(store, "State:/Network/Service/.*/IPv4" as CFString) as? [String]) ?? []
        for key in stateKeys.sorted() {
            let parts = key.split(separator: "/")
            guard parts.count == 5 else { continue }
            let serviceID = String(parts[3])
            guard let ipv4Dict = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                  let interfaceName = ipv4Dict[kSCPropInterfaceName as String] as? String else { continue }
            let addresses = ipv4Dict[kSCPropNetIPv4Addresses as String] as? [String] ?? []
            let router = ipv4Dict[kSCPropNetIPv4Router as String] as? String
            let dnsKey = "State:/Network/Service/\(serviceID)/DNS" as CFString
            let dnsDict = SCDynamicStoreCopyValue(store, dnsKey) as? [String: Any]
            let dnsServers = dnsDict?[kSCPropNetDNSServerAddresses as String] as? [String] ?? []

            let setup = setupByID[serviceID]
            let isNonPhysical = isNonPhysicalSetupType(setup?.type)
            if isNonPhysical
                || isTunnelInterface(interfaceName)
                || addresses.contains(where: isFakeIPAddress)
                || dnsServers.contains(where: isFakeIPAddress) {
                tunnelDetected = true
            }
            // VPN/PPP/IPSec 等非物理配置类型即便使用非标准接口名也绝不混入物理候选列表。
            if isNonPhysical { continue }

            servicesByID[serviceID] = NetworkServiceState(
                id: serviceID,
                interfaceName: interfaceName,
                displayName: setup?.displayName,
                kind: inferInterfaceKind(hardware: setup?.hardware, type: setup?.type, displayName: setup?.displayName),
                ipv4Addresses: addresses,
                router: router,
                dnsServers: dnsServers,
                isHidden: setup?.isHidden ?? false,
                isInactive: setup?.isInactive ?? false
            )
        }

        // 3. 补齐仅存在 Setup:（当前断开未获取 IPv4）的物理服务，使下拉框能看到离线网卡（如断开的 Wi-Fi / iPhone USB）
        for (serviceID, setup) in setupByID where servicesByID[serviceID] == nil {
            if isNonPhysicalSetupType(setup.type) { continue }
            guard let deviceName = setup.deviceName, !deviceName.isEmpty, !isVirtualInterface(deviceName) else { continue }
            servicesByID[serviceID] = NetworkServiceState(
                id: serviceID,
                interfaceName: deviceName,
                displayName: setup.displayName,
                kind: inferInterfaceKind(hardware: setup.hardware, type: setup.type, displayName: setup.displayName),
                ipv4Addresses: [],
                router: nil,
                dnsServers: [],
                isHidden: setup.isHidden,
                isInactive: setup.isInactive
            )
        }

        if !tunnelDetected {
            tunnelDetected = detectActiveTunnelViaGetifaddrs()
        }

        let sortedServices = servicesByID.values.sorted { lhs, rhs in
            if lhs.id != rhs.id { return lhs.id < rhs.id }
            return lhs.interfaceName < rhs.interfaceName
        }

        return NetworkStateSnapshot(
            primaryInterface: primaryInterface,
            primaryServiceID: primaryServiceID,
            serviceOrder: serviceOrder,
            services: sortedServices,
            hasActiveTunnel: tunnelDetected
        )
    }

    private static func boolFlag(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        if let num = value as? NSNumber { return num.boolValue }
        if let str = value as? String {
            let lower = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower == "true" || lower == "1" || lower == "yes"
        }
        return false
    }

    /// 扫描活跃网络接口：检测带非回环、非链路本地 IPv4 的 UP+RUNNING 隧道接口（如 Clash Verge TUN `utun4: 198.18.0.1`），
    /// 自动忽略 macOS 系统默认仅有 IPv6 link-local 的 `utun0`～`utun3`。
    private static func detectActiveTunnelViaGetifaddrs() -> Bool {
        var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPtr) == 0, let first = ifaddrsPtr else { return false }
        defer { freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0 else { continue }
            guard let namePtr = current.pointee.ifa_name,
                  let addrPtr = current.pointee.ifa_addr,
                  addrPtr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: namePtr)
            guard isTunnelInterface(name) else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sin = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            guard inet_ntop(AF_INET, &sin.sin_addr, &hostBuffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let ip = String(cString: hostBuffer)
            if isFakeIPAddress(ip) || isUsableUnicastIPv4(ip) {
                return true
            }
        }
        return false
    }
}
