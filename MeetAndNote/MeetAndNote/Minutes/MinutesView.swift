import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MinutesView: View {
    @Bindable var coordinator: MinutesCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var page = 0
    @State private var deleteConfirmation = false
    @State private var exportError: String?
    @State private var selectedCitation: CitationSelection?
    @State private var copied = false

    private struct CitationSelection: Identifiable {
        let source: MinutesSource
        var id: String { source.id }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.title).foregroundStyle(.tint)
                    .frame(width: 48, height: 48)
                    .background(.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 4) {
                    Text("会议纪要").font(.title2.weight(.semibold))
                    Text(coordinator.sessionTitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Picker("内容", selection: $page) {
                    Text("准备生成").tag(0)
                    Text("纪要结果").tag(1)
                }.pickerStyle(.segmented).frame(width: 190)
                Button { coordinator.close(); dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).padding(8).help("关闭")
                    .accessibilityIdentifier("minutes.close")
            }.padding(22).background(.bar)
            Divider()
            VStack(alignment: .leading, spacing: 16) {
                    if let error = coordinator.errorMessage {
                        notice(error, icon: "exclamationmark.triangle", color: .orange)
                        HStack {
                            if coordinator.hasPendingSave {
                                Button("重试保存") { coordinator.retrySave() }
                            }
                            Button("关闭提示") { coordinator.clearError() }
                        }.controlSize(.small)
                    }
                    if let error = exportError { notice(error, icon: "exclamationmark.triangle", color: .orange) }
                    if coordinator.hasUnsavedResult { notice("纪要尚未保存。请重试保存，或先复制／导出备份。", icon: "externaldrive.badge.exclamationmark", color: .orange) }
                    if coordinator.isGenerating {
                        HStack { ProgressView().controlSize(.small); Text(coordinator.progress).font(.callout) }
                    }
                    if page == 0 {
                        ScrollView { MinutesEditorView(coordinator: coordinator).padding(.trailing, 8) }
                    } else if let result = coordinator.result {
                        resultView(result)
                    } else {
                        ContentUnavailableView("尚无会议纪要", systemImage: "doc.text", description: Text("填写会议资料并确认发送后生成。"))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
            }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    if let status = coordinator.statusMessage { Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                    if page == 0, let reason = coordinator.generationUnavailableReason {
                        Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 10)
                if coordinator.isGenerating || coordinator.isPreparing {
                    Button("取消") { coordinator.cancel() }
                } else if page == 1, coordinator.result != nil {
                    Menu {
                        Button("重新生成…") { page = 0 }
                        Button("删除纪要…", role: .destructive) { deleteConfirmation = true }
                    } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).fixedSize()
                    Button(copied ? "已复制全文" : "复制全文") { copy() }.accessibilityIdentifier("minutes.copy")
                    Button("导出 Markdown…") { export() }.buttonStyle(.borderedProminent)
                } else {
                    Button("检查并生成…") { Task { await coordinator.prepareConfirmation() } }
                        .buttonStyle(.borderedProminent).disabled(!coordinator.canGenerate)
                        .accessibilityIdentifier("minutes.prepare")
                }
            }.padding(18).background(.bar)
        }
        .frame(minWidth: 700, idealWidth: 820, minHeight: 560, idealHeight: 680)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { page = coordinator.result == nil ? 0 : 1 }
        .onChange(of: coordinator.result?.generatedAt) { _, value in
            copied = false
            selectedCitation = nil
            if value != nil { page = 1 }
        }
        .sheet(item: $selectedCitation) { citation in citationView(citation) }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)); copied = false }
            catch {}
        }
        .onDisappear { coordinator.close() }
        .onReceive(NotificationCenter.default.publisher(for: MinutesCredentials.didChange)) { _ in
            coordinator.refreshCredentials()
        }
        .sheet(item: Binding(get: { coordinator.confirmation }, set: { if $0 == nil { coordinator.dismissConfirmation() } })) { confirmation in
            confirmationView(confirmation)
        }
        .confirmationDialog("删除这份会议纪要？", isPresented: $deleteConfirmation) {
            Button("删除纪要", role: .destructive) { coordinator.deleteResult(); page = 0 }
            Button("取消", role: .cancel) {}
        } message: { Text("会议背景、转写和历史图片仍保留。") }
    }

    private func confirmationView(_ confirmation: MinutesConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("确认发送到云端").font(.title2.weight(.semibold))
            Text("\(confirmation.selection.provider.displayName) · \(confirmation.selection.modelID)").font(.headline)
            Text("共 \(confirmation.snapshot.sources.count) 条文字，其中 \(confirmation.snapshot.unfinishedCount) 条尚未定稿。会议资料、格式和补充要求将一起发送；不发送录音、图片或其他会议。可能产生 API 费用。")
                .foregroundStyle(.secondary)
            if confirmation.selection.provider == .openrouter {
                notice("OpenRouter 会将请求路由给下游模型提供方。不保证固定下游或零留存。", icon: "network", color: .orange)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    DisclosureGroup("查看会议资料及生成要求") {
                        Text(verbatim: configurationPreview(confirmation.snapshot.configuration))
                            .font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    DisclosureGroup("查看将发送的全部原文") {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(confirmation.snapshot.sources, id: \.id) { source in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(source.startedAt.formatted()) · \(source.source)\(source.isFinal ? "" : " · 未定稿")")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(verbatim: source.text).textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
            }.frame(minHeight: 150, maxHeight: 330)
            HStack {
                Button("返回修改") { coordinator.dismissConfirmation() }
                Spacer()
                Button("确认发送并生成") { coordinator.generateConfirmed() }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("minutes.confirm")
            }
        }.padding(26).frame(width: 640)
    }

    private func configurationPreview(_ input: MinutesConfiguration) -> String {
        let c = input.context
        return "主题：\(c.title)\n客户：\(c.client)\n项目：\(c.project)\n开始：\(c.start?.formatted() ?? "未填写")\n结束：\(c.end?.formatted() ?? "未填写")\n时区：\(c.timeZoneID)\n时间待核对：\(c.timeNeedsReview ? "是" : "否")\n参会人：\(c.participants)\n议程：\(c.agenda)\n背景：\(c.background)\n\n格式：\n\(input.effectiveTemplate)\n\n补充要求：\n\(input.additionalPrompt)"
    }

    private func resultView(_ result: MeetingMinutes) -> some View {
        let document = MinutesReadingDocument(minutes: result, isStale: coordinator.isStale)
        return VStack(alignment: .leading, spacing: 10) {
            Text("\(result.generatedAt.formatted()) · \(result.providerID) · \(result.actualModels.joined(separator: ", "))")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if coordinator.providerDiffers {
                Text("当前选择的模型与这份纪要的生成来源不同。").font(.caption).foregroundStyle(.secondary)
            }
            if !document.sources.isEmpty {
                Menu("查看引用") {
                    ForEach(Array(result.document.blocks.enumerated()), id: \.offset) { index, block in
                        if !block.sourceIDs.isEmpty {
                            Menu {
                                ForEach(block.sourceIDs, id: \.self) { id in
                                    if let source = document.sources.first(where: { $0.id == id }) {
                                        Button {
                                            selectedCitation = CitationSelection(source: source)
                                        } label: {
                                            Text(verbatim: source.startedAt.formatted(date: .omitted, time: .standard) + " · " + String(source.text.prefix(36)))
                                        }
                                    }
                                }
                            } label: {
                                Text(verbatim: "第 \(index + 1) 段 · " + String((block.text.isEmpty ? block.items.first ?? "行动项" : block.text).prefix(36)))
                            }
                        }
                    }
                }
                .fixedSize()
                .accessibilityIdentifier("minutes.references")
            }
            MinutesTextView(content: document.text)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func citationView(_ citation: CitationSelection) -> some View {
        let source = citation.source
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("引用原文").font(.title3.weight(.semibold))
                Spacer()
                Button("关闭") { selectedCitation = nil }.keyboardShortcut(.cancelAction)
            }
            Text("\(source.startedAt.formatted()) · \(source.source == "microphone" ? "麦克风" : "系统音频")\(source.isFinal ? "" : " · 未定稿")")
                .font(.caption).foregroundStyle(.secondary)
            Text("这是生成时引用的原文快照，仅供核对，不代表结论一定正确。")
                .font(.caption).foregroundStyle(.secondary)
            MinutesTextView(content: NSAttributedString(string: source.text, attributes: [
                .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor
            ]))
            Button("复制原文") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(source.text, forType: .string)
            }
        }.padding(22).frame(width: 580, height: 340)
    }

    private func notice(_ text: String, icon: String, color: Color) -> some View {
        Label(text, systemImage: icon).font(.callout).foregroundStyle(color)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
    }

    private func copy() {
        do {
            let value = try coordinator.readableText()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            copied = true
            exportError = nil
        } catch { exportError = "无法复制纪要，请检查是否存在有效结果。" }
    }

    private func export() {
        do {
            let value = try coordinator.markdown()
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "minutes.md"
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try value.write(to: url, atomically: true, encoding: .utf8)
            exportError = nil
        } catch { exportError = "无法导出纪要，请检查目标目录权限。" }
    }
}
