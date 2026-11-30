import XCTest
@testable import SuperWhisper

final class AIShortcutReplyMetadataTests: XCTestCase {
    func testReturnedModelAndEffortOverrideRequestedLabels() {
        let metadata = AIShortcutReplyMetadata(modelID: "resolved-model-123", effort: "medium",
                                              requestedModel: "model-alias", requestedEffort: "high")
        XCTAssertEqual(metadata.modelSummary, "Modelo: resolved-model-123")
        XCTAssertEqual(metadata.effortSummary, "Esforço: medium")
    }

    func testMissingReportedEffortDoesNotClaimRequestedValueWasApplied() {
        let metadata = AIShortcutReplyMetadata(modelID: "model-123", effort: nil,
                                              requestedModel: "alias", requestedEffort: "high")
        XCTAssertEqual(metadata.effortSummary, "Esforço: não informado pelo provedor (solicitado high)")
    }

    func testMissingRequestedAndReportedEffortShowsModelDefault() {
        let metadata = AIShortcutReplyMetadata(modelID: "model-123", effort: nil,
                                              requestedModel: "alias", requestedEffort: "")
        XCTAssertEqual(metadata.effortSummary, "Esforço: padrão do modelo")
    }

    func testMissingModelDoesNotPresentAliasAsConfirmedProviderModel() {
        let metadata = AIShortcutReplyMetadata(modelID: " ", effort: "",
                                              requestedModel: "model-alias", requestedEffort: "")
        XCTAssertEqual(metadata.modelSummary, "Modelo: não informado pelo provedor (solicitado model-alias)")
    }
}
