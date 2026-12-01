import Foundation
import Testing
@testable import MeetAndNote

@Suite("Minutes response format compatibility")
struct MinutesDocumentDecoderTests {
    @Test("Unused fields may be omitted or null without changing meaningful content", arguments: [false, true])
    func unusedLayoutFields(nulls: Bool) throws {
        var block: [String: Any] = ["kind": "paragraph", "semantic": "discussion", "text": "讨论内容", "sourceIDs": []]
        if nulls { for key in ["items", "headers", "rows"] { block[key] = NSNull() } }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: ["blocks": [block]]), as: UTF8.self)
        let result = try MinutesDocumentDecoder.decode(json)
        #expect(result.blocks.first?.text == "讨论内容")
        #expect(result.blocks.first?.items == [])
        try result.validated(sources: [])
    }

    @Test("A complete JSON fence is unwrapped without accepting surrounding prose")
    func fencedJSON() throws {
        let json = "{\"blocks\":[{\"kind\":\"list\",\"semantic\":\"uncertain\",\"items\":[\"待确认\"],\"sourceIDs\":[]}]}"
        let plain = try MinutesDocumentDecoder.decode(json)
        let fenced = try MinutesDocumentDecoder.decode("```json\n" + json + "\n```")
        #expect(fenced == plain)
        try fenced.validated(sources: [])
        #expect(throws: MinutesError.self) { _ = try MinutesDocumentDecoder.decode("解释：" + json) }
        #expect(throws: MinutesError.self) { _ = try MinutesDocumentDecoder.decode("```json\n" + json) }
        #expect(throws: MinutesError.self) { _ = try MinutesDocumentDecoder.decode("```json\n{\"blocks\":[\n```") }
    }

    @Test("Meaningful fields and evidence are never inferred", arguments: ["semantic", "sourceIDs", "text"])
    func missingRequiredField(field: String) throws {
        var block: [String: Any] = ["kind": "paragraph", "semantic": "discussion", "text": "PRIVATE_CONTENT", "sourceIDs": []]
        block.removeValue(forKey: field)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: ["blocks": [block]]), as: UTF8.self)
        do { _ = try MinutesDocumentDecoder.decode(json); Issue.record("Expected rejection") }
        catch MinutesError.documentStructure(let index, let invalidField) {
            #expect(index == 1)
            #expect(invalidField.rawValue == field)
        }
    }

    @Test("Populated incompatible fields and unknown references are not discarded")
    func keepsInvalidContentForValidation() throws {
        let json = "{\"blocks\":[{\"kind\":\"paragraph\",\"semantic\":\"discussion\",\"text\":\"内容\",\"items\":[\"不能丢弃\"],\"sourceIDs\":[]}]}"
        let result = try MinutesDocumentDecoder.decode(json)
        do { try result.validated(sources: []); Issue.record("Expected rejection") }
        catch MinutesError.documentStructure(let index, let field) { #expect(index == 1); #expect(field == .items) }
        let badCitation = "{\"blocks\":[{\"kind\":\"paragraph\",\"semantic\":\"discussion\",\"text\":\"内容\",\"sourceIDs\":[\"missing\"]}]}"
        let referenced = try MinutesDocumentDecoder.decode(badCitation)
        #expect(throws: MinutesError.self) { try referenced.validated(sources: []) }
    }

    @Test("Duplicate and case-variant citations normalize; unknown citations remain rejected")
    func citationNormalization() throws {
        let id = "00000000-0000-0000-0000-00000000000A"
        let source = MinutesSource(id: id, text: "原文", source: "system", startedAt: Date(timeIntervalSince1970: 1_700_000_000), isFinal: true)
        let duplicated = MinutesDocument(blocks: [.init(kind: .paragraph, semantic: .decision, text: "决定", items: [], headers: [], rows: [],
            sourceIDs: [id, id.lowercased(), " \(id) "])])
        #expect(throws: MinutesError.self) { try duplicated.validated(sources: [source]) }
        let normalized = try duplicated.normalizingCitations(sources: [source])
        #expect(normalized.blocks[0].sourceIDs == [id])
        #expect(normalized.blocks[0].text == "决定")
        let unknown = MinutesDocument(blocks: [
            .init(kind: .heading, semantic: .discussion, text: "标题", items: [], headers: [], rows: [], sourceIDs: []),
            .init(kind: .paragraph, semantic: .discussion, text: "内容", items: [], headers: [], rows: [],
                  sourceIDs: [id, UUID().uuidString, "not-a-uuid"])])
        do { _ = try unknown.normalizingCitations(sources: [source]); Issue.record("Expected rejection") }
        catch MinutesError.unknownCitation(let block, let count) {
            #expect(block == 2)
            #expect(count == 2)
        }
        var metrics: [String: Int] = [:]
        #expect(DiagnosticLogStore.reason(MinutesError.unknownCitation(block: 15, count: 1), metrics: &metrics) == "unknown_citation")
        #expect(metrics["block"] == 15)
    }

    @Test("Errors and diagnostics contain only safe schema field names")
    func safeDiagnostic() {
        let error = MinutesError.documentStructure(block: 4, field: .rows)
        var metrics: [String: Int] = [:]
        #expect(DiagnosticLogStore.reason(error, metrics: &metrics) == "invalid_document_rows")
        #expect(metrics["block"] == 4)
        #expect(error.localizedDescription.contains("rows"))
    }
}
