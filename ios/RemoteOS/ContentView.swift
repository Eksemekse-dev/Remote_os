import SwiftUI
import Network
import UIKit
import Darwin

struct ContentView: View {
    @State private var host = UserDefaults.standard.string(forKey: "host") ?? ""
    @State private var port = UserDefaults.standard.string(forKey: "port") ?? "8765"
    @State private var pairingKey = UserDefaults.standard.string(forKey: "pairingKey") ?? ""
    @State private var status = "Searching for Windows computers…"
    @State private var mode = "Screen"
    @State private var frame: UIImage?
    @State private var client: RemoteClient?
    @State private var wakeMAC = ""
    @State private var textToSend = ""
    @State private var lastDrag = CGSize.zero
    @State private var discoveredHosts: [DiscoveredHost] = []
    @State private var isSearching = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack {
                    TextField("Windows IP", text: $host).textInputAutocapitalization(.never).keyboardType(.decimalPad)
                    TextField("Port", text: $port).keyboardType(.numberPad).frame(width: 65)
                }.textFieldStyle(.roundedBorder)

                HStack {
                    Button(pairingKey.isEmpty ? "Pair device" : "Connect") { Task { await connect() } }
                        .buttonStyle(.borderedProminent)
                    Text(status).font(.caption).lineLimit(2)
                }

                HStack {
                    Button(isSearching ? "Searching…" : "Find Windows PC") { Task { await discoverWindows() } }
                        .disabled(isSearching)
                    if !discoveredHosts.isEmpty {
                        Text("\(discoveredHosts.count) found").font(.caption).foregroundStyle(.secondary)
                    }
                }

                if !discoveredHosts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Computers on this Wi-Fi").font(.caption).foregroundStyle(.secondary)
                        ForEach(discoveredHosts) { item in
                            Button {
                                host = item.host
                                pairingKey = ""
                                UserDefaults.standard.set(item.host, forKey: "host")
                                UserDefaults.standard.removeObject(forKey: "pairingKey")
                                status = "Found \(item.name). Tap Pair device."
                            } label: {
                                HStack {
                                    Image(systemName: "desktopcomputer")
                                    VStack(alignment: .leading) {
                                        Text(item.name).foregroundStyle(.primary)
                                        Text(item.host + ":" + String(item.port)).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if host == item.host { Image(systemName: "checkmark.circle.fill") }
                                }
                            }.buttonStyle(.plain)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }

                Picker("Mode", selection: $mode) {
                    Text("Screen").tag("Screen")
                    Text("Mouse").tag("Mouse")
                    Text("Touchpad").tag("Touchpad")
                }.pickerStyle(.segmented)

                if mode == "Screen" {
                    GeometryReader { geo in
                        ZStack {
                            Color.black
                            if let frame { Image(uiImage: frame).resizable().scaledToFit() }
                            else { Text("Waiting for Windows screen…").foregroundStyle(.white) }
                        }
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                            let size = frame?.size ?? geo.size
                            let x = Int(value.location.x / max(geo.size.width, 1) * size.width)
                            let y = Int(value.location.y / max(geo.size.height, 1) * size.height)
                            send(["type":"moveTo", "x":x, "y":y])
                            send(["type":"click"])
                        })
                    }
                } else {
                    RoundedRectangle(cornerRadius: 18).fill(.gray.opacity(0.15))
                        .overlay(Text(mode == "Mouse" ? "Drag to move • Tap to click • Long press for right click" : "Touchpad • Drag to move • Tap to click"))
                        .gesture(DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                let dx = Int(value.translation.width - lastDrag.width)
                                let dy = Int(value.translation.height - lastDrag.height)
                                lastDrag = value.translation
                                send(["type":"moveBy", "dx":dx * 2, "dy":dy * 2])
                            }
                            .onEnded { _ in lastDrag = .zero })
                        .onTapGesture { send(["type":"click"]) }
                        .onLongPressGesture { send(["type":"rightClick"]) }
                        .frame(minHeight: 240)
                    HStack {
                        Button("Scroll up") { send(["type":"scroll", "delta":120]) }
                        Button("Scroll down") { send(["type":"scroll", "delta":-120]) }
                    }
                }

                HStack {
                    TextField("Type text to Windows", text: $textToSend).textFieldStyle(.roundedBorder)
                    Button("Send") { send(["type":"text", "value":textToSend]); textToSend = "" }
                }
                HStack {
                    TextField("PC MAC for Wake-on-LAN", text: $wakeMAC).textInputAutocapitalization(.never).textFieldStyle(.roundedBorder)
                    Button("Wake") { WakeOnLAN.send(mac: wakeMAC) }
                }
            }.padding().navigationTitle("RemoteOS")
                .task { await discoverWindows() }
        }
    }

    private func discoverWindows() async {
        guard !isSearching else { return }
        isSearching = true
        status = "Searching on the current Wi-Fi…"
        defer { isSearching = false }

        let addresses = LocalNetwork.ipv4AddressesInCurrentSubnet()
        guard !addresses.isEmpty else {
            status = "Could not detect the Wi-Fi subnet. Enter the Windows IP manually."
            return
        }

        var found: [DiscoveredHost] = []
        for start in stride(from: 0, to: addresses.count, by: 32) {
            let batch = Array(addresses[start..<min(start + 32, addresses.count)])
            let results = await withTaskGroup(of: DiscoveredHost?.self, returning: [DiscoveredHost].self) { group in
                for address in batch {
                    group.addTask { await Self.probe(address: address, port: UInt16(port) ?? 8765) }
                }
                var matches: [DiscoveredHost] = []
                for await result in group {
                    if let result { matches.append(result) }
                }
                return matches
            }
            found.append(contentsOf: results)
        }

        discoveredHosts = found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if let first = discoveredHosts.first, discoveredHosts.count == 1 {
            host = first.host
            UserDefaults.standard.set(first.host, forKey: "host")
            status = "Found \(first.name). Tap Pair device."
        } else if discoveredHosts.isEmpty {
            status = "No RemoteOS PC found. Check same Wi-Fi and Windows firewall."
        } else {
            status = "Found \(discoveredHosts.count) PCs. Select the right one."
        }
    }

    private static func probe(address: String, port: UInt16) async -> DiscoveredHost? {
        guard let url = URL(string: "http://\(address):\(port)/discover") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 2.5
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            let result = try JSONDecoder().decode(DiscoveryResponse.self, from: data)
            guard result.service == "RemoteOS", result.status == "ready" else { return nil }
            return DiscoveredHost(host: address, name: result.host, port: result.port)
        } catch { return nil }
    }

    private func connect() async {
        guard let p = UInt16(port), !host.isEmpty else { status = "Select a PC or enter its IP"; return }
        UserDefaults.standard.set(host, forKey: "host")
        UserDefaults.standard.set(port, forKey: "port")
        do {
            if pairingKey.isEmpty {
                status = "Requesting Windows approval…"
                pairingKey = try await RemoteClient.pair(host: host, port: p)
                UserDefaults.standard.set(pairingKey, forKey: "pairingKey")
            }
            let c = RemoteClient(host: host, port: p, key: pairingKey) { image in frame = image }
            client = c
            try await c.connect()
            status = "Connected"
        } catch { status = error.localizedDescription }
    }
    private func send(_ payload: [String: Any]) { client?.send(payload) }
}

private struct DiscoveryResponse: Decodable {
    let service: String
    let status: String
    let host: String
    let port: UInt16
}
private struct DiscoveredHost: Identifiable {
    let host: String
    let name: String
    let port: UInt16
    var id: String { host }
}

private enum LocalNetwork {
    static func ipv4AddressesInCurrentSubnet() -> [String] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(interfaces) }

        var candidates = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            let interface = item.pointee
            if let address = interface.ifa_addr,
               let netmask = interface.ifa_netmask,
               address.pointee.sa_family == UInt8(AF_INET),
               netmask.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                // Wi-Fi on iPhone is normally en0. Ignore loopback and point-to-point links.
                if name.hasPrefix("en"), (interface.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 {
                    let ipSocket = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    let maskSocket = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    let ip = ntohl(ipSocket.sin_addr.s_addr)
                    let mask = ntohl(maskSocket.sin_addr.s_addr)
                    let network = ip & mask
                    let broadcast = network | ~mask
                    guard broadcast > network + 1 else { continue }
                    let hostCount = broadcast - network - 1
                    // Avoid an unexpectedly huge scan on unusual networks.
                    guard hostCount <= 1022 else { continue }
                    for host in (network + 1)..<broadcast where host != ip {
                        let value = in_addr(s_addr: htonl(host))
                        if let cString = inet_ntop(AF_INET, [UInt8](repeating: 0, count: 16), nil, 0) {
                            _ = cString
                        }
                        var addressBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        var mutableValue = value
                        if inet_ntop(AF_INET, &mutableValue, &addressBuffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                            candidates.insert(String(cString: addressBuffer))
                        }
                    }
                }
            }
            cursor = interface.ifa_next
        }
        return candidates.sorted()
    }
}

@MainActor final class RemoteClient: ObservableObject {
    private let host: String, port: UInt16, key: String
    private var task: URLSessionWebSocketTask?
    private let onFrame: (UIImage) -> Void

    init(host: String, port: UInt16, key: String, onFrame: @escaping (UIImage) -> Void) {
        self.host = host; self.port = port; self.key = key; self.onFrame = onFrame
    }

    static func pair(host: String, port: UInt16) async throws -> String {
        var request = URLRequest(url: URL(string: "http://\(host):\(port)/pair")!)
        request.httpMethod = "POST"
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "RemoteOS", code: 1, userInfo: [NSLocalizedDescriptionKey: "Pairing denied or timed out. Approve the request on Windows."])
        }
        let result = try JSONDecoder().decode(PairResponse.self, from: data)
        return result.key
    }

    func connect() async throws {
        var request = URLRequest(url: URL(string: "ws://\(host):\(port)/ws")!)
        request.setValue(key, forHTTPHeaderField: "X-RemoteOS-Key")
        let session = URLSession(configuration: .default)
        task = session.webSocketTask(with: request)
        task?.resume()
        receive()
    }

    func send(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(text)) { _ in }
    }

    private func receive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            if case .success(.data(let data)) = result, let image = UIImage(data: data) {
                DispatchQueue.main.async { self.onFrame(image) }
            }
            self.receive()
        }
    }
}
private struct PairResponse: Decodable { let key: String }

enum WakeOnLAN {
    static func send(mac: String) {
        let bytes = mac.split(whereSeparator: { $0 == ":" || $0 == "-" }).compactMap { UInt8($0, radix: 16) }
        guard bytes.count == 6 else { return }
        let packet = Data(repeating: 0xFF, count: 6) + Data((0..<16).flatMap { _ in bytes })
        let connection = NWConnection(host: "255.255.255.255", port: 9, using: .udp)
        connection.start(queue: .global())
        connection.send(content: packet, completion: .contentProcessed { _ in connection.cancel() })
    }
}
