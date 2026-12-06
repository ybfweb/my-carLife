import Foundation
import Darwin
#if canImport(ExternalAccessory) && !targetEnvironment(macCatalyst)
import ExternalAccessory
#endif

/// Diagnostic probe for wired USB CarLife head units (Honda CONNECT 3.0 / iAP2 EA / USB-NCM / mDNS).
/// All state is confined to the main thread / main RunLoop.
final class CarLifeUSBProbe: NSObject {
    var onLog: ((String) -> Void)?

    private var active = false
    private var interfaceTimer: Timer?
    private var lastInterfaceSnapshot = ""

    private var serviceTypesBrowser: NetServiceBrowser?
    private var carLifeBrowser: NetServiceBrowser?
    private var publishedCarLifeService: NetService?
    private var resolvingServices: [NetService] = []
    private var seenServiceTypes: Set<String> = []

    #if canImport(ExternalAccessory) && !targetEnvironment(macCatalyst)
    private var eaObservers: [NSObjectProtocol] = []
    private var eaSessions: [String: EASession] = [:]
    private var eaRxCounts: [String: Int] = [:]
    #endif

    func start(carLifePort: UInt16 = 7240) {
        DispatchQueue.main.async { [weak self] in
            self?.startOnMain(carLifePort: carLifePort)
        }
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            self?.stopOnMain()
        }
    }

    private func startOnMain(carLifePort: UInt16) {
        stopOnMain()
        active = true
        log("USB探测：已启动（监听网卡变化、ExternalAccessory、mDNS/Bonjour）")

        dumpInterfaces(reason: "启动快照")
        interfaceTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.dumpInterfaces(reason: "网卡变化")
        }

        startBonjour(carLifePort: carLifePort)
        startExternalAccessory()
    }

    private func stopOnMain() {
        guard active || interfaceTimer != nil else { return }
        active = false
        interfaceTimer?.invalidate()
        interfaceTimer = nil
        lastInterfaceSnapshot = ""

        serviceTypesBrowser?.stop()
        serviceTypesBrowser?.delegate = nil
        serviceTypesBrowser = nil

        carLifeBrowser?.stop()
        carLifeBrowser?.delegate = nil
        carLifeBrowser = nil

        publishedCarLifeService?.stop()
        publishedCarLifeService?.delegate = nil
        publishedCarLifeService = nil

        for service in resolvingServices {
            service.stop()
            service.delegate = nil
        }
        resolvingServices.removeAll()
        seenServiceTypes.removeAll()

        stopExternalAccessory()
    }

    // MARK: - Network Interfaces (detects USB-NCM / 169.254.x.x / new en* interfaces)

    private func dumpInterfaces(reason: String) {
        let lines = Self.describeInterfaces()
        let snapshot = lines.joined(separator: "\n")
        guard snapshot != lastInterfaceSnapshot else { return }
        lastInterfaceSnapshot = snapshot
        if lines.isEmpty {
            log("USB探测[\(reason)]：未发现活动非回环网卡")
        } else {
            log("USB探测[\(reason)] 当前网卡（\(lines.count) 条）：\n" + lines.map { "  • " + $0 }.joined(separator: "\n"))
        }
    }

    static func describeInterfaces() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var rows: [String] = []
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            let flags = Int32(entry.pointee.ifa_flags)
            if (flags & IFF_LOOPBACK) != 0 { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)

            var maskText = ""
            if let mask = entry.pointee.ifa_netmask {
                var maskBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(mask, socklen_t(mask.pointee.sa_len), &maskBuf, socklen_t(maskBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    maskText = "/\(String(cString: maskBuf))"
                }
            }

            var flagNames: [String] = []
            if (flags & IFF_UP) != 0 { flagNames.append("UP") }
            if (flags & IFF_RUNNING) != 0 { flagNames.append("RUN") }
            if (flags & IFF_BROADCAST) != 0 { flagNames.append("BCAST") }
            if (flags & IFF_MULTICAST) != 0 { flagNames.append("MCAST") }
            if (flags & IFF_POINTOPOINT) != 0 { flagNames.append("P2P") }

            let proto = family == AF_INET ? "IPv4" : "IPv6"
            rows.append("\(name) [\(proto)] \(ip)\(maskText) (\(flagNames.joined(separator: ",")))")
        }
        return rows.sorted()
    }

    // MARK: - Bonjour / mDNS

    private func startBonjour(carLifePort: UInt16) {
        let publish = NetService(domain: "local.", type: "_carlife._tcp.", name: "CarWithin", port: Int32(carLifePort))
        publish.delegate = self
        publish.publish()
        publishedCarLifeService = publish

        let typesBrowser = NetServiceBrowser()
        typesBrowser.delegate = self
        typesBrowser.searchForServices(ofType: "_services._dns-sd._udp.", inDomain: "local.")
        serviceTypesBrowser = typesBrowser

        let carLife = NetServiceBrowser()
        carLife.delegate = self
        carLife.searchForServices(ofType: "_carlife._tcp.", inDomain: "local.")
        carLifeBrowser = carLife
    }

    // MARK: - ExternalAccessory (iAP2 / MFi)

    private func startExternalAccessory() {
        #if canImport(ExternalAccessory) && !targetEnvironment(macCatalyst)
        let manager = EAAccessoryManager.shared()
        manager.registerForLocalNotifications()
        let center = NotificationCenter.default
        eaObservers = [
            center.addObserver(forName: .EAAccessoryDidConnect, object: nil, queue: .main) { [weak self] note in
                let accessory = note.userInfo?[EAAccessoryKey] as? EAAccessory
                self?.log("USB探测[EA]：收到外设连接事件 -> \(accessory.map(Self.describeAccessory) ?? "未知")")
                self?.scanExternalAccessories(reason: "连接事件")
            },
            center.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: .main) { [weak self] note in
                let accessory = note.userInfo?[EAAccessoryKey] as? EAAccessory
                self?.log("USB探测[EA]：收到外设断开事件 -> \(accessory.map(Self.describeAccessory) ?? "未知")")
                self?.closeDisconnectedSessions()
            }
        ]
        scanExternalAccessories(reason: "启动快照")
        #else
        log("USB探测[EA]：当前平台不支持 ExternalAccessory")
        #endif
    }

    private func stopExternalAccessory() {
        #if canImport(ExternalAccessory) && !targetEnvironment(macCatalyst)
        for observer in eaObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        eaObservers.removeAll()
        for (key, session) in eaSessions {
            closeSessionStreams(session)
            log("USB探测[EA]：已关闭会话 \(key)")
        }
        eaSessions.removeAll()
        eaRxCounts.removeAll()
        EAAccessoryManager.shared().unregisterForLocalNotifications()
        #endif
    }

    #if canImport(ExternalAccessory) && !targetEnvironment(macCatalyst)
    private static func describeAccessory(_ a: EAAccessory) -> String {
        let protos = a.protocolStrings.isEmpty ? "无(未匹配Info.plist或无EA协议)" : a.protocolStrings.joined(separator: ", ")
        return "name=\(a.name), mfr=\(a.manufacturer), model=\(a.modelNumber), fw=\(a.firmwareRevision), hw=\(a.hardwareRevision), id=\(a.connectionID), connected=\(a.isConnected), protocols=[\(protos)]"
    }

    private func scanExternalAccessories(reason: String) {
        let list = EAAccessoryManager.shared().connectedAccessories
        if list.isEmpty {
            log("USB探测[EA/\(reason)]：connectedAccessories 为空（0 个已匹配 MFi/EA 外设）")
            return
        }
        log("USB探测[EA/\(reason)]：发现 \(list.count) 个外设：")
        for accessory in list {
            log("  • " + Self.describeAccessory(accessory))
            for proto in accessory.protocolStrings {
                openEASession(accessory: accessory, protocolString: proto)
            }
        }
    }

    private func openEASession(accessory: EAAccessory, protocolString: String) {
        let key = "\(accessory.connectionID):\(protocolString)"
        guard eaSessions[key] == nil else { return }
        guard let session = EASession(accessory: accessory, forProtocol: protocolString) else {
            log("USB探测[EA]：创建 EASession 失败（\(key)）")
            return
        }
        eaSessions[key] = session
        eaRxCounts[key] = 0
        for stream: Stream? in [session.inputStream, session.outputStream] {
            guard let stream else { continue }
            stream.delegate = self
            stream.schedule(in: .main, forMode: .common)
            stream.open()
        }
        log("USB探测[EA]：已打开 EASession（\(key)），等待车机数据")
    }

    private func closeDisconnectedSessions() {
        let liveIDs = Set(EAAccessoryManager.shared().connectedAccessories.map(\.connectionID))
        for (key, session) in eaSessions where session.accessory.map({ !liveIDs.contains($0.connectionID) }) ?? true {
            closeSessionStreams(session)
            eaSessions.removeValue(forKey: key)
            eaRxCounts.removeValue(forKey: key)
            log("USB探测[EA]：清理已断开会话 \(key)")
        }
    }

    private func closeSessionStreams(_ session: EASession) {
        for stream: Stream? in [session.inputStream, session.outputStream] {
            guard let stream else { continue }
            stream.close()
            stream.remove(from: .main, forMode: .common)
            stream.delegate = nil
        }
    }

    private func sessionKey(for stream: Stream) -> String {
        for (key, session) in eaSessions {
            if session.inputStream === stream || session.outputStream === stream {
                return key
            }
        }
        return "unknown"
    }
    #endif

    private static func hexPreview(_ data: Data, limit: Int = 96) -> String {
        let prefix = data.prefix(limit)
        let hex = prefix.map { String(format: "%02X", $0) }.joined(separator: " ")
        let ascii = prefix.map { (32...126).contains($0) ? String(UnicodeScalar($0)) : "." }.joined()
        let suffix = data.count > limit ? " ...(\(data.count) bytes total)" : ""
        return "[\(hex)]\(suffix) | \"\(ascii)\""
    }

    private func log(_ message: String) {
        onLog?(message)
    }
}

// MARK: - NetServiceBrowserDelegate & NetServiceDelegate

extension CarLifeUSBProbe: NetServiceBrowserDelegate, NetServiceDelegate {
    func netServiceDidPublish(_ sender: NetService) {
        log("USB探测[Bonjour]：已发布 \(sender.name).\(sender.type)\(sender.domain) 端口 \(sender.port)")
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        log("USB探测[Bonjour]：发布 \(sender.type) 失败：\(errorDict)")
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        if browser === serviceTypesBrowser {
            let full = "\(service.name).\(service.type)"
            if seenServiceTypes.insert(full).inserted {
                log("USB探测[mDNS]：局域网/USB 发现服务类型 \(full)")
            }
            return
        }
        log("USB探测[mDNS]：发现 CarLife 服务 \(service.name) (\(service.type)\(service.domain))，正在解析...")
        service.delegate = self
        resolvingServices.append(service)
        service.resolve(withTimeout: 5.0)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        let kind = browser === serviceTypesBrowser ? "全量服务浏览" : "_carlife._tcp 浏览"
        log("USB探测[mDNS]：\(kind)失败：\(errorDict)")
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        let addresses: [String] = (sender.addresses ?? []).compactMap { data in
            data.withUnsafeBytes { raw -> String? in
                guard let addr = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return nil }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(addr, socklen_t(data.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                return String(cString: host)
            }
        }
        var txtInfo = ""
        if let txt = sender.txtRecordData() {
            let dict = NetService.dictionary(fromTXTRecord: txt)
            let pairs = dict.map { "\($0.key)=\(String(decoding: $0.value, as: UTF8.self))" }.sorted()
            if !pairs.isEmpty { txtInfo = " TXT={\(pairs.joined(separator: ", "))}" }
        }
        log("USB探测[mDNS]：已解析 \(sender.name) -> host=\(sender.hostName ?? "?") port=\(sender.port) ip=[\(addresses.joined(separator: ", "))]\(txtInfo)")
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        log("USB探测[mDNS]：解析 \(sender.name) 失败：\(errorDict)")
    }
}

// MARK: - StreamDelegate (ExternalAccessory)

#if canImport(ExternalAccessory) && !targetEnvironment(macCatalyst)
extension CarLifeUSBProbe: StreamDelegate {
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        let key = sessionKey(for: aStream)
        let dir = (aStream is InputStream) ? "IN" : "OUT"
        switch eventCode {
        case .openCompleted:
            log("USB探测[EA/\(key)]：\(dir) 流已打开")
        case .hasSpaceAvailable:
            if (eaRxCounts[key] ?? 0) == 0 {
                log("USB探测[EA/\(key)]：OUT 流可写")
            }
        case .hasBytesAvailable:
            guard let input = aStream as? InputStream else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while input.hasBytesAvailable {
                let n = input.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                let count = (eaRxCounts[key] ?? 0) + 1
                eaRxCounts[key] = count
                if count <= 20 || count % 50 == 0 {
                    let chunk = Data(buffer.prefix(n))
                    log("USB探测[EA/\(key)] 收到包 #\(count)（\(n) 字节）：\(Self.hexPreview(chunk))")
                }
            }
        case .errorOccurred:
            log("USB探测[EA/\(key)]：\(dir) 流错误：\(aStream.streamError?.localizedDescription ?? "未知")")
        case .endEncountered:
            log("USB探测[EA/\(key)]：\(dir) 流已结束")
        default:
            break
        }
    }
}
#endif
