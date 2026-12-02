import Foundation
import LiveKitWebRTC

/// Manages JVB Colibri control messages (`ReceiverVideoConstraints`, `DominantSpeakerEndpointChangeEvent`,
/// `EndpointMessage`) over Colibri WebSocket and/or the WebRTC SCTP `colibri` DataChannel.
@MainActor final class JitsiColibriChannel: NSObject, LKRTCDataChannelDelegate {
    var onDominantSpeaker: ((String?) -> Void)?
    var onEndpointMessage: ((String, [String: Any]) -> Void)?

    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var readerTask: Task<Void, Never>?
    private var dataChannel: LKRTCDataChannel?
    private var closed = false
    private var lastConstraintsPayload: Data?

    func connectWebSocket(url: URL, session: URLSession) {
        guard !closed else { return }
        self.session = session
        let request = URLRequest(url: url, timeoutInterval: 15)
        let ws = session.webSocketTask(with: request)
        ws.maximumMessageSize = 2_000_000
        self.socket = ws
        ws.resume()
        readerTask = Task { [weak self] in
            guard let self else { return }
            while !self.closed && !Task.isCancelled {
                do {
                    let message = try await ws.receive()
                    let data: Data
                    switch message {
                    case .string(let s): data = Data(s.utf8)
                    case .data(let d): data = d
                    @unknown default: continue
                    }
                    self.handleMessage(data)
                } catch {
                    return
                }
            }
        }
        if let lastConstraintsPayload {
            sendRawData(lastConstraintsPayload)
        }
    }

    func attachDataChannel(_ channel: LKRTCDataChannel) {
        guard !closed else { return }
        dataChannel = channel
        channel.delegate = self
        if channel.readyState == .open, let lastConstraintsPayload {
            sendRawData(lastConstraintsPayload)
        }
    }

    func sendVideoConstraints(visibleIDs: Set<String>?, focusedID: String?, cameras: Bool) {
        var payload: [String: Any] = ["colibriClass": "ReceiverVideoConstraints"]
        if !cameras || visibleIDs?.isEmpty == true {
            payload["defaultConstraints"] = ["maxHeight": 0]
            payload["lastN"] = 0
        } else {
            payload["defaultConstraints"] = ["maxHeight": 360]
            var constraints: [String: Any] = [:]
            if let focusedID, !focusedID.isEmpty {
                payload["onStageEndpoints"] = [focusedID]
                constraints[focusedID] = ["maxHeight": 1080]
            } else {
                payload["onStageEndpoints"] = []
            }
            if let visibleIDs {
                for id in visibleIDs where id != focusedID {
                    constraints[id] = ["maxHeight": 360]
                }
                payload["lastN"] = max(1, visibleIDs.count)
            } else {
                payload["lastN"] = -1
            }
            if !constraints.isEmpty {
                payload["constraints"] = constraints
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        lastConstraintsPayload = data
        sendRawData(data)
    }

    func sendEndpointMessage(to recipient: String = "", body: [String: Any]) {
        let envelope: [String: Any] = [
            "colibriClass": "EndpointMessage",
            "to": recipient,
            "msgPayload": body
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope) else { return }
        sendRawData(data)
    }

    func close() {
        closed = true
        onDominantSpeaker = nil
        onEndpointMessage = nil
        readerTask?.cancel(); readerTask = nil
        socket?.cancel(with: .normalClosure, reason: nil); socket = nil
        dataChannel?.delegate = nil
        dataChannel?.close()
        dataChannel = nil
        lastConstraintsPayload = nil
        session = nil
    }

    private func sendRawData(_ data: Data) {
        if let channel = dataChannel, channel.readyState == .open {
            channel.sendData(LKRTCDataBuffer(data: data, isBinary: false))
        }
        if let socket, socket.state == .running, let text = String(data: data, encoding: .utf8) {
            Task { try? await socket.send(.string(text)) }
        }
    }

    private func handleMessage(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cls = json["colibriClass"] as? String else {
            return
        }
        switch cls {
        case "DominantSpeakerEndpointChangeEvent":
            let speaker = json["dominantSpeakerEndpoint"] as? String
            onDominantSpeaker?(speaker?.isEmpty == true ? nil : speaker)
        case "EndpointMessage":
            let from = json["from"] as? String ?? ""
            if let payload = json["msgPayload"] as? [String: Any] {
                onEndpointMessage?(from, payload)
            }
        default:
            break
        }
    }

    nonisolated func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {
        let state = dataChannel.readyState
        Task { @MainActor [weak self] in
            guard let self, !self.closed, state == .open, let data = self.lastConstraintsPayload else { return }
            self.sendRawData(data)
        }
    }

    nonisolated func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
        let data = buffer.data
        Task { @MainActor [weak self] in
            self?.handleMessage(data)
        }
    }
}
