import XCTest
@testable import SuperWhisper

final class AIShortcutReplyMetadataTests: XCTestCase {
    func testReturnedModelAndEffortOverrideRequestedLabels() {
        let metadata = AIShortcutReplyMetadata(modelID: "resolved-model-123", effort: "medium",
                                              requestedModel: "model-alias", requestedEffort: "high")
        XCTAssertEqual(metadata.modelSummary, "resolved-model-123")
        XCTAssertEqual(metadata.effortSummary, "medium")
    }

    func testMissingReportedEffortUsesCompactRequestedValue() {
        let metadata = AIShortcutReplyMetadata(modelID: "model-123", effort: nil,
                                              requestedModel: "alias", requestedEffort: "high")
        XCTAssertEqual(metadata.effortSummary, "high")
    }

    func testMissingRequestedAndReportedEffortShowsModelDefault() {
        let metadata = AIShortcutReplyMetadata(modelID: "model-123", effort: nil,
                                              requestedModel: "alias", requestedEffort: "")
        XCTAssertEqual(metadata.effortSummary, "Padrão")
    }

    func testMissingReportedModelUsesCompactRequestedModel() {
        let metadata = AIShortcutReplyMetadata(modelID: " ", effort: "",
                                              requestedModel: "model-alias", requestedEffort: "")
        XCTAssertEqual(metadata.modelSummary, "model-alias")
    }
}
