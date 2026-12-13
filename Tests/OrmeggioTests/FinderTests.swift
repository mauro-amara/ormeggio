import XCTest
@testable import Ormeggio

/// Finestre del Finder di passaggio (il disco dell'installazione): non si salvano e non si riaprono.
@MainActor
final class FinderTests: XCTestCase {
    func testNormalFoldersAreKept() {
        XCTAssertFalse(FinderBridge.isTemporaryVolume("/Users/qualcuno/Documenti"))
        XCTAssertFalse(FinderBridge.isTemporaryVolume("/Applications"))
    }

    func testMissingDiskIsTemporary() {
        XCTAssertTrue(FinderBridge.isTemporaryVolume("/Volumes/Ormeggio-test-\(UUID().uuidString)"))
        XCTAssertTrue(FinderBridge.isTemporaryVolume("/Volumes/Ormeggio-test-\(UUID().uuidString)/cartella"))
    }

    /// Quando Ormeggio descrive Mission Control nel registro, i titoli delle finestre non ci finiscono.
    func testMissionControlLogHidesWindowTitles() {
        XCTAssertEqual(SpacesManager.safeText("Scrivania 3"), "\"Scrivania 3\"")
        XCTAssertEqual(SpacesManager.safeText("Aggiungi scrivania"), "\"Aggiungi scrivania\"")
        XCTAssertEqual(SpacesManager.safeText("Offerta Cliente riservata - Google Docs"), "testo(39)")
    }
}
