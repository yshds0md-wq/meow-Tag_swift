import SwiftUI
import CoreBluetooth
import AVFoundation
import AudioToolbox
import Speech

// ───────── 設定 ─────────
private let targetPeripheralName = "meow-Tag"
private let serviceUUID = CBUUID(string: "12345678-1234-1234-1234-1234567890AB")
private let charUUID    = CBUUID(string: "ABCDEFAB-1234-5678-90AB-ABCDEFABCDEF")
private let writeAckTimeout: TimeInterval = 1.0
private let timeResyncInterval: TimeInterval = 10 * 60
// ───────────────────────

// MARK: - TagType
enum TagType: UInt8, CaseIterable {
    case A = 0, B = 1, C = 2, D = 3
    case unknown = 255

    var iconName: String {
        switch self {
        case .A: return "IconA"
        case .B: return "IconB"
        case .C: return "IconC"
        case .D: return "IconD"
        default: return "TagIcon"
        }
    }
    var label: String {
        switch self {
        case .A: return "Tama is right there!!"
        case .B: return "type-B"
        case .C: return "type-C"
        case .D: return "type-D"
        default: return "unknown"
        }
    }
}

// MARK: - CommandPayload
enum CommandPayload {
    case ascii1Newline           // /test1.mp3
    case play2                   // /test2.mp3
    case timeSync
    case suppressAuto(seconds: UInt16)

    var data: Data {
        switch self {
        case .ascii1Newline: return Data("1\n".utf8)
        case .play2:         return Data("2\n".utf8)
        case .timeSync:
            var d = Data([0x54]) // 'T'
            var secs = Int64(Date().timeIntervalSince1970).bigEndian
            var tzMin = Int16(TimeZone.current.secondsFromGMT()/60).bigEndian
            withUnsafeBytes(of: &secs) { d.append(contentsOf: $0) }
            withUnsafeBytes(of: &tzMin) { d.append(contentsOf: $0) }
            return d
        case .suppressAuto(let seconds):
            var d = Data([0x53]) // 'S'
            let s: UInt16 = seconds == 0 ? 60 : seconds
            var be = Int16(bitPattern: s).bigEndian
            withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
            return d
        }
    }
}

// MARK: - Discovered Device
struct DiscoveredDevice: Identifiable {
    let id: UUID
    var name: String
    var rssi: Int
    var type: TagType
}

// MARK: - BLE ViewModel（複数接続 + 常時スキャン）
final class BLEVM: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var devices: [DiscoveredDevice] = []
    // id -> (Peripheral, writeChar, type, rssi)
    @Published var connections: [UUID: (peripheral: CBPeripheral, writeChar: CBCharacteristic?, type: TagType, rssi: Int)] = [:]

    private var central: CBCentralManager!
    private var deviceMap: [UUID: DiscoveredDevice] = [:]
    private var timeResyncTimers: [UUID: Timer] = [:]
    private var rssiPollTimers: [UUID: Timer] = [:]

    // ★ 追加: ミュート指示の連投タイマーと締切
    private var burstTimers: [UUID: Timer] = [:]
    private var burstDeadline: [UUID: Date] = [:]

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
    }

    func startScanIfPossible() {
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    // MARK: Central Delegate
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { startScanIfPossible() }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String : Any],
                        rssi RSSI: NSNumber) {
        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
        let name = peripheral.name ?? advName ?? "Unknown"
        guard name.contains(targetPeripheralName) else { return }

        // ManufacturerData 4バイト目でタイプ判定
        var type: TagType = .unknown
        if let md = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data, md.count >= 4 {
            type = TagType(rawValue: md[3]) ?? .unknown
        }

        // RSSI 平滑化
        let newRSSI = RSSI.intValue
        let prev = deviceMap[peripheral.identifier]?.rssi ?? newRSSI
        let smoothed = Int(Double(prev) * 0.7 + Double(newRSSI) * 0.3)

        deviceMap[peripheral.identifier] = DiscoveredDevice(id: peripheral.identifier, name: name, rssi: smoothed, type: type)
        devices = deviceMap.values.sorted { $0.rssi > $1.rssi }

        // 未接続なら自動接続
        if connections[peripheral.identifier] == nil {
            connect(peripheral, as: type)
        }
    }

    // MARK: Connect
    private func connect(_ peripheral: CBPeripheral, as type: TagType) {
        peripheral.delegate = self
        // 追加される瞬間に UI へ出すため、先に辞書へ反映
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            connections[peripheral.identifier] = (peripheral, nil, type, -127)
        }
        central.connect(peripheral, options: nil)
        // スキャンは止めない（他タグも見つけ続ける）
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([serviceUUID])

        // RSSI監視
        rssiPollTimers[peripheral.identifier]?.invalidate()
        rssiPollTimers[peripheral.identifier] = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak peripheral] _ in
            peripheral?.readRSSI()
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        rssiPollTimers[peripheral.identifier]?.invalidate()
        timeResyncTimers[peripheral.identifier]?.invalidate()

        // ★ 連投タイマーも停止・破棄
        burstTimers[peripheral.identifier]?.invalidate()
        burstTimers.removeValue(forKey: peripheral.identifier)
        burstDeadline.removeValue(forKey: peripheral.identifier)

        withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
            connections.removeValue(forKey: peripheral.identifier)
        }
        devices.removeAll { $0.id == peripheral.identifier }
    }

    // MARK: Peripheral Delegate
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svcs = peripheral.services else { return }
        for s in svcs where s.uuid == serviceUUID {
            peripheral.discoverCharacteristics([charUUID], for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let cs = service.characteristics else { return }
        for c in cs where c.uuid == charUUID {
            connections[peripheral.identifier]?.writeChar = c

            // 接続直後に時刻同期
            send(to: peripheral.identifier, payload: .timeSync, preferWithoutResponse: true)

            // 定期時刻同期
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

    // MARK: Write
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

    // MARK: - ★ 追加：ミュート指示を50秒間連投（0.4秒間隔）
    func muteForNextWindow(to id: UUID) {
        burstCommand(to: id,
                     payload: .suppressAuto(seconds: 20), // 次の広告窓で50秒ミュート
                     duration: 60.0,
                     every: 0.3)
    }

    private func burstCommand(to id: UUID,
                              payload: CommandPayload,
                              duration: TimeInterval,
                              every interval: TimeInterval)
    {
        // 既存を停止して張り替え
        burstTimers[id]?.invalidate()

        let deadline = Date().addingTimeInterval(duration)
        burstDeadline[id] = deadline

        // 即時1発（書けるなら）
        send(to: id, payload: payload, preferWithoutResponse: true)

        // 周期送信
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] t in
            guard let self = self else { return }
            // タグが接続辞書に残っているか確認（切断済なら停止）
            guard self.connections[id] != nil else {
                t.invalidate()
                self.burstTimers[id] = nil
                self.burstDeadline[id] = nil
                return
            }
            // 締切チェック
            if let dl = self.burstDeadline[id], Date() >= dl {
                t.invalidate()
                self.burstTimers[id] = nil
                self.burstDeadline[id] = nil
                return
            }
            // 送信（特性未取得なら何もしないが、接続が保たれていれば取得後に送れる）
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
            VStack(spacing: 18) {
                Spacer(minLength: 0)

                if ble.connections.isEmpty {
                    VStack(spacing: 14) {
                        ProgressView()
                        WavyText("meow-Tag を探しています…")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.black.opacity(0.8))
                            .padding(.top, 4)
                    }
                    .padding(.top, 48)
                    .transition(.opacity)
                } else if ble.connections.count == 1, let conn = ble.connections.values.first {
                    TagCard(conn: conn,
                            send: { payload in
                                ble.send(to: conn.peripheral.identifier, payload: payload, preferWithoutResponse: true)
                            },
                            onMute: {
                                ble.muteForNextWindow(to: conn.peripheral.identifier)
                            })
                    .frame(maxWidth: 260)
                    .transition(.asymmetric(insertion: .scale(scale: 0.85).combined(with: .opacity),
                                            removal: .opacity))
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 16)], spacing: 16) {
                        ForEach(Array(ble.connections.values), id: \.peripheral.identifier) { conn in
                            TagCard(conn: conn,
                                    send: { payload in
                                        ble.send(to: conn.peripheral.identifier, payload: payload, preferWithoutResponse: true)
                                    },
                                    onMute: {
                                        ble.muteForNextWindow(to: conn.peripheral.identifier)
                                    })
                            .transition(.asymmetric(insertion: .scale(scale: 0.85).combined(with: .opacity),
                                                    removal: .opacity))
                        }
                    }
                    .padding(.horizontal, 8)
                }

                Spacer(minLength: 0)
                Color.clear.frame(height: 24)
            }
            .padding(.horizontal)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: ble.connections.map { $0.key })
        }
        .onAppear { ble.startScanIfPossible() }
    }
}

// MARK: - TagCard（RippleViewをトリミングせず、ふわっと外まで広げる）
struct TagCard: View {
    let conn: (peripheral: CBPeripheral, writeChar: CBCharacteristic?, type: TagType, rssi: Int)
    var send: (CommandPayload) -> Void
    var onMute: () -> Void   // ★ 追加：ミュート用ハンドラ

    @State private var isRippling = false
    @State private var repeatTimer: Timer? = nil
    private let hapticsSoft = UIImpactFeedbackGenerator(style: .soft)

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                // アイコン本体
                Image(conn.type.iconName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 160, height: 160)
                    .shadow(color: .black.opacity(0.08), radius: 7, x: 0, y: 6)
                    .accessibilityLabel("\(conn.type.label)")

                // ★ トリミングなし：波紋が外側まで広がる
                if isRippling {
                    RippleView()
                        .frame(width: 150, height: 150) // ← アイコンより大きく（広がり調整）
                        .allowsHitTesting(false)
                        .transition(.opacity)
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

            // ラベル
            Text(conn.type.label)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.black.opacity(0.85))

            // 個別ミュート（50秒連投開始）
            Button {
                hapticsSoft.impactOccurred()
                onMute()
            } label: {
                Text("🤫(mute)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 18).padding(.vertical, 8)
                    .background(Color.black.opacity(0.9))
                    .clipShape(Capsule())
            }
            .disabled(conn.writeChar == nil) // 取得前は押せても無駄なので無効化
        }
        .onDisappear {
            stopRepeating()
            isRippling = false
        }
    }

    // MARK: - Ripple制御
    private func startRippleAndRepeating() {
        hapticsSoft.impactOccurred()
        if !isRippling { isRippling = true }
        startRepeating()
    }

    private func toggleRipple() {
        if isRippling {
            isRippling = false
            stopRepeating()
        } else {
            isRippling = true
            startRepeating()
        }
    }

    private func startRepeating() {
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { _ in
            if isRippling {
                send(.ascii1Newline)
            }
        }
    }

    private func stopRepeating() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }
}


// MARK: - 波紋アニメ（ベースサイズ内に収まる描画）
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


// MARK: - ウェーブするテキスト（改良版）
struct WavyText: View {
    let text: String
    @State private var phase: CGFloat = 0

    init(_ text: String) { self.text = text }

    var body: some View {
        TimelineView(.animation) { timeline in
            let date = timeline.date.timeIntervalSinceReferenceDate
            let speed: CGFloat = 2.5    // 波の進行速度
            let wavelength: CGFloat = 0.55 // 文字ごとの波のずれ
            let amplitude: CGFloat = 6   // 振幅（上下の高さ）
            let localPhase = phase + CGFloat(date) * speed

            HStack(spacing: 0) {
                ForEach(Array(text.enumerated()), id: \.offset) { idx, ch in
                    let offsetY = sin(localPhase + CGFloat(idx) * wavelength) * amplitude
                    Text(String(ch))
                        .baselineOffset(offsetY)
                }
            }
            .animation(.linear(duration: 0.02), value: phase)
        }
        .onAppear {
            // 継続的にphaseを進める
            withAnimation(.linear(duration: 2.0).repeatForever(autoreverses: false)) {
                phase += .pi * 2
            }
        }
    }
}
