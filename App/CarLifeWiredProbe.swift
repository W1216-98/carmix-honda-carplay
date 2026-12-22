import Foundation
#if canImport(ExternalAccessory) && !targetEnvironment(macCatalyst)
import ExternalAccessory

/// 有线 CarLife 探测：枚举通过 USB 连接的车机（iAP2 外部配件），
/// 打印车机声明的全部协议名，并尝试打开 CarLife 通道收发探针数据。
///
/// iOS 只会把“协议名已写进本 App Info.plist 的 UISupportedExternalAccessoryProtocols”
/// 的配件暴露给 App，所以候选协议名放在 Info.plist 里；命中后日志会显示车机真实的协议表。
final class CarLifeWiredProbe: NSObject {
    static let shared = CarLifeWiredProbe()

    private static let connectNotification = Notification.Name("EAAccessoryDidConnectNotification")
    private static let disconnectNotification = Notification.Name("EAAccessoryDidDisconnectNotification")
    private static let accessoryKey = "EAAccessoryKey"
    private static let preferredFragments = ["carlife", "baidu", "honda"]

    private var observers: [NSObjectProtocol] = []
    private var session: EASession?
    private var pollTimer: Timer?
    private var started = false
    private var rxBytes = 0
    private var txBytes = 0

    private override init() { super.init() }

    func start() {
        if started { return }
        started = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: Self.connectNotification, object: nil, queue: .main) { [weak self] note in
            let accessory = note.userInfo?[Self.accessoryKey] as? EAAccessory
            LocalDiagnosticLog.append("有线探测：检测到车机接入 \(accessory?.name ?? "-")")
            self?.scan(reason: "接入事件")
        })
        observers.append(center.addObserver(forName: Self.disconnectNotification, object: nil, queue: .main) { [weak self] _ in
            LocalDiagnosticLog.append("有线探测：车机断开")
            self?.closeSession(reason: "车机断开")
        })
        EAAccessoryManager.shared().registerForLocalNotifications()
        scan(reason: "启动")
    }

    func scan(reason: String) {
        let accessories = EAAccessoryManager.shared().connectedAccessories
        LocalDiagnosticLog.append("有线探测（\(reason)）：iOS 暴露给本 App 的车机数量 \(accessories.count)")
        guard !accessories.isEmpty else {
            LocalDiagnosticLog.append("有线探测：暂无匹配车机。若已插线，说明车机声明的协议名不在本 App 的声明列表里。")
            return
        }
        for accessory in accessories {
            let protocols = accessory.protocolStrings.isEmpty
                ? "(空，iAP2 认证可能未完成)"
                : accessory.protocolStrings.joined(separator: ", ")
            LocalDiagnosticLog.append("有线探测：车机 name=\(accessory.name) 型号=\(accessory.modelNumber) 厂商=\(accessory.manufacturer) 固件=\(accessory.firmwareRevision) 序列=\(accessory.serialNumber) 协议=[\(protocols)]")
        }
        guard session == nil else { return }
        for accessory in accessories {
            guard let protocolString = bestProtocol(for: accessory) else { continue }
            openSession(on: accessory, protocolString: protocolString)
            break
        }
    }

    private func bestProtocol(for accessory: EAAccessory) -> String? {
        for fragment in Self.preferredFragments {
            if let hit = accessory.protocolStrings.first(where: { $0.lowercased().contains(fragment) }) {
                return hit
            }
        }
        return accessory.protocolStrings.first
    }

    private func openSession(on accessory: EAAccessory, protocolString: String) {
        guard let session = EASession(accessory: accessory, forProtocol: protocolString) else {
            LocalDiagnosticLog.append("有线探测：打开通道失败 protocol=\(protocolString)")
            return
        }
        self.session = session
        rxBytes = 0
        txBytes = 0
        if let input = session.inputStream {
            input.delegate = self
            input.schedule(in: .main, forMode: .common)
            input.open()
        }
        if let output = session.outputStream {
            output.delegate = self
            output.schedule(in: .main, forMode: .common)
            output.open()
        }
        LocalDiagnosticLog.append("有线探测：通道已打开 protocol=\(protocolString) 车机=\(accessory.name)")
        startPolling()
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.pump()
        }
    }

    private func pump() {
        drainInput()
        drainOutput()
    }

    private func drainInput() {
        guard let input = session?.inputStream, input.hasBytesAvailable else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = input.read(&buffer, maxLength: buffer.count)
        guard count > 0 else { return }
        rxBytes += count
        let head = buffer.prefix(min(count, 48)).map { String(format: "%02X", $0) }.joined(separator: " ")
        LocalDiagnosticLog.append("有线探测：收到车机 \(count) 字节，累计 \(rxBytes)，前段 \(head)")
    }

    private func drainOutput() {
        guard let output = session?.outputStream, output.hasSpaceAvailable, txBytes == 0 else { return }
        // 先发一帧无害探针确认双向通路；真正的 CarLife 握手等拿到真实协议名后再接。
        var probe: [UInt8] = [0x00, 0x00, 0x00, 0x00]
        let written = output.write(&probe, maxLength: probe.count)
        if written > 0 {
            txBytes += written
            LocalDiagnosticLog.append("有线探测：已向车机发送 \(written) 字节探针")
        }
    }

    private func closeSession(reason: String) {
        pollTimer?.invalidate()
        pollTimer = nil
        session?.inputStream?.close()
        session?.outputStream?.close()
        session = nil
        LocalDiagnosticLog.append("有线探测：通道关闭（\(reason)）")
    }
}

extension CarLifeWiredProbe: StreamDelegate {
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        switch eventCode {
        case .hasBytesAvailable:
            drainInput()
        case .hasSpaceAvailable:
            drainOutput()
        case .errorOccurred:
            LocalDiagnosticLog.append("有线探测：通道错误 \(aStream.streamError?.localizedDescription ?? "-")")
        case .endEncountered:
            closeSession(reason: "车机结束会话")
        default:
            break
        }
    }
}
#else
final class CarLifeWiredProbe {
    static let shared = CarLifeWiredProbe()
    private init() {}
    func start() {}
    func scan(reason: String) {}
}
#endif
