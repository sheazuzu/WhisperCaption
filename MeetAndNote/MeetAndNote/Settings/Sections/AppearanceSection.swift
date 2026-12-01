import SwiftUI

/// Unified "look & layout" page — theme, reset windows, and target display.
///
/// This section is the merge of what used to be three separate sidebar
/// entries (General + Appearance + Display). They were collapsed because
/// the underlying knobs are all about *how the app presents itself* on
/// screen, and three near-empty sidebar rows were costing more attention
/// than they earned. Live previewed — switching theme animates the rest
/// of the Settings window immediately via `.preferredColorScheme(...)`
/// installed at the SettingsView root.
struct AppearanceSection: View {

    @Environment(SettingsStore.self) private var store
    @State private var displays: [DisplayInfo] = []
    private let descriptor = SettingsCategoryID.appearance.descriptor

    var body: some View {
        SectionShell(descriptor: descriptor) {

            // Theme tiles
            SettingsCard(
                title: "Theme",
                footer: "Match system follows the macOS Light / Dark setting. Pick Light or Dark to lock the app regardless of the system."
            ) {
                HStack(spacing: 12) {
                    ForEach(AppearanceMode.allCases) { mode in
                        ThemeTile(
                            mode: mode,
                            isSelected: store.appearance == mode
                        ) {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                store.appearance = mode
                            }
                        }
                    }
                }
            }

            // Windows: target display + reset
            SettingsCard(
                title: "Windows",
                footer: "MeetAndNote is always available in the Dock and menu bar. You can also open Settings from the gear button on the Main HUD. Target display tells every window which monitor to land on. Reset clears saved window sizes/positions and re-centres them on the main display — use it when a window has wandered off all displays."
            ) {
                VStack(spacing: 0) {
                    targetDisplayRow(store: store)
                    SettingsRowDivider()
                    resetWindowsRow
                }
            }
        }
        .onAppear { displays = Displays.all() }
    }

    // MARK: - Rows

    private func targetDisplayRow(store: SettingsStore) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SettingsRowLabel(
                    title: "Target display",
                    subtitle: "Where the app's windows land. If the chosen display is disconnected, windows fall back to whatever is available."
                )
                Spacer()
                Picker("", selection: Binding(
                    get: { store.targetDisplayUUID ?? "" },
                    set: { store.targetDisplayUUID = $0.isEmpty ? nil : $0 }
                )) {
                    Text("Default (any display)").tag("")
                    Divider()
                    ForEach(displays) { d in
                        Text(label(for: d)).tag(d.uuid)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }

            if let uuid = store.targetDisplayUUID, Displays.screen(forUUID: uuid) == nil {
                Label(
                    "\(Displays.name(forUUID: uuid)) — not currently connected. Windows will appear on whatever display is available until it's plugged in again.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
        }
    }

    private var resetWindowsRow: some View {
        HStack {
            SettingsRowLabel(
                title: "Reset window positions",
                subtitle: "Restores windows to their default placement on the main display."
            )
            Spacer()
            Button("Reset") {
                NotificationCenter.default.post(name: .resetWindowFrames, object: nil)
            }
            .buttonStyle(.bordered)
        }
    }

    private func label(for d: DisplayInfo) -> String {
        d.isMain ? "\(d.name) — main" : d.name
    }
}

// MARK: - Theme tile

private struct ThemeTile: View {

    let mode: AppearanceMode
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                preview
                Text(mode.displayName)
                    .font(.system(.callout, weight: .medium))
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color.primary.opacity(0.12),
                        lineWidth: isSelected ? 2 : 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Mini "window" mock-up: title bar + two faux text lines.
    private var preview: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(previewBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5)
                )

            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    Circle().fill(Color.red.opacity(0.85)).frame(width: 6, height: 6)
                    Circle().fill(Color.yellow.opacity(0.85)).frame(width: 6, height: 6)
                    Circle().fill(Color.green.opacity(0.85)).frame(width: 6, height: 6)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.top, 6)

                RoundedRectangle(cornerRadius: 2)
                    .fill(previewForeground.opacity(0.55))
                    .frame(height: 4)
                    .padding(.horizontal, 8)

                RoundedRectangle(cornerRadius: 2)
                    .fill(previewForeground.opacity(0.30))
                    .frame(height: 4)
                    .padding(.horizontal, 8)

                Spacer()
            }
        }
        .frame(height: 60)
        .preferredColorScheme(mode.colorScheme)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var previewBackground: Color {
        switch mode {
        case .system: return Color(nsColor: .windowBackgroundColor)
        case .light:  return Color(red: 0.97, green: 0.97, blue: 0.98)
        case .dark:   return Color(red: 0.12, green: 0.12, blue: 0.14)
        }
    }

    private var previewForeground: Color {
        switch mode {
        case .system: return Color.primary
        case .light:  return Color.black
        case .dark:   return Color.white
        }
    }
}

#Preview {
    AppearanceSection()
        .environment(SettingsStore())
        .frame(width: 720, height: 820)
}
