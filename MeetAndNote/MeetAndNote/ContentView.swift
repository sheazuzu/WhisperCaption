import AppKit
import SwiftUI
import QuickLook

/// Live caption chat — single unified feed (messenger-style).
///   System bubbles  → LEFT, neutral purple — "the other side speaking"
///   Microphone      → RIGHT, blue accent  — "me speaking"
/// Both sources are recognized in PARALLEL; their bubbles intermix in a
/// single timeline sorted by `startedAt`. Screenshots ride on the system
/// side.
struct ContentView: View {

    @Environment(CaptionStream.self)     private var stream
    @Environment(SettingsStore.self)     private var settings
    @Environment(ChatHistoryStore.self)  private var history

    /// Transcript keyword search (⌘F) — bar lives in the top bar, match
    /// highlighting/scrolling in the chat feed.
    @State private var search = TranscriptSearchState()

    var body: some View {
        VStack(spacing: 0) {
            TopBar(stream: stream, search: search)
            UnifiedChat(stream: stream, search: search)
            BottomBar(stream: stream)
        }
        .frame(minWidth: 760, idealWidth: 920, minHeight: 600, idealHeight: 720)
        .background(BackgroundGradient())
        .containerBackground(.background.secondary, for: .window)
    }
}

// MARK: - Background

/// Soft accent-tinted vignette behind everything.
private struct BackgroundGradient: View {
    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)

            LinearGradient(
                colors: [
                    Color.accentColor.opacity(0.18),
                    Color.accentColor.opacity(0.04),
                    Color.clear
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .blendMode(.plusLighter)

            RadialGradient(
                colors: [Color.accentColor.opacity(0.10), .clear],
                center: .topLeading,
                startRadius: 20,
                endRadius: 380
            )
            .blendMode(.plusLighter)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Top bar

private struct TopBar: View {
    @Bindable var stream: CaptionStream
    let search: TranscriptSearchState
    @Environment(ChatHistoryStore.self) private var history
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                BrandMark()

                ChatPicker(stream: stream, history: history)

                LanguagePill(stream: stream)

                Spacer(minLength: 12)

                StatusPill(state: stream.state, elapsed: stream.elapsedSeconds)

                ControlButton(stream: stream)

                Button {
                    if search.isPresented { search.dismiss() } else { search.present() }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .keyboardShortcut("f", modifiers: .command)
                .disabled(stream.captions.isEmpty)
                .help("Search transcript (⌘F)")
                .accessibilityLabel("Search transcript")

                Button {
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .help("Settings… (⌘,)")
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("mainHUD.settings")
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)

            if search.isPresented {
                TranscriptSearchBar(search: search)
                    .padding(.horizontal, 22)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            Divider()
                .opacity(0.25)
        }
        .background(.bar)
        .animation(.easeInOut(duration: 0.18), value: search.isPresented)
    }
}

/// App logo + wordmark.
private struct BrandMark: View {
    var body: some View {
        Text("MeetAndNote")
            .font(.system(size: 20, weight: .bold, design: .rounded))
            .tracking(-0.5)
            .foregroundStyle(.primary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("MeetAndNote")
    }
}

private struct ChatPicker: View {
    @Bindable var stream: CaptionStream
    let history: ChatHistoryStore

    @State private var showRenameAlert: Bool = false
    @State private var renameDraft: String = ""

    var body: some View {
        Menu {
            Button {
                stream.newSession()
            } label: {
                Label("New chat", systemImage: "square.and.pencil")
            }
            .disabled(stream.state.isBusy)

            Button {
                beginRename()
            } label: {
                Label("Rename current chat…", systemImage: "pencil")
            }

            if stream.activeSession.hasCustomTitle {
                Button(role: .destructive) {
                    stream.renameActiveSession(to: nil)
                    history.refreshIndex()
                } label: {
                    Label("Reset name to timestamp", systemImage: "arrow.uturn.backward")
                }
            }

            if !history.index.isEmpty {
                Divider()
                Section("History") {
                    ForEach(history.index) { meta in
                        Button {
                            stream.activate(sessionID: meta.id)
                        } label: {
                            if meta.id == stream.activeSession.id {
                                Label(meta.displayName, systemImage: "checkmark")
                            } else {
                                Text(meta.displayName)
                            }
                        }
                        .disabled(stream.state.isBusy && meta.id != stream.activeSession.id)
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                if stream.activeSession.hasCustomTitle {
                    Text(stream.activeSession.displayName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(stream.activeSession.displayName)
                        .font(.system(.callout, design: .monospaced).weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                Capsule(style: .continuous)
                    .fill(.regularMaterial)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityIdentifier("mainHUD.chatMenu")
        .help("Active chat. Open the menu to switch, rename or start a new one.")
        .contextMenu {
            Button("Rename current chat…") { beginRename() }
            if stream.activeSession.hasCustomTitle {
                Button(role: .destructive) {
                    stream.renameActiveSession(to: nil)
                    history.refreshIndex()
                } label: {
                    Text("Reset name to timestamp")
                }
            }
        }
        .alert("Rename chat", isPresented: $showRenameAlert) {
            TextField("Chat name", text: $renameDraft)
            Button("Save") {
                let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                stream.renameActiveSession(to: trimmed.isEmpty ? nil : trimmed)
                history.refreshIndex()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Give this chat a short, memorable name. Leave empty to restore the auto-generated timestamp id.")
        }
    }

    private func beginRename() {
        renameDraft = stream.activeSession.hasCustomTitle ? (stream.activeSession.title ?? "") : ""
        showRenameAlert = true
    }
}

/// Read-only pill that shows the language selection. Full editing
/// happens in Settings → Speech Recognition.
private struct LanguagePill: View {
    let stream: CaptionStream

    private var label: String {
        let langs = stream.languages.selectedLanguages
        if langs.isEmpty { return "Auto" }
        let badges = langs.map(\.badge).sorted()
        if badges.count <= 3 {
            return badges.joined(separator: "+")
        }
        return "\(badges.count) langs"
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "globe")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule(style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .help("Selected languages. Configure in Settings → Speech Recognition.")
    }
}

private struct StatusPill: View {
    let state: CaptionStream.State
    let elapsed: TimeInterval

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
                .shadow(color: dotColor.opacity(0.55), radius: 4)
                .symbolEffect(.pulse, options: .repeating, isActive: state.isRunning)
            Text(label)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
            if state.isRunning {
                Text(formatElapsed(elapsed))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            Capsule(style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(dotColor.opacity(0.25), lineWidth: 0.6)
        )
    }

    private var dotColor: Color {
        switch state {
        case .idle:                                   return .secondary
        case .checkingPermissions, .loadingModel,
             .starting, .stopping:                    return .orange
        case .running:                                return .red
        case .error:                                  return .pink
        }
    }

    private var label: String {
        switch state {
        case .idle:                                   return "Ready"
        case .checkingPermissions:                    return "Checking permissions…"
        case .loadingModel(_, let m):                 return m
        case .starting:                               return "Starting…"
        case .running:                                return "Live"
        case .stopping:                               return "Stopping…"
        case .error:                                  return "Error"
        }
    }

    private func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private struct ControlButton: View {
    @Bindable var stream: CaptionStream

    var body: some View {
        Button(action: { Task { await stream.toggle() } }) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .bold))
                Text(label)
                    .font(.callout.weight(.semibold))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(tint)
        .disabled(stream.state.isBusy)
        .shadow(color: tint.opacity(0.30), radius: 6, y: 3)
    }

    private var label: String {
        switch stream.state {
        case .idle, .error:               return "Start"
        case .running:                    return "Stop"
        case .checkingPermissions:        return "Permissions…"
        case .loadingModel:               return "Loading…"
        case .starting:                   return "Starting…"
        case .stopping:                   return "Stopping…"
        }
    }

    private var symbol: String {
        switch stream.state {
        case .running:                    return "stop.fill"
        case .error:                      return "arrow.clockwise"
        default:                          return "waveform"
        }
    }

    private var tint: Color {
        switch stream.state {
        case .running:                    return .red
        case .error:                      return .orange
        default:                          return .accentColor
        }
    }
}

// MARK: - Unified chat

private struct UnifiedChat: View {
    let stream: CaptionStream
    let search: TranscriptSearchState
    @Environment(SettingsStore.self) private var settings
    @Environment(ChatHistoryStore.self) private var history

    private var isLoading: Bool {
        if case .loadingModel = stream.state { return true }
        return false
    }

    /// Captions sorted by `startedAt` for a stable cross-source timeline.
    private var orderedCaptions: [Caption] {
        stream.captions.sorted { $0.startedAt < $1.startedAt }
    }

    var body: some View {
        VStack(spacing: 12) {
            SourceHeaderRow(
                stream: stream,
                micEnabled: stream.state.isRunning ? stream.activeMicrophone : settings.captureMicrophone,
                systemEnabled: stream.state.isRunning ? stream.activeSystemAudio : settings.captureSystemAudio
            )
            .disabled(stream.state.isBusy || stream.isCleaningUp)
            .padding(.horizontal, 18)
            .padding(.top, 14)

            if stream.hasPendingSourceChanges {
                HStack {
                    Label("Audio source changes apply on next Start", systemImage: "clock")
                        .font(.caption)
                    Spacer()
                    Button("Stop and Apply") {
                        Task { await stream.applySourceChanges() }
                    }
                }
                .padding(.horizontal, 18)
            }

            if case .error(let message) = stream.state {
                ErrorView(message: message, stream: stream)
                    .padding(.horizontal, 18)
            }

            if case .loadingModel(_, let message) = stream.state {
                if orderedCaptions.isEmpty {
                    LoadingView(message: message, isLocal: stream.activeEngine == .whisper)
                } else {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(message).font(.callout)
                    }
                }
            }

            if !orderedCaptions.isEmpty || !isLoading {
                CaptionFeed(
                    captions: orderedCaptions,
                    imageStore: history.imageStore(forSessionID: stream.activeSession.id),
                    search: search
                )
            }
        }
        .frame(maxHeight: .infinity)
        .onChange(of: search.query) { _, _ in
            search.refresh(captions: orderedCaptions)
        }
        .onChange(of: search.isPresented) { _, presented in
            if presented { search.refresh(captions: orderedCaptions) }
        }
        .onChange(of: stream.captions) { _, _ in
            // Live transcription / deletions / session restores — keep
            // the match list in sync while the user is searching.
            if search.isEngaged { search.refresh(captions: orderedCaptions) }
        }
    }
}

/// Two-up header with system on the left, mic on the right. Both halves
/// stay visible at all times; toggling capture-microphone or
/// capture-system-audio dims the matching half, disables its dropdown,
/// and flips the inline switch so the user can toggle either source
/// without leaving the HUD. Changes take effect on the next Start.
private struct SourceHeaderRow: View {
    let stream: CaptionStream
    let micEnabled: Bool
    let systemEnabled: Bool
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        let systemTint = Color.green
        let micTint    = Color.blue
        HStack(spacing: 12) {
            SourceHeaderCard(
                title: "System audio",
                subtitle: stream.state.isRunning ? (systemEnabled ? "Capturing now" : "Not capturing") : "What macOS is playing",
                symbol: "speaker.wave.3.fill",
                tint: systemTint,
                level: systemEnabled ? stream.systemLevel : 0,
                enabled: systemEnabled,
                control: AnyView(
                    HStack(spacing: 8) {
                        Toggle("Capture system audio", isOn: Binding(
                            get: { systemEnabled },
                            set: { settings.captureSystemAudio = $0 }
                        ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .tint(systemTint)
                            .disabled(stream.state.isRunning || !settings.captureMicrophone)
                            .help("Shows the current source. While running, use Next Start to change sources.")
                        if stream.state.isRunning {
                            Menu("Next Start") {
                                Toggle("Capture system audio", isOn: $settings.captureSystemAudio)
                                    .disabled(!settings.captureMicrophone)
                            }
                            .fixedSize()
                        }
                        SourceMenu(
                            direction: .output,
                            selectedUID: Binding(
                                get: { stream.routing.preferredOutputUID },
                                set: { stream.routing.preferredOutputUID = $0 }
                            ),
                            tint: systemTint
                        )
                        .disabled(!systemEnabled)
                    }
                )
            )
            SourceHeaderCard(
                title: "Microphone",
                subtitle: stream.state.isRunning ? (micEnabled ? "Capturing now" : "Not capturing") : "Me speaking",
                symbol: "mic.fill",
                tint: micTint,
                level: micEnabled ? stream.micLevel : 0,
                enabled: micEnabled,
                control: AnyView(
                    HStack(spacing: 8) {
                        Toggle("Capture microphone", isOn: Binding(
                            get: { micEnabled },
                            set: { settings.captureMicrophone = $0 }
                        ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .tint(micTint)
                            .disabled(stream.state.isRunning || !settings.captureSystemAudio)
                            .help("Shows the current source. While running, use Next Start to change sources.")
                        if stream.state.isRunning {
                            Menu("Next Start") {
                                Toggle("Capture microphone", isOn: $settings.captureMicrophone)
                                    .disabled(!settings.captureSystemAudio)
                            }
                            .fixedSize()
                        }
                        SourceMenu(
                            direction: .input,
                            selectedUID: Binding(
                                get: { stream.routing.preferredMicUID },
                                set: { stream.routing.preferredMicUID = $0 }
                            ),
                            tint: micTint
                        )
                        .disabled(!micEnabled)
                    }
                )
            )
        }
    }
}

private struct SourceHeaderCard: View {
    let title: String
    let subtitle: String
    let symbol: String
    let tint: Color
    let level: Float
    let enabled: Bool
    let control: AnyView

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(0.95), tint.opacity(0.70)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )

                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.30), .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.6
                        )

                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
                }
                .frame(width: 36, height: 36)
                .shadow(color: tint.opacity(0.35), radius: 5, y: 2)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                control
            }

            LevelMeter(level: level, tint: tint)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(tint.opacity(0.18), lineWidth: 0.8)
        )
        .overlay(alignment: .top) {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .trim(from: 0.0, to: 0.5)
                .stroke(
                    LinearGradient(
                        colors: [.white.opacity(0.22), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.7
                )
                .blendMode(.plusLighter)
                .allowsHitTesting(false)
        }
        .shadow(color: tint.opacity(0.10), radius: 8, y: 3)
        .opacity(enabled ? 1 : 0.55)
    }
}

/// Single ScrollView holding ALL captions in chronological order.
///
/// Auto-scroll is a single Bool: `SettingsStore.autoScrollMainHUD`, toggled
/// from a button next to "New chat" in the bottom bar. When on AND a stream
/// is running, every caption update jumps the feed to the latest. When off
/// (or when no stream is running), the viewport stays where the user put
/// it — so reading history isn't yanked away by the next partial.
/// Transcript search (⌘F) suspends auto-scroll while a query is active so
/// arriving captions don't yank the viewport away from the match the user
/// is reading.
///
/// We deliberately don't try to auto-detect "user scrolled up" via
/// `onScrollGeometryChange` — that produced a layout feedback loop with
/// `withAnimation` in earlier revisions. Explicit user-controlled toggle
/// is simpler and predictable.
private struct CaptionFeed: View {
    let captions: [Caption]
    let imageStore: ChatImageStore
    let search: TranscriptSearchState

    @Environment(SettingsStore.self) private var settings
    @Environment(CaptionStream.self) private var stream

    /// The active search needle, or nil when search is off/blank.
    private var activeQuery: String? {
        search.isEngaged ? search.trimmedQuery : nil
    }

    var body: some View {
        if captions.isEmpty {
            EmptyState(symbol: "waveform", tint: .secondary)
                .frame(maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(captions) { caption in
                            if let notice = caption.notice {
                                SystemNoticeRow(notice: notice)
                                    .id(caption.id)
                            } else {
                                Bubble(
                                    caption: caption,
                                    imageStore: imageStore,
                                    highlightQuery: activeQuery,
                                    isCurrentMatch: search.currentMatchID == caption.id
                                )
                                .id(caption.id)
                                // While a query is engaged, non-matching
                                // bubbles fade back so matches pop visually.
                                .opacity(
                                    activeQuery == nil || search.matchIDSet.contains(caption.id) ? 1 : 0.3
                                )
                            }
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("bottom")
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: captions.last?.updatedAt) { _, _ in
                    // Streaming path — partial caption updates fire many
                    // times per second. Gated by `isRunning` so the
                    // viewport isn't dragged around when nothing's
                    // actively transcribing.
                    guard settings.autoScrollMainHUD, stream.state.isRunning, activeQuery == nil else { return }
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                .onChange(of: captions.count) { _, _ in
                    // Discrete-event path — any new bubble (engine
                    // utterance, screenshot, etc). Not gated by
                    // `isRunning` because screenshots happen outside the
                    // stream. The delayed re-scroll catches screenshot
                    // bubbles whose final height is only known once the
                    // image has loaded and laid out.
                    guard settings.autoScrollMainHUD, activeQuery == nil else { return }
                    proxy.scrollTo("bottom", anchor: .bottom)
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        guard !search.isEngaged else { return }
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .onChange(of: settings.autoScrollMainHUD) { _, newValue in
                    // Just turned auto-scroll back on — jump to bottom once
                    // so the user lands on the latest message.
                    guard newValue else { return }
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                .onChange(of: search.currentMatchID) { _, _ in
                    // Follow the search cursor — center the current match
                    // so surrounding context stays readable.
                    scrollToCurrentMatch(proxy)
                }
                .onChange(of: search.navigationTick) { _, _ in
                    // Fires on navigation and on "new query, snap to
                    // match #1" — covers the case where the first match's
                    // ID didn't change between queries.
                    scrollToCurrentMatch(proxy)
                }
                .onAppear {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }

    /// Scrolls the current search match to the middle of the viewport.
    private func scrollToCurrentMatch(_ proxy: ScrollViewProxy) {
        guard let id = search.currentMatchID else { return }
        proxy.scrollTo(id, anchor: .center)
    }
}

private struct LevelMeter: View {
    let level: Float    // raw RMS, 0...~1 (speech usually 0.01...0.3)
    let tint: Color

    /// Compress wide dynamic range: sqrt makes quiet speech actually visible.
    private var fillFraction: CGFloat {
        let normalized = min(max(Double(level) * 4.0, 0), 1)
        return CGFloat(normalized.squareRoot())
    }

    private var dB: String {
        // 20·log10(rms). Floor at -60 dB so the readout doesn't go to -inf.
        let l = max(Double(level), 0.000001)
        let value = 20 * log10(l)
        if value < -60 { return "—" }
        return String(format: "%.0f dB", value)
    }

    var body: some View {
        HStack(spacing: 10) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(tint.opacity(0.10))

                    Capsule(style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    tint.opacity(0.55),
                                    tint,
                                    tint.opacity(0.85)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(3, geo.size.width * fillFraction))
                        .shadow(color: tint.opacity(0.45), radius: 4)
                        .animation(.linear(duration: 0.08), value: fillFraction)
                }
            }
            .frame(height: 8)

            Text(dB)
                .font(.system(.caption2, design: .monospaced).weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
                .contentTransition(.numericText())
        }
    }
}

/// Compact dropdown for picking an input or output device.
private struct SourceMenu: View {
    let direction: AudioDevices.Direction
    @Binding var selectedUID: String?
    let tint: Color

    @State private var devices: [AudioDevice] = []

    private var currentLabel: String {
        if let uid = selectedUID, let device = devices.first(where: { $0.uid == uid }) {
            return device.name
        }
        return "System"
    }

    var body: some View {
        Menu {
            Button {
                selectedUID = nil
            } label: {
                if selectedUID == nil {
                    Label("System default", systemImage: "checkmark")
                } else {
                    Text("System default")
                }
            }

            if !devices.isEmpty {
                Divider()
                ForEach(devices) { device in
                    Button {
                        selectedUID = device.uid
                    } label: {
                        if selectedUID == device.uid {
                            Label(device.name, systemImage: "checkmark")
                        } else {
                            Text(device.name)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(currentLabel)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(tint.opacity(0.14))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(tint.opacity(0.30), lineWidth: 0.6)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(maxWidth: 170)
        .onAppear { devices = AudioDevices.devices(for: direction) }
        .onTapGesture { devices = AudioDevices.devices(for: direction) }
    }
}

private struct EmptyState: View {
    let symbol: String
    let tint: Color
    @Environment(CaptionStream.self) private var stream

    private var status: (title: String, detail: String) {
        switch stream.state {
        case .idle:
            return ("Ready to transcribe", "Press Start to begin capturing and transcribing.")
        case .checkingPermissions:
            return ("Checking permissions…", "Allow access to your selected audio sources in System Settings.")
        case .loadingModel(_, let message):
            return (message, "Preparing the selected recognition engine.")
        case .starting:
            return ("Starting audio capture…", "Connecting to your selected audio devices.")
        case .running:
            if max(stream.micLevel, stream.systemLevel) > 0.01 {
                return ("Audio detected", "Waiting for transcription. Audio activity does not necessarily mean speech.")
            }
            return ("Listening…", "Speak or play audio through an enabled source. If nothing appears, check the selected devices.")
        case .stopping:
            return ("Stopping…", "Finishing the current transcription.")
        case .error:
            return ("Transcription unavailable", "Use the recovery options above, then retry.")
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 88, height: 88)
                Image(systemName: symbol)
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(Color.accentColor.gradient)
            }
            Text(status.title)
                .font(.title3.weight(.semibold))
            Text(status.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
    }
}

/// Centered system notice rendered inline in the feed instead of a chat
/// bubble — e.g. the stream-resumed marker that flags where speaker
/// numbering restarted.
private struct SystemNoticeRow: View {
    let notice: Caption.Notice

    private var symbol: String {
        switch notice {
        case .streamResumed:          return "arrow.triangle.2.circlepath"
        case .transcriptionRestarted: return "arrow.clockwise.circle"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(height: 1)

            Label(notice.message, systemImage: symbol)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.center)

            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(height: 1)
        }
        .padding(.vertical, 2)
        .help("Automatic speaker labels restart with every engine session — labels on either side of this marker are not linked.")
    }
}

private struct Bubble: View {
    let caption: Caption
    let imageStore: ChatImageStore
    /// Active transcript-search needle; nil when search is off/blank.
    /// Matches inside the bubble text (and translation) get a yellow
    /// highlight.
    var highlightQuery: String?
    /// True while this bubble is the search's current match — paints the
    /// solid find-bar yellow plus an orange ring around the bubble.
    var isCurrentMatch: Bool

    @Environment(CaptionStream.self) private var stream
    @Environment(SettingsStore.self) private var settings
    @Environment(\.captionTranslator) private var translator

    /// Speaker-rename dialog state (context menu → "Rename speaker…").
    @State private var renamingSpeaker = false
    @State private var renameDraft = ""

    /// Side of the chat the bubble lives on:
    ///   - `.system`     → left (the other side)
    ///   - `.microphone` → right (me speaking)
    private var alignment: HorizontalAlignment {
        switch caption.source {
        case .system:     return .leading
        case .microphone: return .trailing
        }
    }

    private var tint: Color {
        switch caption.source {
        case .system:     return .green
        case .microphone: return .blue
        }
    }

    /// Bubble text, with search hits highlighted when a query is active.
    private var bodyText: AttributedString {
        if let query = highlightQuery, !query.isEmpty {
            TranscriptSearchState.highlighted(caption.text, needle: query, strong: isCurrentMatch)
        } else {
            AttributedString(caption.text)
        }
    }

    var body: some View {
        HStack {
            if alignment == .trailing { Spacer(minLength: 32) }
            VStack(alignment: alignment == .leading ? .leading : .trailing, spacing: 5) {
                if let filename = caption.imageFilename,
                   let thumbnail = imageStore.loadThumbnail(filename: filename) {
                    ScreenshotBubbleBody(
                        thumbnail: thumbnail,
                        fullImageURL: imageStore.url(forFilename: filename),
                        label: caption.text,
                        tint: tint,
                        alignment: alignment,
                        highlightQuery: highlightQuery,
                        isCurrentMatch: isCurrentMatch
                    )
                } else {
                    Text(bodyText)
                        .font(.system(size: settings.bubbleFontSize))
                        .foregroundStyle(caption.isFinal ? .primary : .secondary)
                        .multilineTextAlignment(alignment == .leading ? .leading : .trailing)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            tint.opacity(caption.isFinal ? 0.22 : 0.10),
                                            tint.opacity(caption.isFinal ? 0.14 : 0.06)
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(
                                    isCurrentMatch
                                        ? Color.orange.opacity(0.85)
                                        : tint.opacity(caption.isFinal ? 0.18 : 0.32),
                                    lineWidth: isCurrentMatch ? 2 : (caption.isFinal ? 0.6 : 1)
                                )
                        )
                        .shadow(
                            color: tint.opacity(caption.isFinal ? 0.16 : 0.0),
                            radius: 6,
                            y: 2
                        )
                }

                if let translated = trimmedTranslation {
                    TranslationRow(
                        text: translated,
                        tint: tint,
                        alignment: alignment,
                        highlightQuery: highlightQuery,
                        isCurrentMatch: isCurrentMatch
                    )
                }

                HStack(spacing: 6) {
                    if let speaker = caption.speaker {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Caption.speakerTint(speaker))
                                .frame(width: 6, height: 6)
                            Text(stream.speakerDisplayName(speaker))
                                .foregroundStyle(Caption.speakerTint(speaker))
                        }
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Caption.speakerTint(speaker).opacity(0.14))
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(Caption.speakerTint(speaker).opacity(0.35), lineWidth: 0.5)
                        )
                        .help("Identified by speaker diarization — same color = same speaker within this source.")
                    }
                    if let lang = caption.language {
                        Text(lang.badge)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(.gray.opacity(0.18))
                            )
                    }
                    if !caption.isFinal {
                        Text("…")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .contextMenu { contextMenuContent }
            if alignment == .leading { Spacer(minLength: 32) }
        }
        .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : .trailing)
        .alert("Rename speaker", isPresented: $renamingSpeaker) {
            TextField("Display name", text: $renameDraft)
            Button("Rename") {
                if let speakerID = caption.speaker {
                    stream.renameSpeaker(speakerID, to: renameDraft)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Applies to every bubble, copy, export and meeting minutes in this chat. Leave empty to reset to the default label.")
        }
    }

    // MARK: - Context menu

    private var trimmedTranslation: String? {
        guard let raw = caption.translation else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var sourceLanguageChoices: [Language] {
        let target = settings.translationTargetLanguage
        return stream.languages.selectedLanguages
            .subtracting([target])
            .sorted { $0.displayName < $1.displayName }
    }

    private var hasAnyTranslateOption: Bool {
        let target = settings.translationTargetLanguage
        if let src = caption.language { return src != target }
        return !sourceLanguageChoices.isEmpty
    }

    @ViewBuilder
    private var contextMenuContent: some View {
        let target = settings.translationTargetLanguage
        let trimmed = caption.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasText = !trimmed.isEmpty
        let alreadyTranslated = caption.translation != nil
            && caption.translationLanguage == target

        if let filename = caption.imageFilename {
            // Screenshot bubble — full PNG to the clipboard, not the
            // generic "Screenshot of X" label.
            Button {
                Self.copyImageToPasteboard(filename: filename, imageStore: imageStore)
            } label: {
                Label("Copy image", systemImage: "photo.on.rectangle")
            }
            if let translated = trimmedTranslation {
                Button {
                    Self.copyToPasteboard(translated)
                } label: {
                    Label("Copy translation", systemImage: "doc.on.doc.fill")
                }
            }
            Divider()
        } else if hasText {
            Button {
                Self.copyToPasteboard(trimmed)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            if let translated = trimmedTranslation {
                Button {
                    Self.copyToPasteboard(translated)
                } label: {
                    Label("Copy translation", systemImage: "doc.on.doc.fill")
                }
            }
            Divider()
        }

        if hasText && hasAnyTranslateOption {
            if alreadyTranslated {
                translateMenuItem(
                    label: "Re-translate to \(target.displayName)",
                    systemImage: "arrow.clockwise"
                )
                Button {
                    stream.clearTranslation(forCaptionID: caption.id)
                } label: {
                    Label("Remove translation", systemImage: "xmark.circle")
                }
            } else {
                translateMenuItem(
                    label: "Translate to \(target.displayName)",
                    systemImage: "globe"
                )
            }
            Divider()
        }

        if let speakerID = caption.speaker {
            Button {
                renameDraft = stream.speakerDisplayName(speakerID)
                renamingSpeaker = true
            } label: {
                Label("Rename speaker…", systemImage: "person.crop.circle")
            }
            Divider()
        }

        Button(role: .destructive) {
            stream.deleteCaption(caption.id)
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    private static func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Reads the full-resolution PNG from disk (not the cached thumbnail
    /// — that's resized) and writes it to the general pasteboard as an
    /// NSImage so downstream apps (Preview, image editors, Slack/iMessage)
    /// paste the original quality.
    private static func copyImageToPasteboard(filename: String, imageStore: ChatImageStore) {
        guard let image = imageStore.loadImage(filename: filename) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
    }

    @ViewBuilder
    private func translateMenuItem(label: String, systemImage: String) -> some View {
        // Resolve which source to translate from. Preference order:
        //   1. The language the engine already attached to the caption.
        //   2. If the user has narrowed Speech Recognition to one language,
        //      use that one — the caption can only be in it anyway.
        // Otherwise we don't know, and the submenu asks the user to pick.
        if let src = caption.language {
            singleSourceTranslateButton(label: label, systemImage: systemImage, source: src)
        } else if sourceLanguageChoices.count == 1, let only = sourceLanguageChoices.first {
            singleSourceTranslateButton(label: label, systemImage: systemImage, source: only)
        } else {
            Menu {
                ForEach(sourceLanguageChoices) { lang in
                    Button(lang.displayName) {
                        translator?.requestManualTranslation(
                            captionID: caption.id,
                            sourceLanguage: lang
                        )
                    }
                }
            } label: {
                Label(label, systemImage: systemImage)
            }
            .disabled(translator == nil || sourceLanguageChoices.isEmpty)
        }
    }

    private func singleSourceTranslateButton(
        label: String,
        systemImage: String,
        source: Language
    ) -> some View {
        Button {
            translator?.requestManualTranslation(
                captionID: caption.id,
                sourceLanguage: source
            )
        } label: {
            Label(label, systemImage: systemImage)
        }
        .disabled(translator == nil)
    }
}

/// Compact translation row shown directly under the main bubble. Globe
/// glyph + translated text, indented to the same side as the bubble.
/// No background of its own — visually leans on the parent bubble.
private struct TranslationRow: View {
    let text: String
    let tint: Color
    let alignment: HorizontalAlignment
    /// Active transcript-search needle; nil when search is off/blank.
    var highlightQuery: String?
    /// True while the parent bubble is the search's current match.
    var isCurrentMatch: Bool = false

    @Environment(SettingsStore.self) private var settings

    /// Translation text, with search hits highlighted when a query is
    /// active (matches typed against the translation itself).
    private var displayText: AttributedString {
        if let query = highlightQuery, !query.isEmpty {
            TranscriptSearchState.highlighted(text, needle: query, strong: isCurrentMatch)
        } else {
            AttributedString(text)
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "globe")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint.opacity(0.85))
                .padding(.top, 2)
            Text(displayText)
                .font(.system(size: max(8, settings.bubbleFontSize - 1)))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(alignment == .leading ? .leading : .trailing)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: 420, alignment: alignment == .leading ? .leading : .trailing)
    }
}

/// Screenshot bubble: small caption row with a clickable thumbnail.
/// Click → Quick Look preview using SwiftUI's `.quickLookPreview` (the
/// image is dumped to a temp file the first time it's opened).
private struct ScreenshotBubbleBody: View {
    /// Low-resolution preview shown in the chat. Drives layout cheaply
    /// even when many screenshots are in the same scroll.
    let thumbnail: NSImage
    /// Disk URL of the full-resolution PNG. Used by QuickLook on click;
    /// no temp-file round-trip needed.
    let fullImageURL: URL
    let label: String
    let tint: Color
    let alignment: HorizontalAlignment
    /// Active transcript-search needle; nil when search is off/blank.
    var highlightQuery: String?
    /// True while the parent bubble is the search's current match.
    var isCurrentMatch: Bool = false

    @State private var quickLookURL: URL?

    /// Caption label, with search hits highlighted when a query is
    /// active.
    private var labelText: AttributedString {
        if let query = highlightQuery, !query.isEmpty {
            TranscriptSearchState.highlighted(label, needle: query, strong: isCurrentMatch)
        } else {
            AttributedString(label)
        }
    }

    var body: some View {
        VStack(alignment: alignment == .leading ? .leading : .trailing, spacing: 8) {
            Image(nsImage: thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 320, maxHeight: 200)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(tint.opacity(0.4), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
                .onTapGesture { quickLookURL = fullImageURL }
                .help("Click to preview full size")

            HStack(spacing: 4) {
                Image(systemName: "camera.viewfinder")
                Text(labelText)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(tint.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    isCurrentMatch ? Color.orange.opacity(0.85) : tint.opacity(0.22),
                    lineWidth: isCurrentMatch ? 2 : 0.6
                )
        )
        .quickLookPreview($quickLookURL)
    }
}

private struct LoadingView: View {
    let message: String
    let isLocal: Bool

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.15))
                    .frame(width: 110, height: 110)
                Image(systemName: isLocal ? "brain.head.profile" : "network")
                    .font(.system(size: 52, weight: .light))
                    .foregroundStyle(Color.accentColor.gradient)
                    .symbolEffect(.pulse, options: .repeating)
            }
            Text(message)
                .font(.title3.weight(.semibold))
            Text(isLocal
                 ? "Loading the selected model from your local folder. Later starts can reuse the cache."
                 : "Connecting to your selected transcription service. This requires internet access and valid credentials.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            ProgressView().controlSize(.regular)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

private struct ErrorView: View {
    let message: String
    let stream: CaptionStream
    @Environment(\.openSettings) private var openSettings
    @State private var detailsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Transcription unavailable", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text(stream.isCleaningUp ? "Stopping audio capture…" : "Check the configuration below or retry. Existing captions are preserved.")
                .font(.callout)
                .foregroundStyle(.secondary)
            DisclosureGroup("Error details", isExpanded: $detailsExpanded) {
                ScrollView {
                    Text(message)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 100)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { recoveryActions }
                VStack(alignment: .leading, spacing: 8) { recoveryActions }
            }
            .disabled(stream.isCleaningUp)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .onChange(of: message) { _, _ in detailsExpanded = false }
    }

    @ViewBuilder
    private var recoveryActions: some View {
        Button("Retry") { Task { await stream.start() } }
            .buttonStyle(.borderedProminent)
        switch stream.errorRecovery {
        case .microphonePermission:
            Button("Microphone Permission…") { PermissionsCoordinator.openSettings(for: .microphone) }
        case .screenRecordingPermission:
            Button("Screen Recording Permission…") { PermissionsCoordinator.openSettings(for: .screenRecording) }
        case .speechSettings:
            Button("Speech Recognition…") { showSettings(.speech) }
        case .audioSettings:
            Button("Audio Source Settings…") { showSettings(.privacy) }
        }
        Button("Dismiss") { stream.dismissError() }
    }

    private func showSettings(_ category: SettingsCategoryID) {
        openSettings()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .selectSettingsCategory, object: category)
        }
    }
}

// MARK: - Bottom bar

private struct BottomBar: View {
    let stream: CaptionStream
    @Environment(MinutesCoordinator.self) private var minutes
    @Environment(SettingsStore.self) private var settings

    /// Short-lived "Copied!" badge replacing the button label after a
    /// successful copy. Reset after ~1.3 s so the user clearly sees the
    /// action landed in the clipboard.
    @State private var justCopied: Bool = false
    @State private var copyResetTask: Task<Void, Never>?

    private var engineLabel: String {
        switch settings.transcriptionEngine {
        case .whisper:    return "\(settings.whisperModel.displayName.lowercased()) · on-device"
        case .deepgram:   return "Deepgram Nova-3 · cloud"
        case .elevenlabs: return "ElevenLabs Scribe v2 · cloud"
        case .assemblyai: return "AssemblyAI Universal · cloud"
        case .soniox:     return "Soniox stt-rt-v6 · cloud"
        }
    }

    private var hasAnyCaption: Bool {
        stream.captions.contains { c in
            if c.imageFilename != nil { return true }
            return !c.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
                .opacity(0.25)

            HStack(spacing: 10) {
                Button {
                    stream.newSession()
                } label: {
                    Label("New chat", systemImage: "square.and.pencil")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(stream.state.isBusy)
                .help("Save the current chat to history and start a fresh one.")

                AutoScrollToggle()

                if !stream.knownSpeakerIDs.isEmpty {
                    SpeakerManagerButton()
                }

                Button {
                    copyAllCaptions()
                } label: {
                    if justCopied {
                        Label("Copied!", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Label("Copy all", systemImage: "doc.on.clipboard")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(!hasAnyCaption)
                .help("Copy every caption in this chat to the clipboard as plain transcript text (translations excluded).")

                Button { minutes.open() } label: {
                    Label("Summarize", systemImage: "doc.text.magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .accessibilityIdentifier("minutes.open")
                .help("Prepare meeting notes, then confirm before sending to the selected model.")
                .sheet(isPresented: Binding(get: { minutes.isPresented }, set: { minutes.isPresented = $0 }),
                       onDismiss: { minutes.close() }) {
                    MinutesView(coordinator: minutes)
                }

                Spacer()

                HStack(spacing: 6) {
                    Image(systemName: engineIcon)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(engineLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(.regularMaterial)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                )
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
        }
        .background(.bar)
    }

    private var engineIcon: String {
        switch settings.transcriptionEngine {
        case .whisper:    return "cpu"
        case .deepgram:   return "cloud"
        case .elevenlabs: return "cloud"
        case .assemblyai: return "cloud"
        case .soniox:     return "cloud"
        }
    }

    /// Build the plain-text snapshot and push it to the general
    /// pasteboard. Rows are ordered by `startedAt` to match what the
    /// user sees on screen. Each row carries a `HH:mm:ss` prefix plus a
    /// source tag so "System vs. Me" is preserved when pasted into
    /// notes. Screenshot bubbles are rendered as `[Screenshot: <label>]`
    /// — the image itself is skipped (use the per-bubble "Copy image"
    /// context action for that).
    private func copyAllCaptions() {
        let ordered = stream.captions.sorted { $0.startedAt < $1.startedAt }
        guard !ordered.isEmpty else { return }

        let timeFormatter: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "HH:mm:ss"
            return f
        }()

        var lines: [String] = []
        for caption in ordered {
            let stamp = timeFormatter.string(from: caption.startedAt)

            // System notices (e.g. stream-resumed) become standalone
            // marker lines so pasted transcripts carry the same
            // speaker-continuity warnings the UI shows.
            if let notice = caption.notice {
                lines.append("[\(stamp)] — \(notice.message) —")
                continue
            }

            let sourceTag: String = {
                let base = (caption.source == .microphone) ? "Me" : "System"
                if let speakerID = caption.speaker {
                    return "\(base) · \(stream.speakerDisplayName(speakerID))"
                }
                return base
            }()
            let text = caption.text.trimmingCharacters(in: .whitespacesAndNewlines)

            if caption.imageFilename != nil {
                let label = text.isEmpty ? "Screenshot" : "Screenshot: \(text)"
                lines.append("[\(stamp)] \(sourceTag): [\(label)]")
            } else if !text.isEmpty {
                lines.append("[\(stamp)] \(sourceTag): \(text)")
            }
            // Translations are intentionally excluded — "Copy all" only
            // snapshots the original transcript. Per-bubble right-click
            // → "Copy translation" is still available for one-offs.
        }

        guard !lines.isEmpty else { return }

        let joined = lines.joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(joined, forType: .string)

        // Flash the "Copied!" state and reset after a short beat.
        copyResetTask?.cancel()
        justCopied = true
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_300_000_000)
            guard !Task.isCancelled else { return }
            justCopied = false
        }
    }
}

/// Persistent toggle for the Main HUD's auto-scroll behaviour. Lives next
/// to "New chat" in the bottom bar. Toggling has no immediate effect when
/// no stream is running — auto-scroll only fires while captions arrive.
private struct AutoScrollToggle: View {
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        Toggle(isOn: $settings.autoScrollMainHUD) {
            Label("Auto-scroll", systemImage: "arrow.down.to.line")
        }
        .toggleStyle(.button)
        .controlSize(.regular)
        .help(settings.autoScrollMainHUD
            ? "Auto-scroll ON — feed follows the latest caption. Click to disable so you can read history."
            : "Auto-scroll OFF — feed stays where you scrolled it. Click to follow the latest caption again.")
    }
}

/// Bottom-bar entry for the speaker manager popover: lists everyone the
/// engine diarized in this chat with a live-rename field per speaker.
/// Only visible when at least one speaker label exists.
private struct SpeakerManagerButton: View {
    @Environment(CaptionStream.self) private var stream
    @State private var presented = false

    var body: some View {
        Button {
            presented = true
        } label: {
            Label("Speakers", systemImage: "person.2")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .popover(isPresented: $presented, arrowEdge: .top) {
            SpeakerManagerPopover()
        }
        .help("Rename the speakers identified by diarization in this chat.")
        .accessibilityLabel("Manage speakers")
    }
}

/// The popover itself — one row per diarized speaker with a color dot
/// matching the bubble badges and a text field. Edits apply live and
/// persist with the chat; clearing a field resets to "Speaker N".
private struct SpeakerManagerPopover: View {
    @Environment(CaptionStream.self) private var stream

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Speakers in this chat")
                .font(.headline)
            Text("Names apply to every bubble, copy, export and meeting minutes. Clear a field to reset the default label.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(stream.knownSpeakerIDs, id: \.self) { id in
                HStack(spacing: 8) {
                    Circle()
                        .fill(Caption.speakerTint(id))
                        .frame(width: 8, height: 8)
                    TextField("Speaker \(id + 1)", text: nameBinding(id))
                        .textFieldStyle(.roundedBorder)
                }
            }
        }
        .padding(14)
        .frame(minWidth: 280)
    }

    /// Live binding into the session's speakerNames — each keystroke
    /// persists (the autosave debounce coalesces the disk writes).
    private func nameBinding(_ id: Int) -> Binding<String> {
        Binding(
            get: { stream.activeSession.speakerNames?["\(id)"] ?? "" },
            set: { stream.renameSpeaker(id, to: $0) }
        )
    }
}

#Preview {
    ContentView()
}
