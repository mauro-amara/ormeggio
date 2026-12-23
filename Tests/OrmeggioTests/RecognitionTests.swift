import XCTest
import CoreGraphics
@testable import Ormeggio

/// Riconoscere le finestre aperte quando macOS blocca i file di Chrome: se sbaglia, le finestre restano
/// dove sono, oppure togliendo le scrivanie in più finiscono tutte sulla prima.
@MainActor
final class RecognitionTests: XCTestCase {
    private func tracked(_ bundleID: String, id: CGWindowID, title: String = "", document: String? = nil,
                         tabs: [String]? = nil,
                         frame: CGRect = CGRect(x: 0, y: 0, width: 1200, height: 800), desktop: Int? = 1) -> TrackedWindow {
        TrackedWindow(windowID: id, pid: 1, bundleID: bundleID, appName: bundleID, title: title, frame: frame,
                      live: nil, displayKey: "builtin", desktop: desktop, chromeProfile: nil,
                      isMinimized: false, isFullScreen: false, document: document, tabs: tabs)
    }

    private func saved(_ bundleID: String, title: String, document: String? = nil, tabs: [String]? = nil,
                       index: Int = 0) -> SavedWindow {
        var window = SavedWindow(bundleID: bundleID, appName: bundleID, title: title, index: index, displayKey: "external",
                                 frame: CodableRect(CGRect(x: 0, y: 0, width: 1200, height: 800)))
        window.desktop = 2
        window.windowID = 999
        window.documentURL = document
        window.tabs = tabs
        return window
    }

    private func info(_ index: Int, title: String, urls: [String], active: Int?, frame: CGRect) -> BrowserWindowInfo {
        BrowserWindowInfo(index: index, id: index, title: title, frame: frame, urls: urls, activeIndex: active)
    }

    // MARK: Testo di AppleScript

    func testScriptOutputIsRead() {
        let sep = "\u{1E}"
        let text = "1\t11\tPosta\t-200\t-1000\t1720\t50\thttps://a.example/1\(sep)https://b.example/2\(sep)\t2\n"
            + "2\t\t\t0\t0\t0\t0\t\t\n"
        let windows = BrowserBridge.parseWindows(text)
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(windows[0].urls, ["https://a.example/1", "https://b.example/2"])
        XCTAssertEqual(windows[0].activeURL, "https://b.example/2")
        XCTAssertEqual(windows[0].frame, CGRect(x: -200, y: -1000, width: 1920, height: 1050))
        XCTAssertEqual(windows[1].urls, [])
        XCTAssertNil(windows[1].activeURL)
    }

    /// Il formato vecchio (senza scheda in primo piano) si legge ancora.
    func testScriptOutputWithoutActiveTab() {
        let windows = BrowserBridge.parseWindows("1\t5\tTitolo\t0\t0\t100\t100\thttps://a.example\u{1E}")
        XCTAssertEqual(windows.count, 1)
        XCTAssertNil(windows[0].activeIndex)
    }

    // MARK: Finestre di Chrome e AppleScript

    func testPairsByActivePageFirst() {
        let frame = CGRect(x: 0, y: 0, width: 1920, height: 1050)
        // Tre finestre grandi uguali su tre scrivanie: la posizione non basta, la pagina sì.
        let windows: [(title: String, frame: CGRect, document: String?)] = [
            (title: "", frame: frame, document: "https://mail.example.com/inbox"),
            (title: "", frame: frame, document: "https://calendar.example.com/week")
        ]
        let infos = [
            info(1, title: "Settimana", urls: ["https://x.example", "https://calendar.example.com/week"], active: 2, frame: frame),
            info(2, title: "Posta", urls: ["https://mail.example.com/inbox"], active: 1, frame: frame)
        ]
        XCTAssertEqual(Engine.pairScriptWindows(windows, with: infos), [1, 0])
    }

    func testPairsByTitleWithProfileSuffix() {
        let windows: [(title: String, frame: CGRect, document: String?)] = [
            (title: "Posta - Fissata - Google Chrome - Mario (azienda.example)", frame: .zero, document: nil)
        ]
        let infos = [
            info(1, title: "Altro", urls: ["https://a.example"], active: 1, frame: .zero),
            info(2, title: "Posta", urls: ["https://b.example"], active: 1, frame: .zero)
        ]
        XCTAssertEqual(Engine.pairScriptWindows(windows, with: infos), [1])
    }

    /// Solo la posizione, con due finestre ugualmente vicine: meglio nessuna scheda che quelle di un'altra finestra.
    func testAmbiguousPositionIsNotGuessed() {
        let frame = CGRect(x: 0, y: 0, width: 1920, height: 1050)
        let windows: [(title: String, frame: CGRect, document: String?)] = [
            (title: "", frame: frame, document: nil),
            (title: "", frame: frame, document: nil)
        ]
        let infos = [
            info(1, title: "", urls: ["https://a.example"], active: 1, frame: frame),
            info(2, title: "", urls: ["https://b.example"], active: 1, frame: frame)
        ]
        XCTAssertEqual(Engine.pairScriptWindows(windows, with: infos), [nil, nil])
    }

    func testUniquePositionIsEnough() {
        let windows: [(title: String, frame: CGRect, document: String?)] = [
            (title: "", frame: CGRect(x: 0, y: 0, width: 800, height: 600), document: nil)
        ]
        let infos = [
            info(1, title: "", urls: ["https://a.example"], active: 1, frame: CGRect(x: 10, y: 10, width: 800, height: 600)),
            info(2, title: "", urls: ["https://b.example"], active: 1, frame: CGRect(x: 900, y: 0, width: 1920, height: 1050))
        ]
        XCTAssertEqual(Engine.pairScriptWindows(windows, with: infos), [0])
    }

    // MARK: Abbinamento delle finestre della scena

    /// Slack dichiara una pagina web come documento: non è un documento da riaprire, quindi la sua finestra
    /// si riconosce anche se il titolo (il canale) è cambiato.
    func testWebDocumentDoesNotBlockMatching() {
        let scene = [saved("com.tinyspeck.slackmacgap", title: "canale-a - Slack", document: "https://app.slack.example/client/T1/C1")]
        let open = [tracked("com.tinyspeck.slackmacgap", id: 7, title: "canale-b - Slack")]
        let result = Engine.matchWindows(scene, with: open)
        XCTAssertEqual(result.assignments.count, 1)
        XCTAssertTrue(result.unmatched.isEmpty)
    }

    /// Un vero documento sul Mac resta da riaprire: non va dato a un'altra finestra della stessa app.
    func testRealDocumentStaysStrict() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ormeggio-test-\(UUID().uuidString).txt")
        try "prova".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let scene = [saved("com.example.editor", title: "Relazione", document: file.absoluteString)]
        let open = [tracked("com.example.editor", id: 7, title: "Altro documento")]
        let result = Engine.matchWindows(scene, with: open)
        XCTAssertTrue(result.assignments.isEmpty)
        XCTAssertEqual(result.unmatched.count, 1)
    }

    func testReopenableDocuments() {
        XCTAssertNil(Engine.reopenableDocument("https://example.com/a"))
        XCTAssertNil(Engine.reopenableDocument("file:///Applications/Example.app/Contents/Resources/index.html"))
        XCTAssertNil(Engine.reopenableDocument("file:///percorso/che/non/esiste.txt"))
        XCTAssertNil(Engine.reopenableDocument(nil))
    }

    /// Schede non leggibili: la finestra di Chrome si riconosce dalla pagina in primo piano.
    func testChromeMatchedByActivePageWithoutTabs() {
        let scene = [
            saved(BrowserBridge.chromeID, title: "Posta (3) - Google Chrome", tabs: ["https://mail.example.com/inbox", "https://docs.example.com/d/1"], index: 0),
            saved(BrowserBridge.chromeID, title: "Calendario - Google Chrome", tabs: ["https://calendar.example.com/week"], index: 1)
        ]
        let open = [
            tracked(BrowserBridge.chromeID, id: 21, title: "Calendario, settimana dopo - Google Chrome", document: "https://calendar.example.com/week"),
            tracked(BrowserBridge.chromeID, id: 22, title: "Posta (7) - Google Chrome", document: "https://mail.example.com/inbox")
        ]
        let result = Engine.matchWindows(scene, with: open)
        XCTAssertTrue(result.unmatched.isEmpty)
        let byTitle = Dictionary(uniqueKeysWithValues: result.assignments.map { ($0.saved.title, $0.tracked.windowID) })
        XCTAssertEqual(byTitle["Posta (3) - Google Chrome"], 22)
        XCTAssertEqual(byTitle["Calendario - Google Chrome"], 21)
    }

    /// Una finestra di Chrome che non somiglia a nessuna resta non abbinata: niente finestre a caso.
    func testUnrelatedChromeWindowIsNotTaken() {
        let scene = [saved(BrowserBridge.chromeID, title: "Posta", tabs: ["https://mail.example.com/inbox"])]
        let open = [tracked(BrowserBridge.chromeID, id: 30, title: "Altro", document: "https://altro.example.org/")]
        let result = Engine.matchWindows(scene, with: open)
        XCTAssertTrue(result.assignments.isEmpty)
    }

    // MARK: Numero della finestra o contenuto

    /// Le schede sono passate da una finestra all'altra: conta quello che mostrano, non il numero della finestra.
    func testChromeContentBeatsWindowNumber() {
        var mail = saved(BrowserBridge.chromeID, title: "Posta", tabs: ["https://mail.example.com/inbox", "https://docs.example.com/d/1"], index: 0)
        mail.windowID = 1
        var calendar = saved(BrowserBridge.chromeID, title: "Calendario", tabs: ["https://calendar.example.com/week"], index: 1)
        calendar.windowID = 2
        let open = [
            tracked(BrowserBridge.chromeID, id: 1, tabs: ["https://calendar.example.com/week"]),
            tracked(BrowserBridge.chromeID, id: 2, tabs: ["https://mail.example.com/inbox", "https://docs.example.com/d/1"])
        ]
        let result = Engine.matchWindows([mail, calendar], with: open)
        let byTitle = Dictionary(uniqueKeysWithValues: result.assignments.map { ($0.saved.title, $0.tracked.windowID) })
        XCTAssertEqual(byTitle["Posta"], 2)
        XCTAssertEqual(byTitle["Calendario"], 1)
    }

    /// Schede che non si vedono: vale il numero della finestra, come prima.
    func testWindowNumberWinsWithoutTabs() {
        var window = saved(BrowserBridge.chromeID, title: "Posta", index: 0)
        window.windowID = 5
        let open = [tracked(BrowserBridge.chromeID, id: 6), tracked(BrowserBridge.chromeID, id: 5)]
        let result = Engine.matchWindows([window], with: open)
        XCTAssertEqual(result.assignments.first?.tracked.windowID, 5)
    }

    /// Stesso numero e schede in comune: resta quella, anche se un'altra finestra ha qualcosa di simile.
    func testWindowNumberWinsWhenContentStillThere() {
        var window = saved(BrowserBridge.chromeID, title: "Posta", tabs: ["https://mail.example.com/inbox", "https://docs.example.com/d/1"], index: 0)
        window.windowID = 5
        let open = [
            tracked(BrowserBridge.chromeID, id: 5, tabs: ["https://mail.example.com/inbox", "https://docs.example.com/d/1", "https://x.example"]),
            tracked(BrowserBridge.chromeID, id: 6, tabs: ["https://mail.example.com/other"])
        ]
        let result = Engine.matchWindows([window], with: open)
        XCTAssertEqual(result.assignments.first?.tracked.windowID, 5)
    }

    func testWebAddress() {
        XCTAssertEqual(Engine.webAddress("https://a.example"), "https://a.example")
        XCTAssertNil(Engine.webAddress("file:///tmp/a"))
        XCTAssertNil(Engine.webAddress("chrome://settings"))
        XCTAssertNil(Engine.webAddress(nil))
    }
}
