import SwiftUI

struct MinutesSection: View {
    var body: some View {
        SectionShell(descriptor: SettingsCategoryID.minutes.descriptor) {
            Text("会议纪要使用独立的大模型 API Key，不与语音识别密钥混用。保存至 macOS Keychain，不会写入会议记录或导出文件。")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(MinutesProvider.allCases) { provider in
                MinutesKeyCard(provider: provider)
            }
            Text("设置中的 Key 优先于同平台环境变量。清除后，如启动环境仍设置了对应变量，将继续使用环境变量。保存或清除不会发送会议内容。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct MinutesKeyCard: View {
    let provider: MinutesProvider
    @State private var draft = ""
    @State private var saved = false
    @State private var message: String?
    @State private var failed = false

    var body: some View {
        SettingsCard(title: provider.displayName) {
            VStack(alignment: .leading, spacing: 10) {
                SecureField(saved ? "已保存；输入新的 API Key 以替换" : "输入 API Key", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("minutes.key.\(provider.rawValue)")
                HStack {
                    Label(saved ? "已保存在 Keychain" : "尚未保存 API Key", systemImage: saved ? "checkmark.shield" : "key")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("清除") { persist("") }.disabled(!saved)
                    Button("保存") { persist(draft) }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let message {
                    Text(message).font(.caption).foregroundStyle(failed ? Color.orange : Color.secondary)
                }
            }
        }
        .onAppear {
            saved = !KeychainStore.read(account: MinutesCredentials.account(for: provider)).isEmpty
        }
        .onDisappear { draft = "" }
    }

    private func persist(_ value: String) {
        do {
            try MinutesCredentials.save(value, for: provider)
            saved = !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            draft = ""
            failed = false
            message = saved ? "保存成功，下次启动仍可使用。" : "已清除 Keychain 中的密钥。"
        } catch {
            failed = true
            message = "保存失败。请确认 Keychain 已解锁，且 API Key 不包含换行、长度不超过 8 KB。"
        }
    }
}
