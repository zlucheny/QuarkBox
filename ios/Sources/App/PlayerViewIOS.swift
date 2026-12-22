import SwiftUI
import AVKit
import AVFoundation
import CoreVideo
import QuarkBoxCore

/// Native iOS / iPadOS Cinema Player built on AVPlayer + VideoToolbox + LocalStreamProxy.
struct PlayerViewIOS: View {
    @EnvironmentObject var app: AppStateIOS
    @Environment(\.dismiss) private var dismiss
    let session: PlaybackSessionIOS

    @State private var currentFile: MediaFile
    @State private var streamInfo: PlayStreamInfo?
    @State private var activeVariant: VideoVariant?
    @State private var player: AVPlayer = AVPlayer()
    @State private var timeObserver: Any?

    @State private var isPlaying: Bool = true
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isBuffering: Bool = true
    @State private var loadingText: String = "正在解析高清视频流…"
    @State private var errorMsg: String = ""
    @State private var showControls: Bool = true
    @State private var speed: Float = 1.0
    @State private var showStats: Bool = false
    @State private var statsText: String = "读取中…"
    @State private var showQualitySheet: Bool = false
    @State private var showSubtitleSheet: Bool = false
    @State private var showAudioSheet: Bool = false
    @State private var showExternalSheet: Bool = false
    @State private var showEpisodesSheet: Bool = false
    @State private var subtitleCues: [SubtitleCue] = []
    @State private var activeCues: [SubtitleCue] = []
    @State private var onlineSubs: [OnlineSubtitleCandidate] = []
    @State private var embeddedLegibleTracks: [(id: String, title: String)] = []
    @State private var embeddedAudibleTracks: [(id: String, title: String)] = []
    @State private var activeAudioTrackId: String = ""
    @State private var rawUnsupportedNotice: String = ""
    @State private var itemStatusObs: NSKeyValueObservation?
    @State private var onlineSubSearching: Bool = false
    @State private var onlineSubSearched: Bool = false
    @State private var externalSubIsAutoOnline: Bool = false
    @State private var userManualSubOverride: Bool = false
    @State private var detectedHardsub: Bool = false
    @State private var hardsubGuardRunning: Bool = false
    @State private var videoOutput: AVPlayerItemVideoOutput?
    @State private var loadGeneration: Int = 0
    @State private var subtitleRevision: Int = 0
    @State private var activeProxyUrl: String? = nil
    @State private var brightnessDragStart: Float? = nil
    @State private var activeSubFid: String = ""
    @State private var activeSubText: String = ""
    @State private var subOffsetXFrac: CGFloat = 0
    @State private var subOffsetYFrac: CGFloat = 0
    @State private var draggingSubtitle: Bool = false
    @State private var subtitleDragStart: CGSize = .zero
    @State private var gestureHint: String = ""
    @State private var lastSaveMs: Int64 = 0

    init(session: PlaybackSessionIOS) {
        self.session = session
        _currentFile = State(initialValue: session.file)
    }

    private var is115: Bool {
        let p = currentFile.provider.isEmpty ? session.item.provider : currentFile.provider
        return p.lowercased() == "115"
    }

    private var displayTitle: String {
        if session.item.kind == "tv", currentFile.episode != nil {
            return "\(session.item.displayTitle) · \(currentFile.episodeLabel)"
        }
        return session.item.displayTitle
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            AVPlayerSurfaceIOS(player: player)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.2)) { showControls.toggle() }
                }
                .gesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { val in
                            let dx = val.translation.width
                            let dy = val.translation.height
                            if abs(dy) > abs(dx) && val.startLocation.x < UIScreen.main.bounds.width * 0.45 {
                                if brightnessDragStart == nil {
                                    brightnessDragStart = Float(UIScreen.main.brightness)
                                }
                                let start = brightnessDragStart ?? Float(UIScreen.main.brightness)
                                let newB = max(0.05, min(1.0, start + Float(-dy / 320.0)))
                                UIScreen.main.brightness = CGFloat(newB)
                                gestureHint = "亮度 \(Int(newB * 100))%"
                            }
                        }
                        .onEnded { val in
                            brightnessDragStart = nil
                            let dx = val.translation.width
                            let dy = val.translation.height
                            if abs(dx) > abs(dy) && abs(dx) > 45 && duration > 0 {
                                let delta = Double(dx / 5.0)
                                let target = max(0, min(duration, currentTime + delta))
                                seekTo(target)
                                gestureHint = (delta >= 0 ? "快进 " : "快退 ") + "\(Int(abs(delta)))s"
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { gestureHint = "" }
                        }
                )

            // Live external SRT / ASS / VTT subtitle overlay (preserves ASS colors/bold/italic/alignment, NO black box!)
            if !activeCues.isEmpty || !activeSubText.isEmpty {
                externalSubtitleOverlay
            }

            if !rawUnsupportedNotice.isEmpty && errorMsg.isEmpty {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        Text(rawUnsupportedNotice)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(CinemaTheme.amberBright)
                            .lineLimit(2)
                        if let fallbackVar = streamInfo?.all.first(where: { !$0.isOriginal && $0.format.lowercased() != "direct" }) {
                            Button("切云端转码") {
                                rawUnsupportedNotice = ""
                                switchVariant(fallbackVar)
                            }
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(CinemaTheme.amber).clipShape(Capsule())
                        }
                        Button("外部播放") {
                            rawUnsupportedNotice = ""
                            showExternalSheet = true
                        }
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.white.opacity(0.18)).clipShape(Capsule())
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(CinemaTheme.surface.opacity(0.92))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(CinemaTheme.amber.opacity(0.5), lineWidth: 1))
                    .padding(.bottom, showControls ? 116 : 36)
                }
            }

            // Live Video Info & Bitrate HUD
            if showStats {
                VStack {
                    HStack {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("视频参数与实时码率")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(CinemaTheme.amberBright)
                                Spacer()
                                Button { showStats = false } label: {
                                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundColor(CinemaTheme.muted)
                                }
                            }
                            Divider().background(CinemaTheme.line)
                            Text(statsText)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(CinemaTheme.ivory)
                                .lineSpacing(4)
                        }
                        .padding(12)
                        .frame(maxWidth: 360, alignment: .leading)
                        .background(CinemaTheme.surface.opacity(0.9))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(CinemaTheme.amber.opacity(0.45), lineWidth: 1))
                        .padding(.top, 64)
                        .padding(.leading, 18)
                        Spacer()
                    }
                    Spacer()
                }
            }

            // Loading / Gesture HUD
            if isBuffering && errorMsg.isEmpty {
                HStack(spacing: 10) {
                    ProgressView().tint(CinemaTheme.amber)
                    Text(loadingText.isEmpty ? "正在缓冲…" : loadingText)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(CinemaTheme.ivory)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(CinemaTheme.surface.opacity(0.9))
                .clipShape(Capsule())
            } else if !gestureHint.isEmpty {
                Text(gestureHint)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(CinemaTheme.amberBright)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.75))
                    .clipShape(Capsule())
            }

            // Error Overlay
            if !errorMsg.isEmpty {
                VStack(spacing: 12) {
                    Text("播放遇到问题")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(CinemaTheme.ivory)
                    Text(errorMsg)
                        .font(.system(size: 13))
                        .foregroundColor(CinemaTheme.muted)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("重试") { loadFile(currentFile, forceRefresh: true) }
                            .buttonStyle(.borderedProminent).tint(CinemaTheme.amber)
                        Button("外部播放器 (Infuse/VLC)") { showExternalSheet = true }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(22)
                .background(CinemaTheme.surface.opacity(0.95))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(24)
            }

            // Controls Overlay
            if showControls {
                VStack {
                    // Top Bar
                    HStack(spacing: 12) {
                        Button {
                            saveProgressNow()
                            player.pause()
                            dismiss()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundColor(.white)
                                .padding(8)
                                .background(Color.black.opacity(0.45))
                                .clipShape(Circle())
                        }

                        Text(displayTitle)
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Spacer()

                        Button {
                            showStats.toggle()
                            if showStats { refreshStats() }
                        } label: {
                            Image(systemName: "info.circle")
                                .foregroundColor(showStats ? CinemaTheme.amberBright : .white)
                                .padding(8)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .background(LinearGradient(colors: [Color.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom))

                    Spacer()

                    // Bottom Bar
                    VStack(spacing: 10) {
                        HStack(spacing: 10) {
                            Text(JsonHelper.formatTime(currentTime))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(.white)
                            Slider(
                                value: Binding(
                                    get: { duration > 0 ? currentTime : 0 },
                                    set: { seekTo($0) }
                                ),
                                in: 0...max(1, duration)
                            )
                            .tint(CinemaTheme.amber)
                            Text(JsonHelper.formatTime(duration))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(CinemaTheme.muted)
                        }

                        HStack(spacing: 14) {
                            Button { togglePlayPause() } label: {
                                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 20, weight: .bold))
                                    .foregroundColor(.white)
                            }
                            Button { seekTo(max(0, currentTime - 15)) } label: {
                                Image(systemName: "gobackward.15").foregroundColor(.white)
                            }
                            Button { seekTo(min(duration, currentTime + 15)) } label: {
                                Image(systemName: "goforward.15").foregroundColor(.white)
                            }
                            Spacer()

                            Button {
                                let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]
                                let idx = rates.firstIndex(where: { abs($0 - speed) < 0.05 }) ?? 1
                                speed = rates[(idx + 1) % rates.count]
                                if isPlaying { player.rate = speed }
                            } label: {
                                pillTag("\(String(format: "%.2g", speed))×")
                            }

                            if session.item.kind == "tv" && session.item.distinctEpisodeCount > 1 {
                                Button { showEpisodesSheet = true } label: { pillTag("选集") }
                            }

                            if !embeddedAudibleTracks.isEmpty || (activeVariant?.isOriginal == true) {
                                Button { showAudioSheet = true } label: {
                                    pillTag("音轨", accent: embeddedAudibleTracks.count > 1)
                                }
                            }

                            Button { showSubtitleSheet = true } label: {
                                pillTag("字幕", accent: !activeSubFid.isEmpty)
                            }

                            Button { showQualitySheet = true } label: {
                                pillTag(activeVariant?.shortLabel ?? "画质", accent: true)
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .background(LinearGradient(colors: [.clear, Color.black.opacity(0.84)], startPoint: .top, endPoint: .bottom))
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showControls)
        .onAppear {
            setSubtitleOffset(
                x: CGFloat(app.store.getPrefDouble("subOffsetXFrac", fallback: 0)),
                y: CGFloat(app.store.getPrefDouble("subOffsetYFrac", fallback: 0))
            )
            configureAudioSession()
            loadFile(currentFile, forceRefresh: false)
        }
        .onDisappear {
            saveProgressNow()
            releaseProxyStream()
            itemStatusObs?.invalidate()
            itemStatusObs = nil
            if let obs = timeObserver {
                player.removeTimeObserver(obs)
                timeObserver = nil
            }
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        .sheet(isPresented: $showAudioSheet) {
            NavigationStack {
                List {
                    if embeddedAudibleTracks.isEmpty {
                        Text("系统 AVPlayer 未识别到可切换音轨（iOS 原生不支持 MKV/DTS/TrueHD，可在右上或详情页用 Infuse/VidHub/VLC 播放，或切换清晰度为云端转码）。")
                            .font(.system(size: 13))
                            .foregroundColor(CinemaTheme.muted)
                            .listRowBackground(CinemaTheme.surface)
                    } else {
                        ForEach(embeddedAudibleTracks, id: \.id) { tr in
                            Button {
                                showAudioSheet = false
                                Task { await selectAudibleTrack(id: tr.id) }
                            } label: {
                                HStack {
                                    Text(tr.title).foregroundColor(activeAudioTrackId == tr.id ? CinemaTheme.amberBright : CinemaTheme.ivory)
                                    Spacer()
                                    if activeAudioTrackId == tr.id {
                                        Image(systemName: "checkmark").foregroundColor(CinemaTheme.amber)
                                    }
                                }
                            }
                            .listRowBackground(CinemaTheme.surface)
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .background(CinemaTheme.bg.ignoresSafeArea())
                .navigationTitle("音轨选择")
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium])
        }
        .confirmationDialog("清晰度切换", isPresented: $showQualitySheet, titleVisibility: .visible) {
            ForEach(streamInfo?.all ?? [], id: \.url) { v in
                let label = v.isOriginal ? "\(v.displayLabel)（多线程加速 / HDR）" : "\(v.displayLabel)（云端转码）"
                Button(label) { switchVariant(v) }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("调起外部播放器（支持 MKV / 杜比视界 P7 / DTS）", isPresented: $showExternalSheet, titleVisibility: .visible) {
            ForEach(ExternalIOSPlayer.allCases) { extP in
                Button(extP.rawValue) {
                    player.pause()
                    app.launchExternalPlayer(extP, item: session.item, file: currentFile)
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: $showSubtitleSheet) {
            let isTvItem = session.item.kind == "tv"
            let orderedSubs = MediaParser.sortSubtitlesForFile(session.item.subtitles, file: currentFile, isTv: isTvItem)
            NavigationStack {
                List {
                    if detectedHardsub {
                        Text("已检测到画面内嵌硬字幕（已自动停用重叠外挂，仍可手动切换）")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(CinemaTheme.amberBright)
                            .listRowBackground(CinemaTheme.amberSoft)
                    }

                    Button {
                        showSubtitleSheet = false
                        userManualSubOverride = true
                        subtitleRevision += 1
                        externalSubIsAutoOnline = false
                        subtitleCues = []
                        activeCues = []
                        activeSubText = ""
                        activeSubFid = ""
                        Task { await deselectEmbeddedLegible() }
                    } label: {
                        HStack {
                            Text("关闭字幕").foregroundColor(activeSubFid.isEmpty ? CinemaTheme.amberBright : CinemaTheme.ivory)
                            Spacer()
                            if activeSubFid.isEmpty {
                                Image(systemName: "checkmark").foregroundColor(CinemaTheme.amber)
                            }
                        }
                    }
                    .listRowBackground(CinemaTheme.surface)

                    if !embeddedLegibleTracks.isEmpty {
                        Section("视频内封字幕轨") {
                            ForEach(embeddedLegibleTracks, id: \.id) { emb in
                                Button {
                                    showSubtitleSheet = false
                                    userManualSubOverride = true
                                    subtitleRevision += 1
                                    externalSubIsAutoOnline = false
                                    UserDefaults.standard.removeObject(forKey: "qb_hardsub_\(currentFile.fid)")
                                    Task { await selectEmbeddedLegibleById(emb.id) }
                                } label: {
                                    HStack {
                                        Text(emb.title)
                                            .font(.system(size: 13.5, weight: .medium))
                                            .foregroundColor(activeSubFid == emb.id ? CinemaTheme.amberBright : CinemaTheme.ivory)
                                        Spacer()
                                        if activeSubFid == emb.id {
                                            Image(systemName: "checkmark").foregroundColor(CinemaTheme.amber)
                                        }
                                    }
                                }
                                .listRowBackground(CinemaTheme.surface)
                            }
                        }
                    }

                    ForEach(orderedSubs) { sub in
                        let sc = MediaParser.scoreSubtitleForFile(sub, file: currentFile, isTv: isTvItem)
                        Button {
                            showSubtitleSheet = false
                            userManualSubOverride = true
                            subtitleRevision += 1
                            externalSubIsAutoOnline = false
                            UserDefaults.standard.removeObject(forKey: "qb_hardsub_\(currentFile.fid)")
                            loadSpecificCloudSubtitle(sub)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sub.name)
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundColor(activeSubFid == sub.fid ? CinemaTheme.amberBright : CinemaTheme.ivory)
                                        .lineLimit(2)
                                    Text((isTvItem && sc >= 450 ? "本集匹配 · " : "网盘字幕 · ") + sub.ext.uppercased())
                                        .font(.system(size: 11))
                                        .foregroundColor(CinemaTheme.muted)
                                }
                                Spacer()
                                if activeSubFid == sub.fid {
                                    Image(systemName: "checkmark").foregroundColor(CinemaTheme.amber)
                                }
                            }
                        }
                        .listRowBackground(CinemaTheme.surface)
                    }

                    if !onlineSubs.isEmpty {
                        Section("在线匹配字幕") {
                            ForEach(onlineSubs.prefix(10)) { oSub in
                                Button {
                                    showSubtitleSheet = false
                                    userManualSubOverride = true
                                    subtitleRevision += 1
                                    externalSubIsAutoOnline = false
                                    UserDefaults.standard.removeObject(forKey: "qb_hardsub_\(currentFile.fid)")
                                    loadOnlineSubtitle(oSub)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(oSub.name)
                                                .font(.system(size: 13.5, weight: .medium))
                                                .foregroundColor(activeSubFid == "online:\(oSub.url)" ? CinemaTheme.amberBright : CinemaTheme.ivory)
                                                .lineLimit(2)
                                            Text("在线 · \(oSub.language) · \(oSub.ext.uppercased())")
                                                .font(.system(size: 11))
                                                .foregroundColor(CinemaTheme.muted)
                                        }
                                        Spacer()
                                        if activeSubFid == "online:\(oSub.url)" {
                                            Image(systemName: "checkmark").foregroundColor(CinemaTheme.amber)
                                        }
                                    }
                                }
                                .listRowBackground(CinemaTheme.surface)
                            }
                        }
                    }

                    Button {
                        ensureOnlineSubtitleFallback(for: currentFile, generation: loadGeneration, autoAttach: false, forceRefresh: true)
                    } label: {
                        Text(onlineSubSearching ? "正在搜索在线字幕…" : "搜索 / 刷新在线字幕 (115 / 迅雷)")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(CinemaTheme.amberBright)
                    }
                    .listRowBackground(CinemaTheme.surface)

                    if !subtitleCues.isEmpty || !activeCues.isEmpty || !activeSubText.isEmpty {
                        Section("外挂字幕位置") {
                            HStack {
                                Button("上移") { saveSubtitleOffset(x: subOffsetXFrac, y: subOffsetYFrac - 0.05) }
                                Spacer()
                                Button("复位") { saveSubtitleOffset(x: 0, y: 0) }
                                Spacer()
                                Button("下移") { saveSubtitleOffset(x: subOffsetXFrac, y: subOffsetYFrac + 0.05) }
                            }
                            .buttonStyle(.borderless)
                            .tint(CinemaTheme.amberBright)
                            .listRowBackground(CinemaTheme.surface)
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .background(CinemaTheme.bg.ignoresSafeArea())
                .navigationTitle("字幕选择 (\(orderedSubs.count + onlineSubs.count))")
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showEpisodesSheet) {
            NavigationStack {
                List(session.item.displayFiles(providerFilter: "all")) { f in
                    Button {
                        showEpisodesSheet = false
                        saveProgressNow()
                        currentFile = f
                        loadFile(f, forceRefresh: false)
                    } label: {
                        HStack {
                            Text(f.episodeLabel).foregroundColor(f.fid == currentFile.fid ? CinemaTheme.amberBright : CinemaTheme.ivory)
                            Spacer()
                            if f.fid == currentFile.fid {
                                Image(systemName: "checkmark").foregroundColor(CinemaTheme.amber)
                            }
                        }
                    }
                    .listRowBackground(CinemaTheme.surface)
                }
                .scrollContentBackground(.hidden)
                .background(CinemaTheme.bg.ignoresSafeArea())
                .navigationTitle("选集播放")
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
        }
    }

    private var externalSubtitleOverlay: some View {
        GeometryReader { geo in
            let topCues = activeCues.filter { $0.alignment >= 7 }
            let bottomCues = activeCues.filter { $0.alignment < 7 }
            VStack {
                if !topCues.isEmpty {
                    draggableSubtitle(in: geo.size) { renderStyledCuesIOS(topCues) }
                        .padding(.top, showControls ? 72 : 24)
                }
                Spacer()
                if !bottomCues.isEmpty || (activeCues.isEmpty && !activeSubText.isEmpty) {
                    draggableSubtitle(in: geo.size) {
                        if !bottomCues.isEmpty {
                            renderStyledCuesIOS(bottomCues)
                        } else {
                            Text(activeSubText)
                                .font(.system(size: 18, weight: .bold))
                                .foregroundColor(.white)
                                .multilineTextAlignment(.center)
                                .shadow(color: .black.opacity(0.95), radius: 1.5, x: 0, y: 1)
                                .shadow(color: .black.opacity(0.85), radius: 3.5, x: 0, y: 2)
                        }
                    }
                    .padding(.bottom, showControls ? 108 : 28)
                    .offset(x: subOffsetXFrac * geo.size.width, y: subOffsetYFrac * geo.size.height)
                }
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onDisappear { draggingSubtitle = false }
    }

    private func draggableSubtitle<Content: View>(in size: CGSize, @ViewBuilder content: () -> Content) -> some View {
        content()
            .contentShape(Rectangle())
            .overlay {
                if draggingSubtitle {
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(CinemaTheme.amber.opacity(0.55), lineWidth: 1)
                        .padding(-4)
                        .overlay(alignment: .top) {
                            Text("松手保存字幕位置")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(CinemaTheme.amberBright)
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(.black.opacity(0.7), in: Capsule())
                                .fixedSize()
                                .offset(y: -28)
                        }
                        .allowsHitTesting(false)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .global)
                    .onChanged { value in
                        guard size.width > 0, size.height > 0 else { return }
                        if !draggingSubtitle {
                            subtitleDragStart = CGSize(width: subOffsetXFrac, height: subOffsetYFrac)
                            draggingSubtitle = true
                        }
                        setSubtitleOffset(
                            x: subtitleDragStart.width + value.translation.width / size.width,
                            y: subtitleDragStart.height + value.translation.height / size.height
                        )
                    }
                    .onEnded { _ in
                        draggingSubtitle = false
                        saveSubtitleOffset(x: subOffsetXFrac, y: subOffsetYFrac)
                    }
            )
            .onTapGesture(count: 2) { saveSubtitleOffset(x: 0, y: 0) }
    }

    private func setSubtitleOffset(x: CGFloat, y: CGFloat) {
        subOffsetXFrac = max(-0.38, min(0.38, x))
        subOffsetYFrac = max(-0.70, min(0.15, y))
    }

    private func saveSubtitleOffset(x: CGFloat, y: CGFloat) {
        setSubtitleOffset(x: x, y: y)
        app.store.savePref("subOffsetXFrac", Double(subOffsetXFrac))
        app.store.savePref("subOffsetYFrac", Double(subOffsetYFrac))
    }

    private func releaseProxyStream() {
        if let url = activeProxyUrl {
            LocalStreamProxy.shared.unregisterStream(url)
            activeProxyUrl = nil
        }
    }

    private func renderStyledCuesIOS(_ cues: [SubtitleCue]) -> some View {
        VStack(spacing: 4) {
            ForEach(cues) { cue in
                if cue.spans.isEmpty {
                    Text(cue.text)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .shadow(color: .black.opacity(0.95), radius: 1.5, x: 0, y: 1)
                        .shadow(color: .black.opacity(0.85), radius: 3.5, x: 0, y: 2)
                } else {
                    let combined: Text = cue.spans.reduce(Text("")) { acc, sp in
                        let col: Color = sp.colorRGBA.map { rgba in
                            Color(
                                .sRGB,
                                red: Double((rgba >> 24) & 0xFF) / 255.0,
                                green: Double((rgba >> 16) & 0xFF) / 255.0,
                                blue: Double((rgba >> 8) & 0xFF) / 255.0,
                                opacity: Double(rgba & 0xFF) / 255.0
                            )
                        } ?? .white
                        var seg = Text(sp.text).foregroundColor(col)
                        if sp.bold { seg = seg.bold() }
                        if sp.italic { seg = seg.italic() }
                        return acc + seg
                    }
                    combined
                        .font(.system(size: 18, weight: .semibold))
                        .multilineTextAlignment(.center)
                        .shadow(color: .black.opacity(0.95), radius: 1.5, x: 0, y: 1)
                        .shadow(color: .black.opacity(0.85), radius: 3.5, x: 0, y: 2)
                }
            }
        }
    }

    private func decodeSubtitleFile(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        let gbEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let gb = String(data: data, encoding: gbEnc) { return gb }
        return String(data: data, encoding: .isoLatin1)
    }

    private func pillTag(_ text: String, accent: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .bold))
            .foregroundColor(accent ? CinemaTheme.amberBright : .white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(accent ? CinemaTheme.amberSoft : Color.white.opacity(0.14))
            .clipShape(Capsule())
    }

    private func configureAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func loadFile(_ file: MediaFile, forceRefresh: Bool) {
        releaseProxyStream()
        loadGeneration += 1
        let gen = loadGeneration
        subtitleRevision += 1
        isBuffering = true
        errorMsg = ""
        loadingText = is115 ? "正在获取 115 高清视频流…" : "正在获取夸克高清视频流…"
        subtitleCues = []
        activeCues = []
        onlineSubs = []
        embeddedLegibleTracks = []
        embeddedAudibleTracks = []
        activeAudioTrackId = ""
        rawUnsupportedNotice = ""
        onlineSubSearched = false
        onlineSubSearching = false
        externalSubIsAutoOnline = false
        userManualSubOverride = false
        detectedHardsub = UserDefaults.standard.string(forKey: "qb_hardsub_\(file.fid)") == "1"
        hardsubGuardRunning = false
        activeSubFid = ""
        activeSubText = ""

        Task {
            do {
                let prefer = app.preferOriginalStream ? "raw" : "auto"
                let info: PlayStreamInfo?
                if is115 {
                    let pc = file.pickCode.isEmpty ? file.fid : file.pickCode
                    info = try await app.net115.getPlayStream(pickCode: pc, prefer: prefer, forceRefresh: forceRefresh)
                } else {
                    info = try await app.quark.getTranscodeStream(fid: file.fid, prefer: prefer, forceRefresh: forceRefresh)
                }
                guard gen == loadGeneration else { return }
                guard let valid = info, let picked = valid.selected else {
                    errorMsg = "无法解析视频播放地址，可尝试使用外部播放器"
                    isBuffering = false
                    return
                }
                streamInfo = valid
                let savedSec = app.store.getFileProgress(itemId: session.item.id, fid: file.fid)?.time ?? 0
                startPlayback(variant: picked, resumeSec: savedSec > 15 ? savedSec : 0)
                loadAutoCloudSubtitle(for: file, generation: gen)
            } catch {
                guard gen == loadGeneration else { return }
                errorMsg = error.localizedDescription
                isBuffering = false
            }
        }
    }

    private func switchVariant(_ target: VideoVariant) {
        releaseProxyStream()
        loadGeneration += 1
        let keepTime = currentTime
        let wasAutoOnline = externalSubIsAutoOnline && !userManualSubOverride
        startPlayback(variant: target, resumeSec: keepTime)
        if wasAutoOnline || (!target.isOriginal && subtitleCues.isEmpty && activeSubFid.isEmpty) {
            if wasAutoOnline {
                subtitleCues = []
                activeCues = []
                activeSubText = ""
                activeSubFid = ""
                externalSubIsAutoOnline = false
            }
            loadAutoCloudSubtitle(for: currentFile, generation: loadGeneration)
        }
    }

    private func startPlayback(variant: VideoVariant, resumeSec: Double) {
        releaseProxyStream()
        activeVariant = variant
        isBuffering = true
        errorMsg = ""

        let isRaw = variant.isOriginal || variant.format.lowercased() == "direct"
        let ck = is115 ? (variant.cookie.isEmpty ? app.net115.cookie : variant.cookie) : app.quark.cookie
        let ua = is115
            ? (variant.userAgent.isEmpty ? Netdisk115Client.ua115Browser : variant.userAgent)
            : (variant.userAgent.isEmpty ? QuarkClient.pcClientUA : variant.userAgent)
        let ref = is115
            ? (variant.referer.isEmpty ? Netdisk115Client.referer115 : variant.referer)
            : (variant.referer.isEmpty ? "https://pan.quark.cn/" : variant.referer)
        let orig = is115 ? Netdisk115Client.origin115 : "https://pan.quark.cn"

        let fidSnap = currentFile.fid
        let pcSnap = currentFile.pickCode
        let qClient = app.quark
        let n115Client = app.net115; let is115Snap = is115
        let refreshCb: (@Sendable () async -> String?)?
        if !fidSnap.isEmpty || !pcSnap.isEmpty {
            refreshCb = {
            if is115Snap {
                return try? await n115Client.getDownloadUrlWithCookie(pickCode: pcSnap.isEmpty ? fidSnap : pcSnap, force: true).url
            } else {
                return try? await qClient.getDownloadUrl(fid: fidSnap, force: true)
            }
        }
        } else {
            refreshCb = nil
        }
        let playUrlStr: String
        if isRaw, let proxied = LocalStreamProxy.shared.registerStream(
            remoteUrl: variant.url,
            cookie: ck,
            userAgent: ua,
            referer: ref,
            origin: orig,
            knownSize: variant.size > 0 ? variant.size : currentFile.size,
            ext: currentFile.ext.isEmpty ? "mkv" : currentFile.ext,
            refreshUrl: refreshCb
        ) {
            activeProxyUrl = proxied
            playUrlStr = proxied
        } else {
            playUrlStr = variant.url
        }

        guard let url = URL(string: playUrlStr) else {
            errorMsg = "播放地址无效"
            isBuffering = false
            return
        }

        var headers: [String: String] = ["User-Agent": ua, "Referer": ref]
        if !ck.isEmpty { headers["Cookie"] = ck }
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        let vOut = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_32BGRA)])
        item.add(vOut)
        videoOutput = vOut

        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        itemStatusObs?.invalidate()
        itemStatusObs = nil
        rawUnsupportedNotice = ""

        itemStatusObs = item.observe(\.status, options: [.new]) { observedItem, _ in
            DispatchQueue.main.async {
                if observedItem.status == .failed {
                    let msg = observedItem.error?.localizedDescription ?? "媒体容器/音频编码不受系统 AVPlayer 支持"
                    if isRaw {
                        errorMsg = "iOS 原生 AVPlayer 无法直接解码当前原画封装或音频（如 MKV / DTS / TrueHD）：\(msg)"
                    } else {
                        errorMsg = "播放失败：\(msg)"
                    }
                    isBuffering = false
                } else if observedItem.status == .readyToPlay {
                    Task {
                        await refreshMediaSelectionTracks(for: observedItem, isRawStream: isRaw)
                    }
                }
            }
        }

        player.replaceCurrentItem(with: item)
        if resumeSec > 2 {
            player.seek(to: CMTime(seconds: resumeSec, preferredTimescale: 600))
        }
        player.play()
        player.rate = speed
        isPlaying = true

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.35, preferredTimescale: 600), queue: .main) { time in
            let sec = time.seconds
            if sec.isFinite { currentTime = sec }
            if let dur = player.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                duration = dur
            }
            isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            // Keep the touched cue mounted until the drag can save its final position.
            if !subtitleCues.isEmpty && !draggingSubtitle {
                let cuesNow = SubtitleParser.activeCues(in: subtitleCues, at: currentTime)
                activeCues = cuesNow
                activeSubText = cuesNow.map { $0.text }.joined(separator: "\n")
            }
            if showStats { refreshStats() }
            let now = JsonHelper.nowMs()
            if now - lastSaveMs >= 5000 && duration > 20 && currentTime > 5 {
                lastSaveMs = now
                saveProgressNow()
            }
        }
    }

    private func refreshMediaSelectionTracks(for item: AVPlayerItem, isRawStream: Bool) async {
        let legGroup = try? await item.asset.loadMediaSelectionGroup(for: .legible)
        let audGroup = try? await item.asset.loadMediaSelectionGroup(for: .audible)
        let audioTracks = (try? await item.asset.loadTracks(withMediaType: .audio)) ?? []
        let legList: [(id: String, title: String)] = (legGroup?.options ?? []).enumerated().map { idx, opt in
            let lang = opt.locale?.identifier ?? ""
            let name = opt.displayName.isEmpty ? "内封字幕 \(idx + 1)" : opt.displayName
            let title = lang.isEmpty ? name : "\(name) (\(lang))"
            return (id: "emb_\(idx)", title: title)
        }
        let audList: [(id: String, title: String)] = (audGroup?.options ?? []).enumerated().map { idx, opt in
            let lang = opt.locale?.identifier ?? ""
            let name = opt.displayName.isEmpty ? "音轨 \(idx + 1)" : opt.displayName
            let title = lang.isEmpty ? name : "\(name) (\(lang))"
            return (id: "aud_\(idx)", title: title)
        }
        var curAudId = ""
        if let audGroup = audGroup {
            let sel = item.currentMediaSelection.selectedMediaOption(in: audGroup)
            if let sIdx = audGroup.options.firstIndex(where: { $0 == sel }) {
                curAudId = "aud_\(sIdx)"
            }
        }
        var hasPlayableAudio = false
        for tr in audioTracks {
            if let playable = try? await tr.load(.isPlayable), playable {
                hasPlayableAudio = true
                break
            }
        }
        await MainActor.run {
            embeddedLegibleTracks = legList
            embeddedAudibleTracks = audList
            activeAudioTrackId = curAudId
            if isRawStream && (audioTracks.isEmpty || !hasPlayableAudio) {
                rawUnsupportedNotice = "原画音轨（如 DTS/TrueHD）不受 iOS 原生支持，可能无声"
            } else {
                rawUnsupportedNotice = ""
            }
        }
    }

    private func selectAudibleTrack(id: String) async {
        guard let item = player.currentItem,
              let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
              let idx = Int(id.replacingOccurrences(of: "aud_", with: "")),
              idx >= 0 && idx < group.options.count else { return }
        let opt = group.options[idx]
        await MainActor.run {
            item.select(opt, in: group)
            activeAudioTrackId = id
        }
    }

    private func selectEmbeddedLegibleById(_ id: String) async {
        guard let item = player.currentItem,
              let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
              let idx = Int(id.replacingOccurrences(of: "emb_", with: "")),
              idx >= 0 && idx < group.options.count else { return }
        let opt = group.options[idx]
        await MainActor.run {
            subtitleCues = []
            activeCues = []
            activeSubText = ""
            activeSubFid = id
            externalSubIsAutoOnline = false
            item.select(opt, in: group)
        }
    }

    private func deselectEmbeddedLegible() async {
        guard let item = player.currentItem,
              let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
        await MainActor.run {
            item.select(nil, in: group)
        }
    }

    private func selectBestEmbeddedLegible() async -> Bool {
        guard let item = player.currentItem,
              let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
              !group.options.isEmpty else {
            return false
        }
        let zhBestIdx = group.options.firstIndex { opt in
            let id = (opt.locale?.identifier ?? "").lowercased()
            let title = opt.displayName.lowercased()
            let s = "\(id) \(title)"
            return s.contains("zh") || s.contains("chi") || s.contains("hans") || s.contains("hant")
                || s.contains("cmn") || s.contains("中文") || s.contains("简") || s.contains("繁")
        }
        let pickIdx = zhBestIdx ?? 0
        let pick = group.options[pickIdx]
        await MainActor.run {
            subtitleCues = []
            activeCues = []
            activeSubText = ""
            activeSubFid = "emb_\(pickIdx)"
            externalSubIsAutoOnline = false
            item.select(pick, in: group)
        }
        return true
    }

    private func loadAutoCloudSubtitle(for file: MediaFile, generation gen: Int) {
        let subRev = subtitleRevision
        Task {
            for _ in 0..<20 {
                guard gen == loadGeneration else { return }
                if player.currentItem?.status == .readyToPlay && duration > 0 {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    break
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            guard gen == loadGeneration, subRev == subtitleRevision,
                  !detectedHardsub, !userManualSubOverride else { return }

            // Priority 1: Embedded AVAsset legible track
            if await selectBestEmbeddedLegible() {
                return
            }

            // Priority 2: Explicit cloud folder subtitle
            if let sub = MediaParser.pickBestSubtitleForFile(session.item.subtitles, file: file, isTv: session.item.kind == "tv") {
                guard gen == loadGeneration, subRev == subtitleRevision,
                      !detectedHardsub, !userManualSubOverride else { return }
                await deselectEmbeddedLegible()
                loadSpecificCloudSubtitle(sub)
                return
            }

            // Priority 3 & 4: Hardsub check -> timeline-verified online fallback
            guard gen == loadGeneration, subRev == subtitleRevision,
                  !detectedHardsub, !userManualSubOverride else { return }
            ensureOnlineSubtitleFallback(for: file, generation: gen, autoAttach: true)
        }
    }

    private func captureRawFrameBuffer() -> RawVideoFrame? {
        guard let vOut = videoOutput else { return nil }
        let t = player.currentTime()
        guard vOut.hasNewPixelBuffer(forItemTime: t) || t.seconds > 0 else { return nil }
        guard let pb = vOut.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) else { return nil }
        return HardsubDetector.extractRawFrame(from: pb)
    }

    private func captureAndAnalyzePair(generation gen: Int) async -> HardsubPairResult? {
        guard gen == loadGeneration else { return nil }
        guard let f1 = await MainActor.run(body: { captureRawFrameBuffer() }) else { return nil }
        try? await Task.sleep(nanoseconds: 360_000_000)
        guard gen == loadGeneration else { return nil }
        guard let f2 = await MainActor.run(body: { captureRawFrameBuffer() }) else { return nil }
        return HardsubDetector.compareFramePair(f1, f2)
    }

    private func confirmDetectedHardsub(generation gen: Int, fid: String) {
        guard gen == loadGeneration, !userManualSubOverride else { return }
        detectedHardsub = true
        UserDefaults.standard.set("1", forKey: "qb_hardsub_\(fid)")
        if externalSubIsAutoOnline {
            subtitleCues = []
            activeCues = []
            activeSubText = ""
            activeSubFid = ""
            externalSubIsAutoOnline = false
            gestureHint = "检测到内嵌硬字幕，已关闭重叠在线字幕"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { gestureHint = "" }
        }
    }

    private func detachAutoOnlineOnCaptureFailure(generation gen: Int) {
        guard gen == loadGeneration, !userManualSubOverride else { return }
        if externalSubIsAutoOnline {
            subtitleCues = []
            activeCues = []
            activeSubText = ""
            activeSubFid = ""
            externalSubIsAutoOnline = false
            gestureHint = "当前画面无法检测硬字幕，已取消自动在线字幕以避免重叠，可在字幕菜单手动选择"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { gestureHint = "" }
        }
    }

    private func runHardsubGuard(generation gen: Int, fid: String, probeTimes: [Double]) {
        guard !hardsubGuardRunning, !fid.isEmpty else { return }
        hardsubGuardRunning = true
        Task {
            defer { Task { @MainActor in hardsubGuardRunning = false } }
            var samples = 0
            var captureFailures = 0
            var firstFullFrame: HardsubPairResult?
            var firstFullFrameSec: Double = -1

            while gen == loadGeneration && samples < 6 && !userManualSubOverride && externalSubIsAutoOnline {
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                guard gen == loadGeneration, !userManualSubOverride, externalSubIsAutoOnline, isPlaying, duration > 0 else { continue }
                let pos = currentTime
                if pos < 8.0 { continue }
                if let nextProbe = probeTimes.first(where: { ($0 - pos) > 0.3 && ($0 - pos) <= 2.2 }) {
                    try? await Task.sleep(nanoseconds: UInt64((nextProbe - pos) * 1_000_000_000))
                }
                guard gen == loadGeneration, !userManualSubOverride, externalSubIsAutoOnline, isPlaying else { continue }
                samples += 1
                guard let pair = await captureAndAnalyzePair(generation: gen) else {
                    captureFailures += 1
                    if captureFailures >= 2 {
                        await MainActor.run {
                            detachAutoOnlineOnCaptureFailure(generation: gen)
                        }
                        return
                    }
                    continue
                }
                captureFailures = 0
                if pair.confirmedLetterbox {
                    await MainActor.run { confirmDetectedHardsub(generation: gen, fid: fid) }
                    return
                }
                if pair.hasFullFrameCandidate {
                    let nowPos = currentTime
                    if firstFullFrame == nil {
                        firstFullFrame = pair
                        firstFullFrameSec = nowPos
                    } else if abs(nowPos - firstFullFrameSec) >= 2.5 &&
                        HardsubDetector.hasSubtitleChangedBetween(firstFullFrame, pair) {
                        await MainActor.run { confirmDetectedHardsub(generation: gen, fid: fid) }
                        return
                    }
                }
            }
            if gen == loadGeneration && samples >= 6 && !detectedHardsub && !userManualSubOverride {
                let k = "qb_hardsub_\(fid)"
                if UserDefaults.standard.string(forKey: k) == nil {
                    UserDefaults.standard.set("0", forKey: k)
                }
            }
        }
    }

    private func loadOnlineSubtitle(_ sub: OnlineSubtitleCandidate) {
        let gen = loadGeneration
        let subRev = subtitleRevision
        Task {
            guard let u = await OnlineSubtitleService.downloadToLocal(store: app.store, sub: sub, videoDurationSec: duration),
                  let txt = decodeSubtitleFile(u) else { return }
            await MainActor.run {
                guard gen == loadGeneration, subRev == subtitleRevision else { return }
            }
            guard gen == loadGeneration, subRev == subtitleRevision else { return }
            let parsed = SubtitleParser.parse(txt, ext: sub.ext)
            if !parsed.isEmpty {
                await deselectEmbeddedLegible()
                await MainActor.run {
                    guard gen == loadGeneration, subRev == subtitleRevision else { return }
                    subtitleCues = parsed
                    activeCues = SubtitleParser.activeCues(in: parsed, at: currentTime)
                    activeSubFid = "online:\(sub.url)"
                    externalSubIsAutoOnline = false
                }
            }
        }
    }

    private func ensureOnlineSubtitleFallback(for file: MediaFile, generation gen: Int, autoAttach: Bool, forceRefresh: Bool = false) {
        let subRev = subtitleRevision
        Task {
            let hsKey = "qb_hardsub_\(file.fid)"
            let cachedHs = UserDefaults.standard.string(forKey: hsKey) ?? ""
            if autoAttach && !userManualSubOverride {
                if cachedHs == "1" {
                    await MainActor.run { detectedHardsub = true }
                    return
                }
                if HardsubDetector.hasExplicitHardsubFilename(file.name) && cachedHs != "0" {
                    await MainActor.run {
                        detectedHardsub = true
                        UserDefaults.standard.set("1", forKey: hsKey)
                    }
                    return
                }
            }

            if (!onlineSubSearched || forceRefresh) && !onlineSubSearching {
                await MainActor.run { onlineSubSearching = true }
                let found = await OnlineSubtitleService.search(item: session.item, file: file, net115: app.net115, videoDurationSec: duration)
                await MainActor.run {
                    onlineSubSearching = false
                    guard gen == loadGeneration, subRev == subtitleRevision else { return }
                    onlineSubs = found
                    onlineSubSearched = true
                }
                guard gen == loadGeneration, subRev == subtitleRevision else { return }
            }
            if autoAttach && gen == loadGeneration && subRev == subtitleRevision && !userManualSubOverride && !detectedHardsub && subtitleCues.isEmpty && activeSubFid.isEmpty {
                if cachedHs != "0" && currentTime > 6.0 && isPlaying {
                    let prePair = await captureAndAnalyzePair(generation: gen)
                    guard gen == loadGeneration else { return }
                    guard let validPre = prePair else {
                        await MainActor.run {
                            gestureHint = "当前画面无法检测硬字幕，已暂不自动挂载在线字幕，可在字幕菜单手动选择"
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { gestureHint = "" }
                        }
                        return
                    }
                    if validPre.confirmedLetterbox {
                        await MainActor.run {
                            detectedHardsub = true
                            UserDefaults.standard.set("1", forKey: hsKey)
                        }
                        return
                    }
                }
                for cand in onlineSubs.prefix(3) {
                    guard gen == loadGeneration && subRev == subtitleRevision && !userManualSubOverride && subtitleCues.isEmpty else { break }
                    if let u = await OnlineSubtitleService.downloadToLocal(store: app.store, sub: cand, videoDurationSec: duration),
                       let txt = decodeSubtitleFile(u) {
                        let rep = OnlineSubtitleService.inspectSubtitleTimeline(txt, videoDurationSec: duration)
                        let parsed = SubtitleParser.parse(txt, ext: cand.ext)
                        if !parsed.isEmpty && rep.isValid {
                            await deselectEmbeddedLegible()
                            await MainActor.run {
                                guard gen == loadGeneration, subRev == subtitleRevision else { return }
                                subtitleCues = parsed
                                activeCues = SubtitleParser.activeCues(in: parsed, at: currentTime)
                                activeSubFid = "online:\(cand.url)"
                                externalSubIsAutoOnline = true
                            }
                            if cachedHs != "0" {
                                runHardsubGuard(generation: gen, fid: file.fid, probeTimes: rep.probeTimesSec)
                            }
                            break
                        }
                    }
                }
            }
        }
    }

    private func loadSpecificCloudSubtitle(_ sub: SubtitleTrack) {
        let gen = loadGeneration
        let subRev = subtitleRevision
        Task {
            let localUrl: URL?
            if sub.provider.lowercased() == "115" {
                localUrl = try? await app.net115.downloadSubtitleToLocal(sub)
            } else {
                localUrl = try? await app.quark.downloadSubtitleToLocal(sub)
            }
            guard gen == loadGeneration, subRev == subtitleRevision else { return }
            if let u = localUrl, let txt = decodeSubtitleFile(u) {
                await deselectEmbeddedLegible()
                let parsed = SubtitleParser.parse(txt, ext: sub.ext)
                await MainActor.run {
                    guard gen == loadGeneration, subRev == subtitleRevision else { return }
                    subtitleCues = parsed
                    activeCues = SubtitleParser.activeCues(in: parsed, at: currentTime)
                    activeSubFid = sub.fid
                    externalSubIsAutoOnline = false
                }
            }
        }
    }

    private func togglePlayPause() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            player.rate = speed
            isPlaying = true
        }
    }

    private func seekTo(_ sec: Double) {
        let clamped = max(0, min(duration, sec))
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func saveProgressNow() {
        guard duration > 15 && currentTime > 3 else { return }
        app.store.saveProgress(itemId: session.item.id, fid: currentFile.fid, time: currentTime, duration: duration)
        LibrarySyncService.scheduleCloudPush(store: app.store, quark: app.quark)
        app.progressMap = app.store.progress
    }

    private func refreshStats() {
        let prov = is115 ? "115网盘" : "夸克网盘"
        let v = activeVariant
        let isRaw = v == nil || v!.isOriginal || v!.format.lowercased() == "direct"
        let streamTag = isRaw ? "\(v?.displayLabel ?? "原画")（多线程加速）" : "\(v?.displayLabel ?? "默认流")（云端转码）"
        let size = player.currentItem?.presentationSize ?? .zero
        let resStr = size.width > 0 ? "\(Int(size.width))×\(Int(size.height))" : "读取中…"
        let ev = player.currentItem?.accessLog()?.events.last
        let obsBps = ev?.indicatedBitrate ?? 0
        let apiBr = v?.bitrate ?? 0
        let normApi = apiBr > 0 ? (apiBr < 100_000 ? Double(apiBr) * 1000.0 : Double(apiBr)) : 0
        let brStr: String
        if obsBps > 1000 {
            brStr = String(format: "%.2f Mbps（实时）", obsBps / 1_000_000.0)
        } else if normApi > 1000 {
            brStr = String(format: "%.2f Mbps（档位）", normApi / 1_000_000.0)
        } else if currentFile.size > 0 && duration > 1 {
            brStr = String(format: "~%.2f Mbps（平均）", (Double(currentFile.size) * 8.0 / duration) / 1_000_000.0)
        } else {
            brStr = "读取中…"
        }
        let pxSpd = isRaw ? LocalStreamProxy.shared.currentSpeedBytesPerSec : 0
        let spdStr = pxSpd > 1024 ? "\(JsonHelper.formatBytes(Int64(pxSpd)))/s" : "正常"
        var lines = [
            "片源通道：\(prov) · \(streamTag)",
            "画面规格：\(resStr)",
            "视频码率：\(brStr)",
            "硬解引擎：Apple VideoToolbox (AVPlayer)",
            "加速拉流：\(spdStr)"
        ]
        if !isRaw {
            lines.append("提示：切「原画直链」享原片高码率，MKV/DTS 可在详情页调起 Infuse/VLC")
        }
        statsText = lines.joined(separator: "\n")
    }
}

struct AVPlayerSurfaceIOS: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.showsPlaybackControls = false
        vc.allowsPictureInPicturePlayback = true
        vc.videoGravity = .resizeAspect
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}
