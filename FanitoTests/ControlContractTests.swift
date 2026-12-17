import Security
import XCTest
@testable import Fanito

final class ControlContractTests: XCTestCase {
    func testMigrationAcceptsOnlyCurrentAndPublishedHelperIdentifiers() throws {
        let rule = try XCTUnwrap(FanitoService.helperRequirement(teamID: "TESTTEAM01"))
        var compiled: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(rule as CFString, [], &compiled), errSecSuccess)
        let identifiers = rule.components(separatedBy: "identifier \"").dropFirst().compactMap { $0.split(separator: "\"").first.map(String.init) }
        XCTAssertTrue(identifiers.contains("com.seaony.Fanito.helper"))
        XCTAssertTrue(identifiers.contains("com.seaony.Fanito"))
        XCTAssertEqual(Set(identifiers), ["com.seaony.Fanito.helper", "com.seaony.Fanito"])
        XCTAssertFalse(identifiers.contains("com.seaony.Fanito.other"))
        XCTAssertTrue(rule.contains("1.2.840.113635.100.6.1.13"))
        XCTAssertNil(FanitoService.requirement(identifier: "com.seaony.Fanito.other", teamID: "TESTTEAM01", development: false))
        XCTAssertNil(FanitoService.helperRequirement(teamID: nil))
    }

    func testReleaseRequirementsCompileAndPinBothPeers() throws {
        for id in ["com.seaony.Fanito", "com.seaony.Fanito.helper"] {
            for invalid in [nil, "", "bad\" or true", "123"] as [String?] {
                XCTAssertNil(FanitoService.requirement(identifier: id, teamID: invalid, development: false))
            }
            for development in [true, false] {
                let rule = try XCTUnwrap(FanitoService.requirement(identifier: id, teamID: "TESTTEAM01", development: development))
                var compiled: SecRequirement?
                XCTAssertEqual(SecRequirementCreateWithString(rule as CFString, [], &compiled), errSecSuccess)
                XCTAssertTrue(rule.contains("identifier \"\(id)\""))
                XCTAssertTrue(rule.contains("TESTTEAM01"))
                XCTAssertEqual(rule.contains("1.2.840.113635.100.6.1.13"), !development)
                XCTAssertEqual(rule.contains("1.2.840.113635.100.6.2.6"), !development)
                XCTAssertEqual(rule.contains("get-task-allow"), !development)
            }
        }
    }

    func testReceiptPreservesFailureStageAndRollbackIndependently() throws {
        let error = HelperControlFailure(code: .smcOperationFailed, smcKey: "F0Md", resultCode: 0x10082,
                                         operation: "read", stage: "mode", message: "read failed")
        let receipt = ControlReceipt(requestID: UUID(), phase: .recoveryRequired, targets: [0: 1234.5],
                                     modes: [0: 1], failure: error, rollbackFailed: true)
        let copy = try JSONDecoder().decode(ControlReceipt.self, from: JSONEncoder().encode(receipt))
        XCTAssertEqual(copy, receipt)
        XCTAssertFalse(copy.succeeded)
        XCTAssertEqual(HelperControlFailure.decode(reply: error.encodedReply()), error)
    }

    @MainActor
    func testScheduledOrImmediateInstallRequiresConfirmedRelease() {
        let gate = UpdateResultDelegate()
        XCTAssertFalse(gate.requiresConfirmation)
        XCTAssertTrue(gate.responds(to: NSSelectorFromString("updater:willInstallUpdateOnQuit:immediateInstallationBlock:")))
        XCTAssertTrue(gate.responds(to: NSSelectorFromString("updater:willInstallUpdate:")))
        gate.installationPrepared()
        XCTAssertTrue(gate.requiresConfirmation)
    }
}
