import SwiftUI
import CoreBluetooth
import AVFoundation
import AudioToolbox
import UIKit

// MARK: - 設定
private let targetPeripheralNamePrefix = "" // 何でも受ける。必要なら "tama","maru","jiji" を含む名前だけ等に変更
private let serviceUUID = CBUUID(string: "12345678-1234-1234-1234-1234567890AB")
private let charUUID    = CBUUID(string: "ABCDEFAB-1234-5678-90AB-ABCDEFABCDEF")
private let timeResyncInterval: TimeInterval = 10 * 60

// MARK: - TagType（アイコン名はアセット名と一致させる）
enum TagType: UInt8, CaseIterable {
    case A = 1, B = 2, C = 3, D = 4
    case unknown = 0

    var iconName: String {
        switch self {
        case .A: return "Tama"
        case .B: return "Saba" // 予備（必要なら別名）
        case .C: return "Maru"
        case .D: return "Jiji"
        case .unknown: return "TagIcon"
        }
    }
    var label: String {
        switch self {
        case .A: return "Tama\nis right there!!"
        case .C: return "Maru\nis right there!!"
        case .D: return "Jiji\nis right there!!"
        case .B: return "Saba\nis right there!!"
        case .unknown: return "unknown"
        }
    
    }
}

// MARK: - コマンド
enum CommandPayload {
    case ascii1Newline   // test1.mp3 用
    case play2           // test2.mp3 用
    case timeSync
    case suppressAuto(seconds: UInt16)

    var data: Data {
        switch self {
        case .ascii1Newline:
            return Data([0x01])        // ★ 1バイトコマンド

        case .play2:
            return Data([0x02])        // ★ 1バイトコマンド

        case .timeSync:
            var d = Data([0x54])
            var secs = Int64(Date().timeIntervalSince1970).bigEndian
            var tzMin = Int16(TimeZone.current.secondsFromGMT()/60).bigEndian
            withUnsafeBytes(of: &secs) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: &tzMin) { d.append(contentsOf: $0) }
            return d

        case .suppressAuto(let s):
            var d = Data([0x53])
            let sec: UInt16 = s == 0 ? 60 : s
            var be = Int16(bitPattern: sec).bigEndian
            withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
            return d
        }
    }
}

// MARK: - 構造体
struct DiscoveredDevice: Identifiable {
    let id: UUID
    var name: String
    var rssi: Int
    var type: TagType
}

// MARK: - ユーティリティ（アセット存在検知）
private func assetExists(_ name: String) -> Bool { UIImage(named: name) != nil }
private func resolveIconName(for type: TagType) -> String {
    let n = type.iconName
    return assetExists(n) ? n : "TagIcon"
}

// MARK: - BLE VM
final class BLEVM: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var connections: [UUID: (peripheral: CBPeripheral, writeChar: CBCharacteristic?, type: TagType, rssi: Int)] = [:]

    private var central: CBCentralManager!
    private var timeResyncTimers: [UUID: Timer] = [:]
    private var rssiPollTimers: [UUID: Timer] = [:]
    private var burstTimers: [UUID: Timer] = [:]
    private var burstDeadline: [UUID: Date] = [:]

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
    }

    func startScanIfPossible() {
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: [serviceUUID],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { startScanIfPossible() }
    }

    // 名前フィルタ（任意）
    private func isTarget(peripheral: CBPeripheral, advertisementData: [String: Any]) -> Bool {
        if let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) {
            if targetPeripheralNamePrefix.isEmpty || advName.lowercased().contains(targetPeripheralNamePrefix.lowercased()) {
                return true
            }
        }
        if let pname = peripheral.name {
            if targetPeripheralNamePrefix.isEmpty || pname.lowercased().contains(targetPeripheralNamePrefix.lowercased()) {
                return true
            }
        }
        if let uuids = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID],
           uuids.contains(serviceUUID) { return true }
        return false
    }

    // 名前 → タイプ（Tama/Maru/Jiji）
    private func tagTypeFromName(_ name: String) -> TagType {
        let s = name.lowercased()
        if s.contains("tama") { return .A }
        if s.contains("saba") { return .B }
        if s.contains("maru") { return .C }
        if s.contains("jiji") { return .D }
        return .unknown
    }

    // 発見
    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String : Any],
                        rssi RSSI: NSNumber)
    {
        guard isTarget(peripheral: peripheral, advertisementData: advertisementData) else { return }

        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
                    ?? peripheral.name ?? "meow-Tag"

        // 名前のみでタイプ決定（MDは使わない）
        let type = tagTypeFromName(name)

        // 接続レコードが未作成なら作る
        if connections[peripheral.identifier] == nil {
            connect(peripheral, as: type)
        } else if var conn = connections[peripheral.identifier], type != .unknown {
            conn.type = type
            connections[peripheral.identifier] = conn
        }
    }

    private func connect(_ peripheral: CBPeripheral, as type: TagType) {
        peripheral.delegate = self
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            connections[peripheral.identifier] = (peripheral, nil, type, -127)
        }
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([serviceUUID])

        // RSSIポーリング
        rssiPollTimers[peripheral.identifier]?.invalidate()
        rssiPollTimers[peripheral.identifier] = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak peripheral] _ in
            peripheral?.readRSSI()
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            self.central.connect(peripheral, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        rssiPollTimers[peripheral.identifier]?.invalidate()
        timeResyncTimers[peripheral.identifier]?.invalidate()
        burstTimers[peripheral.identifier]?.invalidate()
        burstTimers.removeValue(forKey: peripheral.identifier)
        burstDeadline.removeValue(forKey: peripheral.identifier)

        withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
            connections.removeValue(forKey: peripheral.identifier)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.central.connect(peripheral, options: nil)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil else { return }
        for s in (peripheral.services ?? []) where s.uuid == serviceUUID {
            peripheral.discoverCharacteristics([charUUID], for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil else { return }
        for c in (service.characteristics ?? []) where c.uuid == charUUID {
            connections[peripheral.identifier]?.writeChar = c

            // 接続直後に時刻同期
            send(to: peripheral.identifier, payload: .timeSync, preferWithoutResponse: true)

            // 定期同期
            timeResyncTimers[peripheral.identifier]?.invalidate()
            timeResyncTimers[peripheral.identifier] = Timer.scheduledTimer(withTimeInterval: timeResyncInterval, repeats: true) { [weak self] _ in
                self?.send(to: peripheral.identifier, payload: .timeSync, preferWithoutResponse: true)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard var conn = connections[peripheral.identifier] else { return }
        let new = RSSI.intValue
        let old = conn.rssi == -127 ? new : conn.rssi
        conn.rssi = Int(Double(old) * 0.7 + Double(new) * 0.3)
        connections[peripheral.identifier] = conn
    }

    // 送信
    func send(to id: UUID, payload: CommandPayload, preferWithoutResponse: Bool) {
        guard let conn = connections[id], let ch = conn.writeChar else { return }
        let data = payload.data
        let canW  = ch.properties.contains(.write)
        let canNR = ch.properties.contains(.writeWithoutResponse)
        if preferWithoutResponse, canNR {
            conn.peripheral.writeValue(data, for: ch, type: .withoutResponse)
            return
        }
        if canW {
            conn.peripheral.writeValue(data, for: ch, type: .withResponse)
        } else if canNR {
            conn.peripheral.writeValue(data, for: ch, type: .withoutResponse)
        }
    }

    // 20秒窓を狙って抑制パケット連打（60秒）
    func muteForNextWindow(to id: UUID) {
        burstCommand(to: id, payload: .suppressAuto(seconds: 20), duration: 60.0, every: 0.3)
    }

    private func burstCommand(to id: UUID, payload: CommandPayload, duration: TimeInterval, every interval: TimeInterval) {
        burstTimers[id]?.invalidate()
        let deadline = Date().addingTimeInterval(duration)
        burstDeadline[id] = deadline
        send(to: id, payload: payload, preferWithoutResponse: true)
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] t in
            guard let self = self else { return }
            guard self.connections[id] != nil else {
                t.invalidate(); self.burstTimers[id] = nil; self.burstDeadline[id] = nil; return
            }
            if let dl = self.burstDeadline[id], Date() >= dl {
                t.invalidate(); self.burstTimers[id] = nil; self.burstDeadline[id] = nil; return
            }
            self.send(to: id, payload: payload, preferWithoutResponse: true)
        }
        burstTimers[id] = timer
    }
}

// MARK: - UI
struct ContentView: View {
    @StateObject var ble = BLEVM()

    var body: some View {
        ZStack {
            Color.white.ignoresSafeArea()
            if ble.connections.isEmpty {
                VStack(spacing: 14) {
                    ProgressView()
                    WavyText("meow-Tag を探しています…")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.black.opacity(0.8))
                        .padding(.top, 4)
                }
                .padding(.top, 48)
            } else {
                let conns = Array(ble.connections.values)
                    .sorted { $0.peripheral.identifier.uuidString < $1.peripheral.identifier.uuidString }
                if conns.count == 1, let conn = conns.first {
                    VStack {
                        Spacer(minLength: 0)
                        TagCard(conn: conn,
                                send: { payload in
                                    ble.send(to: conn.peripheral.identifier, payload: payload, preferWithoutResponse: true)
                                },
                                onMute: {
                                    ble.muteForNextWindow(to: conn.peripheral.identifier)
                                })
                        .frame(maxWidth: 260)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal)
                } else {
                    SlotBoard(conns: conns.prefix(4).map { $0 }) { conn, payload in
                        ble.send(to: conn.peripheral.identifier, payload: payload, preferWithoutResponse: true)
                    } onMute: { conn in
                        ble.muteForNextWindow(to: conn.peripheral.identifier)
                    }
                    .padding(.horizontal, 10)
                }
            }
        }
        .onAppear { ble.startScanIfPossible() }
    }
}

struct SlotBoard: View {
    typealias Conn = (peripheral: CBPeripheral, writeChar: CBCharacteristic?, type: TagType, rssi: Int)
    let conns: [Conn]
    var send: (_ conn: Conn, _ payload: CommandPayload) -> Void
    var onMute: (_ conn: Conn) -> Void

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let centers = slotCenters(in: size, count: min(conns.count, 4))
            let iconSize = suggestedIconSize(for: size, count: conns.count)
            ZStack {
                ForEach(Array(conns.enumerated()), id: \.element.peripheral.identifier) { (idx, conn) in
                    TagCard(conn: conn,
                            send: { payload in send(conn, payload) },
                            onMute: { onMute(conn) })
                    .frame(width: iconSize, height: iconSize)
                    .position(centers[min(idx, centers.count-1)])
                }
            }
        }
    }

    private func slotCenters(in size: CGSize, count: Int) -> [CGPoint] {
        let w = size.width, h = size.height
        switch count {
        case 1: return [CGPoint(x: w*0.5, y: h*0.5)]
        case 2: return [CGPoint(x: w*0.25, y: h*0.5), CGPoint(x: w*0.75, y: h*0.5)]
        case 3: return [CGPoint(x: w*0.25, y: h*0.25), CGPoint(x: w*0.75, y: h*0.25), CGPoint(x: w*0.50, y: h*0.75)]
        default:
            return [CGPoint(x: w*0.25, y: h*0.25),
                    CGPoint(x: w*0.75, y: h*0.25),
                    CGPoint(x: w*0.25, y: h*0.75),
                    CGPoint(x: w*0.75, y: h*0.75)]
        }
    }

    private func suggestedIconSize(for size: CGSize, count: Int) -> CGFloat {
        let d = min(size.width, size.height)
        switch count {
        case 1: return min(260, d * 0.42)
        case 2: return d * 0.34
        case 3: return d * 0.30
        default: return d * 0.28
        }
    }
}

struct TagCard: View {
    let conn: (peripheral: CBPeripheral, writeChar: CBCharacteristic?, type: TagType, rssi: Int)
    var send: (CommandPayload) -> Void
    var onMute: () -> Void

    @State private var isRippling = false
    @State private var repeatTimer: Timer? = nil
    private let hapticsSoft = UIImpactFeedbackGenerator(style: .soft)

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                let iconName = resolveIconName(for: conn.type)
                Image(iconName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 160, height: 160)
                    .shadow(color: .black.opacity(0.08), radius: 7, x: 0, y: 6)
                if isRippling {
                    RippleView()
                        .frame(width: 150, height: 150)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: 160, height: 160)
            .contentShape(Rectangle())
            .highPriorityGesture(
                LongPressGesture(minimumDuration: 0.2).onEnded { _ in
                    startRippleAndRepeating()
                }
            )
            .simultaneousGesture(
                TapGesture().onEnded { toggleRipple() }
            )

            Text(conn.type.label)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.black.opacity(0.85))
                .multilineTextAlignment(.center)  // 中央揃え
                .lineLimit(2)                     // 2行まで表示
                .fixedSize(horizontal: false, vertical: true) // 高さ方向には縮めない

            Button {
                hapticsSoft.impactOccurred()
                onMute()
            } label: {
                Text("🤫")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 18).padding(.vertical, 8)
                    .background(Color.black.opacity(0.9))
                    .clipShape(Capsule())
            }
            .disabled(conn.writeChar == nil)
        }
        .onDisappear { stopRepeating(); isRippling = false }
    }

    private func startRippleAndRepeating() {
        hapticsSoft.impactOccurred()
        if !isRippling { isRippling = true }
        startRepeating()
    }
    private func toggleRipple() {
        if isRippling { isRippling = false; stopRepeating() }
        else { isRippling = true; startRepeating() }
    }
    private func startRepeating() {
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { _ in
            if isRippling { send(.ascii1Newline) }
        }
    }
    private func stopRepeating() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }
}

struct RippleView: View {
    @State private var animate = false
    var body: some View {
        GeometryReader { geo in
            let w = min(geo.size.width, geo.size.height)
            ZStack {
                Circle().stroke(lineWidth: 2)
                    .scaleEffect(animate ? 1.0 : 0.6)
                    .opacity(animate ? 0.0 : 0.5)
                Circle().stroke(lineWidth: 2)
                    .scaleEffect(animate ? 1.3 : 0.8)
                    .opacity(animate ? 0.0 : 0.4)
                Circle().stroke(lineWidth: 2)
                    .scaleEffect(animate ? 1.6 : 1.0)
                    .opacity(animate ? 0.0 : 0.3)
            }
            .frame(width: w, height: w, alignment: .center)
            .animation(.easeOut(duration: 1.2).repeatForever(autoreverses: false), value: animate)
            .onAppear { animate = true }
            .onDisappear { animate = false }
        }
    }
}

struct WavyText: View {
    let text: String
    @State private var phase: CGFloat = 0
    init(_ text: String) { self.text = text }
    var body: some View {
        TimelineView(.animation) { timeline in
            let date = timeline.date.timeIntervalSinceReferenceDate
            let speed: CGFloat = 2.5, wavelength: CGFloat = 0.55, amplitude: CGFloat = 6
            let localPhase = phase + CGFloat(date) * speed
            HStack(spacing: 0) {
                ForEach(Array(text.enumerated()), id: \.offset) { idx, ch in
                    let offsetY = sin(localPhase + CGFloat(idx) * wavelength) * amplitude
                    Text(String(ch)).baselineOffset(offsetY)
                }
            }
            .animation(.linear(duration: 0.02), value: phase)
        }
        .onAppear { withAnimation(.linear(duration: 2.0).repeatForever(autoreverses: false)) { phase += .pi * 2 } }
    }
}
