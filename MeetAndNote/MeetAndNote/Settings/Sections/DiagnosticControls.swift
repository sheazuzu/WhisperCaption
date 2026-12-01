import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticControls: View {
    @State private var busy = false
    @State private var message: String?
    @State private var expiration: Date?
    @State private var confirmClear = false
    @State private var confirmExport = false
    private let logs = DiagnosticLogStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("本地诊断日志仅记录运行阶段、耗时、状态码和诊断任务 ID，不记录会议正文、参会人、Prompt 或 API Key。旧版详细系统日志仍可在 Console 查看，不会整份复制到文件。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("打开日志目录") {
                    run {
                        let directory = try await logs.prepareDirectory()
                        guard NSWorkspace.shared.open(directory) else { throw CocoaError(.fileReadUnknown) }
                    }
                }
                Button("导出诊断日志…") { confirmExport = true }
                Button("清除文件日志…", role: .destructive) { confirmClear = true }
            }.buttonStyle(.bordered).disabled(busy)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let enabled = expiration.map { $0 > context.date } ?? false
                HStack {
                    Button(enabled ? "关闭详细诊断" : "开启详细诊断（15 分钟）") {
                        Task {
                            expiration = await logs.setDebugEnabled(!enabled)
                            logs.record(enabled ? .debugDisabled : .debugEnabled)
                        }
                    }
                    if enabled, let expiration {
                        Text("自动关闭：\(expiration.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Text("每个文件最多 5 MiB，共保留 5 个（约 25 MiB）；超过 7 天在运行期间或下次启动时清理。详细诊断同样脱敏，重启后关闭。")
                .font(.caption).foregroundStyle(.secondary)
            if busy { ProgressView().controlSize(.small) }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .task { expiration = await logs.debugExpiration() }
        .confirmationDialog("清除应用的本地文件日志？", isPresented: $confirmClear) {
            Button("清除文件日志", role: .destructive) {
                run { try await logs.clear(); message = "已清除文件日志。后续运行会继续记录。" }
            }
        } message: { Text("不会删除会议、密钥或 macOS 系统 OSLog。") }
        .confirmationDialog("导出本地诊断日志？", isPresented: $confirmExport) {
            Button("选择导出位置…") { export() }
        } message: {
            Text("包含保留期内的运行时间、模型和诊断任务信息，不含会议正文。不会自动上传；分享前请自行检查。")
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "MeetAndNote-diagnostics.jsonl"
        panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run { try await logs.export(to: url); message = "诊断日志已导出，没有自动上传。" }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do { try await work() }
            catch { message = "无法操作诊断日志，请检查目录权限和磁盘空间。应用其他功能不受影响。" }
        }
    }
}
