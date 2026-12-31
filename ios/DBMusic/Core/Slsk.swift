import Foundation
import UIKit
import Network
import CryptoKit
import Compression

/// 4.3.0: a small Soulseek client inside the app, so the iPhone finds and downloads songs by
/// itself, without the computer. The same client as DB Music on Android (Slsk.kt) and the same
/// rules as DotBase's hidden Nicotine+ (bridge.py): lossless first, whole albums, the next
/// person when one can't send. It answers the same requests ("state", "search", "results",
/// "download", "retry", "remove", "connect") so SongFinder works with both.
///
/// The phone shares nothing and usually can't be reached from outside, so it only gets answers
/// and songs from people whose port is open (most Soulseek users). iOS pauses the app about
/// 30 seconds after it leaves the screen; downloads go on when it comes back.
@MainActor
final class Slsk: ObservableObject {
    static let shared = Slsk()

    /// signed_out, connecting, online, offline, elsewhere, refused
    @Published fileprivate(set) var state = "signed_out"
    @Published private(set) var user = UserDefaults.standard.string(forKey: "slsk.user") ?? ""
    @Published fileprivate(set) var problem = ""
    private var password = Keychain.get("slsk.pass")

    /// The phone downloads by itself when a Soulseek account is saved here.
    var enabled: Bool { !user.isEmpty && !password.isEmpty }

    private let engine = SlskEngine()

    private init() {
        // Signs in again when the app comes back to the screen (iOS cuts connections in the background).
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in Slsk.shared.start() }
        }
        start()
    }

    /// Returns what's wrong with the name or password, or nil when it signs in.
    func signIn(_ name: String, _ pass: String) -> String? {
        let u = name.trimmingCharacters(in: .whitespaces)
        if u.isEmpty || u.count > 30 || !u.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }) {
            return "The name can have up to 30 English letters, numbers and signs, without spaces."
        }
        if pass.isEmpty || pass != pass.trimmingCharacters(in: .whitespaces) { return "Type a password, without spaces at its start or end." }
        user = u; password = pass
        UserDefaults.standard.set(u, forKey: "slsk.user")
        Keychain.set("slsk.pass", pass)
        problem = ""
        Task { await engine.reconnect(u, pass) }
        return nil
    }

    func signOut() {
        user = ""; password = ""
        UserDefaults.standard.removeObject(forKey: "slsk.user")
        Keychain.set("slsk.pass", "")
        Task { await engine.signOut() }
    }

    /// Called when the app opens or comes back: signs in if an account is saved.
    func start() {
        guard enabled else { return }
        let u = user, p = password
        Task { await engine.start(u, p) }
    }

    func handle(_ request: [String: Any]) async throws -> Any {
        if request["op"] as? String == "connect" {
            guard enabled else { throw SlskError("Sign in to Soulseek first.") }
            await engine.reconnect(user, password)
            return NSNull()
        }
        return try await engine.handle(request.mapValues { SendableValue($0) })
    }
}

struct SlskError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

/// [String: Any] crossing into the engine.
struct SendableValue: @unchecked Sendable {
    let v: Any
    init(_ v: Any) { self.v = v }
}

// MARK: - Engine (all state on one actor)

actor SlskEngine {
    private let server = "server.slsknet.org"
    private let serverPort = 2242
    private let version: UInt32 = 177
    private let minor: UInt32 = 1

    private let lossless: Set<String> = ["flac", "wav", "aiff", "aif"]
    private let lossy: Set<String> = ["mp3", "m4a", "ogg", "opus", "wma", "aac"]
    private let variantWords: Set<String> = ["live", "remix", "cover", "karaoke", "instrumental", "acoustic", "demo", "slowed", "reverb", "sped",
                                             "nightcore", "edit", "mashup", "acapella", "tribute", "8d", "canlı", "akustik"]
    private let waiting: Set<String> = ["Queued", "Getting status"]
    private let noConnection: Set<String> = ["Connection timeout", "Connection closed"]
    private let searchTime = 15.0
    private let tryNext = 60.0
    private let folderTime = 20.0
    private let maxFound = 4000
    private let albumSongs = 3...80
    static let home = "Soulseek"
    private let covers: Set<String> = ["cover", "folder", "front"]
    private let images: Set<String> = ["jpg", "jpeg", "png"]
    private let plain: Set<String> = ["music", "muzik", "müzik", "flac", "lossless", "albums", "album", "shared", "share", "downloads", "complete",
                                      "soulseek", "audio", "various", "discography", "studio"]

    private var st = "signed_out"
    private var user = ""
    private var password = ""
    private var serverConn: SConn?
    private var leaving = false
    private var listener: NWListener?
    private var listenPort: UInt16 = 0
    private var tokenSeq = UInt32.random(in: 1000...1_000_000)
    private func token() -> UInt32 { tokenSeq &+= 1; return tokenSeq }

    private var peers: [String: SConn] = [:]
    private var addrWaiters: [String: CheckedContinuation<(String, Int)?, Never>] = [:]
    private var indirect: [UInt32: (String, CheckedContinuation<SConn?, Never>)] = [:]

    final class Search { let words: Set<String>; let at: Date; var found: [String: Item] = [:]; var order: [String] = []; var lossy = 0
        init(_ w: Set<String>) { words = w; at = Date() } }
    private var searches: [UInt32: Search] = [:]
    private var searchOrder: [UInt32] = []

    final class Transfer {
        let user: String, path: String, folder: String, attrs: [UInt32: UInt32], key: String
        var size: Int64
        var status = "Getting status"
        var done: Int64 = 0
        var speed = 0.0
        var queue = 0
        var token: UInt32? = nil
        var file: URL?
        var askedPlace = Date.distantPast
        init(_ u: String, _ p: String, _ s: Int64, _ f: String, _ a: [UInt32: UInt32], key: String) { user = u; path = p; size = s; folder = f; attrs = a; self.key = key }
    }
    private var transfers: [String: Transfer] = [:]
    private var transferOrder: [String] = []
    final class DJob { let others: [Item]; let folder: String; var at: Date; var again = false
        init(_ o: [Item], _ f: String) { others = o; folder = f; at = Date() } }
    private var jobs: [String: DJob] = [:]
    private var origin: [String: String] = [:]
    final class AlbumJob {
        let name: String, root: String, target: String, others: [[Item]], kinds: Set<String>
        var at: Date, asked = 0, extra: Bool
        init(_ n: String, _ r: String, _ t: String, _ o: [[Item]], _ k: Set<String>, at: Date, extra: Bool = false) {
            name = n; root = r; target = t; others = o; kinds = k; self.at = at; self.extra = extra
        }
    }
    private var lists: [String: AlbumJob] = [:]      // "user\0path"
    private var partial: Set<String> = []

    final class Item {
        let id: String, user: String, path: String, size: Int64, ext: String, attrs: [UInt32: UInt32]
        let duration: Int?, bitrate: Int?, rate: Int?, bits: Int?, title: String, lossless: Bool
        var free = false, queue = 0, speed = 0
        var variants: Set<String> = [], ready = 0.0, score = 0.0
        init(id: String, user: String, path: String, size: Int64, ext: String, attrs: [UInt32: UInt32], title: String, lossless: Bool) {
            self.id = id; self.user = user; self.path = path; self.size = size; self.ext = ext; self.attrs = attrs
            duration = attrs[1].map(Int.init); bitrate = attrs[0].map(Int.init); rate = attrs[4].map(Int.init); bits = attrs[5].map(Int.init)
            self.title = title; self.lossless = lossless
        }
    }

    private var ticking = false

    // MARK: Account

    func start(_ u: String, _ p: String) {
        user = u; password = p
        startTicking()
        if st == "signed_out" || st == "offline" { connect() }
    }

    func reconnect(_ u: String, _ p: String) {
        user = u; password = p
        startTicking()
        leaving = true
        closeServer()
        connect()
    }

    func signOut() {
        user = ""; password = ""
        leaving = true
        closeServer()
        applyState("signed_out")
    }

    private func startTicking() {
        guard !ticking else { return }
        ticking = true
        Task { [weak self] in
            var n = 0
            while let self {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await self.tick()
                n += 1
                if n % 40 == 0 { await self.ping() }
            }
        }
    }

    private func ping() { if st == "online" { serverConn?.send(Self.message(32, Data())) } }

    private func applyState(_ s: String) {
        st = s
        Task { @MainActor in Slsk.shared.state = s }
    }

    private func setProblem(_ s: String) { Task { @MainActor in Slsk.shared.problem = s } }

    private func connect() {
        guard !user.isEmpty, !password.isEmpty else { applyState("signed_out"); return }
        leaving = false
        applyState("connecting")
        ensureListener()
        let u = user, p = password, port = UInt32(listenPort)
        Task {
            var conn: SConn?
            do {
                let c = try await SConn.open(server, serverPort, timeout: 15)
                conn = c
                self.setServer(c)
                c.send(Self.message(1, SOut().str(u).str(p).u32(version).str(Self.md5(u + p)).u32(minor).data))
                c.send(Self.message(2, SOut().u32(port).data))
                while true {
                    let len = Int(try await c.u32())
                    if len < 4 || len > 64 * 1024 * 1024 { break }
                    let data = try await c.read(len)
                    var m = SIn(data)
                    let code = m.u32()
                    self.onServer(code, m)
                }
            } catch {}
            conn?.close()
            self.serverClosed(conn)
        }
    }

    private func setServer(_ c: SConn) { serverConn = c }

    private func serverClosed(_ c: SConn?) {
        if serverConn === c { serverConn = nil }
        if !leaving && (st == "online" || st == "connecting") {
            applyState("offline")
            Task {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                self.retryIfOffline()
            }
        }
    }

    private func retryIfOffline() { if st == "offline" && !leaving { connect() } }

    private func closeServer() {
        serverConn?.close(); serverConn = nil
        peers.values.forEach { $0.close() }; peers.removeAll()
    }

    private func ensureListener() {
        guard listener == nil else { return }
        let want = UserDefaults.standard.integer(forKey: "slsk.port")
        let port = want > 0 ? want : 2234 + Int.random(in: 0..<2000)
        guard let p = NWEndpoint.Port(rawValue: UInt16(port)), let l = try? NWListener(using: .tcp, on: p) else { return }
        l.newConnectionHandler = { [weak self] nc in
            guard let self else { nc.cancel(); return }
            Task { await self.incoming(SConn(nc)) }
        }
        l.start(queue: .global(qos: .utility))
        listener = l
        listenPort = UInt16(port)
        UserDefaults.standard.set(port, forKey: "slsk.port")
    }

    /// Someone connected to us: a direct connection (PeerInit) or the answer to our ConnectToPeer.
    private func incoming(_ c: SConn) async {
        do {
            try await c.ready(timeout: 10)
            let len = Int(try await c.u32(timeout: 30))
            guard len >= 1, len <= 4096 else { c.close(); return }
            var d = SIn(try await c.read(len, timeout: 30))
            switch d.u8() {
            case 0:
                let t = d.u32()
                if let w = indirect.removeValue(forKey: t) { w.1.resume(returning: c) } else { c.close() }
            case 1:
                let from = d.str(), type = d.str()
                if type == "P" { peers[from] = c; Task { await self.peerLoop(from, c) } }
                else if type == "F" { Task { await self.fileLoop(from, c) } }
                else { c.close() }
            default: c.close()
            }
        } catch { c.close() }
    }

    // MARK: Server messages

    private func onServer(_ code: UInt32, _ msg: SIn) {
        var m = msg
        switch code {
        case 1:
            if m.bool() {
                applyState("online")
                setProblem("")
                serverConn?.send(Self.message(28, SOut().u32(2).data))           // SetStatus: online
                serverConn?.send(Self.message(35, SOut().u32(0).u32(0).data))    // SharedFoldersFiles
            } else {
                let reason = m.str()
                leaving = true
                setProblem(reason.hasPrefix("INVALIDPASS") ? "Wrong password for this Soulseek name. Each name has one password; if the name is someone else's, choose another."
                    : reason.hasPrefix("INVALIDUSERNAME") ? "Soulseek doesn't accept this name. Choose another."
                    : reason.hasPrefix("SVRFULL") ? "The Soulseek server is full. Try again later."
                    : "Soulseek said: " + reason)
                applyState("refused")
                closeServer()
            }
        case 3:
            let u = m.str(), ip = m.ip(), port = Int(m.u32())
            addrWaiters.removeValue(forKey: u)?.resume(returning: (ip, port))
        case 18:
            let u = m.str(), type = m.str(), ip = m.ip(), port = Int(m.u32()), t = m.u32()
            Task { await self.pierce(u, type, ip, port, t) }
        case 41:
            leaving = true; applyState("elsewhere"); closeServer()
        case 1001:
            let t = m.u32()
            indirect.removeValue(forKey: t)?.1.resume(returning: nil)
        default: break
        }
    }

    /// The server says someone wants to talk: we connect to them and say which request it answers.
    private func pierce(_ u: String, _ type: String, _ ip: String, _ port: Int, _ t: UInt32) async {
        guard let c = try? await SConn.open(ip, port, timeout: 10) else {
            serverConn?.send(Self.message(1001, SOut().u32(t).str(u).data))
            return
        }
        c.send(Self.initMessage(0, SOut().u32(t).data))
        if type == "P" { peers[u] = c; await peerLoop(u, c) }
        else if type == "F" { await fileLoop(u, c) }
        else { c.close() }
    }

    private func peerAddress(_ u: String) async -> (String, Int)? {
        await withCheckedContinuation { (w: CheckedContinuation<(String, Int)?, Never>) in
            addrWaiters[u]?.resume(returning: nil)
            addrWaiters[u] = w
            serverConn?.send(Self.message(3, SOut().str(u).data))
            Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                self.giveUpAddress(u)
            }
        }
    }

    private func giveUpAddress(_ u: String) { addrWaiters.removeValue(forKey: u)?.resume(returning: nil) }

    struct Offline: Error {}

    /// A message connection to someone: direct if their port is open, else they connect to us.
    private func peer(_ u: String) async throws -> SConn {
        if let c = peers[u], c.alive { return c }
        guard let addr = await peerAddress(u) else { throw SlskError("no address") }
        if addr.0 == "0.0.0.0" && addr.1 == 0 { throw Offline() }
        if let c = try? await SConn.open(addr.0, addr.1, timeout: 8) {
            c.send(Self.initMessage(1, SOut().str(user).str("P").u32(0).data))
            peers[u] = c
            Task { await self.peerLoop(u, c) }
            return c
        }
        let t = token()
        let c: SConn? = await withCheckedContinuation { w in
            indirect[t] = (u, w)
            serverConn?.send(Self.message(18, SOut().u32(t).str(u).str("P").data))
            Task {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                self.giveUpIndirect(t)
            }
        }
        guard let c else { throw SlskError("timeout") }
        peers[u] = c
        Task { await self.peerLoop(u, c) }
        return c
    }

    private func giveUpIndirect(_ t: UInt32) { indirect.removeValue(forKey: t)?.1.resume(returning: nil) }

    private func peerLoop(_ u: String, _ c: SConn) async {
        do {
            while true {
                let len = Int(try await c.u32(timeout: 180))
                if len < 4 || len > 128 * 1024 * 1024 { break }
                let data = try await c.read(len, timeout: 180)
                var m = SIn(data)
                let code = m.u32()
                onPeer(u, c, code, m)
            }
        } catch {}
        c.close()
        if peers[u] === c { peers.removeValue(forKey: u) }
    }

    private func onPeer(_ u: String, _ c: SConn, _ code: UInt32, _ msg: SIn) {
        var m = msg
        switch code {
        case 9: if let d = Self.inflate(m.rest()) { onResults(u, d) }
        case 37: if let d = Self.inflate(m.rest()) { onFolder(u, d) }
        case 40:
            let dir = m.u32(), t = m.u32(), path = m.str()
            let size: Int64 = dir == 1 ? m.u64() : 0
            if dir == 1, let tr = transfers[keyOf(u, path)], tr.status != "Finished", tr.status != "Transferring" {
                tr.token = t
                if size > 0 { tr.size = size }
                tr.status = "Getting status"
                c.send(Self.message(41, SOut().u32(t).bool(true).data))
            } else {
                c.send(Self.message(41, SOut().u32(t).bool(false).str("Cancelled").data))
            }
        case 43: c.send(Self.message(50, SOut().str(m.str()).str("File not shared.").data))   // we share nothing
        case 44: let path = m.str(), place = Int(m.u32()); transfers[keyOf(u, path)]?.queue = place
        case 46: let path = m.str(); if let t = transfers[keyOf(u, path)], t.status != "Finished" { t.status = "Cancelled" }
        case 50:
            let path = m.str(), reason = m.str()
            if let t = transfers[keyOf(u, path)], t.status != "Finished", t.status != "Transferring" { t.status = reason }
        default: break
        }
    }

    // MARK: Files

    private func fileLoop(_ u: String, _ c: SConn) async {
        guard let data = try? await c.read(4, timeout: 60) else { c.close(); return }
        var d = SIn(data)
        let t = d.u32()
        guard let tr = transfers.values.first(where: { $0.user == u && $0.token == t && $0.status != "Finished" }) else { c.close(); return }
        do { try await receive(tr, c) } catch { if tr.status == "Transferring" { tr.status = "Connection closed" } }
        c.close()
    }

    private static var incompleteDir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Incomplete", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func receive(_ tr: Transfer, _ c: SConn) async throws {
        let fm = FileManager.default
        let part = Self.incompleteDir.appendingPathComponent(tr.key + "." + ext(tr.path))
        var offset: Int64 = 0
        if let s = (try? fm.attributesOfItem(atPath: part.path))?[.size] as? Int64, s < tr.size { offset = s } else { try? fm.removeItem(at: part) }
        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
        c.send(SOut().u64(offset).data)
        tr.status = "Transferring"; tr.done = offset
        let out = try FileHandle(forWritingTo: part)
        defer { try? out.close() }
        try out.seekToEnd()
        var got = offset
        var mark = Date(), markBytes = got
        while got < tr.size {
            let chunk = try await c.readSome(Int(min(Int64(256 * 1024), tr.size - got)), timeout: 60)
            if chunk.isEmpty { break }
            try out.write(contentsOf: chunk)
            got += Int64(chunk.count)
            let now = Date()
            if now.timeIntervalSince(mark) > 0.7 {
                tr.done = got
                tr.speed = Double(got - markBytes) / now.timeIntervalSince(mark)
                if transfers[tr.key] !== tr { return }      // removed by the user
                mark = now; markBytes = got
            }
        }
        guard got >= tr.size else { if tr.status == "Transferring" { tr.status = "Connection closed" }; return }
        try? out.close()
        let dir = URL(fileURLWithPath: tr.folder, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var dest = dir.appendingPathComponent(Self.safe(base(tr.path)))
        if fm.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent(dest.deletingPathExtension().lastPathComponent + " (" + tr.key.prefix(4) + ")." + dest.pathExtension)
        }
        if (try? fm.moveItem(at: part, to: dest)) == nil { try? fm.copyItem(at: part, to: dest); try? fm.removeItem(at: part) }
        tr.done = tr.size; tr.speed = 0; tr.status = "Finished"; tr.file = dest
        if !images.contains(ext(tr.path)) { Task { @MainActor in await Library.shared.refresh() } }
    }

    private func enqueueDownload(_ u: String, _ path: String, _ folder: String, _ size: Int64, _ attrs: [UInt32: UInt32]) {
        let key = keyOf(u, path)
        let t = Transfer(u, path, size, folder, attrs, key: key)
        if transfers[key] == nil { transferOrder.append(key) }
        transfers[key] = t
        begin(t)
    }

    private func begin(_ t: Transfer) {
        t.status = "Getting status"; t.token = nil; t.speed = 0
        Task {
            do {
                let c = try await self.peer(t.user)
                c.send(Self.message(43, SOut().str(t.path).data))           // QueueUpload
                if t.status == "Getting status" && t.token == nil { t.status = "Queued" }
                c.send(Self.message(51, SOut().str(t.path).data))           // PlaceInQueueRequest
                t.askedPlace = Date()
            } catch is Offline {
                if self.transfers[t.key] === t { t.status = "User logged off" }
            } catch {
                if self.transfers[t.key] === t && t.status == "Getting status" { t.status = "Connection timeout" }
            }
        }
    }

    private func askFolder(_ u: String, _ path: String, _ job: AlbumJob) {
        job.at = Date()
        job.asked += 1
        let t = token()
        Task { if let c = try? await self.peer(u) { c.send(Self.message(36, SOut().u32(t).str(path).data)) } }
    }

    // MARK: Requests (same as DotBase's bridge.py)

    func handle(_ r: [String: SendableValue]) throws -> Any {
        let op = r["op"]?.v as? String ?? ""
        switch op {
        case "state": return opState()
        case "search": return try opSearch(r)
        case "results": return try opResults(r)
        case "download": return try opDownload(r) ?? NSNull()
        case "retry": try opRetry(r); return NSNull()
        case "remove": opRemove(r); return NSNull()
        default: throw SlskError("Unknown request")
        }
    }

    private func needOnline() throws { if st != "online" { throw SlskError("Not connected to Soulseek") } }

    private func opState() -> [String: Any] {
        [
            "state": st, "user": user,
            "downloads": transferOrder.compactMap { transfers[$0] }.filter { !images.contains(ext($0.path)) }.map(describe),
            "listing": Array(Set(lists.values.map(\.name))).sorted(),
            "partial": partial.sorted(),
        ]
    }

    private func str(_ r: [String: SendableValue], _ k: String) -> String { r[k]?.v as? String ?? "" }
    private func int(_ r: [String: SendableValue], _ k: String) -> Int { (r[k]?.v as? NSNumber)?.intValue ?? (r[k]?.v as? Int) ?? -1 }
    private func flag(_ r: [String: SendableValue], _ k: String) -> Bool { (r[k]?.v as? Bool) ?? false }

    private func opSearch(_ r: [String: SendableValue]) throws -> Int {
        try needOnline()
        let text = String(str(r, "text").split(whereSeparator: \.isWhitespace).filter { $0 != "-" }.joined(separator: " ").prefix(200))
        if text.count < 2 { throw SlskError("Type a longer name") }
        while searchOrder.count >= 3 { searches.removeValue(forKey: searchOrder.removeFirst()) }
        let t = token()
        searches[t] = Search(Set(words(text)))
        searchOrder.append(t)
        serverConn?.send(Self.message(26, SOut().u32(t).str(text).data))
        return Int(t)
    }

    private func onResults(_ u: String, _ data: SIn) {
        var d = data
        let name = d.str()
        let t = d.u32()
        guard let s = searches[t] else { return }
        let files = fileList(&d)
        let free = d.bool(), speed = Int(d.u32()), queue = Int(d.u32())
        if s.found.count > maxFound { return }
        for (path, size, attrs) in files {
            let e = ext(path)
            guard lossless.contains(e) || lossy.contains(e), size > 0 else { continue }
            if lossy.contains(e) { s.lossy += 1 }
            let item = makeItem(name.isEmpty ? u : name, path, size, attrs)
            item.free = free; item.queue = queue; item.speed = speed
            let nameWords = Set(words(base(path)))
            item.variants = nameWords.intersection(variantWords).subtracting(s.words)
            item.ready = (item.free ? 40 : 0) - min(30, Double(item.queue) / 2) + min(20, Double(item.speed) / 200000)
            item.score = item.ready + 25 * Double(nameWords.intersection(s.words).count) / Double(max(1, s.words.count))
                - (item.variants.isEmpty ? 0 : 50) + quality(item)
            if s.found[item.id] == nil { s.order.append(item.id) }
            s.found[item.id] = item
        }
    }

    private func quality(_ i: Item) -> Double { i.lossless ? (i.ext == "flac" ? 45 : 40) : Double(min(320, i.bitrate ?? 128)) / 16 }

    private func bestFirst(_ s: Search, _ everything: Bool) -> [Item] {
        s.order.compactMap { s.found[$0] }.filter { everything || $0.lossless }.sorted { $0.score > $1.score }
    }

    final class Album {
        let id: String, lossless: Bool, user: String, root: String, items: [Item], titles: Set<String>
        var score: Double, copies: [Album] = []
        init(id: String, lossless: Bool, user: String, root: String, items: [Item], titles: Set<String>, score: Double) {
            self.id = id; self.lossless = lossless; self.user = user; self.root = root; self.items = items; self.titles = titles; self.score = score
        }
    }

    private func albums(_ s: Search, _ everything: Bool) -> [Album] {
        var folderOrder: [String] = []
        var folders: [String: (String, String, Bool, [Item])] = [:]
        for i in s.order.compactMap({ s.found[$0] }) where everything || i.lossless {
            let k = i.user + "\u{0}" + albumRoot(i.path) + "\u{0}" + (i.lossless ? "1" : "0")
            if folders[k] == nil { folderOrder.append(k); folders[k] = (i.user, albumRoot(i.path), i.lossless, []) }
            folders[k]!.3.append(i)
        }
        var found: [Album] = []
        for k in folderOrder {
            guard let f = folders[k] else { continue }
            let (u, root, isLossless, items) = f
            let name = Set(words(root.split(separator: "\\").suffix(3).joined(separator: " ")))
            let titles = Set(items.map(\.title))
            let missing = s.words.subtracting(name)
            guard albumSongs.contains(titles.count), items.allSatisfy({ it in missing.allSatisfy { words(base(it.path)).contains($0) } }) else { continue }
            let last = Set(words(after(root, "\\")))
            let score = items[0].ready - (last.intersection(variantWords).subtracting(s.words).isEmpty ? 0 : 50)
                + (items.map(quality).min() ?? 0) - Double(min(15, last.subtracting(s.words).count))
            found.append(Album(id: keyOf(u, root + "\u{0}" + (isLossless ? "true" : "false")), lossless: isLossless, user: u, root: root,
                               items: items, titles: titles, score: score))
        }
        found.sort { $0.score > $1.score }
        var groups: [[Album]] = []
        for a in found {
            if let gi = groups.firstIndex(where: { g in
                g[0].lossless == a.lossless && Double(g[0].titles.intersection(a.titles).count) >= 0.6 * Double(g[0].titles.union(a.titles).count)
            }) { groups[gi].append(a) } else { groups.append([a]) }
        }
        let out: [Album] = groups.map { g in
            let counts = g.map(\.titles.count)
            let usual = Set(counts).max { a, b in
                let ca = counts.filter { $0 == a }.count, cb = counts.filter { $0 == b }.count
                return ca != cb ? ca < cb : a < b
            } ?? 1
            let sorted = g.sorted { $0.score + 60 * min(1, Double($0.titles.count) / Double(usual)) > $1.score + 60 * min(1, Double($1.titles.count) / Double(usual)) }
            sorted[0].copies = Array(sorted.dropFirst())
            return sorted[0]
        }
        return out.sorted { $0.score + 5 * Double(min(6, $0.copies.count)) > $1.score + 5 * Double(min(6, $1.copies.count)) }
    }

    private func opt(_ v: Int?) -> Any { v.map { $0 as Any } ?? NSNull() }

    private func same<T: Hashable>(_ items: [Item], _ f: (Item) -> T) -> T? {
        let s = Set(items.map(f)); return s.count == 1 ? s.first : nil
    }

    private func showAlbum(_ a: Album) -> [String: Any] {
        let items = a.items
        let lengths = items.map(\.duration)
        let parts = a.root.split(separator: "\\", omittingEmptySubsequences: false).map(String.init)
        let folder = parts.count > 1 ? parts[max(0, parts.count - 3)..<(parts.count - 1)].joined(separator: " / ") : ""
        return [
            "id": a.id, "name": after(a.root, "\\"), "user": a.user, "folder": folder,
            "songs": items.count, "size": items.reduce(Int64(0)) { $0 + $1.size },
            "duration": opt(lengths.allSatisfy { $0 != nil } ? lengths.reduce(0) { $0 + ($1 ?? 0) } : nil),
            "ext": same(items, \.ext) ?? (items[0].lossless ? "lossless" : "lossy"),
            "bitrate": items.map { $0.bitrate ?? 0 }.min() ?? 0, "lossless": a.lossless,
            "rate": opt(same(items) { $0.rate ?? -1 }.flatMap { $0 < 0 ? nil : $0 }),
            "bits": opt(same(items) { $0.bits ?? -1 }.flatMap { $0 < 0 ? nil : $0 }),
            "free": items[0].free, "queue": items[0].queue, "copies": a.copies.count,
        ]
    }

    private func opResults(_ r: [String: SendableValue]) throws -> [String: Any] {
        guard let s = searches[UInt32(truncatingIfNeeded: int(r, "search"))] else { throw SlskError("Search again") }
        let everything = flag(r, "everything")
        var found: [[String: Any]] = []
        var names: [String] = []
        for i in bestFirst(s, everything).prefix(40) {
            let p = i.path.split(separator: "\\", omittingEmptySubsequences: false).map(String.init)
            let n = before(base(i.path), ".")
            names.append(n)
            found.append([
                "id": i.id, "user": i.user, "size": i.size, "ext": i.ext,
                "duration": opt(i.duration), "bitrate": opt(i.bitrate), "rate": opt(i.rate),
                "bits": opt(i.bits), "lossless": i.lossless, "free": i.free, "queue": i.queue, "speed": i.speed,
                "name": n, "folder": p.count > 1 ? p[max(0, p.count - 3)..<(p.count - 1)].joined(separator: " / ") : "",
            ])
        }
        let al = Array(albums(s, everything).prefix(12))
        let song = names.prefix(5).contains { n in s.words.allSatisfy { words(n).contains($0) } }
        return [
            "found": found, "albums": al.map(showAlbum), "first": !al.isEmpty && !song ? "album" : "song",
            "total": s.found.count - s.lossy, "lossy": s.lossy, "done": Date().timeIntervalSince(s.at) > searchTime,
        ]
    }

    private func opDownload(_ r: [String: SendableValue]) throws -> String? {
        try needOnline()
        guard let s = searches[UInt32(truncatingIfNeeded: int(r, "search"))] else { throw SlskError("Search again") }
        let folder = homeFolder
        if r["album"] != nil {
            let want = str(r, "album")
            for best in albums(s, true) {
                let copies = [best] + best.copies
                for a in copies where a.id == want { return getAlbum(a.user, a.root, a.items, copies, folder) }
            }
            throw SlskError("Search again")
        }
        guard let item = s.found[str(r, "id")] else { throw SlskError("Search again") }
        if flag(r, "whole") {
            let root = albumRoot(item.path)
            let items = s.order.compactMap { s.found[$0] }.filter { $0.user == item.user && albumRoot($0.path) == root && $0.lossless == item.lossless }
            let name = getAlbum(item.user, root, items, [], folder)
            if Set(items.map { before($0.path, "\\") }).count == 1 && before(item.path, "\\") != root { partial.insert(name) }
            return name
        }
        var others: [Item] = []
        var users: Set<String> = [item.user]
        let itemWords = s.words.intersection(words(base(item.path)))
        for o in bestFirst(s, true) {
            let sameSong = Set(words(base(o.path))).isSuperset(of: itemWords)
            if !users.contains(o.user), o.lossless == item.lossless, o.variants == item.variants, sameSong, sameLength(item, o) {
                users.insert(o.user); others.append(o)
            }
        }
        enqueue(item, Array(others.prefix(6)), folder, item.id)
        return nil
    }

    /// Where downloads go: Documents/Music/Soulseek, so they join the library.
    private var homeFolder: String = {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Music", isDirectory: true).appendingPathComponent(SlskEngine.home, isDirectory: true).path
    }()

    private func sameLength(_ a: Item, _ b: Item) -> Bool {
        guard let x = a.duration, let y = b.duration else { return true }
        return abs(x - y) <= 4
    }

    private func getAlbum(_ u: String, _ root: String, _ items: [Item], _ copies: [Album], _ folder: String) -> String {
        let name = albumName(root)
        let target = (folder as NSString).appendingPathComponent(Self.safe(name))
        let others = Array(copies.filter { $0.user != u }.map(\.items).prefix(6))
        let kinds = items[0].lossless ? lossless : Set(items.map(\.ext))
        let job = AlbumJob(name, root, target, others, kinds, at: Date())
        for i in items.sorted(by: { $0.path < $1.path }) { enqueueSong(i, job) }
        partial.remove(name)
        let folders = Set([root] + items.map { before($0.path, "\\") })
        for p in folders {
            lists[u + "\u{0}" + p] = AlbumJob(name, root, target, others, kinds, at: Date().addingTimeInterval(-folderTime + 3),
                                             extra: p == root && items.allSatisfy { before($0.path, "\\") != root })
        }
        return name
    }

    private func enqueueSong(_ i: Item, _ job: AlbumJob) {
        let others = job.others.compactMap { list in list.first { $0.title == i.title && sameLength(i, $0) } }
        var disc = before(i.path, "\\")
        if disc.hasPrefix(job.root) { disc.removeFirst(job.root.count) }
        disc = disc.trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
        enqueue(i, others, disc.isEmpty ? job.target : (job.target as NSString).appendingPathComponent(Self.safe(disc)), i.id)
    }

    private func onFolder(_ u: String, _ data: SIn) {
        var d = data
        _ = d.u32()   // token
        _ = d.str()   // folder asked for
        let ndir = Int(d.u32())
        for _ in 0..<ndir {
            let path = d.str().replacingOccurrences(of: "/", with: "\\")
            let files = fileList(&d)
            guard let job = lists.removeValue(forKey: u + "\u{0}" + path) else { continue }
            let sized = files.filter { $0.1 > 0 }
            let songs = sized.filter { job.kinds.contains(ext($0.0)) }
            if songs.count > albumSongs.upperBound { partial.insert(job.name); continue }
            for (n, size, attrs) in songs {
                let item = makeItem(u, path + "\\" + n, size, attrs)
                if !have(item, job) { enqueueSong(item, job) }
            }
            if let cover = sized.first(where: { covers.contains(before($0.0, ".").lowercased()) && images.contains(ext($0.0)) && $0.1 < 20_000_000 }) {
                enqueueDownload(u, path + "\\" + cover.0, job.target, cover.1, [:])
            }
        }
    }

    private func have(_ item: Item, _ job: AlbumJob) -> Bool {
        transfers.values.contains { albumOf($0.folder) == job.name && origin[$0.key] == item.id }
    }

    private func enqueue(_ item: Item, _ others: [Item], _ folder: String, _ from: String) {
        origin[item.id] = from
        jobs[item.id] = DJob(others, folder)
        enqueueDownload(item.user, item.path, folder, item.size, item.attrs)
    }

    private func tick() {
        let now = Date()
        if st != "online" {
            jobs.values.forEach { $0.at = now }; lists.values.forEach { $0.at = now }
            return
        }
        for (k, job) in lists where now.timeIntervalSince(job.at) >= folderTime {
            let parts = k.split(separator: "\u{0}", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            if job.asked < 3 { askFolder(parts[0], parts[1], job) }
            else { lists.removeValue(forKey: k); if !job.extra { partial.insert(job.name) } }
        }
        // Where the line is: asked again every minute.
        for t in transfers.values where t.status == "Queued" && now.timeIntervalSince(t.askedPlace) > 60 {
            t.askedPlace = now
            peers[t.user]?.send(Self.message(51, SOut().str(t.path).data))
        }
        let sending = Set(transfers.values.filter { $0.status == "Transferring" }.map(\.user))
        for (key, job) in jobs {
            guard let t = transfers[key], t.status != "Finished" else { jobs.removeValue(forKey: key); continue }
            if job.others.isEmpty {
                if noConnection.contains(t.status) && !job.again && now.timeIntervalSince(job.at) > 8 { job.again = true; begin(t) }
                else if !waiting.contains(t.status) && !noConnection.contains(t.status) { job.at = now }
            } else if t.status == "Transferring" || (waiting.contains(t.status) && sending.contains(t.user)) {
                job.at = now
            } else if !waiting.contains(t.status) || now.timeIntervalSince(job.at) > tryNext || t.status == "User logged off" {
                jobs.removeValue(forKey: key)
                transfers.removeValue(forKey: key)
                transferOrder.removeAll { $0 == key }
                enqueue(job.others[0], Array(job.others.dropFirst()), job.folder, origin[key] ?? key)
            }
        }
    }

    private func describe(_ t: Transfer) -> [String: Any] {
        var o: [String: Any] = [
            "id": t.key, "name": base(t.path), "user": t.user, "size": t.size, "done": t.done, "speed": t.speed,
            "queue": t.queue, "status": t.status, "origin": origin[t.key] ?? t.key, "others": jobs[t.key]?.others.count ?? 0,
            "album": albumOf(t.folder),
        ]
        if t.status == "Finished" { o["song"] = "phone"; o["path"] = t.file?.path ?? "" }
        return o
    }

    private func picked(_ r: [String: SendableValue]) -> [Transfer] {
        if r["album"] != nil {
            let a = str(r, "album")
            return a.isEmpty ? [] : transfers.values.filter { albumOf($0.folder) == a }
        }
        return transfers[str(r, "id")].map { [$0] } ?? []
    }

    private func opRetry(_ r: [String: SendableValue]) throws {
        try needOnline()
        for t in picked(r) where !waiting.contains(t.status) && t.status != "Finished" && t.status != "Transferring" { begin(t) }
    }

    private func opRemove(_ r: [String: SendableValue]) {
        for t in picked(r) {
            jobs.removeValue(forKey: t.key); transfers.removeValue(forKey: t.key)
            transferOrder.removeAll { $0 == t.key }
        }
        if r["album"] != nil {
            let n = str(r, "album")
            lists = lists.filter { $0.value.name != n }
            partial.remove(n)
        }
    }

    // MARK: Names

    private func words(_ s: String) -> [String] {
        s.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init)
    }

    private func keyOf(_ u: String, _ p: String) -> String {
        let h = SHA256.hash(data: Data((u + "\u{0}" + p).utf8))
        return String(h.map { String(format: "%02x", $0) }.joined().prefix(20))
    }

    private static func md5(_ s: String) -> String {
        Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Text after the last `ch`, or the whole text when there is none.
    private func after(_ s: String, _ ch: Character) -> String {
        guard let i = s.lastIndex(of: ch) else { return s }
        return String(s[s.index(after: i)...])
    }

    /// Text before the last `ch`; `missing` (or the whole text) when there is none.
    private func before(_ s: String, _ ch: Character, missing: String? = nil) -> String {
        guard let i = s.lastIndex(of: ch) else { return missing ?? s }
        return String(s[..<i])
    }

    private func base(_ p: String) -> String { after(p, "\\") }

    private func ext(_ p: String) -> String {
        let b = base(p)
        guard let i = b.lastIndex(of: ".") else { return "" }
        return String(b[b.index(after: i)...]).lowercased()
    }

    /// '01 - Artist - Song.flac' and '1. Song.flac' are the same song.
    private func titleOf(_ p: String) -> String {
        let stem = before(base(p), ".")
        var s = stem.replacingOccurrences(of: "^\\s*(\\d{1,2}-)?\\d{1,3}(?=\\D)[\\s._)-]*", with: "", options: .regularExpression)
        if s.isEmpty { s = stem }
        var tail = s
        if let r = s.range(of: " - ", options: .backwards) { tail = String(s[r.upperBound...]) }
        if tail.isEmpty { tail = s }
        return words(tail).joined(separator: " ")
    }

    private func isDisc(_ name: String) -> Bool {
        name.range(of: "^(cd|dis[ck])[\\s._-]*\\d+\\b", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The album's folder: the one above for 'CD1' and 'Disc 2'.
    private func albumRoot(_ p: String) -> String {
        let folder = before(p, "\\", missing: "")
        let above = before(folder, "\\", missing: "")
        let last = after(folder, "\\")
        return !above.isEmpty && isDisc(last) ? above : folder
    }

    private func albumName(_ root: String) -> String {
        let above = before(root, "\\", missing: "")
        let last = after(root, "\\")
        let artist = after(above, "\\")
        let isPlain = !above.contains("\\") || artist.count < 2 || artist.hasPrefix("@") || Set(words(artist)).isSubset(of: plain)
        let name = isPlain || Set(words(last)).isSuperset(of: words(artist)) ? last : artist + " - " + last
        let t = String(name.prefix(150)).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return t.isEmpty ? "Album" : t
    }

    /// The album that a download's folder belongs to, or '' for a single song.
    private func albumOf(_ folder: String) -> String {
        let parts = folder.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
        guard let at = parts.lastIndex(of: Self.home), parts.count > at + 1 else { return "" }
        return parts[at + 1]
    }

    private func makeItem(_ u: String, _ path: String, _ size: Int64, _ attrs: [UInt32: UInt32]) -> Item {
        let e = ext(path)
        return Item(id: keyOf(u, path), user: u, path: path, size: size, ext: e, attrs: attrs, title: titleOf(path), lossless: lossless.contains(e))
    }

    private func fileList(_ d: inout SIn) -> [(String, Int64, [UInt32: UInt32])] {
        let n = Int(d.u32())
        var out: [(String, Int64, [UInt32: UInt32])] = []
        out.reserveCapacity(min(n, 10000))
        for _ in 0..<n {
            guard d.ok else { break }
            _ = d.u8()
            let name = d.str().replacingOccurrences(of: "/", with: "\\")
            let size = d.fileSize()
            d.skip(Int(d.u32()))     // obsolete extension
            let na = Int(d.u32())
            var attrs: [UInt32: UInt32] = [:]
            for _ in 0..<na {
                let k = d.u32(), v = d.u32()
                if [0, 1, 2, 4, 5].contains(k) { attrs[k] = v }
            }
            out.append((name, size, attrs))
        }
        return out
    }

    static func safe(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let t = String(s.unicodeScalars.map { bad.contains($0) ? "_" : Character($0) })
            .trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return t.isEmpty ? "_" : String(t.prefix(120))
    }

    /// zlib (with its 2-byte header) → bytes.
    static func inflate(_ data: Data) -> SIn? {
        guard data.count > 2 else { return nil }
        let src = data.dropFirst(2)
        var out = Data()
        let chunk = 64 * 1024
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { dst.deallocate() }
        var stream = compression_stream(dst_ptr: dst, dst_size: 0, src_ptr: UnsafePointer(dst), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(&stream) }
        let ok: Bool = src.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            stream.src_ptr = base
            stream.src_size = raw.count
            while true {
                stream.dst_ptr = dst
                stream.dst_size = chunk
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                out.append(dst, count: chunk - stream.dst_size)
                if out.count > 128 * 1024 * 1024 { return false }
                if status == COMPRESSION_STATUS_END { return true }
                if status == COMPRESSION_STATUS_ERROR { return !out.isEmpty }
                if stream.dst_size == chunk && stream.src_size == 0 { return true }
            }
        }
        return ok ? SIn(out) : nil
    }

    // MARK: Wire format (little endian)

    static func message(_ code: UInt32, _ payload: Data) -> Data {
        SOut().u32(UInt32(payload.count + 4)).u32(code).data + payload
    }

    static func initMessage(_ code: UInt8, _ payload: Data) -> Data {
        SOut().u32(UInt32(payload.count + 1)).u8(code).data + payload
    }
}

struct SOut {
    var data = Data()
    func u8(_ v: UInt8) -> SOut { var o = self; o.data.append(v); return o }
    func u32(_ v: UInt32) -> SOut { var o = self; withUnsafeBytes(of: v.littleEndian) { o.data.append(contentsOf: $0) }; return o }
    func u64(_ v: Int64) -> SOut { var o = self; withUnsafeBytes(of: UInt64(bitPattern: v).littleEndian) { o.data.append(contentsOf: $0) }; return o }
    func bool(_ v: Bool) -> SOut { u8(v ? 1 : 0) }
    func str(_ s: String) -> SOut { let e = Data(s.utf8); var o = u32(UInt32(e.count)); o.data.append(e); return o }
}

/// Reads a message; reading past the end gives zeros and empty texts instead of crashing.
struct SIn {
    let a: [UInt8]
    var p = 0
    init(_ d: Data, at: Int = 0) { a = [UInt8](d); p = at }
    var ok: Bool { p <= a.count }
    private mutating func take(_ n: Int) -> ArraySlice<UInt8> {
        guard n >= 0, p + n <= a.count else { p = a.count + 1; return [] }
        defer { p += n }
        return a[p..<(p + n)]
    }
    mutating func u8() -> UInt8 { take(1).first ?? 0 }
    mutating func u32() -> UInt32 { take(4).reversed().reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func u64() -> Int64 { Int64(bitPattern: take(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }) }
    mutating func fileSize() -> Int64 {
        if p + 7 < a.count, a[p + 7] == 255 { let v = Int64(u32()); _ = take(4); return v }
        return u64()
    }
    mutating func bool() -> Bool { u8() != 0 }
    mutating func skip(_ n: Int) { _ = take(n) }
    mutating func str() -> String {
        let n = Int(u32())
        let b = Array(take(n))
        return String(bytes: b, encoding: .utf8) ?? String(bytes: b, encoding: .isoLatin1) ?? ""
    }
    mutating func ip() -> String { let b = Array(take(4)); return b.count == 4 ? "\(b[3]).\(b[2]).\(b[1]).\(b[0])" : "0.0.0.0" }
    mutating func rest() -> Data { let r = p < a.count ? Data(a[p...]) : Data(); p = a.count; return r }
}

// MARK: - A TCP connection with async reads

final class SConn: @unchecked Sendable {
    let c: NWConnection
    private let q = DispatchQueue(label: "slsk.conn")
    private var buffer = Data()
    private(set) var alive = true

    init(_ c: NWConnection) { self.c = c }

    static func open(_ host: String, _ port: Int, timeout: Double) async throws -> SConn {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 else { throw SlskError("bad port") }
        let opts = NWProtocolTCP.Options()
        opts.enableKeepalive = true
        let conn = SConn(NWConnection(host: NWEndpoint.Host(host), port: p, using: NWParameters(tls: nil, tcp: opts)))
        try await conn.ready(timeout: timeout)
        return conn
    }

    /// Starts the connection and waits until it can be used.
    func ready(timeout: Double) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var done = false
            let finish: (Error?) -> Void = { e in
                guard !done else { return }
                done = true
                if let e { cont.resume(throwing: e) } else { cont.resume() }
            }
            c.stateUpdateHandler = { [weak self] s in
                switch s {
                case .ready: finish(nil)
                case .failed(let e), .waiting(let e): finish(e); self?.close()
                case .cancelled: finish(SlskError("closed")); self?.alive = false
                default: break
                }
            }
            q.asyncAfter(deadline: .now() + timeout) { [weak self] in
                if !done { finish(SlskError("timeout")); self?.close() }
            }
            c.start(queue: q)
        }
    }

    private func receive(max: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            c.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, complete, error in
                if let error { cont.resume(throwing: error) }
                else if let data, !data.isEmpty { cont.resume(returning: data) }
                else if complete { cont.resume(throwing: SlskError("closed")) }
                else { cont.resume(returning: Data()) }
            }
        }
    }

    /// Runs `body`; closes the connection if it takes longer than `seconds`.
    private func timed<T>(_ seconds: Double?, _ body: () async throws -> T) async throws -> T {
        guard let seconds else { return try await body() }
        let guardTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            if !Task.isCancelled { self?.close() }
        }
        defer { guardTask.cancel() }
        return try await body()
    }

    func read(_ n: Int, timeout: Double? = nil) async throws -> Data {
        try await timed(timeout) {
            while buffer.count < n {
                guard alive else { throw SlskError("closed") }
                buffer.append(try await receive(max: max(65536, n - buffer.count)))
            }
            let out = buffer.prefix(n)
            buffer.removeFirst(n)
            return Data(out)
        }
    }

    /// Up to `n` bytes, whatever has arrived.
    func readSome(_ n: Int, timeout: Double? = nil) async throws -> Data {
        try await timed(timeout) {
            if buffer.isEmpty {
                guard alive else { throw SlskError("closed") }
                buffer = try await receive(max: n)
            }
            let out = buffer.prefix(n)
            buffer.removeFirst(out.count)
            return Data(out)
        }
    }

    func u32(timeout: Double? = nil) async throws -> UInt32 {
        var i = SIn(try await read(4, timeout: timeout))
        return i.u32()
    }

    func send(_ d: Data) {
        guard alive else { return }
        c.send(content: d, completion: .contentProcessed { [weak self] e in if e != nil { self?.close() } })
    }

    func close() {
        alive = false
        c.cancel()
    }
}
