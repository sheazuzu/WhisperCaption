import SwiftUI

/// CC HUD window behaviour and per-display geometry.
struct CCHUDSection: View {

    @Environment(CCHUDController.self) private var ccHUD
    @State private var displays: [DisplayInfo] = []
    private let descriptor = SettingsCategoryID.ccHUD.descriptor

    var body: some View {
        SectionShell(descriptor: descriptor) {

            WindowCard(hud: HUDDescriptor.ccHUD)

            // Per-display geometry + preview button.
            SettingsCard(
                title: "Size",
                footer: "Per-display width / height / bottom offset for the caption strip. Height is the minimum — the strip grows taller automatically when a long caption needs more room."
            ) {
                if displays.isEmpty {
                    Text("No displays detected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(displays.enumerated()), id: \.element.id) { idx, d in
                            CCHudSizeRow(display: d)
                            if idx < displays.count - 1 {
                                SettingsRowDivider()
                            }
                        }
                    }

                    SettingsRowDivider()

                    HStack {
                        SettingsRowLabel(
                            title: "Preview",
                            subtitle: "Show the strip with two example replies so you can tune height, width, and position."
                        )
                        Spacer()
                        HStack(spacing: 8) {
                            Button {
                                ccHUD.showDemo()
                            } label: {
                                Label("Show example", systemImage: "eye")
                            }
                            .buttonStyle(.borderedProminent)

                            Button {
                                ccHUD.dismiss()
                            } label: {
                                Label("Hide", systemImage: "eye.slash")
                            }
                            .buttonStyle(.bordered)
                            .disabled(!ccHUD.isShown)
                        }
                    }
                }
            }
        }
        .onAppear { displays = Displays.all() }
    }
}

/// Per-display geometry tuner — Width, Height, Bottom offset. Moved here
/// from DisplaySection so every CC HUD knob lives in one place.
private struct CCHudSizeRow: View {

    @Environment(SettingsStore.self) private var store
    let display: DisplayInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(rowTitle)
                .font(.callout.weight(.semibold))

            sliderRow(
                title: "Width",
                value: Binding(
                    get: { store.ccHUDWidthFraction(forDisplayUUID: display.uuid) },
                    set: { store.setCCHUDWidthFraction($0, forDisplayUUID: display.uuid) }
                ),
                range: SettingsStore.ccHUDWidthFractionRange,
                trailing: "\(Int(store.ccHUDWidthFraction(forDisplayUUID: display.uuid) * 100))%"
            )

            sliderRow(
                title: "Height",
                value: Binding(
                    get: { store.ccHUDHeight(forDisplayUUID: display.uuid) },
                    set: { store.setCCHUDHeight($0, forDisplayUUID: display.uuid) }
                ),
                range: SettingsStore.ccHUDHeightRange,
                trailing: "\(Int(store.ccHUDHeight(forDisplayUUID: display.uuid)))pt"
            )
            sliderRow(
                title: "Bottom",
                value: Binding(
                    get: { store.ccHUDBottomOffset(forDisplayUUID: display.uuid) },
                    set: { store.setCCHUDBottomOffset($0, forDisplayUUID: display.uuid) }
                ),
                range: SettingsStore.ccHUDBottomOffsetRange,
                trailing: "\(Int(store.ccHUDBottomOffset(forDisplayUUID: display.uuid)))pt"
            )
        }
        .padding(.vertical, 4)
    }

    private func sliderRow(title: String, value: Binding<Double>, range: ClosedRange<Double>, trailing: String) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .frame(width: 60, alignment: .leading)
                .foregroundStyle(.secondary)
                .font(.callout)
            Slider(value: value, in: range)
            Text(trailing)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .trailing)
                .contentTransition(.numericText())
        }
    }

    private var rowTitle: String {
        display.isMain ? "\(display.name) — main" : display.name
    }
}
