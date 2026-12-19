import SwiftUI
import Network
import UIKit

struct ContentView: View {
    @State private var host = "192.168.1.10"
    @State private var port = "8765"
    @State private var pairingKey = UserDefaults.standard.string(forKey: "pairingKey") ?? ""
    @State private var status = "Not connected"
    @State private var mode = "Screen"
    @State private var frame: UIImage?
    @State private var client: RemoteClient?
    @State private var wakeMAC = ""
    @State private var textToSend = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack {
                    TextField("Windows IP", text: $host).textInputAutocapitalization(.never).keyboardType(.decimalPad)
                    TextField("Port", text: $port).keyboardType(.numberPad).frame(width: 65)
                }.textFieldStyle(.roundedBorder)
                HStack {
                    Button("Pair / Connect") { Task { await connect() } }.buttonStyle(.borderedProminent)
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
                        }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onEnded { v in
                            send(["type":"move", "x":Int(v.location.x), "y":Int(v.location.y)])
                            send(["type":"click"])
                        })
                    }
                } else {
                    RoundedRectangle(cornerRadius: 18).fill(.gray.opacity(0.15))
                        .overlay(Text(mode == "Mouse" ? "Tap to click • Drag to move" : "Touchpad • Drag to move • Two-finger scroll"))
                        .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                            send(["type":"move", "x":Int(v.translation.width), "y":Int(v.translation.height)])
                        }.onEnded { _ in })
                        .onTapGesture { send(["type":"click"]) }
                        .frame(minHeight: 240)
                }
                HStack {
                    TextField("Type text to Windows", text: $textToSend)
                        .textFieldStyle(.roundedBorder)
                    Button("Send") { send(["type":"text", "value":textToSend]); textToSend = "" }
                }
                HStack {
                    TextField("PC MAC for Wake-on-LAN", text: $wakeMAC).textInputAutocapitalization(.never).textFieldStyle(.roundedBorder)
                    Button("Wake") { WakeOnLAN.send(mac: wakeMAC) }
                }
            }.padding()
            .navigationTitle("RemoteOS")
        }
    }

    private func connect() async {
        guard let p = UInt16(port) else { status = "Invalid port"; return }
        if pairingKey.isEmpty {
            status = "Pairing is not yet available: approve pairing on Windows host."
            return
        }
        let c = RemoteClient(host: host, port: p, key: pairingKey) { image in frame = image }
        client = c
        do { try await c.connect(); status = "Connected" } catch { status = error.localizedDescription }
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
    func connect() async throws {
        var request = URLRequest(url: URL(string: "ws://\(host):\(port)/ws")!)
        request.setValue(key, forHTTPHeaderField: "X-RemoteOS-Key")
        let session = URLSession(configuration: .default)
        task = session.webSocketTask(with: request)
        task?.resume()
        receive()
    }
    func send(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload), let text = String(data: data, encoding: .utf8) else { return }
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
