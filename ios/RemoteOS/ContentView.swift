import SwiftUI
import Network
import UIKit

struct ContentView: View {
    @State private var host = UserDefaults.standard.string(forKey: "host") ?? "192.168.1.10"
    @State private var port = UserDefaults.standard.string(forKey: "port") ?? "8765"
    @State private var pairingKey = UserDefaults.standard.string(forKey: "pairingKey") ?? ""
    @State private var status = "Not connected"
    @State private var mode = "Screen"
    @State private var frame: UIImage?
    @State private var client: RemoteClient?
    @State private var wakeMAC = ""
    @State private var textToSend = ""
    @State private var lastDrag = CGSize.zero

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
        }
    }

    private func connect() async {
        guard let p = UInt16(port), !host.isEmpty else { status = "Enter a valid host and port"; return }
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
