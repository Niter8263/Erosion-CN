//
//  AdCaptureView.swift
//  Erosion
//
//  广告缓存自动捕获（快照差集 + 体积内容盲扫）
//
//  设计说明：
//  iOS 不允许一个 App 在后台监视另一个 App 的容器，Erosion 切到后台数秒内就会被挂起，
//  也没有文件系统事件 API 可用。所以这里用等效方案：
//    ① 进入页面时对目标容器做一次全量快照（路径 / 大小 / mtime）；
//    ② 你去打开目标 App，让开屏广告出现；
//    ③ 切回 Erosion 时自动重新扫描并做差集，窗口期内新增或变更的目录就是广告缓存。
//  另外提供「盲扫」模式：不做差集，直接按目录名、图片/视频占比、体积打分，
//  用于广告已经缓存好、启动不再写盘的情况。
//
//  本文件为独立新增文件，工程使用 PBXFileSystemSynchronizedRootGroup，
//  放入 Erosion/ 目录即会被自动编译，无需修改 project.pbxproj。
//

import SwiftUI
import Foundation
import Darwin
import UniformTypeIdentifiers

// MARK: - 模型

nonisolated struct AdCaptureFileMeta: Codable, Hashable, Sendable {
    var size: Int64
    var mtime: Double
    var isDir: Bool
}

nonisolated struct AdCaptureSnapshot: Codable, Sendable {
    var containerPath: String
    var bundleID: String
    var displayTitle: String
    var createdAt: Date
    var files: [String: AdCaptureFileMeta]
}

nonisolated struct AdCaptureAppOption: Identifiable, Hashable, Sendable {
    var id: String { containerPath }
    let containerPath: String
    let bundleID: String
    let displayTitle: String
    let isAppGroup: Bool
}

nonisolated enum AdCaptureReason: String, Hashable, Sendable {
    case keyword
    case newDirectory
    case newFiles
    case media
    case config
    case bulky

    func text(isEn: Bool) -> String {
        switch self {
        case .keyword:      return isEn ? "Ad keyword in name" : "目录名命中广告特征"
        case .newDirectory: return isEn ? "Created during launch" : "启动期间新建目录"
        case .newFiles:     return isEn ? "New files written" : "启动期间写入新文件"
        case .media:        return isEn ? "Contains images / video" : "含图片 / 视频素材"
        case .config:       return isEn ? "Contains config file" : "含 json / plist 配置"
        case .bulky:        return isEn ? "Large payload" : "体积偏大"
        }
    }
}

nonisolated enum AdCaptureSource: String, Hashable, Sendable {
    case diff
    case blind
}

nonisolated struct AdCaptureHit: Identifiable, Hashable, Sendable {
    var id: String { fullPath }
    let relPath: String
    let fullPath: String
    let score: Int
    let bytes: Int64
    let fileCount: Int
    let newest: Date
    let reasons: [AdCaptureReason]
    let source: AdCaptureSource
}

// MARK: - 取消令牌

nonisolated final class AdCaptureCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }
}

// MARK: - 扫描引擎

nonisolated enum AdCaptureEngine {

    /// 与官方扫描保持一致：只看这四个根目录，避免钻进系统快照 / WebKit 等无关区域
    static let scanRoots = ["Documents", "Library/Caches", "Library/Application Support", "tmp"]

    private static let imageExts: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp", "tiff"]
    private static let videoExts: Set<String> = ["mp4", "mov", "m4v", "avi"]
    private static let configExts: Set<String> = ["json", "plist", "xml", "yaml", "yml"]

    /// 日志 / 崩溃 / 数据库类文件：目录里这类文件占多数时判定为噪音
    private static let logishExts: Set<String> = [
        "log", "txt", "crash", "ips", "diag", "trace", "db", "sqlite",
        "sqlite3", "wal", "shm", "realm", "tmp", "lock", "plist~"
    ]

    /// 强命中的广告特征词（子串匹配）
    private static let adKeywords: [String] = [
        "splash", "launchad", "launch_ad", "openscreenad", "open_screen_ad",
        "adcache", "ad_cache", "adscache", "ads_cache", "startupad", "bootad",
        "advert", "pangle", "gdt", "csj", "tanx", "kwad", "ksad", "buad",
        "jadyun", "sigmob", "mintegral", "topon", "anythink", "tradplus",
        "applovin", "unityads", "vungle", "ironsource", "chartboost", "inmobi",
        "admob", "googlemobileads", "gromore", "beizi", "octopus", "sakuraad",
        "wb_ad", "wbad", "zhad", "xyad", "qmad", "xmlyad"
    ]

    /// 日志 / 埋点 / 网络缓存等噪音目录（按词元匹配，避免 login 被当成 log）
    private static let noiseTokens: Set<String> = [
        "log", "logs", "crash", "crashes", "crashreporter", "telemetry",
        "analytics", "metrics", "apm", "bugly", "firebase", "crashlytics",
        "umeng", "sensors", "mmkv", "nsurlsessiond", "webkit", "cookies",
        "httpstorages", "snapshot", "snapshots", "fscacheddata", "preferences",
        "downloads", "download", "uploads", "upload", "database", "databases",
        "sdcache", "sdwebimage", "kingfisher", "yycache",
        // 标准根目录本身不该成为候选（只有散落文件直接落在这里时才会出现）
        "documents", "library", "caches", "tmp", "temps", "application"
    ]

    // MARK: 快照

    static func walk(
        containerURL: URL,
        maxDepth: Int = 4,
        token: AdCaptureCancelToken? = nil
    ) -> [String: AdCaptureFileMeta] {
        var out: [String: AdCaptureFileMeta] = [:]
        let rootPath = containerURL.standardizedFileURL.path

        for root in scanRoots {
            if token?.isCancelled == true { break }
            let start = (rootPath as NSString).appendingPathComponent(root)
            var st = stat()
            guard lstat(start, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            walkDir(path: start, rootPath: rootPath, depth: 1, maxDepth: maxDepth, out: &out, token: token)
        }
        return out
    }

    private static func walkDir(
        path: String,
        rootPath: String,
        depth: Int,
        maxDepth: Int,
        out: inout [String: AdCaptureFileMeta],
        token: AdCaptureCancelToken?
    ) {
        if token?.isCancelled == true { return }
        if depth > maxDepth { return }
        if out.count > 150_000 { return }

        guard let names = try? fm.contentsOfDirectory(atPath: path) else { return }

        for name in names {
            if token?.isCancelled == true { return }
            if name == "." || name == ".." { continue }

            let full = (path as NSString).appendingPathComponent(name)
            var st = stat()
            guard lstat(full, &st) == 0 else { continue }

            let fmt = st.st_mode & S_IFMT
            if fmt == S_IFLNK { continue }

            let rel: String
            if full.count > rootPath.count + 1 {
                rel = String(full.dropFirst(rootPath.count + 1))
            } else {
                rel = name
            }

            let isDir = (fmt == S_IFDIR)
            let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000

            out[rel] = AdCaptureFileMeta(
                size: isDir ? 0 : Int64(st.st_size),
                mtime: mtime,
                isDir: isDir
            )

            if isDir {
                walkDir(path: full, rootPath: rootPath, depth: depth + 1, maxDepth: maxDepth, out: &out, token: token)
            }
        }
    }

    // MARK: 差集

    private struct DirDelta {
        var added = 0
        var changed = 0
        var bytes: Int64 = 0
        var newest: Double = 0
        var images = 0
        var videos = 0
        var configs = 0
        var logFiles = 0
        var isNewDir = false
    }

    static func diff(
        old: [String: AdCaptureFileMeta],
        new: [String: AdCaptureFileMeta],
        containerPath: String
    ) -> [AdCaptureHit] {
        var deltas: [String: DirDelta] = [:]

        for (rel, meta) in new {
            let previous = old[rel]
            let isNew = (previous == nil)
            let isChanged = previous.map { $0.size != meta.size || abs($0.mtime - meta.mtime) > 0.5 } ?? false
            guard isNew || isChanged else { continue }

            if meta.isDir {
                if isNew {
                    var d = deltas[rel] ?? DirDelta()
                    d.isNewDir = true
                    d.newest = max(d.newest, meta.mtime)
                    deltas[rel] = d
                }
                continue
            }

            let parent = (rel as NSString).deletingLastPathComponent
            guard !parent.isEmpty else { continue }   // 容器根目录下的散落文件不处理

            var d = deltas[parent] ?? DirDelta()
            if isNew { d.added += 1 } else { d.changed += 1 }
            d.bytes += meta.size
            d.newest = max(d.newest, meta.mtime)

            let ext = (rel as NSString).pathExtension.lowercased()
            if imageExts.contains(ext) { d.images += 1 }
            else if videoExts.contains(ext) { d.videos += 1 }
            else if configExts.contains(ext) { d.configs += 1 }
            else if logishExts.contains(ext) { d.logFiles += 1 }

            deltas[parent] = d
        }

        var hits: [AdCaptureHit] = []
        for (rel, d) in deltas {
            let name = (rel as NSString).lastPathComponent
            let scored = score(
                name: name,
                bytes: d.bytes,
                images: d.images,
                videos: d.videos,
                configs: d.configs,
                logFiles: d.logFiles,
                isNewDir: d.isNewDir,
                added: d.added
            )
            guard !scored.noisy, scored.score > 0 else { continue }
            guard d.added > 0 || d.changed > 0 || d.isNewDir else { continue }

            hits.append(
                AdCaptureHit(
                    relPath: rel,
                    fullPath: (containerPath as NSString).appendingPathComponent(rel),
                    score: scored.score,
                    bytes: d.bytes,
                    fileCount: d.added + d.changed,
                    newest: Date(timeIntervalSince1970: d.newest),
                    reasons: scored.reasons,
                    source: .diff
                )
            )
        }

        return hits.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.bytes > rhs.bytes
        }
    }

    // MARK: 盲扫

    static func blindScan(
        containerURL: URL,
        maxDepth: Int = 4,
        token: AdCaptureCancelToken? = nil
    ) -> [AdCaptureHit] {
        struct Stats {
            var bytes: Int64 = 0
            var files = 0
            var images = 0
            var videos = 0
            var configs = 0
            var logFiles = 0
            var newest: Double = 0
        }

        var stats: [String: Stats] = [:]
        let rootPath = containerURL.standardizedFileURL.path

        func accumulate(path: String, depth: Int) {
            if token?.isCancelled == true { return }
            if depth > maxDepth { return }
            guard let names = try? fm.contentsOfDirectory(atPath: path) else { return }

            for name in names {
                if name == "." || name == ".." { continue }
                let full = (path as NSString).appendingPathComponent(name)

                var st = stat()
                guard lstat(full, &st) == 0 else { continue }

                let fmt = st.st_mode & S_IFMT
                if fmt == S_IFLNK { continue }

                let rel: String
                if full.count > rootPath.count + 1 {
                    rel = String(full.dropFirst(rootPath.count + 1))
                } else {
                    rel = name
                }

                let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000

                if fmt == S_IFDIR {
                    accumulate(path: full, depth: depth + 1)
                    continue
                }

                let parent = (rel as NSString).deletingLastPathComponent
                guard !parent.isEmpty else { continue }

                var s = stats[parent] ?? Stats()
                s.files += 1
                s.bytes += Int64(st.st_size)
                s.newest = max(s.newest, mtime)

                let ext = (rel as NSString).pathExtension.lowercased()
                if imageExts.contains(ext) { s.images += 1 }
                else if videoExts.contains(ext) { s.videos += 1 }
                else if configExts.contains(ext) { s.configs += 1 }
                else if logishExts.contains(ext) { s.logFiles += 1 }

                stats[parent] = s
            }
        }

        for root in scanRoots {
            if token?.isCancelled == true { break }
            let start = (rootPath as NSString).appendingPathComponent(root)
            var st = stat()
            guard lstat(start, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            accumulate(path: start, depth: 1)
        }

        var hits: [AdCaptureHit] = []
        for (rel, s) in stats {
            let name = (rel as NSString).lastPathComponent
            let scored = score(
                name: name,
                bytes: s.bytes,
                images: s.images,
                videos: s.videos,
                configs: s.configs,
                logFiles: s.logFiles,
                isNewDir: false,
                added: 0
            )
            guard !scored.noisy, scored.score > 0 else { continue }
            // 盲扫只保留有素材或配置、且体积不寒酸的目录
            guard s.images + s.videos + s.configs > 0 else { continue }
            guard s.bytes >= 64 * 1024 else { continue }

            hits.append(
                AdCaptureHit(
                    relPath: rel,
                    fullPath: (rootPath as NSString).appendingPathComponent(rel),
                    score: scored.score,
                    bytes: s.bytes,
                    fileCount: s.files,
                    newest: Date(timeIntervalSince1970: s.newest),
                    reasons: scored.reasons,
                    source: .blind
                )
            )
        }

        let sorted = hits.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.bytes > rhs.bytes
        }
        return Array(sorted.prefix(40))
    }

    // MARK: 打分

    private static func score(
        name: String,
        bytes: Int64,
        images: Int,
        videos: Int,
        configs: Int,
        logFiles: Int,
        isNewDir: Bool,
        added: Int
    ) -> (score: Int, reasons: [AdCaptureReason], noisy: Bool) {

        let lowered = name.lowercased()

        // 噪音目录直接判负，避免 log / 埋点干扰
        let tokens = lowered
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        if tokens.contains(where: { noiseTokens.contains($0) }) {
            return (0, [], true)
        }
        if lowered.hasPrefix(".com.apple.") || lowered == "cache.db" {
            return (0, [], true)
        }

        // 名字正常但内容全是 .log / .crash / 数据库文件，同样判为噪音
        let interesting = images + videos + configs
        if logFiles > 0 && logFiles >= max(1, interesting) {
            return (0, [], true)
        }

        var value = 0
        var reasons: [AdCaptureReason] = []

        if adKeywords.contains(where: { lowered.contains($0) }) {
            value += 60
            reasons.append(.keyword)
        }
        if isNewDir {
            value += 25
            reasons.append(.newDirectory)
        }
        if added > 0 {
            value += 10
            reasons.append(.newFiles)
        }
        if images > 0 || videos > 0 {
            value += 20
            reasons.append(.media)
        }
        if configs > 0 {
            value += 10
            reasons.append(.config)
        }
        if bytes > 2_000_000 {
            value += 20
            reasons.append(.bulky)
        } else if bytes > 512_000 {
            value += 10
            reasons.append(.bulky)
        }

        return (value, reasons, false)
    }
}

// MARK: - 页面

struct AdCaptureView: View {

    private enum Phase {
        case idle
        case waiting
        case done
    }

    @Environment(\.scenePhase) private var scenePhase

    @State private var appOptions: [AdCaptureAppOption] = []
    @State private var isLoadingApps = false
    @State private var loadError: String?
    @State private var showAppPicker = false
    @State private var selected: AdCaptureAppOption?

    @State private var phase: Phase = .idle
    @State private var snapshot: AdCaptureSnapshot?
    @State private var hits: [AdCaptureHit] = []
    @State private var blindHits: [AdCaptureHit] = []
    @State private var isScanning = false
    @State private var statusText = ""
    @State private var token: AdCaptureCancelToken?

    private static let snapshotFileName = "erosion_adcapture_snapshot.json"

    private static var isEn: Bool { LocalizationManager.isEnglish }

    var body: some View {
        List {
            targetSection
            howItWorksSection

            if isScanning {
                scanningSection
            } else {
                actionSection
            }

            if !hits.isEmpty {
                resultSection(
                    title: Self.isEn ? "Written during launch (diff)" : "本次启动写入（差集）",
                    symbol: "clock.arrow.circlepath",
                    items: hits
                )
            }

            if !blindHits.isEmpty {
                resultSection(
                    title: Self.isEn ? "Blind scan candidates" : "盲扫候选（按可疑度）",
                    symbol: "magnifyingglass.circle",
                    items: blindHits
                )
            }

            if hits.isEmpty && blindHits.isEmpty && phase == .done {
                Section {
                    Text(Self.isEn
                         ? "Nothing looked like an ad cache. The splash ad may be loaded straight from memory, or the app simply did not write to disk this time."
                         : "没找到像广告缓存的东西。可能开屏广告是纯联网实时加载、没有落盘，或者这次启动什么都没写。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(Self.isEn ? "Ad Cache Capture" : "广告缓存捕获")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showAppPicker) {
            AdCaptureAppPickerSheet(
                options: appOptions,
                isLoading: isLoadingApps,
                errorText: loadError,
                onRetry: { loadAppOptionsIfNeeded(force: true) },
                selection: $selected
            )
        }
        .onAppear {
            restoreSnapshotIfNeeded()
            loadAppOptionsIfNeeded()
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            autoCompareIfNeeded()
        }
    }

    // MARK: 分区

    private var targetSection: some View {
        Section {
            Button {
                showAppPicker = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: selected?.isAppGroup == true ? "person.3" : "square.grid.2x2")
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selected?.displayTitle ?? (Self.isEn ? "Choose an app" : "选择应用"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        if let selected {
                            Text(selected.bundleID)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text(Self.isEn ? "Tap to pick the app you want to inspect" : "点一下选择要排查的 App")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 2)
            }
        } header: {
            HeaderLabel(Self.isEn ? "Target" : "目标应用", symbol: "scope")
        } footer: {
            if let error = loadError {
                Text(error).foregroundStyle(.red)
            }
        }
    }

    private var howItWorksSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text(Self.isEn
                         ? "iOS suspends Erosion as soon as you switch apps and offers no file-system events, so live monitoring is impossible. This page takes a snapshot, lets you go trigger the ad, then diffs when you come back."
                         : "iOS 在你切走后会立即挂起 Erosion，也没有文件系统事件可用，所以做不到真正的后台监听。这里改成：进页先拍一张快照 → 你去开 App 触发广告 → 切回来时自动对比。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                }

                Label {
                    Text(Self.isEn
                         ? "If the ad is already cached, launching writes nothing and the diff will be empty — use Blind scan instead."
                         : "如果广告早已缓存，启动时不会写盘，差集就是空的——这时用「盲扫」按体积和内容找。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var scanningSection: some View {
        Section {
            HStack(spacing: 10) {
                ProgressView()
                Text(statusText).foregroundStyle(.secondary)
                Spacer()
                Button(role: .destructive) {
                    token?.cancel()
                } label: {
                    Text(Self.isEn ? "Stop" : "停止")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.borderless)
            }
            .padding(.vertical, 4)
        }
    }

    private var actionSection: some View {
        Section {
            Button {
                startSnapshot()
            } label: {
                Label(Self.isEn ? "① Snapshot and go trigger the ad" : "① 采样，然后去开 App 触发广告", systemImage: "camera.aperture")
            }
            .disabled(selected == nil || isScanning)

            Button {
                runCompare()
            } label: {
                Label(Self.isEn ? "② I'm back — compare" : "② 我回来了，开始对比", systemImage: "arrow.left.arrow.right")
            }
            .disabled(snapshot == nil || isScanning)

            Button {
                startBlindScan()
            } label: {
                Label(Self.isEn ? "Blind scan (size + content)" : "盲扫（按体积和内容）", systemImage: "magnifyingglass")
            }
            .disabled(selected == nil || isScanning)
        } header: {
            HeaderLabel(Self.isEn ? "Actions" : "操作", symbol: "play.circle")
        } footer: {
            if phase == .waiting {
                Text(Self.isEn
                     ? "Snapshot saved. Switch to the target app now, wait for the splash ad, then come back — comparison starts automatically."
                     : "快照已保存。现在切到目标 App，等开屏广告出现后切回来，会自动开始对比。")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func resultSection(title: String, symbol: String, items: [AdCaptureHit]) -> some View {
        Section {
            ForEach(items) { hit in
                hitRow(hit)
            }
        } header: {
            HeaderLabel("\(title) · \(items.count)", symbol: symbol)
        }
    }

    private func hitRow(_ hit: AdCaptureHit) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(hit.relPath)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(2)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Text("\(hit.score)")
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(scoreColor(hit.score).opacity(0.16), in: Capsule())
                    .foregroundStyle(scoreColor(hit.score))
                    .fixedSize()
            }

            HStack(spacing: 10) {
                Text(ByteCountFormatter.string(fromByteCount: hit.bytes, countStyle: .file))
                if hit.fileCount > 0 {
                    Text(Self.isEn ? "\(hit.fileCount) file(s)" : "\(hit.fileCount) 个文件")
                }
                Text(timeText(hit.newest))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            if !hit.reasons.isEmpty {
                Text(hit.reasons.map { $0.text(isEn: Self.isEn) }.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }

            HStack(spacing: 14) {
                NavigationLink {
                    FileBrowserView(path: URL(fileURLWithPath: hit.fullPath), shouldGrant: true)
                } label: {
                    Text(Self.isEn ? "Browse" : "查看目录")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)

                Button {
                    addToWatchList(hit)
                } label: {
                    Label(
                        isWatched(hit)
                            ? (Self.isEn ? "Watched" : "已在锁死列表")
                            : (Self.isEn ? "Add to Ad Blocker" : "加入锁死列表"),
                        systemImage: isWatched(hit) ? "checkmark.shield.fill" : "lock.shield"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .disabled(isWatched(hit))
            }
            .padding(.top, 2)
        }
        .padding(.vertical, 3)
    }

    // MARK: 动作

    private func loadAppOptionsIfNeeded(force: Bool = false) {
        if !force {
            guard appOptions.isEmpty, !isLoadingApps else { return }
        }
        guard !isLoadingApps else { return }

        isLoadingApps = true
        loadError = nil
        if force { appOptions = [] }

        let selfBID = Bundle.main.bundleIdentifier ?? "com.jbdotparty.Erosion"

        // 三级兜底解析 Bundle ID：
        // 1. CSStore 已有的容器图谱（不触发发现）
        // 2. CSStore 允许触发发现（首次进入时快照可能还没加载，这一步是关键）
        // 3. 直接读容器目录的 xattr
        // 都失败时用容器 UUID 兜底，保证列表永远不为空，也不会漏条目。
        DispatchQueue.global(qos: .userInitiated).async {
            var discovered: [(path: String, bid: String, isGroup: Bool)] = []
            var seenKeys = Set<String>()
            var rawAppCount = 0
            var rawGroupCount = 0
            var resolvedCount = 0

            let roots: [(base: String, isGroup: Bool)] = [
                (FSURL.appContainers.path, false),
                (FSURL.appGroup.path, true)
            ]

            for root in roots {
                var paths = fsHandlers.getDirPaths(root.base)
                if paths.isEmpty {
                    // 枚举接口没给东西时，直接列目录兜一层
                    _ = wq.grantAccess(path: root.base, requireWrite: false)
                    let names = (try? fm.contentsOfDirectory(atPath: root.base)) ?? []
                    paths = names.map { (root.base as NSString).appendingPathComponent($0) }
                }
                if root.isGroup {
                    rawGroupCount = paths.count
                } else {
                    rawAppCount = paths.count
                }

                for raw in paths {
                    let norm = CSStoreEngine.normalizeVarPath(raw)
                    let url = URL(fileURLWithPath: norm)

                    var resolved = CSStoreEngine.shared.bundleID(forContainerPath: norm, allowDiscovery: false)
                    if resolved == nil {
                        // xattr 比触发 CSStore 发现便宜，先试它
                        resolved = getBIDFromXattr(url)
                    }
                    if resolved == nil {
                        resolved = CSStoreEngine.shared.bundleID(forContainerPath: norm, allowDiscovery: true)
                    }
                    if resolved != nil { resolvedCount += 1 }

                    let bid = resolved ?? url.lastPathComponent
                    guard !bid.isEmpty, bid.caseInsensitiveCompare(selfBID) != .orderedSame else {
                        continue
                    }

                    let key = "\(root.isGroup ? "g" : "a"):\(bid.lowercased())"
                    guard seenKeys.insert(key).inserted else { continue }
                    discovered.append((norm, bid, root.isGroup))
                }
            }

            let counts = (rawAppCount, rawGroupCount, resolvedCount)

            DispatchQueue.main.async {
                let options = discovered.map { item -> AdCaptureAppOption in
                    AdCaptureAppOption(
                        containerPath: item.path,
                        bundleID: item.bid,
                        displayTitle: item.isGroup
                            ? Self.groupTitle(item.bid)
                            : AppContainerDirectoryHelper.displayName(for: item.bid),
                        isAppGroup: item.isGroup
                    )
                }.sorted {
                    if $0.isAppGroup != $1.isAppGroup { return !$0.isAppGroup }
                    return $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending
                }

                self.appOptions = options
                self.isLoadingApps = false
                if options.isEmpty {
                    self.loadError = LocalizationManager.isEnglish
                        ? "Scanned \(counts.0) app + \(counts.1) group containers, resolved \(counts.2) Bundle IDs, 0 entries. Check the App Group line in the home log."
                        : "扫到 \(counts.0) 个应用容器、\(counts.1) 个共享组，解析出 \(counts.2) 个 Bundle ID，最终可用 0 条。请去主页日志看 App Group 那行是否为空。"
                }
            }
        }
    }

    private func startSnapshot() {
        guard let target = selected else { return }
        isScanning = true
        hits = []
        blindHits = []
        statusText = Self.isEn ? "Scanning container…" : "正在扫描容器…"

        let newToken = AdCaptureCancelToken()
        token = newToken

        DispatchQueue.global(qos: .userInitiated).async {
            _ = wq.grantAccess(path: target.containerPath, requireWrite: false)
            let files = AdCaptureEngine.walk(
                containerURL: URL(fileURLWithPath: target.containerPath),
                maxDepth: 4,
                token: newToken
            )

            let snap = AdCaptureSnapshot(
                containerPath: target.containerPath,
                bundleID: target.bundleID,
                displayTitle: target.displayTitle,
                createdAt: Date(),
                files: files
            )

            DispatchQueue.main.async {
                self.isScanning = false
                self.token = nil
                if newToken.isCancelled {
                    self.statusText = ""
                    return
                }
                self.snapshot = snap
                self.phase = .waiting
                self.statusText = ""
                self.saveSnapshot(snap)
                Haptic.shared.notify(.success)
            }
        }
    }

    private func runCompare() {
        guard let snap = snapshot else { return }
        isScanning = true
        statusText = Self.isEn ? "Comparing…" : "正在对比…"

        let newToken = AdCaptureCancelToken()
        token = newToken

        DispatchQueue.global(qos: .userInitiated).async {
            _ = wq.grantAccess(path: snap.containerPath, requireWrite: false)
            let files = AdCaptureEngine.walk(
                containerURL: URL(fileURLWithPath: snap.containerPath),
                maxDepth: 4,
                token: newToken
            )
            let result = AdCaptureEngine.diff(
                old: snap.files,
                new: files,
                containerPath: snap.containerPath
            )

            DispatchQueue.main.async {
                self.isScanning = false
                self.token = nil
                if newToken.isCancelled {
                    self.statusText = ""
                    return
                }
                self.hits = result
                self.phase = .done
                self.statusText = ""
                if !result.isEmpty {
                    Haptic.shared.notify(.success)
                }
            }
        }
    }

    private func startBlindScan() {
        guard let target = selected else { return }
        isScanning = true
        hits = []
        blindHits = []
        statusText = Self.isEn ? "Blind scanning…" : "正在盲扫…"

        let newToken = AdCaptureCancelToken()
        token = newToken

        DispatchQueue.global(qos: .userInitiated).async {
            _ = wq.grantAccess(path: target.containerPath, requireWrite: false)
            let result = AdCaptureEngine.blindScan(
                containerURL: URL(fileURLWithPath: target.containerPath),
                maxDepth: 4,
                token: newToken
            )

            DispatchQueue.main.async {
                self.isScanning = false
                self.token = nil
                if newToken.isCancelled {
                    self.statusText = ""
                    return
                }
                self.blindHits = result
                self.phase = .done
                self.statusText = ""
            }
        }
    }

    private func addToWatchList(_ hit: AdCaptureHit) {
        let url = URL(fileURLWithPath: hit.fullPath)
        let owner = (try? fm.attributesOfItem(atPath: hit.fullPath)[.ownerAccountName] as? String) ?? ""

        guard AdCustomWatchStore.shared.canAddAsCustomTarget(url: url, owner: owner) else {
            Alertinator.shared.alert(
                title: Self.isEn ? "Blocked by safety policy" : "被安全策略拦截",
                body: Self.isEn
                    ? "This path is a protected directory, a container root, or an unsupported file type."
                    : "该路径属于受保护目录、容器根目录，或不受支持的文件类型。"
            )
            return
        }

        let canon = AdCustomWatchStore.canonicalVarPath(url.standardizedFileURL.path)
        AdCustomWatchStore.shared.addValidatedRule(canonicalPath: canon, note: hit.relPath)
        Haptic.shared.notify(.success)

        Alertinator.shared.alert(
            title: Self.isEn ? "Added to Ad Blocker" : "已加入广告锁死列表",
            body: Self.isEn
                ? "Find it under Splash Ad Blocker and lock it when you are ready."
                : "回到「开屏广告缓存精准锁死」页就能看到这条自定义规则，确认无误后再锁死。"
        )
    }

    private func isWatched(_ hit: AdCaptureHit) -> Bool {
        AdCustomWatchStore.shared.contains(url: URL(fileURLWithPath: hit.fullPath))
    }

    // MARK: 快照持久化

    private func saveSnapshot(_ snap: AdCaptureSnapshot) {
        // 文件过多时不再落盘，避免写一个几十 MB 的 JSON
        guard snap.files.count <= 60_000 else { return }
        let url = URL.documentsDirectory.appendingPathComponent(Self.snapshotFileName)
        guard let data = try? JSONEncoder().encode(snap) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func restoreSnapshotIfNeeded() {
        guard snapshot == nil else { return }
        let url = URL.documentsDirectory.appendingPathComponent(Self.snapshotFileName)
        guard let data = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(AdCaptureSnapshot.self, from: data) else {
            return
        }
        // 超过 2 小时的快照没有参考价值
        guard Date().timeIntervalSince(snap.createdAt) < 7200 else {
            try? fm.removeItem(at: url)
            return
        }
        snapshot = snap
        phase = .waiting
        if let match = appOptions.first(where: { $0.containerPath == snap.containerPath }) {
            selected = match
        } else {
            selected = AdCaptureAppOption(
                containerPath: snap.containerPath,
                bundleID: snap.bundleID,
                displayTitle: snap.displayTitle,
                isAppGroup: snap.containerPath.contains("/Shared/AppGroup/")
            )
        }
    }

    private func autoCompareIfNeeded() {
        guard phase == .waiting, !isScanning, let snap = snapshot else { return }
        let age = Date().timeIntervalSince(snap.createdAt)
        // 刚采完样就切回来不算，太久的快照也不算
        guard age > 2, age < 1800 else { return }
        runCompare()
    }

    // MARK: 小工具

    private func scoreColor(_ score: Int) -> Color {
        if score >= 80 { return .red }
        if score >= 50 { return .orange }
        return .secondary
    }

    private func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    nonisolated private static func groupTitle(_ id: String) -> String {
        if id.hasPrefix("group.") {
            return String(id.dropFirst("group.".count))
        }
        return id
    }
}

// MARK: - 选择器

private struct AdCaptureAppPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let options: [AdCaptureAppOption]
    let isLoading: Bool
    let errorText: String?
    let onRetry: () -> Void
    @Binding var selection: AdCaptureAppOption?

    @State private var query = ""

    private static var isEn: Bool { LocalizationManager.isEnglish }

    private var filtered: [AdCaptureAppOption] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return options }
        return options.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(text) ||
            $0.bundleID.localizedCaseInsensitiveContains(text)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading && options.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(Self.isEn ? "Reading containers…" : "正在读取容器…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if options.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "externaldrive.badge.questionmark")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(errorText ?? (Self.isEn ? "No container available." : "没有可用的容器"))
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 24)
                        Button {
                            onRetry()
                        } label: {
                            Label(Self.isEn ? "Reload" : "重新加载", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(filtered) { option in
                        Button {
                            selection = option
                            dismiss()
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.displayTitle)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                    Text(option.bundleID)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if option.isAppGroup {
                                    Text(Self.isEn ? "Group" : "共享组")
                                        .font(.system(size: 10, weight: .semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.teal.opacity(0.15), in: Capsule())
                                        .foregroundStyle(.teal)
                                        .fixedSize()
                                }
                                if selection?.containerPath == option.containerPath {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                    .searchable(text: $query, prompt: Self.isEn ? "App name or Bundle ID" : "应用名或 Bundle ID")
                }
            }
            .navigationTitle(Self.isEn ? "Choose App" : "选择应用")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        ToolbarLabel("关闭", symbol: "xmark")
                    }
                }
            }
        }
    }
}
