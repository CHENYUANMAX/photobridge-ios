import Foundation
import Network
import UIKit
import Photos
import Darwin

// MARK: - Local HTTP/1.1 Server + UDP LAN Discovery Beacon (Zero external dependencies)

final class LocalHTTPServer: ObservableObject {
    static let defaultHTTPPort: UInt16 = 45889
    static let discoveryUDPPort: UInt16 = 45888

    @Published var isRunning: Bool = false
    @Published var localIPs: [String] = []
    @Published var pinCode: String = ""
    @Published var lastClientText: String = "等待电脑连接…"
    @Published var recentLogs: [String] = []

    private var listener: NWListener?
    private let serverQueue = DispatchQueue(label: "com.photobridge.http.server", qos: .userInitiated, attributes: .concurrent)
    private let beaconQueue = DispatchQueue(label: "com.photobridge.udp.beacon", qos: .utility)
    private var beaconTimer: DispatchSourceTimer?

    init() {
        self.pinCode = Self.loadOrCreatePin()
        self.localIPs = Self.getWiFiIPv4Addresses()
    }

    private static func loadOrCreatePin() -> String {
        let key = "PhotoBridgePairingPin"
        if let saved = UserDefaults.standard.string(forKey: key), saved.count == 4 {
            return saved
        }
        let pin = String(format: "%04d", Int.random(in: 1000...9999))
        UserDefaults.standard.set(pin, forKey: key)
        return pin
    }

    func regeneratePin() {
        let pin = String(format: "%04d", Int.random(in: 1000...9999))
        UserDefaults.standard.set(pin, forKey: "PhotoBridgePairingPin")
        DispatchQueue.main.async {
            self.pinCode = pin
            self.appendLog("已重置配对码：\(pin)")
        }
    }

    func refreshIPs() {
        let ips = Self.getWiFiIPv4Addresses()
        DispatchQueue.main.async {
            self.localIPs = ips
        }
    }

    func start() {
        guard !isRunning else { return }
        refreshIPs()

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            guard let nwPort = NWEndpoint.Port(rawValue: Self.defaultHTTPPort) else { return }
            let listener = try NWListener(using: params, on: nwPort)
            listener.service = NWListener.Service(name: UIDevice.current.name, type: "_photobridge._tcp")

            listener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.refreshIPs()
                        self.appendLog("局域网服务已启动（端口 \(Self.defaultHTTPPort)）")
                        self.startUDPBeacon()
                    case .failed(let err):
                        self.isRunning = false
                        self.appendLog("服务启动失败：\(err.localizedDescription)")
                        self.stopUDPBeacon()
                    case .cancelled:
                        self.isRunning = false
                        self.stopUDPBeacon()
                    default:
                        break
                    }
                }
            }

            listener.newConnectionHandler = { [weak self] conn in
                self?.handleNewConnection(conn)
            }

            listener.start(queue: serverQueue)
            self.listener = listener
        } catch {
            DispatchQueue.main.async {
                self.appendLog("无法监听端口：\(error.localizedDescription)")
            }
        }
    }

    func stop() {
        stopUDPBeacon()
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async {
            self.isRunning = false
            self.appendLog("局域网服务已停止")
        }
    }

    private func appendLog(_ text: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let line = "[\(fmt.string(from: Date()))] \(text)"
        DispatchQueue.main.async {
            self.recentLogs.insert(line, at: 0)
            if self.recentLogs.count > 24 {
                self.recentLogs = Array(self.recentLogs.prefix(24))
            }
        }
    }

    // MARK: UDP LAN Beacon (Same Wi-Fi Auto-Discovery)

    private func startUDPBeacon() {
        stopUDPBeacon()
        let timer = DispatchSource.makeTimerSource(queue: beaconQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            self?.sendUDPBeaconOnce()
        }
        timer.resume()
        self.beaconTimer = timer
    }

    private func stopUDPBeacon() {
        beaconTimer?.cancel()
        beaconTimer = nil
    }

    private func sendUDPBeaconOnce() {
        let ips = Self.getWiFiIPv4Addresses()
        let payload: [String: Any] = [
            "service": "photobridge-ios",
            "version": "1.1",
            "deviceName": UIDevice.current.name,
            "port": Int(Self.defaultHTTPPort),
            "ips": ips,
            "photoCount": PhotoLibraryManager.shared.totalAssetCount(),
            "requiresPin": true
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        defer { close(fd) }

        var broadcastEnable: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcastEnable, socklen_t(MemoryLayout<Int32>.size))

        var targets = ["255.255.255.255"]
        for ip in ips {
            let parts = ip.split(separator: ".")
            if parts.count == 4 {
                targets.append("\(parts[0]).\(parts[1]).\(parts[2]).255")
            }
        }

        for targetIP in Set(targets) {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = Self.discoveryUDPPort.bigEndian
            if inet_pton(AF_INET, targetIP, &addr.sin_addr) == 1 {
                data.withUnsafeBytes { rawBuf in
                    guard let baseAddr = rawBuf.baseAddress else { return }
                    withUnsafePointer(to: &addr) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            _ = sendto(fd, baseAddr, data.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }
    }

    // MARK: Wi-Fi IPv4 Enumeration

    static func getWiFiIPv4Addresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                if name.hasPrefix("en") {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: hostname)
                        if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || ip.hasPrefix("172.") {
                            if name == "en0" {
                                result.insert(ip, at: 0)
                            } else if !result.contains(ip) {
                                result.append(ip)
                            }
                        }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return result
    }

    // MARK: Connection & HTTP/1.1 Parser

    private struct AlbumsResponse: Codable {
        let ok: Bool
        let smartAlbums: [AlbumDTO]
        let userAlbums: [AlbumDTO]
    }

    private struct AssetsResponse: Codable {
        let ok: Bool
        let albumId: String
        let total: Int
        let offset: Int
        let limit: Int
        let items: [AssetDTO]
    }

    private struct CreateAlbumResponse: Codable {
        let ok: Bool
        let album: AlbumDTO
    }

    private struct HTTPRequest {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
    }

    private func handleNewConnection(_ conn: NWConnection) {
        conn.start(queue: serverQueue)
        readHTTPRequest(conn: conn, buffer: Data())
    }

    private func readHTTPRequest(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if error != nil {
                conn.cancel()
                return
            }

            var acc = buffer
            if let chunk = data {
                acc.append(chunk)
            }

            let delimiter = Data([13, 10, 13, 10]) // \r\n\r\n
            if let headerRange = acc.range(of: delimiter) {
                let headerData = acc[..<headerRange.lowerBound]
                let bodyStart = headerRange.upperBound
                guard let headerStr = String(data: headerData, encoding: .utf8) else {
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": "bad_request"])
                    return
                }
                let lines = headerStr.components(separatedBy: "\r\n")
                guard let firstLine = lines.first else {
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": "bad_request"])
                    return
                }
                let parts = firstLine.split(separator: " ")
                guard parts.count >= 2 else {
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": "bad_request"])
                    return
                }
                let method = String(parts[0]).uppercased()
                let rawTarget = String(parts[1])

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }

                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                let currentBodyCount = acc.count - bodyStart
                if currentBodyCount < contentLength && !isComplete {
                    self.readHTTPRequest(conn: conn, buffer: acc)
                    return
                }

                let bodyEnd = min(acc.count, bodyStart + contentLength)
                let bodyData = acc.subdata(in: bodyStart..<bodyEnd)

                let comps = URLComponents(string: "http://localhost" + rawTarget)
                let path = comps?.path ?? rawTarget
                var query: [String: String] = [:]
                comps?.queryItems?.forEach { item in
                    query[item.name] = item.value ?? ""
                }

                let req = HTTPRequest(method: method, path: path, query: query, headers: headers, body: bodyData)
                self.route(req: req, conn: conn)
                return
            }

            if isComplete || acc.count > 2_000_000 {
                conn.cancel()
            } else {
                self.readHTTPRequest(conn: conn, buffer: acc)
            }
        }
    }

    // MARK: Router

    private func route(req: HTTPRequest, conn: NWConnection) {
        // Public ping endpoint
        if req.method == "GET" && req.path == "/api/ping" {
            sendJSON(conn: conn, status: 200, object: [
                "ok": true,
                "service": "photobridge-ios",
                "version": "1.1",
                "capabilities": ["trim"],
                "deviceName": UIDevice.current.name,
                "photoCount": PhotoLibraryManager.shared.totalAssetCount(),
                "authStatus": PhotoLibraryManager.shared.authorizationStatusString,
                "requiresPin": true
            ])
            return
        }

        // Verify PIN token for all other API calls
        let providedPin = req.headers["x-auth-token"] ?? req.query["token"] ?? ""
        if providedPin != self.pinCode {
            sendJSON(conn: conn, status: 401, object: ["ok": false, "error": "invalid_pin"])
            return
        }

        // Verify PhotoKit permission
        if !PhotoLibraryManager.shared.isAuthorized {
            sendJSON(conn: conn, status: 403, object: ["ok": false, "error": "photo_permission_denied"])
            return
        }

        // Mark active client on UI
        if case let .hostPort(host, _) = conn.endpoint {
            let hostStr = "\(host)"
            DispatchQueue.main.async {
                self.lastClientText = "电脑已直连：\(hostStr)"
            }
        }

        let pm = PhotoLibraryManager.shared

        switch (req.method, req.path) {
        case ("GET", "/api/info"):
            appendLog("电脑端完成配对连接")
            sendJSON(conn: conn, status: 200, object: pm.getDeviceInfo())

        case ("GET", "/api/albums"):
            do {
                let res = try pm.listAlbums()
                sendEncodable(conn: conn, status: 200, value: AlbumsResponse(ok: true, smartAlbums: res.smartAlbums, userAlbums: res.userAlbums))
            } catch {
                sendJSON(conn: conn, status: 500, object: ["ok": false, "error": error.localizedDescription])
            }

        case ("GET", "/api/assets"):
            let albumId = req.query["albumId"] ?? "smart:all"
            let offset = Int(req.query["offset"] ?? "0") ?? 0
            let limit = Int(req.query["limit"] ?? "120") ?? 120
            let mediaType = req.query["mediaType"] ?? "all"
            let sort = req.query["sort"] ?? "desc"
            let q = req.query["q"] ?? ""
            do {
                let res = try pm.listAssets(albumId: albumId, offset: offset, limit: limit, mediaTypeFilter: mediaType, sortOrder: sort, query: q)
                sendEncodable(conn: conn, status: 200, value: AssetsResponse(ok: true, albumId: albumId, total: res.total, offset: offset, limit: limit, items: res.items))
            } catch {
                sendJSON(conn: conn, status: 500, object: ["ok": false, "error": error.localizedDescription])
            }

        case ("GET", "/api/thumb"):
            guard let aid = req.query["id"], !aid.isEmpty else {
                sendJSON(conn: conn, status: 400, object: ["ok": false, "error": "missing_id"])
                return
            }
            let size = CGFloat(min(max(Int(req.query["size"] ?? "380") ?? 380, 120), 900))
            if let jpg = pm.renderJPEG(assetId: aid, maxSize: size, quality: 0.78, aspectFill: true) {
                sendData(conn: conn, status: 200, contentType: "image/jpeg", data: jpg, cacheControl: "public, max-age=86400")
            } else {
                sendJSON(conn: conn, status: 404, object: ["ok": false, "error": "thumb_not_found"])
            }

        case ("GET", "/api/preview"):
            guard let aid = req.query["id"], !aid.isEmpty else {
                sendJSON(conn: conn, status: 400, object: ["ok": false, "error": "missing_id"])
                return
            }
            let maxSize = CGFloat(min(max(Int(req.query["maxSize"] ?? "2200") ?? 2200, 600), 4096))
            if let jpg = pm.renderJPEG(assetId: aid, maxSize: maxSize, quality: 0.88, aspectFill: false) {
                sendData(conn: conn, status: 200, contentType: "image/jpeg", data: jpg, cacheControl: "public, max-age=3600")
            } else {
                sendJSON(conn: conn, status: 404, object: ["ok": false, "error": "preview_not_found"])
            }

        case ("GET", "/api/media"):
            guard let aid = req.query["id"], !aid.isEmpty else {
                sendJSON(conn: conn, status: 400, object: ["ok": false, "error": "missing_id"])
                return
            }
            pm.resolveOriginalMediaFile(assetId: aid) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let media):
                    self.streamFile(conn: conn, media: media, rangeHeader: req.headers["range"])
                case .failure(let err):
                    self.sendJSON(conn: conn, status: 404, object: ["ok": false, "error": err.localizedDescription])
                }
            }

        case ("POST", "/api/albums/create"):
            let body = parseJSONObject(req.body)
            let title = body["title"] as? String ?? ""
            pm.createAlbum(title: title) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let dto):
                    self.appendLog("新建相册：\(dto.title)")
                    self.sendEncodable(conn: conn, status: 200, value: CreateAlbumResponse(ok: true, album: dto))
                case .failure(let err):
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": err.localizedDescription])
                }
            }

        case ("POST", "/api/albums/rename"):
            let body = parseJSONObject(req.body)
            let albumId = body["albumId"] as? String ?? ""
            let title = body["title"] as? String ?? ""
            pm.renameAlbum(albumId: albumId, title: title) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success:
                    self.appendLog("重命名相册 -> \(title)")
                    self.sendJSON(conn: conn, status: 200, object: ["ok": true])
                case .failure(let err):
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": err.localizedDescription])
                }
            }

        case ("POST", "/api/albums/delete"):
            let body = parseJSONObject(req.body)
            let albumId = body["albumId"] as? String ?? ""
            pm.deleteAlbum(albumId: albumId) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success:
                    self.appendLog("删除了 1 个自建相册")
                    self.sendJSON(conn: conn, status: 200, object: ["ok": true])
                case .failure(let err):
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": err.localizedDescription])
                }
            }

        case ("POST", "/api/assets/add-to-album"):
            let body = parseJSONObject(req.body)
            let ids = body["assetIds"] as? [String] ?? []
            let target = body["targetAlbumId"] as? String ?? ""
            pm.addAssets(assetIds: ids, to: target) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let cnt):
                    self.appendLog("已将 \(cnt) 项加入相册")
                    self.sendJSON(conn: conn, status: 200, object: ["ok": true, "addedCount": cnt])
                case .failure(let err):
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": err.localizedDescription])
                }
            }

        case ("POST", "/api/assets/move-to-album"):
            let body = parseJSONObject(req.body)
            let ids = body["assetIds"] as? [String] ?? []
            let source = body["sourceAlbumId"] as? String
            let target = body["targetAlbumId"] as? String ?? ""
            pm.moveAssets(assetIds: ids, from: source, to: target) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let cnt):
                    self.appendLog("已移动 \(cnt) 项到新相册")
                    self.sendJSON(conn: conn, status: 200, object: ["ok": true, "movedCount": cnt])
                case .failure(let err):
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": err.localizedDescription])
                }
            }

        case ("POST", "/api/assets/remove-from-album"):
            let body = parseJSONObject(req.body)
            let ids = body["assetIds"] as? [String] ?? []
            let albumId = body["albumId"] as? String ?? ""
            pm.removeAssets(assetIds: ids, from: albumId) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let cnt):
                    self.appendLog("已从相册移出 \(cnt) 项")
                    self.sendJSON(conn: conn, status: 200, object: ["ok": true, "removedCount": cnt])
                case .failure(let err):
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": err.localizedDescription])
                }
            }

        case ("POST", "/api/assets/favorite"):
            let body = parseJSONObject(req.body)
            let ids = body["assetIds"] as? [String] ?? []
            let fav = body["favorite"] as? Bool ?? true
            pm.setFavorite(assetIds: ids, favorite: fav) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let cnt):
                    self.appendLog(fav ? "收藏了 \(cnt) 项" : "取消收藏 \(cnt) 项")
                    self.sendJSON(conn: conn, status: 200, object: ["ok": true, "count": cnt])
                case .failure(let err):
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": err.localizedDescription])
                }
            }

        case ("POST", "/api/assets/trim"):
            let body = parseJSONObject(req.body)
            let assetId = body["assetId"] as? String ?? ""
            let startSec = (body["start"] as? NSNumber)?.doubleValue ?? 0.0
            let endSec = (body["end"] as? NSNumber)?.doubleValue ?? 0.0
            let mode = (body["mode"] as? String ?? "replace").lowercased()
            appendLog(mode == "copy" ? "开始无损另存剪裁视频…" : "请求覆盖剪裁原视频，请留意屏幕确认…")
            pm.trimVideo(assetId: assetId, startSeconds: startSec, endSeconds: endSec, mode: mode) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let info):
                    self.appendLog(mode == "copy" ? "已另存剪裁版视频" : "已同步剪裁原视频")
                    self.sendJSON(conn: conn, status: 200, object: info)
                case .failure(PhotoBridgeError.userCancelled):
                    self.appendLog("已取消视频剪裁修改")
                    self.sendJSON(conn: conn, status: 200, object: ["ok": false, "cancelled": true, "error": "user_cancelled"])
                case .failure(let err):
                    self.appendLog("视频剪裁失败：\(err.localizedDescription)")
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": err.localizedDescription])
                }
            }

        case ("POST", "/api/assets/delete"):
            let body = parseJSONObject(req.body)
            let ids = body["assetIds"] as? [String] ?? []
            appendLog("请求删除 \(ids.count) 项，等待屏幕确认…")
            pm.deleteAssets(assetIds: ids) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let cnt):
                    self.appendLog("已删除 \(cnt) 项（移入最近删除）")
                    self.sendJSON(conn: conn, status: 200, object: ["ok": true, "deletedCount": cnt])
                case .failure(PhotoBridgeError.userCancelled):
                    self.appendLog("已取消删除操作")
                    self.sendJSON(conn: conn, status: 200, object: ["ok": false, "cancelled": true, "error": "user_cancelled"])
                case .failure(let err):
                    self.sendJSON(conn: conn, status: 400, object: ["ok": false, "error": err.localizedDescription])
                }
            }

        default:
            sendJSON(conn: conn, status: 404, object: ["ok": false, "error": "not_found"])
        }
    }

    // MARK: Chunked File Streaming with HTTP 206 Range Support (4K Video & Lossless Export)

    private func streamFile(conn: NWConnection, media: PhotoLibraryManager.ResolvedMediaFile, rangeHeader: String?) {
        let totalSize = media.fileSize
        var start: Int64 = 0
        var end: Int64 = max(0, totalSize - 1)
        var statusCode = 200
        var statusText = "OK"

        if let range = rangeHeader, range.lowercased().hasPrefix("bytes=") {
            let spec = String(range.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if let s = Int64(bounds[0]) {
                    start = max(0, min(s, totalSize - 1))
                    if let e = Int64(bounds[1]) {
                        end = max(start, min(e, totalSize - 1))
                    } else {
                        end = totalSize - 1
                    }
                    statusCode = 206
                    statusText = "Partial Content"
                } else if let suffixLen = Int64(bounds[1]), suffixLen > 0 {
                    start = max(0, totalSize - suffixLen)
                    end = totalSize - 1
                    statusCode = 206
                    statusText = "Partial Content"
                }
            }
        }

        let contentLength = totalSize > 0 ? (end - start + 1) : 0
        let encodedName = media.filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "file"

        var headerLines = [
            "HTTP/1.1 \(statusCode) \(statusText)",
            "Content-Type: \(media.mimeType)",
            "Content-Length: \(contentLength)",
            "Accept-Ranges: bytes",
            "Content-Disposition: inline; filename*=UTF-8''\(encodedName)",
            "Connection: close"
        ]
        if statusCode == 206 {
            headerLines.append("Content-Range: bytes \(start)-\(end)/\(totalSize)")
        }
        let headerStr = headerLines.joined(separator: "\r\n") + "\r\n\r\n"

        guard let handle = try? FileHandle(forReadingFrom: media.fileURL) else {
            sendJSON(conn: conn, status: 500, object: ["ok": false, "error": "cannot_open_file"])
            return
        }

        do {
            try handle.seek(toOffset: UInt64(start))
        } catch {
            try? handle.close()
            sendJSON(conn: conn, status: 500, object: ["ok": false, "error": "seek_failed"])
            return
        }

        let headerData = Data(headerStr.utf8)
        conn.send(content: headerData, completion: .contentProcessed { [weak self] err in
            if err != nil {
                try? handle.close()
                conn.cancel()
                return
            }
            self?.sendNextChunk(conn: conn, handle: handle, remaining: contentLength)
        })
    }

    private func sendNextChunk(conn: NWConnection, handle: FileHandle, remaining: Int64) {
        if remaining <= 0 {
            try? handle.close()
            conn.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
                conn.cancel()
            })
            return
        }

        let chunkSize = Int(min(remaining, 256 * 1024))
        let chunk: Data
        do {
            chunk = try handle.read(upToCount: chunkSize) ?? Data()
        } catch {
            try? handle.close()
            conn.cancel()
            return
        }

        if chunk.isEmpty {
            try? handle.close()
            conn.cancel()
            return
        }

        let nextRemaining = remaining - Int64(chunk.count)
        conn.send(content: chunk, isComplete: nextRemaining <= 0, completion: .contentProcessed { [weak self] err in
            if err != nil || nextRemaining <= 0 {
                try? handle.close()
                conn.cancel()
                return
            }
            self?.sendNextChunk(conn: conn, handle: handle, remaining: nextRemaining)
        })
    }

    // MARK: Response Helpers

    private func parseJSONObject(_ data: Data) -> [String: Any] {
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private func sendJSON(conn: NWConnection, status: Int, object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{\"ok\":false}".utf8)
        sendData(conn: conn, status: status, contentType: "application/json; charset=utf-8", data: data, cacheControl: "no-store")
    }

    private func sendEncodable<T: Encodable>(conn: NWConnection, status: Int, value: T) {
        let data = (try? JSONEncoder().encode(value)) ?? Data("{\"ok\":false}".utf8)
        sendData(conn: conn, status: status, contentType: "application/json; charset=utf-8", data: data, cacheControl: "no-store")
    }

    private func sendData(conn: NWConnection, status: Int, contentType: String, data: Data, cacheControl: String) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        default: reason = "Error"
        }

        let header = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: \(contentType)",
            "Content-Length: \(data.count)",
            "Cache-Control: \(cacheControl)",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")

        var packet = Data(header.utf8)
        packet.append(data)
        conn.send(content: packet, isComplete: true, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}
