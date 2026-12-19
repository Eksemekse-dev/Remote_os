import SwiftUI
import Network
import UIKit
import Darwin

// MARK: - Shared types

struct DiscoveredHost: Identifiable, Equatable {
    let host: String
    let name: String
    let port: UInt16
    var id: String { host }
}

private struct DiscoveryResponse: Decodable {
    let service: String
    let status: String
    let host: String
    let port: UInt16
}

private struct PairResponse: Decodable { let key: String }

enum RemoteError: LocalizedError {
    case invalidAddress
    case pairingDenied
    case rejected

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "Invalid address."
        case .pairingDenied:
            return "Pairing was denied or timed out. Run approve.ps1 on the PC within 2 minutes and try again."
        case .rejected:
            return "The PC rejected this iPhone. Use “Forget pairing” in Settings and pair again."
        }
    }
}

enum ControlMode: String, CaseIterable, Identifiable {
    case screen = "Screen"
    case mouse = "Mouse"
    case touchpad = "Touchpad"
    var id: String { rawValue }
}

@MainActor
enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
}

// MARK: - App model

@MainActor
final class AppModel: ObservableObject {
    enum ConnectionState: Equatable { case disconnected, pairing, connecting, connected }

    @Published var host: String
    @Published var port: String
    @Published var wakeMAC: String
    @Published private(set) var state: ConnectionState = .disconnected
    @Published private(set) var status = "Not connected"
    @Published private(set) var frame: UIImage?
    @Published private(set) var discovered: [DiscoveredHost] = []
    @Published private(set) var isSearching = false
    @Published private(set) var hasSearched = false
    @Published private(set) var wakeMessage = ""

    private var client: RemoteClient?
    private var discoveryTask: Task<Void, Never>?
    private var userInitiatedDisconnect = false
    private let defaults = UserDefaults.standard

    init() {
        let defaults = UserDefaults.standard
        let savedHost = defaults.string(forKey: "host") ?? ""
        host = savedHost
        port = defaults.string(forKey: "port") ?? "8765"
        wakeMAC = defaults.string(forKey: "wakeMAC") ?? ""

        // Migrate the old single pairing key to a per-PC key.
        if let legacy = defaults.string(forKey: "pairingKey"), !legacy.isEmpty, !savedHost.isEmpty {
            var stored = defaults.dictionary(forKey: "pairingKeys") as? [String: String] ?? [:]
            if stored[savedHost] == nil { stored[savedHost] = legacy }
            defaults.set(stored, forKey: "pairingKeys")
        }
        defaults.removeObject(forKey: "pairingKey")
    }

    // MARK: Pairing keys

    private var keys: [String: String] {
        defaults.dictionary(forKey: "pairingKeys") as? [String: String] ?? [:]
    }

    var isPaired: Bool { keys[host.trimmingCharacters(in: .whitespaces)] != nil }

    func isHostPaired(_ address: String) -> Bool { keys[address] != nil }

    func forgetPairing() {
        var stored = keys
        stored[host.trimmingCharacters(in: .whitespaces)] = nil
        defaults.set(stored, forKey: "pairingKeys")
        objectWillChange.send()
        status = "Pairing removed. Connect again to pair."
    }

    private func store(key: String, for address: String) {
        var stored = keys
        stored[address] = key
        defaults.set(stored, forKey: "pairingKeys")
        objectWillChange.send()
    }

    // MARK: Discovery

    func startDiscovery() {
        guard !isSearching, state == .disconnected else { return }
        discoveryTask = Task { await discover() }
    }

    private func discover() async {
        isSearching = true
        discovered = []
        status = "Searching on this Wi-Fi…"
        defer {
            isSearching = false
            hasSearched = true
        }

        let portValue = UInt16(port.trimmingCharacters(in: .whitespaces)) ?? 8765
        var addresses = LocalNetwork.ipv4Candidates()
        let saved = host.trimmingCharacters(in: .whitespaces)
        if !saved.isEmpty {
            // Probe the last used PC first so it shows up immediately.
            addresses.removeAll { $0 == saved }
            addresses.insert(saved, at: 0)
        }
        guard !addresses.isEmpty else {
            status = "Wi-Fi not detected. Connect to Wi-Fi or enter the Windows IP manually."
            return
        }

        for attempt in 0..<2 {
            await scan(addresses, port: portValue)
            if !discovered.isEmpty || Task.isCancelled { break }
            if attempt == 0 {
                // The first scan can fail while iOS is still showing the Local Network permission prompt.
                status = "Retrying…"
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }
        guard !Task.isCancelled else { return }

        switch discovered.count {
        case 0:
            status = "No RemoteOS PC found. Check that the host is running, both devices are on the same Wi-Fi, and Local Network access is allowed for RemoteOS in iOS Settings."
        case 1:
            status = "Found \(discovered[0].name). Tap it to connect."
        default:
            status = "Found \(discovered.count) PCs. Choose one."
        }
    }

    private func scan(_ addresses: [String], port: UInt16) async {
        let session = Self.makeProbeSession()
        defer { session.invalidateAndCancel() }
        await withTaskGroup(of: DiscoveredHost?.self) { group in
            var iterator = addresses.makeIterator()
            // Sliding window: keep up to 48 probes in flight instead of waiting for whole batches.
            for _ in 0..<48 {
                guard let address = iterator.next() else { break }
                group.addTask { await Self.probe(address: address, port: port, session: session) }
            }
            while let result = await group.next() {
                if let result { self.add(result) }
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if let address = iterator.next() {
                    group.addTask { await Self.probe(address: address, port: port, session: session) }
                }
            }
        }
    }

    private func add(_ item: DiscoveredHost) {
        guard !discovered.contains(where: { $0.host == item.host }) else { return }
        discovered.append(item)
        discovered.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        status = discovered.count == 1 ? "Found \(item.name)" : "Found \(discovered.count) PCs…"
    }

    nonisolated private static func makeProbeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.2
        config.timeoutIntervalForResource = 2.0
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 2
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: config)
    }

    nonisolated private static func probe(address: String, port: UInt16, session: URLSession) async -> DiscoveredHost? {
        guard let url = URL(string: "http://\(address):\(port)/discover") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 1.2
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            let result = try JSONDecoder().decode(DiscoveryResponse.self, from: data)
            guard result.service == "RemoteOS", result.status == "ready" else { return nil }
            return DiscoveredHost(host: address, name: result.host, port: result.port)
        } catch {
            return nil
        }
    }

    // MARK: Connection

    func connect(to item: DiscoveredHost) {
        host = item.host
        port = String(item.port)
        connect()
    }

    func connect() {
        guard state == .disconnected else { return }
        userInitiatedDisconnect = false
        Task { _ = await performConnect() }
    }

    func disconnect() {
        userInitiatedDisconnect = true
        client?.close()
        client = nil
        state = .disconnected
        status = "Disconnected"
        frame = nil
        UIApplication.shared.isIdleTimerDisabled = false
        startDiscovery()
    }

    @discardableResult
    private func performConnect() async -> Bool {
        let address = host.trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty, let portValue = UInt16(port.trimmingCharacters(in: .whitespaces)) else {
            status = "Choose a PC or enter its IP and port."
            return false
        }
        host = address
        defaults.set(address, forKey: "host")
        defaults.set(port, forKey: "port")

        do {
            let key: String
            if let existing = keys[address] {
                key = existing
            } else {
                state = .pairing
                status = "Waiting for approval — run approve.ps1 on the Windows PC (within 2 minutes)."
                key = try await RemoteClient.pair(host: address, port: portValue)
                store(key: key, for: address)
                Haptics.success()
            }

            state = .connecting
            status = "Connecting…"
            let newClient = RemoteClient(host: address, port: portValue, key: key)
            newClient.onFrame = { [weak self] image in self?.frame = image }
            newClient.onClose = { [weak self] _ in self?.connectionLost() }
            try await newClient.connect()

            client = newClient
            state = .connected
            status = "Connected to \(address)"
            UIApplication.shared.isIdleTimerDisabled = true
            return true
        } catch {
            state = .disconnected
            status = describe(error)
            return false
        }
    }

    private func connectionLost() {
        guard client != nil else { return }
        client = nil
        frame = nil
        state = .disconnected
        UIApplication.shared.isIdleTimerDisabled = false
        guard !userInitiatedDisconnect else { return }

        Task {
            for attempt in 1...3 {
                status = "Connection lost. Reconnecting (\(attempt)/3)…"
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if userInitiatedDisconnect || state != .disconnected { return }
                if await performConnect() { return }
            }
            status = "Connection lost. Tap Connect to try again."
        }
    }

    private func describe(_ error: Error) -> String {
        if let remote = error as? RemoteError { return remote.errorDescription ?? "Connection error." }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .cannotFindHost:
                return "Can't reach the PC. Check Wi-Fi, that RemoteOS Host is running, and Local Network access for RemoteOS in iOS Settings."
            default:
                break
            }
        }
        return error.localizedDescription
    }

    // MARK: Input

    func send(_ payload: [String: Any]) { client?.send(payload) }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        send(["type": "text", "value": text])
    }

    func sendKey(_ name: String) { send(["type": "key", "name": name]) }

    func wake() {
        defaults.set(wakeMAC, forKey: "wakeMAC")
        if WakeOnLAN.send(mac: wakeMAC) {
            wakeMessage = "Wake packet sent."
            Haptics.success()
        } else {
            wakeMessage = "Enter a valid MAC address, for example AA:BB:CC:DD:EE:FF."
        }
    }
}

// MARK: - Root view

@MainActor
struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var mode: ControlMode = .screen
    @State private var showSettings = false
    @State private var showKeyboard = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                StatusBar(model: model)

                if model.state == .connected {
                    controlArea
                    bottomControls
                } else {
                    ConnectionView(model: model)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
            .navigationTitle("RemoteOS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView(model: model) }
            .task { model.startDiscovery() }
        }
    }

    @ViewBuilder private var controlArea: some View {
        switch mode {
        case .screen: ScreenView(model: model)
        case .mouse: TouchpadView(model: model, showButtons: true)
        case .touchpad: TouchpadView(model: model, showButtons: false)
        }
    }

    private var bottomControls: some View {
        VStack(spacing: 10) {
            if showKeyboard { KeyboardBar(model: model) }

            HStack(spacing: 10) {
                if mode == .screen {
                    ActionButton(title: "Left", symbol: "cursorarrow.click") { model.send(["type": "click"]); Haptics.tap() }
                    ActionButton(title: "Right", symbol: "contextualmenu.and.cursorarrow") { model.send(["type": "rightClick"]); Haptics.tap() }
                    ActionButton(title: nil, symbol: "arrow.up") { model.send(["type": "scroll", "delta": 120]) }
                    ActionButton(title: nil, symbol: "arrow.down") { model.send(["type": "scroll", "delta": -120]) }
                }
                Spacer(minLength: 0)
                ActionButton(title: nil, symbol: showKeyboard ? "keyboard.chevron.compact.down" : "keyboard") {
                    withAnimation(.easeInOut(duration: 0.2)) { showKeyboard.toggle() }
                }
            }

            Picker("Mode", selection: $mode) {
                ForEach(ControlMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
        }
    }
}

// MARK: - Status

@MainActor
private struct StatusBar: View {
    @ObservedObject var model: AppModel

    private var color: Color {
        switch model.state {
        case .connected: return .green
        case .connecting, .pairing: return .orange
        case .disconnected: return model.isSearching ? .blue : .gray
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(model.status)
                .font(.footnote)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if model.state == .connected {
                Button("Disconnect", role: .destructive) { model.disconnect() }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Connection screen

@MainActor
private struct ConnectionView: View {
    @ObservedObject var model: AppModel
    @State private var showManual = false

    private var busy: Bool { model.state == .pairing || model.state == .connecting }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if busy {
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large)
                        Text(model.state == .pairing ? "Pairing with \(model.host)" : "Connecting to \(model.host)")
                            .font(.headline)
                        if model.state == .pairing {
                            Text("On the Windows PC run\n.\\windows\\approve.ps1\nand type YES.")
                                .font(.callout)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                } else {
                    lastPCButton
                    computersSection
                    manualSection
                }
            }
            .padding(.top, 4)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder private var lastPCButton: some View {
        let saved = model.host.trimmingCharacters(in: .whitespaces)
        if !saved.isEmpty && model.isPaired {
            Button {
                model.connect()
            } label: {
                Label("Connect to \(saved)", systemImage: "bolt.horizontal.fill")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }

    private var computersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Computers on this Wi-Fi").font(.headline)
                Spacer()
                if model.isSearching {
                    ProgressView()
                } else {
                    Button { model.startDiscovery() } label: { Label("Search", systemImage: "arrow.clockwise") }
                        .font(.subheadline)
                }
            }

            if model.discovered.isEmpty {
                Text(model.isSearching ? "Looking for PCs running RemoteOS Host…" : "No PC found yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                ForEach(model.discovered) { item in
                    Button { model.connect(to: item) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "desktopcomputer").font(.title2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).font(.body.weight(.semibold)).foregroundStyle(.primary)
                                Text("\(item.host):\(String(item.port))").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.isHostPaired(item.host) {
                                Label("Paired", systemImage: "checkmark.seal.fill")
                                    .labelStyle(.iconOnly)
                                    .foregroundStyle(.green)
                            } else {
                                Text("Pair").font(.subheadline.weight(.semibold))
                            }
                            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                        }
                        .padding(14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var manualSection: some View {
        DisclosureGroup("Enter IP manually", isExpanded: $showManual) {
            VStack(spacing: 10) {
                HStack {
                    TextField("Windows IP, e.g. 192.168.1.20", text: $model.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.numbersAndPunctuation)
                    TextField("Port", text: $model.port)
                        .keyboardType(.numberPad)
                        .frame(width: 64)
                }
                .textFieldStyle(.roundedBorder)

                Button { model.connect() } label: {
                    Text(model.isPaired ? "Connect" : "Pair device").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.host.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.top, 8)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Screen mode

@MainActor
private struct ScreenView: View {
    @ObservedObject var model: AppModel
    @State private var lastMove = Date.distantPast

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let frame = model.frame {
                    Image(uiImage: frame)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    VStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text("Waiting for the Windows screen…")
                            .font(.footnote)
                            .foregroundStyle(Color.white.opacity(0.8))
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        guard Date().timeIntervalSince(lastMove) > 0.02 else { return }
                        lastMove = Date()
                        moveCursor(to: value.location, in: geo.size, clamp: true)
                    }
                    .onEnded { value in moveCursor(to: value.location, in: geo.size, clamp: true) }
            )
            .simultaneousGesture(
                SpatialTapGesture().onEnded { value in
                    if moveCursor(to: value.location, in: geo.size, clamp: false) {
                        model.send(["type": "click"])
                        Haptics.tap()
                    }
                }
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.primary.opacity(0.12)))
    }

    /// Maps a touch point to Windows screen coordinates, accounting for the letterboxing of the fitted image.
    @discardableResult
    private func moveCursor(to point: CGPoint, in container: CGSize, clamp: Bool) -> Bool {
        guard let frame = model.frame, frame.size.width > 1, frame.size.height > 1 else { return false }
        let rect = Self.fittedRect(for: frame.size, in: container)
        guard rect.width > 0, rect.height > 0 else { return false }
        if !clamp && !rect.contains(point) { return false }
        let nx = min(max((point.x - rect.minX) / rect.width, 0), 1)
        let ny = min(max((point.y - rect.minY) / rect.height, 0), 1)
        model.send([
            "type": "moveTo",
            "x": Int(nx * (frame.size.width - 1)),
            "y": Int(ny * (frame.size.height - 1))
        ])
        return true
    }

    private static func fittedRect(for image: CGSize, in container: CGSize) -> CGRect {
        let scale = min(container.width / image.width, container.height / image.height)
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }
}

// MARK: - Mouse / touchpad mode

@MainActor
private struct TouchpadView: View {
    @ObservedObject var model: AppModel
    let showButtons: Bool

    @State private var sentX = 0
    @State private var sentY = 0
    @State private var scrollStep = 0

    private let sensitivity: CGFloat = 2

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                pad
                scrollStrip
            }
            if showButtons {
                HStack(spacing: 10) {
                    bigButton("Left click", symbol: "cursorarrow.click") { model.send(["type": "click"]) }
                    bigButton("Right click", symbol: "contextualmenu.and.cursorarrow") { model.send(["type": "rightClick"]) }
                }
                .frame(height: 56)
            }
        }
    }

    private var pad: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color(.secondarySystemGroupedBackground))
            .overlay(
                VStack(spacing: 6) {
                    Image(systemName: "hand.point.up.left").font(.largeTitle)
                    Text(showButtons ? "Drag to move the pointer" : "Drag to move • Tap to click\nLong press for right click")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary)
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        let tx = Int((value.translation.width * sensitivity).rounded())
                        let ty = Int((value.translation.height * sensitivity).rounded())
                        let dx = tx - sentX
                        let dy = ty - sentY
                        guard dx != 0 || dy != 0 else { return }
                        sentX = tx
                        sentY = ty
                        model.send(["type": "moveBy", "dx": dx, "dy": dy])
                    }
                    .onEnded { _ in sentX = 0; sentY = 0 }
            )
            .onTapGesture { model.send(["type": "click"]); Haptics.tap() }
            .onLongPressGesture(minimumDuration: 0.45) {
                if !showButtons {
                    model.send(["type": "rightClick"])
                    Haptics.tap()
                }
            }
    }

    private var scrollStrip: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color(.tertiarySystemGroupedBackground))
            .frame(width: 44)
            .overlay(
                VStack {
                    Image(systemName: "chevron.up")
                    Spacer()
                    Text("Scroll").font(.caption2).rotationEffect(.degrees(-90)).fixedSize()
                    Spacer()
                    Image(systemName: "chevron.down")
                }
                .padding(.vertical, 12)
                .foregroundStyle(.secondary)
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let step = Int((value.translation.height / 14).rounded())
                        let diff = step - scrollStep
                        guard diff != 0 else { return }
                        scrollStep = step
                        model.send(["type": "scroll", "delta": diff * 120])
                    }
                    .onEnded { _ in scrollStep = 0 }
            )
    }

    private func bigButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button { action(); Haptics.tap() } label: {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(.systemGray))
    }
}

// MARK: - Keyboard

@MainActor
private struct KeyboardBar: View {
    @ObservedObject var model: AppModel
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            TextField("Type to Windows…", text: $text)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.send)
                .focused($focused)
                .onSubmit { submit() }
            Button("Send") { submit() }
                .buttonStyle(.borderedProminent)
                .disabled(text.isEmpty)
            ActionButton(title: nil, symbol: "return") { model.sendKey("enter") }
            ActionButton(title: nil, symbol: "delete.left") { model.sendKey("backspace") }
        }
        .onAppear { focused = true }
    }

    private func submit() {
        guard !text.isEmpty else { return }
        model.sendText(text)
        text = ""
        focused = true
    }
}

@MainActor
private struct ActionButton: View {
    let title: String?
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if let title { Label(title, systemImage: symbol) } else { Image(systemName: symbol) }
            }
            .font(.subheadline.weight(.semibold))
            .frame(minWidth: 44, minHeight: 44)
            .padding(.horizontal, title == nil ? 0 : 6)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(title ?? symbol)
    }
}

// MARK: - Settings

@MainActor
private struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Windows PC") {
                    TextField("IP address", text: $model.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.numbersAndPunctuation)
                    TextField("Port", text: $model.port).keyboardType(.numberPad)
                    Button("Forget pairing for this PC", role: .destructive) { model.forgetPairing() }
                        .disabled(!model.isPaired)
                }

                Section {
                    TextField("MAC, e.g. AA:BB:CC:DD:EE:FF", text: $model.wakeMAC)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button("Wake PC") { model.wake() }
                    if !model.wakeMessage.isEmpty {
                        Text(model.wakeMessage).font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Wake-on-LAN")
                } footer: {
                    Text("Wake-on-LAN must be enabled in the PC firmware and network adapter settings.")
                }

                Section {
                    Text("Traffic is not encrypted. Use RemoteOS only on a trusted local network.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }
}

// MARK: - Networking helpers

enum LocalNetwork {
    struct Subnet {
        let ip: UInt32
        let mask: UInt32
    }

    /// IPv4 address/netmask pairs of the active Wi-Fi/Ethernet interfaces (`en*`).
    static func wifiSubnets() -> [Subnet] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(interfaces) }

        var result: [Subnet] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            // `defer` guarantees the cursor always advances, even when we `continue` below.
            defer { cursor = item.pointee.ifa_next }
            let entry = item.pointee

            guard let address = entry.ifa_addr,
                  let netmask = entry.ifa_netmask,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            guard (entry.ifa_flags & UInt32(IFF_UP)) != 0,
                  (entry.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            guard String(cString: entry.ifa_name).hasPrefix("en") else { continue }

            let ipRaw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let maskRaw = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            result.append(Subnet(ip: UInt32(bigEndian: ipRaw), mask: UInt32(bigEndian: maskRaw)))
        }
        return result
    }

    /// Addresses to probe, nearest to the iPhone's own address first.
    /// Networks larger than a /24 are limited to the /24 around the iPhone instead of being skipped.
    static func ipv4Candidates() -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        for subnet in wifiSubnets() {
            let mask: UInt32 = subnet.mask < 0xFFFF_FF00 ? 0xFFFF_FF00 : subnet.mask
            let network = subnet.ip & mask
            let broadcast = network | ~mask
            guard broadcast > network + 1 else { continue }

            var hosts = Array((network + 1)..<broadcast).filter { $0 != subnet.ip }
            hosts.sort { abs(Int64($0) - Int64(subnet.ip)) < abs(Int64($1) - Int64(subnet.ip)) }
            for value in hosts {
                let text = string(from: value)
                if seen.insert(text).inserted { ordered.append(text) }
            }
        }
        return ordered
    }

    static func broadcastAddresses() -> [String] {
        var result = ["255.255.255.255"]
        for subnet in wifiSubnets() {
            let text = string(from: (subnet.ip & subnet.mask) | ~subnet.mask)
            if !result.contains(text) { result.append(text) }
        }
        return result
    }

    private static func string(from value: UInt32) -> String {
        "\(value >> 24).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
    }
}

@MainActor
final class RemoteClient {
    private let host: String
    private let port: UInt16
    private let key: String
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var receiveTask: Task<Void, Never>?
    private var isClosed = false

    var onFrame: ((UIImage) -> Void)?
    var onClose: ((Error?) -> Void)?

    init(host: String, port: UInt16, key: String) {
        self.host = host
        self.port = port
        self.key = key
    }

    nonisolated static func pair(host: String, port: UInt16) async throws -> String {
        guard let url = URL(string: "http://\(host):\(port)/pair") else { throw RemoteError.invalidAddress }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // The host waits up to 2 minutes for the user to approve on Windows.
        request.timeoutInterval = 135

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 135
        config.timeoutIntervalForResource = 140
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RemoteError.pairingDenied }
        return try JSONDecoder().decode(PairResponse.self, from: data).key
    }

    func connect() async throws {
        guard let url = URL(string: "ws://\(host):\(port)/ws") else { throw RemoteError.invalidAddress }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "X-RemoteOS-Key")
        request.timeoutInterval = 6

        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: request)
        self.session = session
        task = socket
        socket.resume()

        // Verify the handshake really succeeded instead of reporting "Connected" immediately.
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                socket.sendPing { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
        } catch {
            close()
            if let urlError = error as? URLError, urlError.code == .badServerResponse { throw RemoteError.rejected }
            throw error
        }
        startReceiving(socket)
    }

    func send(_ payload: [String: Any]) {
        guard !isClosed,
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(text)) { _ in }
    }

    func close() {
        isClosed = true
        receiveTask?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
    }

    private func startReceiving(_ socket: URLSessionWebSocketTask) {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await socket.receive()
                    guard let self else { return }
                    if case .data(let data) = message {
                        // Decode off the main thread so the UI stays smooth.
                        let image = await Task.detached(priority: .userInitiated) {
                            UIImage(data: data)?.preparingForDisplay()
                        }.value
                        if let image, !self.isClosed { self.onFrame?(image) }
                    }
                } catch {
                    self?.handleFailure(error)
                    return
                }
            }
        }
    }

    private func handleFailure(_ error: Error) {
        guard !isClosed else { return }
        close()
        onClose?(error)
    }
}

enum WakeOnLAN {
    /// Sends a magic packet to the local broadcast addresses. Returns false for an invalid MAC.
    @discardableResult
    static func send(mac: String) -> Bool {
        let digits = mac.filter { $0.isASCII && $0.isHexDigit }
        guard digits.count == 12 else { return false }
        var bytes: [UInt8] = []
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let value = UInt8(digits[index..<next], radix: 16) else { return false }
            bytes.append(value)
            index = next
        }
        guard bytes.count == 6 else { return false }

        let packet = Data(repeating: 0xFF, count: 6) + Data((0..<16).flatMap { _ in bytes })
        for address in LocalNetwork.broadcastAddresses() {
            let connection = NWConnection(host: NWEndpoint.Host(address), port: 9, using: .udp)
            connection.start(queue: .global())
            connection.send(content: packet, completion: .contentProcessed { _ in connection.cancel() })
        }
        return true
    }
}
