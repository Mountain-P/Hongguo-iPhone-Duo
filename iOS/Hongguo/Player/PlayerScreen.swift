import AVFoundation
import HongguoCore
import SwiftUI
import UIKit

extension CatalogService {
    var usesHongguoWebsiteCatalog: Bool {
        self is NativeCatalogService || self is DirectWebService
    }
}

@MainActor
struct PlayerScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @EnvironmentObject private var appModel: AppModel
    @StateObject private var model: PlayerModel
    @StateObject private var prefetchNetworkPolicy = PlaybackPrefetchNetworkPolicy()
    private let onClose: (() -> Void)?
    private let onSeriesSwipe: ((Int) -> Void)?
    private let isPreview: Bool
    private let websiteSeriesURL: URL?
    private let playbackSession: PlaybackRouteSession?
    private let onOpenSeries: (() -> Void)?
    private let onTransitionFrameConsumed: ((UUID) -> Void)?
    private let related: [Series]
    @State private var showingEpisodes = false
    @State private var showingMore = false
    @State private var showingComments = false
    @StateObject private var pip = PictureInPictureController()
    @StateObject private var danmaku = DanmakuController()
    @StateObject private var comments = CommentsController()
    @AppStorage("danmaku.enabled.v1") private var danmakuEnabled = false
    @AppStorage("danmaku.fontScale.v1") private var danmakuFontScale = 1.0
    @AppStorage("danmaku.opacity.v1") private var danmakuOpacity = 0.9
    @AppStorage("danmaku.density.v1") private var danmakuDensity = 1.0
    @AppStorage("danmaku.speed.v1") private var danmakuSpeed = 1.0
    @State private var controlsVisible = true
    // A new preference version applies the fill-first default once to existing
    // installs. Subsequent manual fit/fill choices remain persistent.
    @AppStorage("playerFillsScreen.v2") private var fillsScreen = true
    @State private var isScrubbing = false
    @State private var scrubPosition: Double = 0
    @State private var hideTask: Task<Void, Never>?
    @State private var episodeNotice: String?
    @State private var episodeNoticeTask: Task<Void, Never>?
    @State private var seekNotice: PlaybackDoubleTap.Side?
    @State private var seekNoticeTask: Task<Void, Never>?
    @GestureState private var holdingBoost = false
    @State private var boostStarted = false
    @State private var boostCommitted = false
    @State private var boostStartedLocked = false
    @State private var suppressBoostUntilRelease = false
    @State private var lastBoostEndAt = Date.distantPast
    @State private var lastHoverRevealAt = Date.distantPast
    @State private var lastHoverLocation: CGPoint?
    @State private var transitionFrame: PlaybackTransitionFrame?
    @State private var surfaceReadyItem: UUID?
    @State private var swipe: EpisodeSwipeState?
    @GestureState private var episodeDragging = false

    init(series: Series, episodes: [Episode], initialEpisodeID: String, resumeSeconds: Double,
         service: any CatalogService, onProgress: @escaping (Episode, Double, Double) -> Void,
         onClose: (() -> Void)? = nil, onSeriesSwipe: ((Int) -> Void)? = nil,
         isPreview: Bool = false, onOpenSeries: (() -> Void)? = nil,
         transitionFrame: PlaybackTransitionFrame? = nil, onTransitionFrameConsumed: ((UUID) -> Void)? = nil,
         handoff: PreviewPlaybackHandoff? = nil, handoffContext: PlaybackHandoffEligibility.Context? = nil,
         sceneActive: Bool = true, retainedModel: PlayerModel? = nil, session: PlaybackRouteSession? = nil,
         related: [Series] = []) {
        self.onClose = onClose
        self.onSeriesSwipe = onSeriesSwipe
        self.isPreview = isPreview
        self.websiteSeriesURL = service.usesHongguoWebsiteCatalog ? WebsiteEpisode.seriesURL(seriesID: series.id) : nil
        self.playbackSession = session
        self.onOpenSeries = onOpenSeries
        self.onTransitionFrameConsumed = onTransitionFrameConsumed
        // Related works are only shown off the preview feed, where the user is watching
        // the full series and the detail metadata has been loaded.
        self.related = isPreview ? [] : related
        _transitionFrame = State(initialValue: transitionFrame?.matches(seriesID: series.id,
            episodeID: retainedModel?.currentEpisode?.id ?? initialEpisodeID,
            seconds: retainedModel?.elapsed ?? resumeSeconds) == true ? transitionFrame : nil)
        _model = StateObject(wrappedValue: retainedModel ?? Self.makeModel(series: series, episodes: episodes,
            initialEpisodeID: initialEpisodeID, resumeSeconds: resumeSeconds, service: service,
            onProgress: onProgress, isPreview: isPreview, handoff: handoff,
            context: handoffContext, sceneActive: sceneActive))
    }

    static func makeModel(series: Series, episodes: [Episode], initialEpisodeID: String,
                                  resumeSeconds: Double, service: any CatalogService,
                                  onProgress: @escaping (Episode, Double, Double) -> Void, isPreview: Bool,
                                  handoff: PreviewPlaybackHandoff?, context: PlaybackHandoffEligibility.Context?,
                                  sceneActive: Bool) -> PlayerModel {
        if !isPreview, let handoff, let context,
           let reused = handoff.claim(detail: .init(series: series, episodes: episodes),
               episodeID: initialEpisodeID, seconds: resumeSeconds, service: service,
               context: context, sceneActive: sceneActive, onProgress: onProgress) { return reused }
        handoff?.dispose()
        return PlayerModel(series: series, episodes: episodes, initialEpisodeID: initialEpisodeID,
            resumeSeconds: resumeSeconds, service: service, onProgress: onProgress, isPreview: isPreview)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                // Only the media canvas ignores native bar/container insets.
                // Its picture frame stays unchanged as the controls appear.
                GeometryReader { geometry in
                    let region = viewingRegion(geometry)
                    ZStack(alignment: .topLeading) {
                        Color.black
                        NativePlayerSurface(player: model.player, fillsScreen: fillsScreen,
                            onReadyForDisplayChange: { ready in
                                surfaceReadyItem = ready ? model.playbackItemIdentity : nil
                                if ready { model.recordFirstFrame() }
                                finishTransitionIfReady()
                            },
                            onLayerAvailable: { layer in
                                guard !isPreview else { return }
                                pip.attach(to: layer)
                            })
                            .frame(width: region.width, height: region.height)
                            .clipped()
                            .position(x: region.midX, y: region.midY)
                        if let displayFrame = transitionFrame ?? model.episodeTransitionFrame {
                            Image(uiImage: displayFrame.image).resizable()
                                .aspectRatio(contentMode: fillsScreen ? .fill : .fit)
                                .frame(width: region.width, height: region.height).clipped()
                                .position(x: region.midX, y: region.midY)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                        danmakuLayer(region: region)
                        videoTouchSurface(width: geometry.size.width)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                        if let seekNotice {
                            PlaybackSeekNotice(side: seekNotice)
                                .accessibilityIdentifier("player.seekNotice")
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .onContinuousHover(coordinateSpace: .global, perform: updateHover)
                    .onHover { inside in
                        if !inside { scheduleAutoHide() }
                    }
                }
                .ignoresSafeArea(.container)

                // Foreground information follows the system-provided safe area,
                // independently of the full-bleed picture behind the native bars.
                GeometryReader { geometry in
                    let region = viewingRegion(geometry)
                    ZStack(alignment: .topLeading) {
                        floatingInformation(in: region)
                            .opacity(controlsVisible ? 1 : 0)
                            .allowsHitTesting(controlsVisible)
                            .accessibilityHidden(!controlsVisible)
                        statusOverlay
                            .frame(width: region.width, height: region.height)
                            .position(x: region.midX, y: region.midY)
                        centralPlaybackControl
                            .position(x: region.midX, y: region.midY)
                        VStack(spacing: 8) {
                            speedBoostHint.padding(.top, 12)
                            PlaybackQualityStatus(model: model)
                                .accessibilityIdentifier("player.qualityNotice")
                            PlaybackAudioStatus(model: model)
                                .accessibilityIdentifier("player.audioNotice")
                            episodeSwipeFeedback
                            if let episodeNotice {
                                Text(episodeNotice)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: 44)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .accessibilityIdentifier("player.episodeNotice")
                                    .allowsHitTesting(false)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(width: region.width, height: region.height)
                        .position(x: region.midX, y: region.midY)
                        .allowsHitTesting(model.isSpeedBoostLocked)
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
            .background { Color.black.ignoresSafeArea() }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { playerToolbar }
            // System bars overlay the picture; their axis/placement stays native.
            .toolbarBackground(.hidden, for: .navigationBar, .bottomBar)
            .toolbar(controlsVisible ? .visible : .hidden, for: .navigationBar, .bottomBar)
        }
        .background { Color.black.ignoresSafeArea() }
        .foregroundStyle(.white)
        .tint(.white)
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .task {
            guard !Task.isCancelled, playbackSession?.isDisposed != true else { return }
            if isPreview { model.setAutoNext(false) }
            model.setPrefetchNetworkAllowed(!isPreview && prefetchNetworkPolicy.allowsPrefetch)
            model.setSceneActive(scenePhase == .active)
            model.start()
            scheduleAutoHide()
        }
        .onDisappear {
            hideTask?.cancel()
            episodeNoticeTask?.cancel()
            clearSeekNotice()
            endBoostGesture()
            cancelEpisodeSwipe()
            discardTransitionFrame()
            if playbackSession == nil { model.stop() }
            Task { await appModel.flushLibrary() }
        }
        .onChange(of: scenePhase) { _, phase in
            model.setSceneActive(phase == .active)
            if phase != .active {
                episodeNoticeTask?.cancel()
                episodeNotice = nil
                clearSeekNotice()
                cancelEpisodeSwipe()
                discardTransitionFrame()
                cancelBoostGesture(); showControls()
            }
        }
        .onChange(of: model.isPlaying) { _, _ in scheduleAutoHide() }
        .onChange(of: prefetchNetworkPolicy.allowsPrefetch) { _, allowed in
            model.setPrefetchNetworkAllowed(!isPreview && allowed)
        }
        .onChange(of: model.canPausePlayback) { _, canPause in
            if !canPause { Task { await appModel.flushLibrary() } }
        }
        .onChange(of: model.isLoading) { _, loading in
            if loading { clearSeekNotice(); cancelBoostGesture(); cancelEpisodeSwipe(); surfaceReadyItem = nil }
            finishTransitionIfReady()
            scheduleAutoHide()
        }
        .onChange(of: model.isBuffering) { _, _ in scheduleAutoHide() }
        .onChange(of: model.errorMessage) { _, message in
            if message != nil { clearSeekNotice(); discardTransitionFrame() }
            showControls()
        }
        .onChange(of: model.currentEpisode?.id) { _, episodeID in
            if episodeID != transitionFrame?.episodeID { discardTransitionFrame() }
            clearSeekNotice()
            cancelEpisodeSwipe()
        }
        .onChange(of: model.elapsed) { _, _ in finishTransitionIfReady() }
        .task(id: episodeDragging) {
            guard !episodeDragging else { return }
            await Task.yield()
            if !episodeDragging { cancelEpisodeSwipe() }
        }
        .onChange(of: showingEpisodes) { _, _ in clearSeekNotice(); showControls() }
        .onChange(of: voiceOverEnabled) { _, _ in showControls() }
        .onChange(of: holdingBoost) { _, holding in
            if !holding {
                Task { @MainActor in
                    // The normal release callback owns feedback. Give it this turn
                    // before silently cleaning up a cancelled gesture.
                    await Task.yield()
                    guard !holdingBoost else { return }
                    if boostStarted { endBoostGesture() }
                    suppressBoostUntilRelease = false
                }
            }
        }
        .sheet(isPresented: $showingEpisodes) { episodePicker }
        .sheet(isPresented: $showingMore) {
            PlayerMoreSheet(model: model, fillsScreen: $fillsScreen, websiteSeriesURL: websiteSeriesURL,
                            danmakuEnabled: $danmakuEnabled, danmakuFontScale: $danmakuFontScale,
                            danmakuOpacity: $danmakuOpacity, danmakuDensity: $danmakuDensity,
                            danmakuSpeed: $danmakuSpeed, onDanmakuEnabledChange: { reloadDanmaku() })
        }
        .sheet(isPresented: $showingComments) {
            CommentsSheet(controller: comments, related: related)
        }
        .onChange(of: model.currentEpisode?.id) { _, _ in
            if showingComments { reloadComments() }
        }
    }

    @ToolbarContentBuilder
    private var playerToolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button {
                model.pauseAndSave()
                if let onClose { onClose() }
                else { dismiss() }
            } label: { Label("關閉", systemImage: "chevron.down") }
        }
        if isPreview, let onOpenSeries {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    cancelBoostGesture()
                    model.pauseAndSave()
                    onOpenSeries()
                } label: { Label("看整部", systemImage: "play.rectangle") }
                    .accessibilityIdentifier("player.openSeries")
            }
        }
        ToolbarItemGroup(placement: .bottomBar) {
            if !isPreview {
                Button(action: presentEpisodePicker) { Label("選集", systemImage: "square.grid.2x2") }
                    .accessibilityIdentifier("player.episodes")
            }
            Button { model.skip(-10, feedback: true); showControls() } label: { Label("後退十秒", systemImage: "gobackward.10") }
                .disabled(model.isLoading || model.duration <= 0)
            Button { model.skip(10, feedback: true); showControls() } label: { Label("前進十秒", systemImage: "goforward.10") }
                .disabled(model.isLoading || model.duration <= 0)
            speedMenu
            if isPreview {
                if model.supportsPlaybackQuality {
                    PlaybackQualityMenu(model: model)
                        .accessibilityIdentifier("player.quality")
                        .simultaneousGesture(TapGesture().onEnded { showControls() })
                }
                Button {
                    fillsScreen.toggle()
                    showControls()
                } label: {
                    Label(fillsScreen ? "顯示完整畫面" : "填滿螢幕",
                          systemImage: fillsScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .accessibilityValue(fillsScreen ? "等比填滿" : "完整比例")
            } else {
                Button {
                    danmakuEnabled.toggle()
                    if danmakuEnabled { reloadDanmaku() }
                    showControls()
                } label: {
                    Label(danmakuEnabled ? "關閉彈幕" : "開啟彈幕",
                          systemImage: danmakuEnabled ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                }
                .accessibilityValue(danmakuEnabled ? "開" : "關")
                .accessibilityIdentifier("player.danmaku")
                Button {
                    reloadComments()
                    showingComments = true
                    showControls()
                } label: { Label("評論", systemImage: "bubble.left.and.text.bubble.right") }
                    .accessibilityIdentifier("player.comments")
                if pip.isSupported {
                    Button {
                        pip.toggle()
                        showControls()
                    } label: {
                        Label(pip.isActive ? "結束子母畫面" : "子母畫面",
                              systemImage: pip.isActive ? "pip.exit" : "pip.enter")
                    }
                    .disabled(!pip.isPossible)
                    .accessibilityIdentifier("player.pip")
                }
                Button {
                    showingMore = true
                    showControls()
                } label: { Label("更多", systemImage: "ellipsis") }
                    .accessibilityIdentifier("player.more")
            }
        }
    }

    private var speedMenu: some View {
        Menu {
            ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { rate in
                Button {
                    model.selectSpeed(rate, feedback: true)
                    cancelBoostGesture()
                    showControls()
                } label: {
                    if model.effectiveSpeed == rate {
                        Label(String(format: "%g×", Double(rate)), systemImage: "checkmark")
                    } else { Text(String(format: "%g×", Double(rate))) }
                }
            }
        } label: { Label("播放速度", systemImage: "speedometer") }
            .accessibilityValue(String(format: "%g 倍速", Double(model.effectiveSpeed)))
            .simultaneousGesture(TapGesture().onEnded { showControls() })
    }

    @ViewBuilder
    private func danmakuLayer(region: CGRect) -> some View {
        ZStack {
            Color.clear
                .onChange(of: model.currentEpisode?.id) { _, _ in reloadDanmaku() }
                .task(id: danmakuEnabled) { if danmakuEnabled { reloadDanmaku() } }
            if danmakuEnabled && !isPreview && !danmaku.comments.isEmpty {
                DanmakuOverlay(comments: danmaku.comments, player: model.player,
                               fontScale: danmakuFontScale, opacity: danmakuOpacity,
                               density: danmakuDensity, speed: danmakuSpeed)
            }
        }
        .frame(width: region.width, height: region.height)
        .position(x: region.midX, y: region.midY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func reloadDanmaku() {
        guard danmakuEnabled, !isPreview, let episode = model.currentEpisode else { return }
        danmaku.ensureLoaded(seriesID: model.series.id, vid: episode.id, durationMs: Int(max(0, model.duration) * 1000))
    }

    private func reloadComments() {
        guard !isPreview, let episode = model.currentEpisode else { return }
        comments.ensureLoaded(seriesID: model.series.id, vid: episode.id)
    }

    private func viewingRegion(_ geometry: GeometryProxy) -> CGRect {
        let bounds = CGRect(origin: .zero, size: geometry.size)
        guard #available(iOS 27.1, *) else { return bounds }
        func expanded(_ frame: CGRect, margins: EdgeInsets) -> CGRect {
            CGRect(x: frame.minX - margins.leading, y: frame.minY - margins.top,
                   width: frame.width + margins.leading + margins.trailing,
                   height: frame.height + margins.top + margins.bottom)
        }
        let folds = geometry.reservedRegions(kind: .division).filter(\.isActive).map { expanded($0.frame, margins: $0.margins) }
        let cameras = geometry.reservedRegions(kind: .occlusion).filter(\.isActive).map { expanded($0.frame, margins: $0.margins) }
        let aspect = model.videoAspectRatio.isFinite && model.videoAspectRatio > 0 ? model.videoAspectRatio : 9 / 16
        var region = PlayerViewingRegion.best(in: bounds, avoiding: folds, aspect: aspect, anchor: CGPoint(x: bounds.midX, y: bounds.midY))
        let renderedFrame = fillsScreen ? region : PlayerViewingRegion.fit(region, aspect: aspect)
        if cameras.contains(where: { $0.intersects(renderedFrame) }) {
            region = PlayerViewingRegion.best(in: region, avoiding: cameras, aspect: aspect, anchor: CGPoint(x: region.midX, y: region.midY))
        }
        return region
    }

    private func floatingInformation(in region: CGRect) -> some View {
        let compact = region.height < 400
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            informationPanel(compact: compact)
                .frame(maxWidth: 560)
                .padding(.horizontal, compact ? 12 : 16)
                .padding(.bottom, compact ? 8 : 12)
        }
        .frame(width: region.width, height: region.height, alignment: .bottom)
        .position(x: region.midX, y: region.midY)
    }

    @ViewBuilder
    private func informationPanel(compact: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 16 : 20, style: .continuous)
        let content = footer(compact: compact)
            .padding(.horizontal, compact ? 12 : 16)
            .padding(.top, compact ? 8 : 10)
            .padding(.bottom, compact ? 4 : 6)
        if reduceTransparency {
            content
                .background(Color(white: 0.12), in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
        } else if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.ultraThinMaterial, in: shape)
        }
    }

    private func footer(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(model.series.title)
                    .font((compact ? Font.caption : .subheadline).weight(.semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let episode = model.currentEpisode {
                    Text("第 \(episode.number) 集")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            HStack(spacing: 8) {
                Text(timeLabel(isScrubbing ? scrubPosition : model.elapsed))
                    .frame(minWidth: 34, alignment: .leading)
                    .accessibilityLabel("已播放 \(timeLabel(model.elapsed))")
                FinePlaybackScrubber(elapsed: model.elapsed, duration: model.duration,
                    disabled: model.isLoading || model.duration <= 0,
                    bufferedRanges: model.bufferedRanges,
                    onEditingChanged: { editing, seconds in
                        if editing { clearSeekNotice(); cancelBoostGesture(); cancelEpisodeSwipe() }
                        isScrubbing = editing
                        scrubPosition = seconds
                        showControls()
                    }, onSeek: { model.seek(to: $0); showControls() })
                    .id(model.currentEpisode?.id)
                Text(timeLabel(model.duration))
                    .frame(minWidth: 34, alignment: .trailing)
                    .accessibilityLabel("總長 \(timeLabel(model.duration))")
            }
            .font(.caption.monospacedDigit())
            .frame(minHeight: 44)
            if !isPreview {
                Button(action: presentEpisodePicker) {
                    HStack(spacing: 8) {
                        Label("選集", systemImage: "list.bullet.rectangle")
                        Spacer(minLength: 8)
                        Text("共 \(model.episodes.count) 集")
                            .font(.caption).foregroundStyle(.white.opacity(0.8))
                        Image(systemName: "chevron.up")
                            .font(.caption.weight(.semibold))
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.episodes.isEmpty)
                .accessibilityLabel("選集")
                .accessibilityValue("共 \(model.episodes.count) 集")
                .accessibilityIdentifier("player.episodes")
            }
            if isPreview, onSeriesSwipe != nil {
                Text("上滑看下一部").font(.caption2).foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: .infinity).padding(.bottom, 5)
            }
        }
    }

    private func presentEpisodePicker() {
        clearSeekNotice()
        cancelBoostGesture()
        cancelEpisodeSwipe()
        showingEpisodes = true
        showControls()
    }

    @ViewBuilder
    private func videoTouchSurface(width: CGFloat) -> some View {
        let touch = Color.clear
            .contentShape(Rectangle())
            .gesture(videoTapGesture(width: width))
            .simultaneousGesture(speedBoostGesture)
            .simultaneousGesture(verticalSwipeGesture)
            .id(model.playbackItemIdentity)
            .accessibilityLabel("影片")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { showControls() }
            .accessibilityAction(named: Text("顯示播放控制")) { showControls() }
            .accessibilityAction(named: Text("後退十秒")) { seekFromDoubleTap(.backward) }
            .accessibilityAction(named: Text("前進十秒")) { seekFromDoubleTap(.forward) }
            .accessibilityAction(named: Text(model.canPausePlayback ? "暫停" : "播放")) {
                togglePlaybackFromUser()
            }
            .accessibilityAction(named: Text(model.isSpeedBoostLocked ? "解除 2 倍速鎖定" : "鎖定 2 倍速")) {
                cancelBoostGesture()
                if model.isSpeedBoostLocked { model.unlockSpeedBoost(feedback: true) }
                else { model.lockSpeedBoost(feedback: true) }
            }
        if !isPreview {
            touch
                .accessibilityAction(named: Text("下一集")) { navigateEpisode(.next) }
                .accessibilityAction(named: Text("上一集")) { navigateEpisode(.previous) }
        } else if onSeriesSwipe != nil {
            touch
                .accessibilityAction(named: Text("下一部推薦")) { onSeriesSwipe?(1) }
                .accessibilityAction(named: Text("上一部推薦")) { onSeriesSwipe?(-1) }
        } else { touch }
    }

    private func videoTapGesture(width: CGFloat) -> some Gesture {
        SpatialTapGesture(count: 2)
            .exclusively(before: SpatialTapGesture(count: 1))
            .onEnded { result in
                switch result {
                case .first(let value):
                    // Use this surface's geometry; Duo can change width.
                    if let side = PlaybackDoubleTap.side(x: Double(value.location.x), width: Double(width)) {
                        seekFromDoubleTap(side)
                    }
                case .second:
                    guard !boostStarted, !holdingBoost, !episodeDragging,
                          Date().timeIntervalSince(lastBoostEndAt) > 0.25 else { return }
                    toggleControlsVisibility()
                }
            }
    }

    private func seekFromDoubleTap(_ side: PlaybackDoubleTap.Side) {
        guard scenePhase == .active, !showingEpisodes, !isScrubbing, !episodeDragging,
              !boostStarted, !holdingBoost, model.isInitialSeekComplete,
              Date().timeIntervalSince(lastBoostEndAt) > 0.25,
              model.skip(PlaybackDoubleTap.seekOffset(side: side), feedback: true) else { return }
        seekNoticeTask?.cancel()
        seekNotice = side
        seekNoticeTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard !Task.isCancelled else { return }
            seekNotice = nil
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-playback-gesture-diagnostics") {
            NSLog("PlaybackDoubleTap preview=0 direction=%@ controls=%d", side == .backward ? "backward" : "forward", controlsVisible ? 1 : 0)
        }
        #endif
    }

    private func clearSeekNotice() {
        seekNoticeTask?.cancel()
        seekNoticeTask = nil
        seekNotice = nil
    }

    private var verticalSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 20)
            .updating($episodeDragging) { _, state, _ in state = true }
            .onChanged { value in
                guard canSwipeEpisode, !isPreview,
                      let current = model.currentEpisode,
                      let index = model.episodes.firstIndex(where: { $0.id == current.id }) else { return }
                if swipe == nil { swipe = EpisodeSwipeState(currentIndex: index,
                    episodeAvailability: model.episodes.map(\.isAvailable)) }
                let previouslyArmed = swipe?.feedback.isArmed == true
                swipe?.update(horizontal: Double(value.translation.width), vertical: Double(value.translation.height),
                    isHolding: holdingBoost || boostStarted, isScrubbing: isScrubbing)
                if !previouslyArmed, swipe?.feedback.isArmed == true {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            }
            .onEnded { value in
                defer { cancelEpisodeSwipe() }
                guard canSwipeEpisode, !boostStarted, !holdingBoost else { return }
                if isPreview {
                    guard abs(value.translation.height) > 90,
                          abs(value.translation.height) > abs(value.translation.width) * 1.2 else { return }
                    onSeriesSwipe?(value.translation.height < 0 ? 1 : -1)
                    return
                }
                guard var completed = swipe else { return }
                let target = completed.end(horizontal: Double(value.translation.width), vertical: Double(value.translation.height))
                let feedback = completed.feedback
                let isBoundary = feedback.blockedReason == .firstEpisode || feedback.blockedReason == .lastEpisode ||
                    feedback.blockedReason == .unavailableEpisode
                // A returned/diagonal drag never commits, including at a boundary.
                let boundaryAttempt = isBoundary && feedback.direction != nil && abs(value.translation.height) > 90 &&
                    abs(value.translation.height) > abs(value.translation.width) * 1.2
                if target != nil || boundaryAttempt {
                    navigateEpisode(value.translation.height < 0 ? .next : .previous)
                }
            }
    }

    private var canSwipeEpisode: Bool {
        !showingEpisodes && !isScrubbing && scenePhase == .active && !model.isLoading &&
            Date().timeIntervalSince(lastBoostEndAt) > 0.25
    }

    @ViewBuilder
    private var episodeSwipeFeedback: some View {
        if let feedback = swipe?.feedback, let direction = feedback.direction,
           feedback.progress > 0.12, !boostStarted, !holdingBoost {
            HStack(spacing: 10) {
                Image(systemName: direction == .next ? "arrow.up" : "arrow.down")
                VStack(alignment: .leading, spacing: 3) {
                    Text(swipeTitle(feedback)).font(.subheadline.weight(.semibold))
                    Text(feedback.blockedReason != nil ? "放開保留目前分集" :
                        (feedback.isArmed ? "放開切換" : "繼續滑動，放開可返回"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                ProgressView(value: feedback.progress).frame(width: 45).tint(Theme.accent)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
            .offset(y: CGFloat(feedback.progress * (direction == .next ? -6 : 6)))
            .padding(.top, 54).allowsHitTesting(false)
            .accessibilityIdentifier("player.episodeSwipeFeedback")
        }
    }

    private func swipeTitle(_ feedback: EpisodeSwipeState.Feedback) -> String {
        switch feedback.blockedReason {
        case .firstEpisode: return "已經是第一集了"
        case .lastEpisode: return "已經是最後一集了"
        case .unavailableEpisode: return "相鄰分集尚未開放"
        default:
            if let index = feedback.targetIndex, model.episodes.indices.contains(index) {
                return "第 \(model.episodes[index].number) 集"
            }
            return "滑動切換分集"
        }
    }

    private func cancelEpisodeSwipe() {
        withAnimation(.easeOut(duration: 0.18)) { swipe = nil }
    }

    private func discardTransitionFrame() {
        guard let id = transitionFrame?.id else { return }
        transitionFrame = nil
        onTransitionFrameConsumed?(id)
    }

    private func finishTransitionIfReady() {
        guard surfaceReadyItem == model.playbackItemIdentity, model.isInitialSeekComplete else { return }
        if model.episodeTransitionFrame != nil {
            model.finishVisualTransition()
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-playback-transition-diagnostics") {
                NSLog("EpisodeTransition ready=1 released=1")
            }
            #endif
        }
        guard transitionFrame != nil else { return }
        // Native surface readiness and the completed initial seek must both belong to this route.
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-playback-transition-diagnostics") {
            NSLog("PlaybackTransition formal ready=1 seekComplete=1 released=1")
        }
        #endif
        discardTransitionFrame()
    }

    private func navigateEpisode(_ direction: EpisodeNavigation.Direction) {
        guard !showingEpisodes, !isScrubbing, scenePhase == .active else { return }
        cancelBoostGesture()
        let message: String
        switch model.navigateEpisode(direction) {
        case .episode(let episode): message = "第 \(episode.number) 集"
        case .first: message = "已經是第一集了"
        case .last: message = "已經是最後一集了"
        case .unavailable(let episode): message = "第 \(episode.number) 集尚未開放"
        case .missingCurrent: message = "分集尚未準備好，請稍後再試"
        }
        episodeNoticeTask?.cancel()
        episodeNotice = message
        if voiceOverEnabled { UIAccessibility.post(notification: .announcement, argument: message) }
        episodeNoticeTask = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled else { return }
            episodeNotice = nil
        }
    }

    private func updateHover(_ phase: HoverPhase) {
        switch phase {
        case .active(let location):
            guard !holdingBoost, !boostStarted else { return }
            // Global coordinates stay stable as native bars resize the safe
            // viewport. Only actual pointer movement reveals the controls.
            if let previous = lastHoverLocation {
                let dx = location.x - previous.x, dy = location.y - previous.y
                guard dx * dx + dy * dy >= 9 else { return }
            }
            let now = Date()
            guard now.timeIntervalSince(lastHoverRevealAt) >= 0.15 else { return }
            lastHoverLocation = location
            lastHoverRevealAt = now
            showControls()
        case .ended:
            scheduleAutoHide()
        }
    }

    @ViewBuilder
    private var statusOverlay: some View {
        if model.isLoading || model.showsBufferingIndicator {
            ProgressView(model.isLoading ? "正在準備影片…" : "影片緩衝中…")
                .padding(20)
                .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 16))
                .offset(y: model.isBuffering && !model.isLoading ? -80 : 0)
                .allowsHitTesting(false)
        }
        if let message = model.errorMessage {
            VStack(spacing: 18) {
                Image(systemName: "play.slash.fill").font(.largeTitle)
                Text(message).multilineTextAlignment(.center).font(.callout)
                Button("重新載入") {
                    model.retry()
                    showControls()
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                if !isPreview {
                    if let websiteSeriesURL {
                        Link(destination: websiteSeriesURL) { Label("在紅果官網開啟劇頁", systemImage: "arrow.up.right.square") }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("player.openWebsite")
                    }
                    if model.episodes.count > 1 {
                        Button("選擇其他集數", action: presentEpisodePicker).buttonStyle(.bordered)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 340)
            .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 20))
            .padding()
        }
    }

    private func togglePlaybackFromUser() {
        cancelBoostGesture()
        model.togglePlayback()
        showControls()
    }

    @ViewBuilder
    private var centralPlaybackControl: some View {
        if !model.isLoading, model.errorMessage == nil, model.duration > 0,
           controlsVisible || !model.canPausePlayback {
            let button = Button(action: togglePlaybackFromUser) {
                Image(systemName: model.canPausePlayback ? "pause.fill" : "play.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .frame(width: 68, height: 68)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.canPausePlayback ? "暫停" : "播放")
            .accessibilityIdentifier("player.centerPlayPause")
            if reduceTransparency {
                button.background(Color(white: 0.12), in: Circle())
            } else if #available(iOS 26.0, *) {
                button.glassEffect(.regular.interactive(), in: Circle())
            } else {
                button.background(.ultraThinMaterial, in: Circle())
            }
        }
    }

    private func showControls() {
        hideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
        scheduleAutoHide()
    }

    private func toggleControlsVisibility() {
        hideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
        if controlsVisible { scheduleAutoHide() }
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        guard controlsVisible, model.isPlaying, !model.isLoading, !model.isBuffering, model.errorMessage == nil,
              !showingEpisodes, !isScrubbing, !voiceOverEnabled, !boostStarted, scenePhase == .active else { return }
        hideTask = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }
        }
    }

    private var speedBoostGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.35, maximumDistance: 28)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($holdingBoost) { value, state, _ in
                if case .second(true, _) = value { state = true }
            }
            .onChanged { value in
                guard case .second(true, let drag) = value,
                      !suppressBoostUntilRelease,
                      !model.isLoading, model.errorMessage == nil, model.duration > 0 else { return }
                if !boostStarted {
                    clearSeekNotice()
                    cancelEpisodeSwipe()
                    boostStarted = true
                    boostCommitted = false
                    boostStartedLocked = model.isSpeedBoostLocked
                    hideTask?.cancel()
                    model.beginSpeedBoost(feedback: true)
                }
                guard !boostCommitted, let drag else { return }
                if !boostStartedLocked, drag.translation.height <= -60 {
                    model.lockSpeedBoost(feedback: true)
                    boostCommitted = true
                } else if boostStartedLocked, drag.translation.height >= 60 {
                    model.unlockSpeedBoost(feedback: true)
                    model.endSpeedBoost()
                    boostCommitted = true
                }
            }
            .onEnded { _ in endBoostGesture(feedback: !suppressBoostUntilRelease); suppressBoostUntilRelease = false }
    }

    private func cancelBoostGesture() {
        if holdingBoost || boostStarted { suppressBoostUntilRelease = true }
        endBoostGesture()
    }

    private func endBoostGesture(feedback: Bool = false) {
        if boostStarted { lastBoostEndAt = Date() }
        model.endSpeedBoost(feedback: feedback && boostStarted)
        boostStarted = false
        boostCommitted = false
        if controlsVisible { scheduleAutoHide() }
    }

    @ViewBuilder
    private var speedBoostHint: some View {
        if model.isSpeedBoostLocked {
            Button {
                cancelBoostGesture()
                model.unlockSpeedBoost(feedback: true)
            } label: {
                Label("2 倍速已鎖定 · 長按下滑解除", systemImage: "lock.fill")
                    .font(.caption.weight(.semibold))
                    .lineLimit(2)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("解除 2 倍速鎖定")
            .padding(.horizontal, 16)
        } else if model.isSpeedBoosting {
            Text("2 倍速 · 上滑鎖定")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.horizontal, 16)
                .accessibilityAddTraits(.updatesFrequently)
        }
    }

    private func timeLabel(_ value: Double) -> String {
        let seconds = value.isFinite ? max(0, Int(value)) : 0
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var episodePicker: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 12)], spacing: 12) {
                    ForEach(model.episodes) { episode in
                        Button {
                            model.select(episode)
                            showingEpisodes = false
                        } label: {
                            VStack(spacing: 5) {
                                Text("\(episode.number)").font(.headline)
                                if !episode.isAvailable { Image(systemName: "lock.fill").font(.caption2) }
                            }
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .foregroundStyle(episode.isAvailable ? Color.white : Theme.muted)
                            .background(model.currentEpisode?.id == episode.id ? Theme.accent : Color.white.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 12))
                        }
                        .disabled(!episode.isAvailable)
                        .accessibilityLabel("第 \(episode.number) 集\(episode.isAvailable ? "" : "，來源未提供")")
                        .id(episode.id)
                    }
                }
                .padding(20)
                Text("播放依來源當次提供的影片為準。")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20)
            }
            .navigationTitle(model.series.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingEpisodes = false } label: { Label("完成", systemImage: "checkmark") }
                }
            }
            .onAppear {
                // Open where the viewer is, not episode 1 — short-drama runs are
                // often 60–100+ episodes, so landing on the current one matters.
                guard let current = model.currentEpisode?.id else { return }
                DispatchQueue.main.async { proxy.scrollTo(current, anchor: .center) }
            }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

@MainActor
struct NativePlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    let fillsScreen: Bool
    var onReadyForDisplayChange: ((Bool) -> Void)? = nil
    var onLayerAvailable: ((AVPlayerLayer) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerLayerSurface {
        let view = PlayerLayerSurface()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.clipsToBounds = true
        view.playerLayer.player = player
        view.playerLayer.videoGravity = fillsScreen ? .resizeAspectFill : .resizeAspect
        context.coordinator.observe(view.playerLayer, player: player, callback: onReadyForDisplayChange)
        // Hand the backing layer up (outside this update pass) so Picture-in-Picture can bind to it.
        if let onLayerAvailable {
            let layer = view.playerLayer
            Task { @MainActor in onLayerAvailable(layer) }
        }
        return view
    }

    func updateUIView(_ view: PlayerLayerSurface, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
            context.coordinator.observe(view.playerLayer, player: player, callback: onReadyForDisplayChange)
        } else { context.coordinator.update(callback: onReadyForDisplayChange) }
        view.playerLayer.videoGravity = fillsScreen ? .resizeAspectFill : .resizeAspect
    }

    static func dismantleUIView(_ view: PlayerLayerSurface, coordinator: Coordinator) {
        coordinator.invalidate()
        view.playerLayer.player = nil
    }

    @MainActor
    final class Coordinator {
        private var readyObservation: NSKeyValueObservation?
        private var itemObservation: NSKeyValueObservation?
        private var callback: ((Bool) -> Void)?
        private weak var layer: AVPlayerLayer?
        private weak var observedItem: AVPlayerItem?
        private var generation = UUID()
        private var itemGeneration = UUID()
        private var lastReady: Bool?

        func observe(_ layer: AVPlayerLayer, player: AVPlayer, callback: ((Bool) -> Void)?) {
            invalidate()
            self.layer = layer
            self.callback = callback
            let token = generation
            bindReadiness(to: player.currentItem, layer: layer, token: token)
            itemObservation = player.observe(\.currentItem, options: [.new]) { [weak self] player, _ in
                let item = player.currentItem
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token,
                          let layer = self.layer, layer.player?.currentItem === item else { return }
                    self.bindReadiness(to: item, layer: layer, token: token)
                }
            }
        }

        private func bindReadiness(to item: AVPlayerItem?, layer: AVPlayerLayer, token: UUID) {
            readyObservation?.invalidate()
            itemGeneration = UUID()
            let itemToken = itemGeneration
            observedItem = item
            // Readiness is per item: an old true must not suppress the new item's true.
            lastReady = nil
            // Deliver state outside UIViewRepresentable's update transaction.
            readyObservation = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token, self.itemGeneration == itemToken,
                          self.observedItem === item, let layer = self.layer,
                          layer.player?.currentItem === item else { return }
                    // Query the current layer instead of delivering an older captured ready bit.
                    self.report(item != nil && layer.isReadyForDisplay)
                }
            }
        }

        func update(callback: ((Bool) -> Void)?) { self.callback = callback }

        func invalidate() {
            generation = UUID(); itemGeneration = UUID()
            readyObservation?.invalidate(); readyObservation = nil
            itemObservation?.invalidate(); itemObservation = nil
            callback = nil; layer = nil; observedItem = nil; lastReady = nil
        }

        private func report(_ ready: Bool) {
            guard lastReady != ready else { return }
            lastReady = ready
            callback?(ready)
        }
    }
}

@MainActor
final class PlayerLayerSurface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}





/// Only the picture avoids active fold/camera regions. Native containers place all bars.
enum PlayerViewingRegion {
    static func fit(_ rect: CGRect, aspect: CGFloat) -> CGRect {
        let width = max(0, min(rect.width, rect.height * aspect))
        let height = width / aspect
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }

    static func best(in bounds: CGRect, avoiding obstacles: [CGRect], aspect: CGFloat, anchor: CGPoint) -> CGRect {
        let regions = obstacles.reduce([bounds]) { regions, obstacle in
            regions.flatMap { region -> [CGRect] in
                let blocked = region.intersection(obstacle)
                guard !blocked.isNull, blocked.width > 0, blocked.height > 0 else { return [region] }
                return [
                    CGRect(x: region.minX, y: region.minY, width: blocked.minX - region.minX, height: region.height),
                    CGRect(x: blocked.maxX, y: region.minY, width: region.maxX - blocked.maxX, height: region.height),
                    CGRect(x: region.minX, y: region.minY, width: region.width, height: blocked.minY - region.minY),
                    CGRect(x: region.minX, y: blocked.maxY, width: region.width, height: region.maxY - blocked.maxY)
                ].filter { $0.width > 1 && $0.height > 1 }
            }
        }
        func score(_ candidate: CGRect) -> CGFloat {
            let image = fit(candidate, aspect: aspect)
            let dx = image.midX - anchor.x, dy = image.midY - anchor.y
            return image.width * image.height - (dx * dx + dy * dy) * 0.15
        }
        return regions.max { score($0) < score($1) } ?? bounds
    }
}
