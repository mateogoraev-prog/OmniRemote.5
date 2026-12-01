import CoreBluetooth
import Foundation
import Network
import SwiftUI

// MARK: - Models
enum AppError: LocalizedError {
    case msg(String)
    var errorDescription: String? {
        switch self { case .msg(let s): return s }
    }
}

enum PayloadFormat: String, Codable, CaseIterable, Identifiable {
    case text, hex, base64
    var id: String { rawValue }
    var title: String {
        switch self {
        case .text: return "Текст"
        case .hex: return "HEX"
        case .base64: return "Base64"
        }
    }
}

enum ConnectionKind: String, Codable, CaseIterable, Identifiable {
    case http, tcp, udp, wol, ble
    var id: String { rawValue }
    var title: String {
        switch self {
        case .http: return "HTTP / веб-запрос"
        case .tcp: return "TCP"
        case .udp: return "UDP"
        case .wol: return "Wake-on-LAN"
        case .ble: return "Bluetooth LE"
        }
    }
    var hint: String {
        switch self {
        case .http: return "ИК-хабы на ESP (Tasmota, ESPHome), Home Assistant, любые вебхуки. В шаблоне {payload} заменяется кодом команды."
        case .tcp, .udp: return "Сырые байты на хост:порт. Код команды берётся из поля команды (текст, HEX или Base64)."
        case .wol: return "В команде укажите MAC-адрес, например AA:BB:CC:DD:EE:FF. Хост можно оставить пустым (широковещание)."
        case .ble: return "Запись в характеристику BLE. Нужны имя (или его начало) и UUID сервиса и характеристики вашего устройства."
        }
    }
}

struct Connection: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String = "Новое подключение"
    var kind: ConnectionKind = .http
    var host: String = ""
    var port: Int = 80
    // HTTP
    var urlTemplate: String = "http://192.168.1.50/cm?cmnd={payload}"
    var httpMethod: String = "GET"
    var headers: String = ""
    var body: String = ""
    // BLE
    var bleNamePrefix: String = ""
    var bleServiceUUID: String = ""
    var bleCharUUID: String = ""
    var bleWithResponse: Bool = false
}

struct Command: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var payload: String
    var format: PayloadFormat = .text
}

struct Device: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var symbol: String = "power"
    var connectionID: UUID?
    var commands: [Command] = []
}

struct Snapshot: Codable {
    var devices: [Device]
    var connections: [Connection]
}

extension Command {
    /// Байты команды согласно выбранному формату.
    func bytes() throws -> Data {
        switch format {
        case .text:
            return Data(payload.utf8)
        case .base64:
            let cleaned = payload.filter { !$0.isWhitespace }
            guard let d = Data(base64Encoded: cleaned) else { throw AppError.msg("Неверный Base64 в команде «\(name)»") }
            return d
        case .hex:
            var s = payload.lowercased()
            for junk in ["0x", ",", " ", "\n", "\t", ":", "-"] { s = s.replacingOccurrences(of: junk, with: "") }
            guard !s.isEmpty, s.count % 2 == 0 else { throw AppError.msg("HEX в команде «\(name)» должен иметь чётное число символов") }
            var out = Data()
            var idx = s.startIndex
            while idx < s.endIndex {
                let next = s.index(idx, offsetBy: 2)
                guard let b = UInt8(s[idx..<next], radix: 16) else { throw AppError.msg("Неверный HEX в команде «\(name)»") }
                out.append(b)
                idx = next
            }
            return out
        }
    }
}

/// Разбор пакетного ввода: по строке на команду, вида «Имя = код».
func parseBulk(_ text: String, format: PayloadFormat) -> [Command] {
    text.split(whereSeparator: \.isNewline).compactMap { line in
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let name = line[line.startIndex..<eq].trimmingCharacters(in: .whitespaces)
        let code = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !code.isEmpty else { return nil }
        return Command(name: name, payload: code, format: format)
    }
}

// MARK: - Store
@MainActor
final class Store: ObservableObject {
    @Published var devices: [Device] = [] { didSet { save() } }
    @Published var connections: [Connection] = [] { didSet { save() } }

    private var loading = true
    private let url: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("omniremote.json")
    }()

    init() {
        if let data = try? Data(contentsOf: url),
           let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
            devices = snap.devices
            connections = snap.connections
        }
        loading = false
    }

    private func save() {
        guard !loading else { return }
        let snap = Snapshot(devices: devices, connections: connections)
        if let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func connection(for device: Device) -> Connection? {
        connections.first { $0.id == device.connectionID }
    }

    func exportJSON() -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let snap = Snapshot(devices: devices, connections: connections)
        return (try? String(data: enc.encode(snap), encoding: .utf8)) ?? "{}"
    }

    /// Импорт с объединением: записи с тем же id заменяются, новые добавляются.
    func importJSON(_ text: String) throws {
        guard let data = text.data(using: .utf8),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else {
            throw AppError.msg("Не удалось разобрать JSON")
        }
        for c in snap.connections {
            if let i = connections.firstIndex(where: { $0.id == c.id }) { connections[i] = c } else { connections.append(c) }
        }
        for d in snap.devices {
            if let i = devices.firstIndex(where: { $0.id == d.id }) { devices[i] = d } else { devices.append(d) }
        }
    }
}

// MARK: - Sender
@MainActor
final class Sender {
    static let shared = Sender()
    private let ble = BLEClient()

    func send(_ cmd: Command, via c: Connection) async throws {
        switch c.kind {
        case .http:
            try await sendHTTP(c, cmd)
        case .tcp, .udp:
            guard !c.host.isEmpty else { throw AppError.msg("Не указан хост") }
            try await sendNetwork(host: c.host, port: c.port, udp: c.kind == .udp, data: try cmd.bytes())
        case .wol:
            let packet = try magicPacket(mac: cmd.payload)
            let host = c.host.isEmpty ? "255.255.255.255" : c.host
            try await sendNetwork(host: host, port: c.port == 80 ? 9 : c.port, udp: true, data: packet)
        case .ble:
            try await ble.write(try cmd.bytes(), conn: c)
        }
    }

    // MARK: HTTP

    private func sendHTTP(_ c: Connection, _ cmd: Command) async throws {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = cmd.payload.addingPercentEncoding(withAllowedCharacters: allowed) ?? cmd.payload

        func fill(_ s: String, encode: Bool) -> String {
            s.replacingOccurrences(of: "{payload}", with: encode ? encoded : cmd.payload)
        }

        guard let url = URL(string: fill(c.urlTemplate, encode: true)), url.scheme != nil else {
            throw AppError.msg("Неверный URL в подключении «\(c.name)»")
        }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = c.httpMethod.isEmpty ? "GET" : c.httpMethod.uppercased()
        for line in c.headers.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { req.setValue(v, forHTTPHeaderField: k) }
        }
        if !c.body.isEmpty, req.httpMethod != "GET" {
            req.httpBody = Data(fill(c.body, encode: false).utf8)
        }
        let (_, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw AppError.msg("Устройство ответило кодом \(http.statusCode)")
        }
    }

    // MARK: TCP / UDP

    private func sendNetwork(host: String, port: Int, udp: Bool, data: Data) async throws {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 else {
            throw AppError.msg("Неверный порт")
        }
        let queue = DispatchQueue(label: "omniremote.net")
        let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: udp ? .udp : .tcp)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var finished = false
            func finish(_ error: Error?) {
                if finished { return }
                finished = true
                conn.cancel()
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: data, completion: .contentProcessed { err in finish(err) })
                case .failed(let err):
                    finish(err)
                case .cancelled:
                    finish(AppError.msg("Соединение отменено"))
                default:
                    break
                }
            }
            queue.asyncAfter(deadline: .now() + 6) { finish(AppError.msg("Таймаут соединения")) }
            conn.start(queue: queue)
        }
    }

    // MARK: Wake-on-LAN

    private func magicPacket(mac: String) throws -> Data {
        let hex = mac.filter { $0.isHexDigit }
        guard hex.count == 12 else { throw AppError.msg("MAC должен содержать 12 hex-символов") }
        var macBytes = [UInt8]()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            macBytes.append(UInt8(hex[idx..<next], radix: 16) ?? 0)
            idx = next
        }
        var data = Data(repeating: 0xFF, count: 6)
        for _ in 0..<16 { data.append(contentsOf: macBytes) }
        return data
    }
}

// MARK: - Bluetooth LE
/// Одноразовое ожидание результата с таймаутом.
@MainActor
final class Pending<T> {
    private var cont: CheckedContinuation<T, Error>?
    private var generation = 0

    func wait(timeout: TimeInterval, start: () -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
            generation += 1
            let mine = generation
            cont = c
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.generation == mine else { return }
                self.finish(.failure(AppError.msg("Таймаут Bluetooth")))
            }
            start()
        }
    }

    func finish(_ result: Result<T, Error>) {
        guard let c = cont else { return }
        cont = nil
        c.resume(with: result)
    }
}

func parseUUID(_ s: String) -> CBUUID? {
    let t = s.trimmingCharacters(in: .whitespaces)
    guard [4, 8, 36].contains(t.count),
          t.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
    return CBUUID(string: t)
}

@MainActor
final class BLEClient: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager?
    private let power = Pending<Void>()
    private let scan = Pending<CBPeripheral>()
    private let connect = Pending<Void>()
    private let services = Pending<Void>()
    private let chars = Pending<Void>()
    private let written = Pending<Void>()

    private var cache: [UUID: (CBPeripheral, CBCharacteristic)] = [:]
    private var nameFilter = ""
    private var wantedChar: CBUUID?

    // MARK: Public

    func write(_ data: Data, conn: Connection) async throws {
        guard let service = parseUUID(conn.bleServiceUUID), let charUUID = parseUUID(conn.bleCharUUID) else {
            throw AppError.msg("Задайте корректные UUID сервиса и характеристики")
        }
        let (peripheral, characteristic) = try await target(conn: conn, service: service, charUUID: charUUID)
        if conn.bleWithResponse {
            try await written.wait(timeout: 5) {
                peripheral.writeValue(data, for: characteristic, type: .withResponse)
            }
        } else {
            peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
        }
    }

    // MARK: Steps

    private func ensureCentral() async throws {
        if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
        guard let central else { return }
        if central.state == .poweredOn { return }
        try await power.wait(timeout: 8) {}
    }

    private func target(conn: Connection, service: CBUUID, charUUID: CBUUID) async throws -> (CBPeripheral, CBCharacteristic) {
        try await ensureCentral()
        guard let central else { throw AppError.msg("Bluetooth недоступен") }

        if let cached = cache[conn.id], cached.0.state == .connected {
            return cached
        }
        cache[conn.id] = nil

        // Поиск
        nameFilter = conn.bleNamePrefix
        let peripheral: CBPeripheral = try await scan.wait(timeout: 10) {
            central.scanForPeripherals(withServices: [service], options: nil)
        }
        central.stopScan()

        // Подключение
        peripheral.delegate = self
        try await connect.wait(timeout: 8) { central.connect(peripheral, options: nil) }

        // Сервис и характеристика
        wantedChar = charUUID
        try await services.wait(timeout: 6) { peripheral.discoverServices([service]) }
        guard let svc = peripheral.services?.first(where: { $0.uuid == service }) else {
            central.cancelPeripheralConnection(peripheral)
            throw AppError.msg("Сервис не найден на устройстве")
        }
        try await chars.wait(timeout: 6) { peripheral.discoverCharacteristics([charUUID], for: svc) }
        guard let ch = svc.characteristics?.first(where: { $0.uuid == charUUID }) else {
            central.cancelPeripheralConnection(peripheral)
            throw AppError.msg("Характеристика не найдена")
        }
        cache[conn.id] = (peripheral, ch)
        return (peripheral, ch)
    }

    // MARK: CBCentralManagerDelegate

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        Task { @MainActor in
            switch state {
            case .poweredOn: self.power.finish(.success(()))
            case .unauthorized: self.power.finish(.failure(AppError.msg("Нет разрешения на Bluetooth (Настройки → OmniRemote)")))
            case .poweredOff: self.power.finish(.failure(AppError.msg("Bluetooth выключен")))
            case .unsupported: self.power.finish(.failure(AppError.msg("Bluetooth не поддерживается")))
            default: break
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        Task { @MainActor in
            if self.nameFilter.isEmpty || name.lowercased().hasPrefix(self.nameFilter.lowercased()) {
                self.scan.finish(.success(peripheral))
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in self.connect.finish(.success(())) }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let e = error ?? AppError.msg("Не удалось подключиться")
        Task { @MainActor in self.connect.finish(.failure(e)) }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        Task { @MainActor in
            self.cache = self.cache.filter { $0.value.0.identifier != id }
        }
    }

    // MARK: CBPeripheralDelegate

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            if let error { self.services.finish(.failure(error)) } else { self.services.finish(.success(())) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            if let error { self.chars.finish(.failure(error)) } else { self.chars.finish(.success(())) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            if let error { self.written.finish(.failure(error)) } else { self.written.finish(.success(())) }
        }
    }
}

// MARK: - Devices
struct DevicesView: View {
    @EnvironmentObject var store: Store

    var body: some View {
        NavigationStack {
            Group {
                if store.devices.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "remote").font(.system(size: 48)).foregroundColor(.secondary)
                        Text("Пока нет устройств").font(.headline)
                        Text("Сначала добавьте подключение на вкладке «Подключения», затем создайте устройство и вставьте в него свои коды.")
                            .multilineTextAlignment(.center)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 32)
                    }
                } else {
                    List {
                        ForEach(store.devices) { device in
                            NavigationLink(value: device.id) {
                                Label(device.name, systemImage: device.symbol)
                            }
                        }
                        .onDelete { store.devices.remove(atOffsets: $0) }
                    }
                }
            }
            .navigationTitle("Устройства")
            .navigationDestination(for: UUID.self) { id in
                DeviceView(deviceID: id)
            }
            .toolbar {
                Button {
                    store.devices.append(Device(name: "Новое устройство", connectionID: store.connections.first?.id))
                } label: { Image(systemName: "plus") }
            }
        }
    }
}

struct DeviceView: View {
    @EnvironmentObject var store: Store
    let deviceID: UUID
    @State private var status: String = ""
    @State private var statusIsError = false
    @State private var editing = false

    private var index: Int? { store.devices.firstIndex { $0.id == deviceID } }

    var body: some View {
        Group {
            if let i = index {
                let device = store.devices[i]
                ScrollView {
                    if device.commands.isEmpty {
                        Text("Нет команд. Нажмите «Изменить» и добавьте коды.")
                            .foregroundColor(.secondary).padding(.top, 40)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 12)], spacing: 12) {
                        ForEach(device.commands) { cmd in
                            Button { fire(cmd, device: device) } label: {
                                Text(cmd.name)
                                    .font(.subheadline.weight(.semibold))
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: .infinity, minHeight: 56)
                                    .padding(6)
                                    .background(Color.accentColor.opacity(0.15))
                                    .cornerRadius(12)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding()
                }
                .safeAreaInset(edge: .bottom) {
                    if !status.isEmpty {
                        Text(status)
                            .font(.footnote)
                            .padding(10)
                            .frame(maxWidth: .infinity)
                            .background(statusIsError ? Color.red.opacity(0.2) : Color.green.opacity(0.2))
                    }
                }
                .navigationTitle(device.name)
                .toolbar { Button("Изменить") { editing = true } }
                .sheet(isPresented: $editing) { DeviceEditView(deviceID: deviceID) }
            } else {
                Text("Устройство удалено")
            }
        }
    }

    private func fire(_ cmd: Command, device: Device) {
        guard let conn = store.connection(for: device) else {
            show("Выберите подключение в настройках устройства", error: true)
            return
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task {
            do {
                try await Sender.shared.send(cmd, via: conn)
                show("Отправлено: \(cmd.name)", error: false)
            } catch {
                show(error.localizedDescription, error: true)
            }
        }
    }

    private func show(_ text: String, error: Bool) {
        status = text
        statusIsError = error
    }
}

struct DeviceEditView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let deviceID: UUID

    @State private var bulkText = ""
    @State private var bulkFormat: PayloadFormat = .hex

    private var index: Int? { store.devices.firstIndex { $0.id == deviceID } }

    private let symbols = ["power", "tv", "speaker.wave.2", "fan", "lightbulb", "air.conditioner.horizontal",
                           "bolt", "car", "bicycle", "scooter", "lock", "gamecontroller", "desktopcomputer", "remote"]

    var body: some View {
        NavigationStack {
            if let i = index {
                Form {
                    Section("Устройство") {
                        TextField("Название", text: $store.devices[i].name)
                        Picker("Иконка", selection: $store.devices[i].symbol) {
                            ForEach(symbols, id: \.self) { Label($0, systemImage: $0).tag($0) }
                        }
                        Picker("Подключение", selection: $store.devices[i].connectionID) {
                            Text("Не выбрано").tag(UUID?.none)
                            ForEach(store.connections) { Text($0.name).tag(UUID?.some($0.id)) }
                        }
                    }

                    Section("Команды") {
                        ForEach($store.devices[i].commands) { $cmd in
                            VStack(alignment: .leading) {
                                TextField("Название кнопки", text: $cmd.name)
                                TextField("Код / данные", text: $cmd.payload, axis: .vertical)
                                    .font(.system(.footnote, design: .monospaced))
                                Picker("Формат", selection: $cmd.format) {
                                    ForEach(PayloadFormat.allCases) { Text($0.title).tag($0) }
                                }.pickerStyle(.segmented)
                            }
                        }
                        .onDelete { store.devices[i].commands.remove(atOffsets: $0) }
                        Button("Добавить команду") {
                            store.devices[i].commands.append(Command(name: "Кнопка", payload: ""))
                        }
                    }

                    Section {
                        TextEditor(text: $bulkText)
                            .frame(minHeight: 110)
                            .font(.system(.footnote, design: .monospaced))
                        Picker("Формат", selection: $bulkFormat) {
                            ForEach(PayloadFormat.allCases) { Text($0.title).tag($0) }
                        }.pickerStyle(.segmented)
                        Button("Добавить из списка") {
                            store.devices[i].commands.append(contentsOf: parseBulk(bulkText, format: bulkFormat))
                            bulkText = ""
                        }
                    } header: {
                        Text("Пакетное добавление")
                    } footer: {
                        Text("По строке на команду: Название = код\nНапример: Питание = 20DF10EF")
                    }
                }
                .navigationTitle("Редактирование")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Готово") { dismiss() } }
            }
        }
    }
}

// MARK: - Connections
struct ConnectionsView: View {
    @EnvironmentObject var store: Store

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.connections) { c in
                    NavigationLink(value: c.id) {
                        VStack(alignment: .leading) {
                            Text(c.name)
                            Text(c.kind.title).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
                .onDelete { store.connections.remove(atOffsets: $0) }
            }
            .overlay {
                if store.connections.isEmpty {
                    Text("Подключение описывает, КАК отправлять команды: ИК-хаб по Wi-Fi, TCP/UDP, Bluetooth и т.д.")
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                        .padding(32)
                }
            }
            .navigationTitle("Подключения")
            .navigationDestination(for: UUID.self) { id in ConnectionEditView(connectionID: id) }
            .toolbar {
                Menu {
                    Button("Tasmota IR (HTTP)") {
                        var c = Connection(name: "Tasmota IR")
                        c.urlTemplate = "http://192.168.1.50/cm?cmnd={payload}"
                        store.connections.append(c)
                    }
                    Button("Вебхук / Home Assistant (POST)") {
                        var c = Connection(name: "Webhook")
                        c.urlTemplate = "http://homeassistant.local:8123/api/webhook/ВАШ_ID"
                        c.httpMethod = "POST"
                        c.body = "{payload}"
                        store.connections.append(c)
                    }
                    Button("TCP") { store.connections.append(Connection(name: "TCP", kind: .tcp, port: 8000)) }
                    Button("UDP") { store.connections.append(Connection(name: "UDP", kind: .udp, port: 8000)) }
                    Button("Wake-on-LAN") { store.connections.append(Connection(name: "Wake-on-LAN", kind: .wol, port: 9)) }
                    Button("Bluetooth LE") { store.connections.append(Connection(name: "Bluetooth", kind: .ble)) }
                } label: { Image(systemName: "plus") }
            }
        }
    }
}

struct ConnectionEditView: View {
    @EnvironmentObject var store: Store
    let connectionID: UUID

    private var index: Int? { store.connections.firstIndex { $0.id == connectionID } }

    var body: some View {
        if let i = index {
            Form {
                Section {
                    TextField("Название", text: $store.connections[i].name)
                    Picker("Тип", selection: $store.connections[i].kind) {
                        ForEach(ConnectionKind.allCases) { Text($0.title).tag($0) }
                    }
                } footer: {
                    Text(store.connections[i].kind.hint)
                }

                switch store.connections[i].kind {
                case .http:
                    Section("HTTP") {
                        TextField("URL-шаблон", text: $store.connections[i].urlTemplate, axis: .vertical)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("Метод (GET/POST)", text: $store.connections[i].httpMethod)
                            .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        TextField("Заголовки (Ключ: значение, по строке)", text: $store.connections[i].headers, axis: .vertical)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("Тело ({payload} — код как есть)", text: $store.connections[i].body, axis: .vertical)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                case .tcp, .udp, .wol:
                    Section("Сеть") {
                        TextField("Хост / IP", text: $store.connections[i].host)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Stepper("Порт: \(store.connections[i].port)", value: $store.connections[i].port, in: 1...65535)
                    }
                case .ble:
                    Section("Bluetooth LE") {
                        TextField("Имя устройства (начало, можно пусто)", text: $store.connections[i].bleNamePrefix)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("UUID сервиса", text: $store.connections[i].bleServiceUUID)
                            .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        TextField("UUID характеристики", text: $store.connections[i].bleCharUUID)
                            .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        Toggle("Запись с подтверждением", isOn: $store.connections[i].bleWithResponse)
                    }
                }
            }
            .navigationTitle(store.connections[i].name)
            .navigationBarTitleDisplayMode(.inline)
        } else {
            Text("Подключение удалено")
        }
    }
}

struct BackupView: View {
    @EnvironmentObject var store: Store
    @State private var importText = ""
    @State private var message = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Экспорт") {
                    ShareLink(item: store.exportJSON()) {
                        Label("Поделиться всеми устройствами и кодами", systemImage: "square.and.arrow.up")
                    }
                }
                Section {
                    TextEditor(text: $importText)
                        .frame(minHeight: 160)
                        .font(.system(.footnote, design: .monospaced))
                    Button("Импортировать") {
                        do {
                            try store.importJSON(importText)
                            message = "Готово"
                            importText = ""
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                } header: {
                    Text("Импорт (вставьте JSON)")
                } footer: {
                    Text(message)
                }
            }
            .navigationTitle("Импорт/экспорт")
        }
    }
}

// MARK: - App
@main
struct OmniRemoteApp: App {
    @StateObject private var store = Store()

    var body: some Scene {
        WindowGroup {
            TabView {
                DevicesView()
                    .tabItem { Label("Устройства", systemImage: "square.grid.2x2") }
                ConnectionsView()
                    .tabItem { Label("Подключения", systemImage: "antenna.radiowaves.left.and.right") }
                BackupView()
                    .tabItem { Label("Импорт/экспорт", systemImage: "square.and.arrow.up.on.square") }
            }
            .environmentObject(store)
        }
    }
}
