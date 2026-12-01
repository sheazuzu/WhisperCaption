import Foundation

nonisolated enum MinutesError: Error, LocalizedError, Sendable {
    case invalidInput(String), invalidResponse, missingConfiguration(String), unsafePath
    case missingSession, unsupportedVersion, storageFailure, cancelled, network(String), budgetExceeded
    case incompleteResponse, invalidDocument, unsupportedOutput
    case invalidCitation(block: Int), missingFinalEvidence(block: Int)
    case unknownCitation(block: Int, count: Int)
    case documentStructure(block: Int, field: MinutesDocumentField)

    var errorDescription: String? {
        switch self {
        case .invalidInput(let message), .missingConfiguration(let message), .network(let message): return message
        case .invalidResponse: return "模型响应格式异常，未覆盖原有纪要。"
        case .incompleteResponse: return "模型未完成输出，可能达到输出长度上限。请缩短格式要求或更换模型后重新生成；旧纪要未被覆盖。"
        case .invalidDocument: return "模型返回的文档为空、过大或结构异常，未覆盖原有纪要。请导出诊断日志以便排查。"
        case .documentStructure(let block, let field):
            let location = block > 0 ? "第 \(block) 个内容块" : "响应整体"
            return "模型输出结构校验失败：\(location)，字段 \(field.rawValue)。旧纪要未被覆盖；请提供此错误信息或诊断日志，无需提供会议正文。"
        case .unsupportedOutput: return "模型返回了拒绝信息、工具调用或不支持的输出，未覆盖原有纪要。"
        case .invalidCitation(let block): return "纪要第 \(block) 个内容块的引用数据不一致，未覆盖原有纪要。请导出诊断日志排查。"
        case .unknownCitation(let block, let count): return "纪要第 \(block) 个内容块包含 \(count) 个无法匹配本次输入原文的引用。已排除重复及大小写差异，旧纪要未被覆盖。请导出诊断日志，以定位分段或合并阶段的问题。"
        case .missingFinalEvidence(let block): return "纪要第 \(block) 个内容块把缺少定稿原文依据的内容标为决策或行动项，未覆盖原有纪要。请要求模型将不确定内容标为待确认后重新生成。"
        case .unsafePath: return "会议资料路径不安全，操作已停止。"
        case .missingSession: return "原会议已删除或发生变化，请重新打开。"
        case .unsupportedVersion: return "会议资料版本不受支持，请更新应用；文件未被覆盖。"
        case .storageFailure: return "无法读写会议资料，请检查磁盘和权限；原文件未被主动删除。"
        case .cancelled: return "生成已取消。"
        case .budgetExceeded: return "会议内容或生成要求超出本次处理上限，请缩短输入后重试。"
        }
    }
}

nonisolated struct MeetingContext: Codable, Equatable, Sendable {
    var title = ""
    var client = ""
    var project = ""
    var participants = ""
    var agenda = ""
    var background = ""
    var start: Date?
    var end: Date?
    var timeZoneID = TimeZone.current.identifier
    var timeNeedsReview = true
}

nonisolated struct MinutesDefaults: Codable, Equatable, Sendable {
    var schemaVersion = 1
    var formatTemplate = MinutesConfiguration.defaultTemplate
    var additionalPrompt = ""
}

nonisolated struct MinutesConfiguration: Codable, Equatable, Sendable {
    var schemaVersion = 1
    var context = MeetingContext()
    var formatTemplate = Self.defaultTemplate
    var additionalPrompt = ""

    static let defaultTemplate = """
    # 会议纪要
    ## 会议概要
    用简洁中文概述会议目的与主要结果。
    ## 讨论要点
    按议题列出关键讨论，保留不同意见与尚未确定的内容。
    ## 明确决策
    仅列出原文确认的决策，并附原文引用。
    ## 行动项
    使用结构化文字列表，不使用表格。每项分行列出事项、负责人、期限；原文未明确的内容写“未明确”。
    ## 待确认问题
    列出信息缺口与后续需要核对的问题。
    """

    var effectiveTemplate: String {
        formatTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.defaultTemplate : formatTemplate
    }

    static func initial(title: String, createdAt: Date, defaults: MinutesDefaults) -> Self {
        var value = Self()
        value.context.title = title
        value.context.start = Date(timeIntervalSince1970: floor(createdAt.timeIntervalSince1970))
        value.formatTemplate = defaults.formatTemplate
        value.additionalPrompt = defaults.additionalPrompt
        return value
    }

    func validate() throws {
        guard schemaVersion == 1 else { throw MinutesError.unsupportedVersion }
        guard TimeZone(identifier: context.timeZoneID) != nil else { throw MinutesError.invalidInput("请选择有效时区。") }
        for date in [context.start, context.end].compactMap({ $0 }) {
            guard date.timeIntervalSince1970.isFinite else { throw MinutesError.invalidInput("会议时间无效。") }
        }
        if let end = context.end {
            guard let start = context.start, end >= start else { throw MinutesError.invalidInput("结束时间应晚于开始时间。") }
        }
        let fields = [context.title, context.client, context.project, context.participants, context.agenda,
                      context.background, effectiveTemplate, additionalPrompt]
        guard fields.allSatisfy({ $0.utf8.count <= 8_000 }), fields.reduce(0, { $0 + $1.utf8.count }) <= 16_000 else {
            throw MinutesError.invalidInput("会议资料、模板和补充要求总计最多 16 KB，单个字段最多 8 KB。")
        }
        guard fields.allSatisfy({ !$0.contains("\0") }) else { throw MinutesError.invalidInput("输入包含无效控制字符。") }
    }
}
