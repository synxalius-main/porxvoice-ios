// ProxVoice for iOS — proximity voice chat for Minecraft Bedrock.
// Talks to the same ProxVoice server (Cloudflare) as the web page, so app users and web users hear each other.
// Unlike the web page, this app keeps the mic and speaker running when you switch to Minecraft.
// Rooms work like the web page: https://…/r/<room>/  (no room = the main room).

import SwiftUI
import AVFoundation
import UIKit
import WebRTC

// MARK: - App

@main
struct ProxVoiceApp: App {
    @StateObject private var voice = VoiceClient()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(voice)
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - Data

struct PeerInfo: Identifiable {
    let id: String
    var name: String
    var dist: Double
    var muted: Bool
    var connected: Bool
}

struct Pos {
    var name: String
    var x: Double, y: Double, z: Double
    var dim: String
}

private func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? Double(v as? String ?? "") ?? 0 }

// MARK: - One WebRTC connection to another player

final class Peer: NSObject, RTCPeerConnectionDelegate {
    let id: String
    var name: String
    weak var client: VoiceClient?
    var pc: RTCPeerConnection?
    var sender: RTCRtpSender?
    var remoteTrack: RTCAudioTrack?
    var dist = Double.infinity
    var sending = true
    var muted = false
    var connected = false
    var remoteSet = false
    var pendingIce: [RTCIceCandidate] = []

    init(id: String, name: String, client: VoiceClient) {
        self.id = id
        self.name = name
        self.client = client
    }

    private func gotTrack(_ track: RTCAudioTrack) {
        DispatchQueue.main.async {
            self.remoteTrack = track
            self.client?.updateAudio()
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        if let t = stream.audioTracks.first { gotTrack(t) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        if let t = rtpReceiver.track as? RTCAudioTrack { gotTrack(t) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async {
            self.connected = (newState == .connected || newState == .completed)
            if newState == .failed { self.client?.restartPeer(self.id) }
            self.client?.refreshPeers()
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        DispatchQueue.main.async { self.client?.sendIce(to: self.id, candidate) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

// MARK: - Voice client (server socket + WebRTC + audio)

final class VoiceClient: NSObject, ObservableObject {
    enum Phase { case start, connecting, code, inVoice }

    @Published var phase: Phase = .start
    @Published var serverURL: String = UserDefaults.standard.string(forKey: "server") ?? "https://proxvoice.maythawin-sae.workers.dev"
    @Published var code = ""
    @Published var minecraftOnline = false
    @Published var error = ""
    @Published var myName = ""
    @Published var gameOK = false
    @Published var gameText = "กำลังรอข้อมูลจากเกม"
    @Published var peers: [PeerInfo] = []
    @Published var muted = false { didSet { applyMic() } }
    // "ปิดหู": hear nobody (like the web page's deafen button)
    @Published var deaf = false { didSet { updateAudio() } }
    // room: "" = main room, otherwise /r/<room>/ on the server (same rooms as the web page and Android app)
    @Published var room: String = UserDefaults.standard.string(forKey: "room") ?? ""
    @Published var recentRooms: [String] = UserDefaults.standard.stringArray(forKey: "recentRooms") ?? []
    @Published var connectedRoom = ""
    @Published var volume: Double = (UserDefaults.standard.object(forKey: "vol") as? Double) ?? 1.0 {
        didSet { UserDefaults.standard.set(volume, forKey: "vol"); updateAudio() }
    }

    private var session = URLSession(configuration: .default)
    private var ws: URLSessionWebSocketTask?
    private var socketID = 0
    private var pingTimer: Timer?

    private let factory: RTCPeerConnectionFactory
    private var localTrack: RTCAudioTrack?
    private var conns: [String: Peer] = [:]
    private var me = ""
    private var range = 24.0
    private var fadeStart = 4.0
    private var iceServers: [RTCIceServer] = [RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302"])]
    private var positions: [String: Pos] = [:]
    private var inGame = false

    // Keeps the app awake in the background while nobody else is connected yet
    // (WebRTC only records once there is another player to talk to).
    private let keepAlive = AVAudioEngine()
    private var keepAliveOn = false
    private var audioActive = false

    override init() {
        _ = RTCInitializeSSL()
        // Mix with other apps so Minecraft keeps its own sound
        let cfg = RTCAudioSessionConfiguration.webRTC()
        cfg.category = AVAudioSession.Category.playAndRecord.rawValue
        cfg.mode = AVAudioSession.Mode.voiceChat.rawValue
        cfg.categoryOptions = [.mixWithOthers, .allowBluetooth, .defaultToSpeaker]
        RTCAudioSessionConfiguration.setWebRTC(cfg)
        factory = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(audioInterrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
    }

    // MARK: audio session

    private func startAudio() {
        guard !audioActive else { return }
        let rtc = RTCAudioSession.sharedInstance()
        rtc.lockForConfiguration()
        do {
            try rtc.setConfiguration(RTCAudioSessionConfiguration.webRTC(), active: true)
            audioActive = true
        } catch {
            self.error = "เปิดเสียงไม่ได้: \(error.localizedDescription)"
        }
        rtc.unlockForConfiguration()
        startKeepAlive()
    }

    private func stopAudio() {
        stopKeepAlive()
        guard audioActive else { return }
        let rtc = RTCAudioSession.sharedInstance()
        rtc.lockForConfiguration()
        try? rtc.setActive(false)
        rtc.unlockForConfiguration()
        audioActive = false
    }

    private func startKeepAlive() {
        guard !keepAliveOn, conns.isEmpty else { return }
        let input = keepAlive.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { return }
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { _, _ in }
        do {
            try keepAlive.start()
            keepAliveOn = true
        } catch {
            input.removeTap(onBus: 0)
        }
    }

    private func stopKeepAlive() {
        guard keepAliveOn else { return }
        keepAlive.inputNode.removeTap(onBus: 0)
        keepAlive.stop()
        keepAliveOn = false
    }

    @objc private func audioInterrupted(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
        DispatchQueue.main.async {
            guard self.phase != .start else { return }
            try? AVAudioSession.sharedInstance().setActive(true)
            if self.keepAliveOn { try? self.keepAlive.start() }
        }
    }

    // MARK: rooms

    static func isRoomName(_ r: String) -> Bool {
        r.range(of: "^[a-z0-9][a-z0-9-]{1,31}$", options: .regularExpression) != nil
    }

    /// Accepts a room name or a pasted room link (https://server/r/<room>/). Returns false if it is not valid.
    @discardableResult
    func applyRoomInput() -> Bool {
        var r = room.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let m = r.range(of: "/r/[a-z0-9][a-z0-9-]{1,31}", options: .regularExpression) {
            // a link: take the server from it too
            if r.hasPrefix("http"), let u = URL(string: r), let host = u.host {
                serverURL = (u.scheme ?? "https") + "://" + host + (u.port.map { ":\($0)" } ?? "")
            }
            r = String(r[m].dropFirst(3))
        }
        if r.isEmpty || r == "main" { room = ""; return true }
        guard VoiceClient.isRoomName(r) else {
            error = "ชื่อห้องใช้ได้แค่ a-z 0-9 และ - ยาว 2–32 ตัว"
            return false
        }
        room = r
        return true
    }

    func pickRoom(_ r: String) {
        room = r
        error = ""
    }

    private func rememberRoom(_ r: String) {
        UserDefaults.standard.set(r, forKey: "room")
        guard !r.isEmpty else { return }
        recentRooms = [r] + recentRooms.filter { $0 != r }
        if recentRooms.count > 6 { recentRooms = Array(recentRooms.prefix(6)) }
        UserDefaults.standard.set(recentRooms, forKey: "recentRooms")
    }

    func forgetRoom(_ r: String) {
        recentRooms.removeAll { $0 == r }
        UserDefaults.standard.set(recentRooms, forKey: "recentRooms")
    }

    private var httpBase: String {
        var base = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if !base.hasPrefix("http") && !base.hasPrefix("ws") { base = "https://" + base }
        return base
    }

    /// Link to give friends (opens the web page of this room; the apps can paste it too)
    var roomLink: String {
        httpBase + (connectedRoom.isEmpty ? "/" : "/r/\(connectedRoom)/")
    }

    var roomTitle: String { connectedRoom.isEmpty ? "ห้องหลัก" : "ห้อง \(connectedRoom)" }

    // MARK: server socket

    func requestCode() { connect(first: ["type": "request-code"]) }

    func joinWithCode(_ c: String) {
        let c = c.trimmingCharacters(in: .whitespaces)
        guard !c.isEmpty else { return }
        connect(first: ["type": "join", "code": c])
    }

    private func connect(first: [String: Any]) {
        error = ""
        guard applyRoomInput() else { return }
        AVAudioSession.sharedInstance().requestRecordPermission { ok in
            DispatchQueue.main.async {
                guard ok else {
                    self.error = "ต้องอนุญาตไมค์ก่อน: ตั้งค่า > ProxVoice > ไมโครโฟน"
                    return
                }
                self.openSocket(first: first)
            }
        }
    }

    private func openSocket(first: [String: Any]) {
        UserDefaults.standard.set(serverURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "server")
        var base = httpBase
        if base.hasPrefix("https://") { base = "wss://" + base.dropFirst(8) }
        else if base.hasPrefix("http://") { base = "ws://" + base.dropFirst(7) }
        let roomNow = room
        guard let url = URL(string: base + (roomNow.isEmpty ? "" : "/r/\(roomNow)") + "/ws") else {
            error = "ที่อยู่เซิร์ฟเวอร์ไม่ถูกต้อง"
            return
        }
        closeSocket()
        startAudio()
        connectedRoom = roomNow
        rememberRoom(roomNow)
        phase = .connecting
        socketID += 1
        let task = session.webSocketTask(with: url)
        ws = task
        task.resume()
        listen(task, socketID)
        send(first)
        pingTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            self?.ws?.sendPing { _ in }
        }
    }

    private func closeSocket() {
        pingTimer?.invalidate()
        pingTimer = nil
        socketID += 1
        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil
    }

    private func listen(_ task: URLSessionWebSocketTask, _ sid: Int) {
        task.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, sid == self.socketID else { return }
                switch result {
                case .failure(let e):
                    self.dropped("หลุดจากเซิร์ฟเวอร์ (\(e.localizedDescription))")
                case .success(let message):
                    var text: String?
                    switch message {
                    case .string(let s): text = s
                    case .data(let d): text = String(data: d, encoding: .utf8)
                    @unknown default: break
                    }
                    if let t = text, let d = t.data(using: .utf8),
                       let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                        self.onServer(obj)
                    }
                    self.listen(task, sid)
                }
            }
        }
    }

    private func send(_ obj: [String: Any]) {
        guard let ws = ws,
              let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8) else { return }
        ws.send(.string(s)) { _ in }
    }

    private func dropped(_ why: String) {
        let wasIn = phase == .inVoice || phase == .code || phase == .connecting
        leave()
        if wasIn { error = why + " — กดขอรหัสใหม่แล้วเชื่อมอีกครั้ง" }
    }

    func leave() {
        closeSocket()
        for id in Array(conns.keys) { dropPeer(id, restartKeepAlive: false) }
        localTrack = nil
        stopAudio()
        positions = [:]
        peers = []
        code = ""
        myName = ""
        phase = .start
    }

    // MARK: messages from the server

    private func onServer(_ m: [String: Any]) {
        let type = m["type"] as? String ?? ""
        switch type {
        case "error":
            error = m["error"] as? String ?? "เกิดข้อผิดพลาด"
            if phase == .connecting { phase = .start; closeSocket(); stopAudio() }
        case "code":
            code = (m["code"] as? String ?? "").uppercased()
            minecraftOnline = m["minecraftOnline"] as? Bool ?? false
            phase = .code
        case "welcome":
            me = m["id"] as? String ?? ""
            myName = m["name"] as? String ?? "?"
            range = num(m["range"]) > 0 ? num(m["range"]) : 24
            fadeStart = num(m["fadeStart"])
            if let list = m["iceServers"] as? [[String: Any]] {
                let servers: [RTCIceServer] = list.compactMap { s in
                    let urls = (s["urls"] as? [String]) ?? ((s["urls"] as? String).map { [$0] } ?? [])
                    guard !urls.isEmpty else { return nil }
                    return RTCIceServer(urlStrings: urls, username: s["username"] as? String, credential: s["credential"] as? String)
                }
                if !servers.isEmpty { iceServers = servers }
            }
            if localTrack == nil {
                let src = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
                localTrack = factory.audioTrack(with: src, trackId: "mic0")
            }
            applyMic()
            phase = .inVoice
            error = ""
            for p in m["peers"] as? [[String: Any]] ?? [] {
                if let id = p["id"] as? String { addPeer(id, name: p["name"] as? String ?? "?") }
            }
            refreshPeers()
        case "peer-joined":
            if let id = m["id"] as? String { addPeer(id, name: m["name"] as? String ?? "?") }
        case "peer-left":
            if let id = m["id"] as? String { dropPeer(id) }
        case "peer-state":
            if let id = m["id"] as? String, let p = conns[id] {
                p.muted = m["muted"] as? Bool ?? false
                refreshPeers()
            }
        case "signal":
            if let from = m["from"] as? String, let data = m["data"] as? [String: Any] { onSignal(from, data) }
        case "pos":
            inGame = m["inGame"] as? Bool ?? false
            let gameOnline = m["gameOnline"] as? Bool ?? false
            gameOK = gameOnline && inGame
            gameText = !gameOnline ? "เกมไม่ได้ส่งข้อมูล (เช็ก /connect)" : (inGame ? "อยู่ในเกม — คุยได้" : "ยังไม่ได้อยู่ในเกม")
            var next: [String: Pos] = [:]
            for p in m["players"] as? [[String: Any]] ?? [] {
                guard let id = p["id"] as? String else { continue }
                next[id] = Pos(name: p["name"] as? String ?? "?", x: num(p["x"]), y: num(p["y"]), z: num(p["z"]), dim: p["dim"] as? String ?? "")
                if let peer = conns[id], let n = p["name"] as? String { peer.name = n }
            }
            positions = next
            updateAudio()
            refreshPeers()
        default:
            break
        }
    }

    // MARK: WebRTC

    private func addPeer(_ id: String, name: String) {
        guard id != me, conns[id] == nil, let track = localTrack else { return }
        if conns.isEmpty { stopKeepAlive() } // WebRTC takes over the mic from here
        let peer = Peer(id: id, name: name, client: self)
        let config = RTCConfiguration()
        config.iceServers = iceServers
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        let cons = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: ["DtlsSrtpKeyAgreement": "true"])
        let made: RTCPeerConnection? = factory.peerConnection(with: config, constraints: cons, delegate: peer)
        guard let pc = made else { return }
        peer.pc = pc
        peer.sender = pc.add(track, streamIds: ["mic"])
        conns[id] = peer
        // the player with the "smaller" id starts the call (same rule as the web page)
        if me < id { makeOffer(peer) }
        refreshPeers()
    }

    private var sdpConstraints: RTCMediaConstraints {
        RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": "false"], optionalConstraints: nil)
    }

    private func makeOffer(_ peer: Peer) {
        guard let pc = peer.pc else { return }
        pc.offer(for: sdpConstraints) { [weak self] sdp, _ in
            guard let sdp = sdp else { return }
            pc.setLocalDescription(sdp) { _ in
                DispatchQueue.main.async { self?.sendSDP(to: peer.id, sdp) }
            }
        }
    }

    private func sendSDP(to id: String, _ sdp: RTCSessionDescription) {
        send(["type": "signal", "to": id, "data": ["sdp": ["type": RTCSessionDescription.string(for: sdp.type), "sdp": sdp.sdp]]])
    }

    func sendIce(to id: String, _ c: RTCIceCandidate) {
        var ice: [String: Any] = ["candidate": c.sdp, "sdpMLineIndex": Int(c.sdpMLineIndex)]
        if let mid = c.sdpMid { ice["sdpMid"] = mid }
        send(["type": "signal", "to": id, "data": ["ice": ice]])
    }

    private func onSignal(_ from: String, _ data: [String: Any]) {
        if conns[from] == nil { addPeer(from, name: positions[from]?.name ?? "?") }
        guard let peer = conns[from], let pc = peer.pc else { return }
        if let sdp = data["sdp"] as? [String: Any], let t = sdp["type"] as? String, let s = sdp["sdp"] as? String {
            let desc = RTCSessionDescription(type: RTCSessionDescription.type(for: t), sdp: s)
            pc.setRemoteDescription(desc) { [weak self] err in
                DispatchQueue.main.async {
                    guard err == nil else { return }
                    peer.remoteSet = true
                    for c in peer.pendingIce { pc.add(c) { _ in } }
                    peer.pendingIce = []
                    guard t == "offer", let self = self else { return }
                    pc.answer(for: self.sdpConstraints) { ans, _ in
                        guard let ans = ans else { return }
                        pc.setLocalDescription(ans) { _ in
                            DispatchQueue.main.async { self.sendSDP(to: from, ans) }
                        }
                    }
                }
            }
        } else if let ice = data["ice"] as? [String: Any], let c = ice["candidate"] as? String, !c.isEmpty {
            let cand = RTCIceCandidate(sdp: c, sdpMLineIndex: Int32(num(ice["sdpMLineIndex"])), sdpMid: ice["sdpMid"] as? String)
            if peer.remoteSet { pc.add(cand) { _ in } } else { peer.pendingIce.append(cand) }
        }
    }

    func restartPeer(_ id: String) {
        guard let p = conns[id] else { return }
        let name = p.name
        dropPeer(id, restartKeepAlive: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, self.phase == .inVoice else { return }
            self.addPeer(id, name: name)
            if self.conns.isEmpty { self.startKeepAlive() }
        }
    }

    private func dropPeer(_ id: String, restartKeepAlive: Bool = true) {
        guard let p = conns.removeValue(forKey: id) else { return }
        p.pc?.close()
        p.pc = nil
        if restartKeepAlive && conns.isEmpty && phase == .inVoice { startKeepAlive() }
        refreshPeers()
    }

    // MARK: distance → volume

    func updateAudio() {
        let mine = positions[me]
        for peer in conns.values {
            var gain = 0.0
            if let a = mine, let b = positions[peer.id], a.dim == b.dim, inGame {
                let d = ((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y) + (b.z - a.z) * (b.z - a.z)).squareRoot()
                peer.dist = d
                gain = d <= fadeStart ? 1 : max(0, 1 - (d - fadeStart) / max(1, range - fadeStart))
                gain = gain * gain // smoother falloff
            } else {
                peer.dist = .infinity
            }
            peer.remoteTrack?.source.volume = deaf ? 0 : gain * volume
            // stop uploading my voice to players who are far away (saves mobile data)
            let shouldSend = peer.dist <= range + 8
            if shouldSend != peer.sending, let sender = peer.sender {
                peer.sending = shouldSend
                sender.track = shouldSend ? localTrack : nil
            }
        }
    }

    private func applyMic() {
        localTrack?.isEnabled = !muted
        if phase == .inVoice { send(["type": "state", "muted": muted]) }
    }

    func refreshPeers() {
        peers = conns.values
            .map { PeerInfo(id: $0.id, name: $0.name, dist: $0.dist, muted: $0.muted, connected: $0.connected) }
            .sorted { $0.dist < $1.dist }
    }

    var rangeText: String { "\(Int(range))" }
}

// MARK: - Screens

private let purple = Color(red: 0.62, green: 0.45, blue: 1.0)
private let card = Color(red: 0.12, green: 0.10, blue: 0.18)
private let bg = Color(red: 0.06, green: 0.05, blue: 0.10)

struct ContentView: View {
    @EnvironmentObject var v: VoiceClient
    @State private var bdsCode = ""
    @State private var showServer = false
    @State private var copied = false

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 16) {
                    HStack {
                        Image(systemName: "waveform.circle.fill").font(.system(size: 30)).foregroundColor(purple)
                        VStack(alignment: .leading, spacing: 0) {
                            Text("ProxVoice").font(.system(size: 26, weight: .bold))
                            if v.phase != .start {
                                Text(v.roomTitle).font(.caption).foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(.top, 8)

                    if !v.error.isEmpty {
                        Text(v.error)
                            .font(.subheadline)
                            .foregroundColor(Color(red: 1, green: 0.5, blue: 0.55))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color.red.opacity(0.12))
                            .cornerRadius(12)
                    }

                    switch v.phase {
                    case .start: startView
                    case .connecting: Box { HStack { ProgressView(); Text("กำลังเชื่อมต่อ…").padding(.leading, 8) } }
                    case .code: codeView
                    case .inVoice: voiceView
                    }
                }
                .padding(16)
            }
        }
    }

    private var startView: some View {
        VStack(spacing: 16) {
            Box {
                VStack(alignment: .leading, spacing: 10) {
                    Text("ห้อง").font(.headline)
                    Text("ใส่ชื่อห้องที่แอดมินให้มา หรือวางลิงก์ห้อง • เว้นว่าง = ห้องหลัก").font(.subheadline).foregroundColor(.secondary)
                    TextField("ชื่อห้อง เช่น mysmp", text: $v.room)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                        .padding(12).background(Color.black.opacity(0.35)).cornerRadius(10)
                    if !v.recentRooms.isEmpty {
                        Text("ห้องล่าสุด").font(.caption).foregroundColor(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                RoomChip(title: "ห้องหลัก", on: v.room.isEmpty) { v.pickRoom("") }
                                ForEach(v.recentRooms, id: \.self) { r in
                                    RoomChip(title: r, on: v.room == r) { v.pickRoom(r) }
                                        .contextMenu {
                                            Button(role: .destructive) { v.forgetRoom(r) } label: { Label("ลบออกจากรายการ", systemImage: "trash") }
                                        }
                                }
                            }
                        }
                    }
                }
            }
            Box {
                VStack(alignment: .leading, spacing: 10) {
                    Text("ขอรหัส → พิมพ์ในเกม").font(.headline)
                    Text("เซิร์ฟ BDS: พิมพ์ /voice:link รหัส • โลกส่วนตัว: พิมพ์รหัสในแชท").font(.subheadline).foregroundColor(.secondary)
                    BigButton(title: "ขอรหัส", icon: "key.fill") { v.requestCode() }
                }
            }
            Box {
                VStack(alignment: .leading, spacing: 10) {
                    Text("มีรหัส 6 หลักจากเกม").font(.headline)
                    Text("เซิร์ฟ BDS: พิมพ์ /voice:link ในเกม แล้วใส่รหัส 6 หลักที่ได้").font(.subheadline).foregroundColor(.secondary)
                    TextField("รหัส 6 หลัก", text: $bdsCode)
                        .keyboardType(.numberPad)
                        .padding(12).background(Color.black.opacity(0.35)).cornerRadius(10)
                    BigButton(title: "เชื่อมต่อ", icon: "link") { v.joinWithCode(bdsCode) }
                }
            }
            Box {
                VStack(alignment: .leading, spacing: 10) {
                    Button { withAnimation { showServer.toggle() } } label: {
                        HStack {
                            Text("ตั้งค่าเซิร์ฟเวอร์").font(.subheadline)
                            Spacer()
                            Image(systemName: showServer ? "chevron.up" : "chevron.down")
                        }
                        .foregroundColor(.secondary)
                    }
                    if showServer {
                        TextField("https://…workers.dev", text: $v.serverURL)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .keyboardType(.URL)
                            .font(.footnote)
                            .padding(10).background(Color.black.opacity(0.35)).cornerRadius(10)
                    }
                }
            }
        }
    }

    private var codeView: some View {
        Box {
            VStack(spacing: 14) {
                Text("พิมพ์รหัสนี้ในเกม").font(.headline)
                Text(v.code)
                    .font(.system(size: 44, weight: .heavy, design: .monospaced))
                    .kerning(6)
                    .foregroundColor(purple)
                Text("เซิร์ฟ BDS: /voice:link \(v.code.lowercased())")
                    .font(.system(.subheadline, design: .monospaced))
                Text(v.minecraftOnline
                     ? "โลกส่วนตัว: พิมพ์รหัสในแชท • หมดอายุใน 10 นาที • สลับไปเกมได้เลย แอปยังทำงานอยู่"
                     : "หมดอายุใน 10 นาที • โลกส่วนตัว: เจ้าของโลกต้องรัน bridge และพิมพ์ /connect ก่อน")
                    .font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
                HStack {
                    BigButton(title: "คัดลอก", icon: "doc.on.doc") { UIPasteboard.general.string = v.code.lowercased() }
                    BigButton(title: "ยกเลิก", icon: "xmark", tint: .gray) { v.leave() }
                }
            }
        }
    }

    private var voiceView: some View {
        VStack(spacing: 16) {
            Box {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Avatar(name: v.myName, on: !v.muted)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(v.myName).font(.headline)
                            HStack(spacing: 6) {
                                Circle().fill(v.gameOK ? Color.green : Color.orange).frame(width: 8, height: 8)
                                Text(v.gameText).font(.caption).foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                    }
                    HStack {
                        BigButton(title: v.muted ? "ไมค์ปิดอยู่" : "ปิดไมค์", icon: v.muted ? "mic.slash.fill" : "mic.fill", tint: v.muted ? .red : purple) {
                            v.muted.toggle()
                        }
                        BigButton(title: v.deaf ? "เปิดหู" : "ปิดหู", icon: v.deaf ? "speaker.slash.fill" : "headphones", tint: v.deaf ? .red : .gray) {
                            v.deaf.toggle()
                        }
                    }
                    HStack {
                        BigButton(title: copied ? "คัดลอกแล้ว" : "ลิงก์ห้อง", icon: "link", tint: .gray) {
                            UIPasteboard.general.string = v.roomLink
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        }
                        BigButton(title: "ออก / เปลี่ยนห้อง", icon: "rectangle.portrait.and.arrow.right", tint: .gray) { v.leave() }
                    }
                    HStack {
                        Image(systemName: "speaker.wave.1.fill").foregroundColor(.secondary)
                        Slider(value: $v.volume, in: 0...2).accentColor(purple)
                        Image(systemName: "speaker.wave.3.fill").foregroundColor(.secondary)
                    }
                    Text("พับจอไปเล่นเกมได้เลย เสียงยังทำงาน • ได้ยินในระยะ \(v.rangeText) บล็อก")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            Box {
                VStack(alignment: .leading, spacing: 10) {
                    Text("ผู้เล่น").font(.headline)
                    if v.peers.isEmpty {
                        Text("ยังไม่มีใครเชื่อมต่อ").font(.subheadline).foregroundColor(.secondary)
                    }
                    ForEach(v.peers) { p in
                        HStack(spacing: 12) {
                            Avatar(name: p.name, on: p.connected && p.dist <= 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name + (p.muted ? " · ปิดไมค์" : "")).font(.subheadline.weight(.semibold))
                                Text(distText(p)).font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                            if !p.connected { ProgressView().scaleEffect(0.7) }
                        }
                        .opacity(p.dist.isFinite ? 1 : 0.55)
                    }
                }
            }
        }
    }

    private func distText(_ p: PeerInfo) -> String {
        if !p.connected { return "กำลังเชื่อมเสียง…" }
        if !p.dist.isFinite { return "อยู่คนละมิติ / ไม่ได้อยู่ในเกม" }
        return "ห่าง \(Int(p.dist.rounded())) บล็อก"
    }
}

struct Box<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(card)
            .cornerRadius(18)
    }
}

struct BigButton: View {
    let title: String
    let icon: String
    var tint: Color = purple
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon)
                Text(title).fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(tint.opacity(0.9))
            .foregroundColor(.white)
            .cornerRadius(12)
        }
    }
}

struct RoomChip: View {
    let title: String
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(on ? purple.opacity(0.85) : Color.black.opacity(0.35))
                .foregroundColor(.white)
                .cornerRadius(20)
        }
    }
}

struct Avatar: View {
    let name: String
    let on: Bool
    var body: some View {
        Text(String(name.prefix(1)).uppercased())
            .font(.headline)
            .frame(width: 40, height: 40)
            .background(purple.opacity(0.25))
            .clipShape(Circle())
            .overlay(Circle().stroke(on ? Color.green : Color.clear, lineWidth: 2))
    }
}
