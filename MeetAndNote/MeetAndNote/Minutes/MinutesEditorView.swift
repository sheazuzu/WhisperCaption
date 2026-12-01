import SwiftUI

struct MinutesEditorView: View {
    @Bindable var coordinator: MinutesCoordinator
    @Environment(\.openSettings) private var openSettings
    @State private var showFormat = false
    @State private var showMore = false
    @State private var confirmDefaults = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 20) {
                        Picker("服务商", selection: $coordinator.selection.provider) {
                            ForEach(MinutesProvider.allCases) { Text($0.displayName).tag($0) }
                        }
                        .accessibilityIdentifier("minutes.provider")
                        Picker("模型", selection: $coordinator.selection.modelID) {
                            ForEach(coordinator.selection.provider.models) { Text($0.displayName).tag($0.id) }
                        }
                        .accessibilityIdentifier("minutes.model")
                    }
                    Label(coordinator.credentialAvailable ? "API Key 已配置" : "尚未配置 API Key",
                          systemImage: coordinator.credentialAvailable ? "checkmark.shield" : "key")
                        .foregroundStyle(coordinator.credentialAvailable ? Color.green : Color.orange)
                        .font(.callout)
                    Button("配置 API Key…") {
                        openSettings()
                        DispatchQueue.main.async {
                            NotificationCenter.default.post(name: .selectSettingsCategory, object: SettingsCategoryID.minutes)
                        }
                    }
                    .controlSize(.small)
                    Text("在设置 → 会议纪要中保存至 macOS Keychain。兼容已有环境变量，设置中的密钥优先。")
                        .font(.caption).foregroundStyle(.secondary)
                    if coordinator.selection.provider == .openrouter {
                        Label("OpenRouter 可能将文本交给下游模型提供方处理；不保证固定下游或零留存。", systemImage: "network")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("只在确认生成后发送文本。按所选服务计费；不会自动切换其他平台。TokenHub 待核实后接入。")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(8)
            } label: { Label("生成模型", systemImage: "sparkles") }

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("会议主题", text: $coordinator.configuration.context.title)
                        .accessibilityIdentifier("minutes.title")
                    HStack {
                        TextField("客户（可选）", text: $coordinator.configuration.context.client)
                            .accessibilityIdentifier("minutes.client")
                        TextField("项目（可选）", text: $coordinator.configuration.context.project)
                    }
                    Toggle("填写会议开始时间", isOn: Binding(
                        get: { coordinator.configuration.context.start != nil },
                        set: { coordinator.configuration.context.start = $0 ? Date() : nil
                            if !$0 { coordinator.configuration.context.end = nil }
                        }))
                    if coordinator.configuration.context.start != nil {
                        DatePicker("开始", selection: Binding(
                            get: { coordinator.configuration.context.start ?? Date() },
                            set: { coordinator.configuration.context.start = $0; coordinator.configuration.context.timeNeedsReview = false }
                        ))
                        .environment(\.timeZone, TimeZone(identifier: coordinator.configuration.context.timeZoneID) ?? .current)
                        if coordinator.configuration.context.timeNeedsReview {
                            HStack {
                                Text("预填的是会话创建时间，待核对。")
                                    .font(.caption).foregroundStyle(.orange)
                                Button("已核对") { coordinator.configuration.context.timeNeedsReview = false }
                                    .controlSize(.small)
                            }
                        }
                    }
                    labeledEditor("参会人及角色", hint: "每行一位，例如：陈工 · 客户技术负责人。不会自动识别发言归属。",
                                  text: $coordinator.configuration.context.participants, height: 65)
                    DisclosureGroup("更多背景", isExpanded: $showMore) {
                        VStack(alignment: .leading, spacing: 12) {
                            TextField("时区，例如 Asia/Shanghai", text: $coordinator.configuration.context.timeZoneID)
                            Toggle("填写结束时间", isOn: Binding(
                                get: { coordinator.configuration.context.end != nil },
                                set: { coordinator.configuration.context.end = $0 ? (coordinator.configuration.context.start ?? Date()) : nil }
                            )).disabled(coordinator.configuration.context.start == nil)
                            if coordinator.configuration.context.end != nil {
                                DatePicker("结束", selection: Binding(
                                    get: { coordinator.configuration.context.end ?? Date() },
                                    set: { coordinator.configuration.context.end = $0 }
                                ))
                                .environment(\.timeZone, TimeZone(identifier: coordinator.configuration.context.timeZoneID) ?? .current)
                            }
                            labeledEditor("议程与会议目标", hint: "议程只作为背景，不代表已经讨论或形成结论。", text: $coordinator.configuration.context.agenda, height: 65)
                            labeledEditor("补充背景", hint: "客户业务、项目阶段、术语说明等。", text: $coordinator.configuration.context.background, height: 90)
                        }.padding(.top, 10)
                    }
                    Text("资料仅用于当前会议并自动保存在本机；不会带入其他客户会议。")
                        .font(.caption).foregroundStyle(.secondary)
                }.textFieldStyle(.roundedBorder).padding(8)
            } label: { Label("会议资料", systemImage: "person.2.text.square") }

            GroupBox {
                DisclosureGroup("格式与生成要求", isExpanded: $showFormat) {
                    VStack(alignment: .leading, spacing: 14) {
                        labeledEditor("纪要格式模板", hint: "Markdown 结构或示例：支持标题、段落、列表和表格。清空则使用内置格式。",
                                      text: $coordinator.configuration.formatTemplate, height: 170)
                        labeledEditor("补充 Prompt", hint: "例如：重点总结客户的疑虑；用英文输出；行动项放最前面。",
                                      text: $coordinator.configuration.additionalPrompt, height: 95)
                        HStack {
                            Button("恢复内置默认") { coordinator.restoreDefaults() }
                            Spacer()
                            Button("设为以后默认…") { confirmDefaults = true }
                        }.controlSize(.small)
                        Text("恢复仅影响当前会议。设为默认只保存格式和 Prompt，不复制客户、参会人或背景。总输入上限 16 KB，单字段 8 KB。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.top, 10)
                }.padding(8)
            }
        }
        .disabled(coordinator.isGenerating || coordinator.isPreparing)
        .confirmationDialog("将格式和补充要求设为以后会议的默认值？", isPresented: $confirmDefaults) {
            Button("保存默认格式与要求") { coordinator.saveDefaults() }
            Button("取消", role: .cancel) {}
        } message: { Text("已有会议的资料和配置不会改变。") }
    }

    private func labeledEditor(_ title: String, hint: String, text: Binding<String>, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.medium))
            TextEditor(text: text)
                .font(.body)
                .frame(height: height)
                .padding(5)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.12)))
                .accessibilityLabel(title)
            Text(hint).font(.caption).foregroundStyle(.secondary)
        }
    }
}
