import Foundation

public struct SyncResultSummary: Sendable {
    public let mergedItems: Int
    public let mergedProgress: Int
    public let downloadedCovers: Int

    public init(mergedItems: Int, mergedProgress: Int, downloadedCovers: Int) {
        self.mergedItems = mergedItems
        self.mergedProgress = mergedProgress
        self.downloadedCovers = downloadedCovers
    }
}

private actor CloudSyncCoordinator {
    private var inFlight = false
    private var debounceTask: Task<Void, Never>?

    func pull(store: AppStore, quark: QuarkClient) async -> SyncResultSummary? {
        guard quark.hasCookie else { return nil }
        while inFlight { try? await Task.sleep(nanoseconds: 100_000_000) }
        inFlight = true
        defer { inFlight = false }

        do {
            guard let json = try await quark.downloadSyncSnapshot(), !json.isEmpty else { return nil }
            let res = try LibrarySyncService.importSyncJson(json, store: store)
            store.config.lastCloudSyncAt = JsonHelper.nowMs()
            store.saveConfig()
            return res
        } catch {
            store.log("pullFromQuarkCloud failed: \(error.localizedDescription)")
            return nil
        }
    }

    func push(store: AppStore, quark: QuarkClient, forceIfEmpty: Bool) async -> Bool {
        guard quark.hasCookie else { return false }
        if !forceIfEmpty && !store.config.autoCloudSync { return false }
        if !forceIfEmpty && store.library.isEmpty && store.progress.isEmpty && store.config.scanRoots.isEmpty {
            return false
        }
        while inFlight { try? await Task.sleep(nanoseconds: 100_000_000) }
        inFlight = true
        defer { inFlight = false }

        do {
            if let remoteJson = try await quark.downloadSyncSnapshot(), !remoteJson.isEmpty {
                try LibrarySyncService.importSyncJson(remoteJson, store: store)
            }
            let json = LibrarySyncService.buildExportJson(store: store)
            _ = try await quark.uploadSyncSnapshot(json)
            store.config.lastCloudSyncAt = JsonHelper.nowMs()
            store.saveConfig()
            return true
        } catch {
            store.log("pushToQuarkCloud failed: \(error.localizedDescription)")
            return false
        }
    }

    func scheduleDebouncedPush(store: AppStore, quark: QuarkClient) {
        guard quark.hasCookie, store.config.autoCloudSync else { return }
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled else { return }
            _ = await push(store: store, quark: quark, forceIfEmpty: false)
        }
    }
}

/// Cross-platform QuarkBox library sync engine (Windows / Android / macOS / iOS).
/// Schema: `quarkbox-sync-v1`. Strictly excludes all cookies, tokens, and API keys!
public enum LibrarySyncService {
    public static let schemaVersion = "quarkbox-sync-v1"
    private static let coordinator = CloudSyncCoordinator()

    public static func buildExportJson(store: AppStore) -> String {
        let roots: [[String: Any]] = store.config.scanRoots.map { r in
            [
                "provider": r.provider.isEmpty ? "quark" : r.provider,
                "fid": r.fid,
                "name": r.name,
                "path": r.path
            ]
        }

        var itemsArr: [[String: Any]] = []
        for it in store.library {
            var d = store.serializeMediaItem(it)
            d.removeValue(forKey: "cover")
            d.removeValue(forKey: "coverLocal")
            if var md = d["meta"] as? [String: Any] {
                md.removeValue(forKey: "cover")
                md.removeValue(forKey: "coverLocal")
                d["meta"] = md
            }
            if let localPath = store.resolveLocalCoverPath(for: it), !localPath.path.isEmpty {
                d["coverFile"] = URL(fileURLWithPath: localPath).lastPathComponent
            }
            itemsArr.append(d)
        }

        var progObj: [String: Any] = [:]
        for (k, v) in store.progress {
            var fObj: [String: Any] = [:]
            for (fk, fp) in v.files {
                fObj[fk] = ["time": fp.time, "duration": fp.duration, "at": fp.at]
            }
            progObj[k] = ["lastFid": v.lastFid, "lastAt": v.lastAt, "files": fObj]
        }

        let payload: [String: Any] = [
            "schema": schemaVersion,
            "exportedAt": JsonHelper.nowMs(),
            "scanRoots": roots,
            "library": itemsArr,
            "progress": progObj
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "{}"
    }

    @discardableResult
    public static func importSyncJson(_ jsonText: String, store: AppStore) throws -> SyncResultSummary {
        guard let data = jsonText.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuarkError.apiError("同步 JSON 格式无效")
        }

        // 1. Merge scanRoots
        var roots = store.config.scanRoots
        var existingRootKeys = Set(roots.map { "\($0.provider.isEmpty ? "quark" : $0.provider):\($0.fid)" })
        for rObj in JsonHelper.list(root, "scanRoots") {
            guard let rd = rObj as? [String: Any] else { continue }
            let fid = JsonHelper.str(rd, "fid")
            if fid.isEmpty { continue }
            let prov = JsonHelper.str(rd, "provider", "quark")
            let k = "\(prov.isEmpty ? "quark" : prov):\(fid)"
            if existingRootKeys.insert(k).inserted {
                roots.append(ScanRoot(
                    fid: fid,
                    name: JsonHelper.str(rd, "name", fid),
                    path: JsonHelper.str(rd, "path", "/"),
                    provider: prov.isEmpty ? "quark" : prov
                ))
            }
        }
        store.config.scanRoots = roots

        // 2. Smart merge library
        var current = store.library
        var byId: [String: Int] = [:]
        var byKey: [String: Int] = [:]
        for (idx, it) in current.enumerated() {
            if !it.id.isEmpty { byId[it.id] = idx }
            if !it.key.isEmpty { byKey[it.key.lowercased()] = idx }
        }

        var mergedItems = 0
        for obj in JsonHelper.list(root, "library") {
            guard let d = obj as? [String: Any] else { continue }
            var inc = store.parseMediaItem(d)
            if inc.id.isEmpty { continue }
            inc.cover = ""
            if var m = inc.meta {
                m.cover = ""
                inc.meta = m
            }

            if let existingIdx = byId[inc.id] ?? byKey[inc.key.lowercased()] {
                let cur = current[existingIdx]
                let preferIncoming = (inc.manualLocked && !cur.manualLocked)
                    || (inc.updatedAt > cur.updatedAt)
                    || (cur.meta == nil && inc.meta != nil)
                if preferIncoming {
                    var merged = inc
                    if cur.manualLocked && !inc.manualLocked {
                        merged.manualLocked = true
                    }
                    let sameMeta = cur.meta?.title == merged.meta?.title
                        && cur.meta?.doubanId == merged.meta?.doubanId
                        && cur.meta?.year == merged.meta?.year
                    if merged.cover.isEmpty && !cur.cover.isEmpty && sameMeta {
                        merged.cover = cur.cover
                    }
                    current[existingIdx] = merged
                    mergedItems += 1
                }
            } else {
                byId[inc.id] = current.count
                if !inc.key.isEmpty { byKey[inc.key.lowercased()] = current.count }
                current.append(inc)
                mergedItems += 1
            }
        }
        store.library = current
        store.saveLibrary()

        // 3. Merge progress (supports both nested {lastFid, lastAt, files} and flat Android WatchProgress)
        var mergedProg = 0
        if let pDict = JsonHelper.dict(root, "progress") {
            for (itemId, val) in pDict {
                guard let pd = val as? [String: Any] else { continue }
                if let filesDict = JsonHelper.dict(pd, "files") {
                    let current = store.progress[itemId]
                    var ip = current ?? ItemProgress()
                    for (fid, value) in filesDict where !fid.isEmpty {
                        guard let fd = value as? [String: Any] else { continue }
                        let at = JsonHelper.int64Val(fd, "at")
                        if let local = ip.files[fid], local.at >= at { continue }
                        ip.files[fid] = FileProgress(
                            time: JsonHelper.doubleVal(fd, "time"),
                            duration: JsonHelper.doubleVal(fd, "duration"),
                            at: at
                        )
                    }

                    // A device may retain a last-played marker without its file record.
                    let incAt = JsonHelper.int64Val(pd, "lastAt")
                    if incAt > ip.lastAt || (incAt == ip.lastAt && ip.lastFid.isEmpty) {
                        ip.lastFid = JsonHelper.str(pd, "lastFid")
                        ip.lastAt = incAt
                    }
                    if let latest = ip.files.max(by: {
                        ($0.value.at, $0.key) < ($1.value.at, $1.key)
                    }), latest.value.at > ip.lastAt || (latest.value.at == ip.lastAt && ip.lastFid.isEmpty) {
                        ip.lastFid = latest.key
                        ip.lastAt = latest.value.at
                    }
                    if current != ip {
                        store.progress[itemId] = ip
                        mergedProg += 1
                    }
                } else {
                    let fid = JsonHelper.str(pd, "fid")
                    let posSec = JsonHelper.doubleVal(pd, "positionMs") / 1000.0
                    let durSec = JsonHelper.doubleVal(pd, "durationMs") / 1000.0
                    let upAt = JsonHelper.int64Val(pd, "updatedAt")
                    let curAt = store.progress[itemId]?.lastAt ?? 0
                    if !fid.isEmpty && (store.progress[itemId] == nil || upAt > curAt) {
                        var ip = store.progress[itemId] ?? ItemProgress()
                        ip.lastFid = fid
                        ip.lastAt = upAt
                        ip.files[fid] = FileProgress(time: posSec, duration: durSec, at: upAt)
                        store.progress[itemId] = ip
                        mergedProg += 1
                    }
                }
            }
        }
        store.saveConfig()
        store.saveProgressMap()
        return SyncResultSummary(mergedItems: mergedItems, mergedProgress: mergedProg, downloadedCovers: 0)
    }

    public static func pullFromQuarkCloud(store: AppStore, quark: QuarkClient) async -> SyncResultSummary? {
        await coordinator.pull(store: store, quark: quark)
    }

    @discardableResult
    public static func pushToQuarkCloud(store: AppStore, quark: QuarkClient, forceIfEmpty: Bool = false) async -> Bool {
        await coordinator.push(store: store, quark: quark, forceIfEmpty: forceIfEmpty)
    }

    public static func scheduleCloudPush(store: AppStore, quark: QuarkClient) {
        Task {
            await coordinator.scheduleDebouncedPush(store: store, quark: quark)
        }
    }
}
