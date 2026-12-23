import AppKit

enum EngineState: Equatable {
    case active(String)
    case idle
    case working
    case needsPermission
}

/// Una finestra aperta, su qualsiasi scrivania.
struct TrackedWindow {
    let windowID: CGWindowID?
    let pid: pid_t
    let bundleID: String
    let appName: String
    var title: String
    var frame: CGRect
    /// Elemento di Accessibilità: c'è se macOS lo espone (di solito per le scrivanie visibili).
    var live: LiveWindow?
    var displayKey: String
    /// Scrivania del monitor (da 1). Nil se è su tutte le scrivanie o non si sa.
    var desktop: Int?
    var chromeProfile: String?
    var isMinimized: Bool
    var isFullScreen: Bool
    /// Documento della finestra: per il Finder l'indirizzo della cartella mostrata.
    var document: String? = nil
    /// Schede aperte (Chrome), dai file di sessione.
    var tabs: [String]? = nil
    /// Scheda in primo piano (Chrome): serve per lo zoom, che vale per il sito della scheda mostrata.
    var activeTab: String? = nil
}

/// Tempi dei passi del richiamo, nel registro: dicono dove se ne vanno i secondi.
@MainActor
final class StepClock {
    private let start = Date()
    private var last = Date()

    func mark(_ label: String) {
        let now = Date()
        Log.write("Tempo: \(label) \(StepClock.seconds(now.timeIntervalSince(last))) (totale \(StepClock.seconds(now.timeIntervalSince(start))))")
        last = now
    }

    var total: TimeInterval { Date().timeIntervalSince(start) }

    /// "1,8 s"
    static func seconds(_ value: TimeInterval) -> String {
        String(format: "%.1f s", value).replacingOccurrences(of: ".", with: ",")
    }
}

/// Una finestra salvata abbinata alla finestra aperta che la rappresenta.
struct Assignment {
    let saved: SavedWindow
    var tracked: TrackedWindow
    /// La finestra è stata spostata o ha cambiato stato: va riposizionata.
    var needsFrame = false
}

/// Salva e richiama le scene.
@MainActor
final class Engine {
    let store: SceneStore
    var onStateChange: (@MainActor () -> Void)?
    /// Avvisa l'interfaccia di cosa sta facendo e di cosa ha fatto (richiamo e salvataggio).
    var onActivity: (@MainActor (ActivityReport) -> Void)?
    /// Toglie il riquadro a schermo.
    var onHideActivity: (@MainActor () -> Void)?
    /// Il riquadro "Monitor collegati: aspetto che macOS finisca" è a schermo e nessun altro l'ha sostituito.
    private var waitingShown = false
    /// Chiede all'utente il profilo delle finestre di Chrome che Ormeggio non riconosce da solo.
    var askChromeProfiles: (@MainActor (_ titles: [String], _ profiles: [ChromeProfile]) -> [String?])?

    private(set) var state: EngineState = .idle {
        didSet { if state != oldValue { onStateChange?() } }
    }

    private var lastFingerprint: String?
    private var isBusy = false {
        didSet {
            // Se i monitor sono cambiati mentre lavoravo, ora rimetto la scena giusta per quelli nuovi.
            if oldValue, !isBusy, recheckWhenIdle {
                recheckWhenIdle = false
                scheduleCheck(reason: "monitor cambiati mentre lavoravo", delay: 1)
            }
        }
    }
    private var recheckWhenIdle = false
    /// Finestre delle altre scrivanie lette durante un richiamo: la lettura costa, la faccio una volta per app.
    private var remoteCache: [pid_t: (elements: [CGWindowID: AXUIElement], complete: Bool)] = [:]

    private func remoteWindows(pid: pid_t) -> (elements: [CGWindowID: AXUIElement], complete: Bool) {
        if let cached = remoteCache[pid] { return cached }
        let found = WindowManager.remoteWindows(pid: pid)
        remoteCache[pid] = found
        return found
    }

    private func elementsOnAllDesktops(pid: pid_t) -> [CGWindowID: AXUIElement] {
        remoteWindows(pid: pid).elements
    }

    /// Finestre "fantasma" trovate dall'ultimo inventario: chiuse ma tenute in memoria dall'app.
    /// macOS le conta, ma non si vedono e non si possono spostare: Ormeggio le ignora.
    private(set) var ghostWindows: [CGWindowID: String] = [:]
    private var pendingCheck: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    static let settingsID = "com.apple.systempreferences"

    init(store: SceneStore) {
        self.store = store
    }

    // MARK: Impostazioni

    /// Richiama da sola la scena automatica quando cambiano i monitor.
    var autoApplyEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "autoApply") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoApply") }
    }

    /// Riduce nel Dock le finestre che non fanno parte della scena, sulle scrivanie della scena.
    var minimizeOthers: Bool {
        get { UserDefaults.standard.object(forKey: "minimizeOthers") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "minimizeOthers") }
    }

    /// Gestisce le scrivanie (le crea, le toglie, ci sposta le finestre).
    var manageSpaces: Bool {
        get { UserDefaults.standard.object(forKey: "manageSpaces") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "manageSpaces") }
    }

    var activeSceneID: UUID? {
        get { UserDefaults.standard.string(forKey: "activeScene").flatMap { UUID(uuidString: $0) } }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "activeScene") }
    }

    var activeScene: SavedScene? {
        activeSceneID.flatMap { store.scene(id: $0) }
    }

    var isWorking: Bool { isBusy }

    // MARK: Avvio e osservazione

    func start() {
        for app in WindowManager.regularApps() {
            WindowManager.disableFullAccessibility(pid: app.processIdentifier)
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.scheduleCheck(reason: "monitor cambiati") }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.scheduleCheck(reason: "risveglio", delay: 4) }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            Task { @MainActor in self.appLaunched(bundleID) }
        })
        refreshState()
        scheduleCheck(reason: "avvio", delay: 5)
    }

    func refreshState() {
        if !WindowManager.isTrusted(prompt: false) {
            state = .needsPermission
        } else if isBusy {
            state = .working
        } else if let scene = activeScene {
            state = .active(scene.name)
        } else {
            state = .idle
        }
    }

    private func scheduleCheck(reason: String, delay: Double = 3) {
        pendingCheck?.cancel()
        pendingCheck = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if Task.isCancelled { return }
            await self?.autoCheck(reason: reason)
        }
    }

    private func autoCheck(reason: String) async {
        let fingerprint = DisplayManager.fingerprint(DisplayManager.activeDisplays())
        // All'avvio (anche dopo un aggiornamento) prendo solo nota dei monitor: non sposto niente.
        guard let previous = lastFingerprint else {
            lastFingerprint = fingerprint
            if activeSceneID == nil, let scene = store.autoScene(for: fingerprint) { activeSceneID = scene.id }
            refreshState()
            return
        }
        if isBusy, fingerprint != previous {
            recheckWhenIdle = true
            Log.write("Monitor cambiati mentre lavoro: ci penso appena ho finito")
        }
        guard fingerprint != previous, !isBusy else {
            refreshState()
            // Un controllo precedente aveva mostrato l'attesa ed è stato annullato: i monitor sono tornati
            // come prima, quindi non c'è niente da fare e il riquadro non deve restare.
            if !isBusy { clearWaiting() }
            return
        }
        if let active = activeScene, active.fingerprint != fingerprint {
            activeSceneID = nil
        }
        refreshState()
        guard autoApplyEnabled, store.autoScene(for: fingerprint) != nil else {
            lastFingerprint = fingerprint
            Log.write("Monitor cambiati (\(reason)): nessuna scena automatica per questi monitor")
            clearWaiting()
            return
        }
        onActivity?(ActivityReport(
            kind: .working,
            title: "Monitor collegati: aspetto che macOS finisca",
            subtitle: "Poi rimetto tutto come nella scena"
        ))
        waitingShown = true
        Log.write("Monitor cambiati (\(reason)): aspetto che macOS finisca")
        // Rete di sicurezza: l'attesa non resta mai a schermo più di un minuto.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard let self, self.waitingShown, !self.isBusy else { return }
            Log.write("Attesa dei monitor rimasta a schermo per un minuto: la tolgo")
            self.clearWaiting()
        }
        // Se arrivano altri cambiamenti, questo controllo viene annullato e ne parte uno nuovo.
        guard await waitForStableDisplays(), !Task.isCancelled else { return }
        let settled = DisplayManager.fingerprint(DisplayManager.activeDisplays())
        lastFingerprint = settled
        guard let scene = store.autoScene(for: settled) else {
            Log.write("Monitor cambiati (\(reason)): a monitor fermi nessuna scena automatica")
            waitingShown = false
            onActivity?(ActivityReport(kind: .success, title: "Nessuna scena per questi monitor", subtitle: nil))
            return
        }
        // Se sto già lavorando (per esempio un salvataggio) ci riprovo appena finisco.
        if isBusy {
            lastFingerprint = previous
            recheckWhenIdle = true
            Log.write("Monitor fermi ma sto lavorando: richiamo \"\(scene.name)\" appena finisco")
            return
        }
        Log.write("Richiamo automatico di \"\(scene.name)\" (\(reason))")
        await apply(scene)
    }

    /// Toglie il riquadro di attesa dei monitor, se è ancora a schermo.
    private func clearWaiting() {
        guard waitingShown else { return }
        waitingShown = false
        onHideActivity?()
    }

    /// Dopo un cambio di monitor macOS impiega diversi secondi a rimettere le scrivanie sul monitor giusto.
    /// Aspetto che monitor e numero di scrivanie restino uguali per 4 secondi di fila, al massimo 40 secondi.
    /// Restituisce false se nel frattempo il controllo è stato annullato.
    private func waitForStableDisplays() async -> Bool {
        var last = ""
        var stableSince = Date()
        let started = Date()
        while Date().timeIntervalSince(started) < 40 {
            if Task.isCancelled { return false }
            let displays = DisplayManager.activeDisplays()
            let layouts = SpacesManager.layouts(for: displays)
            let counts = displays.map { "\($0.key):\(layouts[$0.id]?.count ?? -1)" }.joined(separator: ",")
            let snapshot = DisplayManager.fingerprint(displays) + "|" + counts
            if snapshot != last {
                last = snapshot
                stableSince = Date()
            } else if Date().timeIntervalSince(stableSince) >= 4 {
                Log.write("Monitor fermi dopo \(Int(Date().timeIntervalSince(started))) secondi: \(counts)")
                return true
            }
            await Input.pause(1)
        }
        Log.write("Monitor ancora in movimento dopo 40 secondi: procedo")
        return !Task.isCancelled
    }

    /// Quando si apre un'app, mette le sue finestre dove le vuole la scena attiva.
    private func appLaunched(_ bundleID: String?) {
        guard let bundleID, autoApplyEnabled, !isBusy, let scene = activeScene,
              scene.windows.contains(where: { $0.bundleID == bundleID }) else { return }
        Task { @MainActor in
            await Input.pause(2)
            guard !self.isBusy else { return }
            await self.placeLaunchedApp(bundleID, scene: scene)
        }
    }

    private func placeLaunchedApp(_ bundleID: String, scene: SavedScene) async {
        remoteCache = [:]
        let displays = DisplayManager.activeDisplays()
        let tracked = inventory(displays: displays, profiles: []).filter { $0.bundleID == bundleID }
        let result = match(scene.windows.filter { $0.bundleID == bundleID }, with: tracked)
        guard !result.assignments.isEmpty else { return }
        isBusy = true
        refreshState()
        var assignments = result.assignments
        await relocate(&assignments, scene: scene, displays: displays, thorough: false)
        await placeFrames(&assignments, scene: scene, displays: displays, thorough: false)
        isBusy = false
        refreshState()
    }

    // MARK: Salvataggio

    func saveScene(name: String, autoApply: Bool) async {
        remoteCache = [:]
        guard !isBusy else { return }
        guard WindowManager.isTrusted(prompt: false) else {
            refreshState()
            return
        }
        isBusy = true
        refreshState()
        var scene = capture(name: name)
        scene.autoApply = autoApply
        if BrowserBridge.chromeDataBlocked(), let previous = store.scene(named: name) {
            // macOS non mi lascia leggere schede e zoom di Chrome: tengo quelli della scena di prima,
            // invece di cancellarli. Le finestre di Chrome sono le stesse finché Chrome resta aperto.
            for index in scene.windows.indices where scene.windows[index].bundleID == BrowserBridge.chromeID && scene.windows[index].tabs == nil {
                guard let id = scene.windows[index].windowID,
                      let old = previous.windows.first(where: { $0.windowID == id }) else { continue }
                scene.windows[index].tabs = old.tabs
                if scene.windows[index].chromeProfile == nil { scene.windows[index].chromeProfile = old.chromeProfile }
            }
            scene.chromeZoom = previous.chromeZoom
            Log.write("Dati di Chrome bloccati da macOS: tengo schede e zoom della scena salvata prima")
        }
        store.save(scene)
        let savedID = store.scene(named: name)?.id
        activeSceneID = savedID
        lastFingerprint = scene.fingerprint
        isBusy = false
        refreshState()
        reportSaved(scene)
        if let savedID, scene.windows.contains(where: { $0.bundleID == BrowserBridge.chromeID }), !BrowserBridge.chromeDataBlocked() {
            scheduleChromeZoomRefresh(id: savedID)
        }
        Log.write("Scena \"\(name)\" salvata: \(scene.windows.count) finestre, \(scene.apps.count) app. "
                  + scene.windows.map { "\($0.appName) [\($0.displayKey) scrivania \($0.desktop.map { "\($0)" } ?? "?")]" }.joined(separator: ", "))
    }

    func deleteScene(id: UUID) {
        if activeSceneID == id { activeSceneID = nil }
        store.delete(id: id)
        refreshState()
    }

    func renameScene(id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.update(id: id) { $0.name = trimmed }
        refreshState()
    }

    func setAutoApply(id: UUID, _ enabled: Bool) {
        store.update(id: id) { $0.autoApply = enabled }
    }

    func setIcon(id: UUID, _ icon: String) {
        store.update(id: id) { $0.icon = icon }
    }

    /// Fotografa lo stato del Mac. Legge le finestre di tutte le scrivanie senza spostarsi.
    private func capture(name: String) -> SavedScene {
        let displays = DisplayManager.activeDisplays()
        let layouts = SpacesManager.layouts(for: displays)

        let running = WindowManager.regularApps()
        let runningIDs = Set(running.compactMap(\.bundleIdentifier))
        // AppleScript solo se macOS ha già dato il permesso: così non compare nessuna domanda.
        func scriptable(_ bundleID: String) -> Bool {
            runningIDs.contains(bundleID) && BrowserBridge.automationCode(bundleID: bundleID, ask: false) == 0
        }
        let finderFolders = scriptable(FinderBridge.bundleID) ? FinderBridge.openFolders() : []
        let chromeInfos = scriptable(BrowserBridge.chromeID) ? BrowserBridge.windows(bundleID: BrowserBridge.chromeID) : []
        var safariInfos = scriptable(BrowserBridge.safariID) ? BrowserBridge.windows(bundleID: BrowserBridge.safariID) : []
        let profiles = runningIDs.contains(BrowserBridge.chromeID) ? BrowserBridge.chromeProfiles() : []
        // Schede, profilo e posizione di ogni finestra di Chrome, dai file di sessione: nessun permesso.
        let chromeSessions = runningIDs.contains(BrowserBridge.chromeID) ? ChromeSession.windows(profiles: profiles) : []
        Log.write("Sessioni di Chrome lette: \(chromeSessions.count) finestre, \(chromeSessions.reduce(0) { $0 + $1.tabs.count }) schede")

        // Profili di Chrome già noti dalle scene salvate, per le finestre ancora aperte.
        var knownProfiles: [CGWindowID: String] = [:]
        for scene in store.scenes {
            for window in scene.windows {
                if let id = window.windowID, let profile = window.chromeProfile { knownProfiles[id] = profile }
            }
        }

        let tracked = inventory(displays: displays, profiles: profiles, knownProfiles: knownProfiles, strict: true)

        let savedDisplays = displays.map { display in
            DisplayInfo(
                key: display.key,
                name: display.name,
                isBuiltin: display.isBuiltin,
                bounds: CodableRect(display.bounds),
                mode: display.mode,
                spaceCount: layouts[display.id]?.count,
                currentDesktop: layouts[display.id]?.currentIndex.map { $0 + 1 }
            )
        }

        // Ogni finestra di Chrome aperta con la sua finestra della sessione.
        let chromeIndices = tracked.indices.filter { tracked[$0].bundleID == BrowserBridge.chromeID }
        let chromeFound = ChromeSession.assign(
            chromeIndices.map { (title: tracked[$0].title, frame: tracked[$0].frame, profile: tracked[$0].chromeProfile) },
            sessions: chromeSessions
        )
        var sessionFor: [Int: ChromeSessionWindow] = [:]
        for (position, trackedIndex) in chromeIndices.enumerated() {
            if let session = chromeFound[position] { sessionFor[trackedIndex] = session }
        }
        // Le finestre senza sessione (da macOS 27 i file di Chrome possono essere bloccati): schede da AppleScript.
        let withoutSession = chromeIndices.filter { sessionFor[$0] == nil }
        let scriptPairs = Engine.pairScriptWindows(
            withoutSession.map { (title: tracked[$0].title, frame: tracked[$0].frame, document: tracked[$0].document) },
            with: chromeInfos)
        var scriptFor: [Int: BrowserWindowInfo] = [:]
        for (position, trackedIndex) in withoutSession.enumerated() {
            if let found = scriptPairs[position] { scriptFor[trackedIndex] = chromeInfos[found] }
        }
        if !withoutSession.isEmpty {
            Log.write("Schede di Chrome chieste a Chrome: \(chromeInfos.count) finestre lette, \(scriptFor.count) di \(withoutSession.count) riconosciute")
        }

        var unusedFolders = finderFolders
        var counters: [String: Int] = [:]
        var windows: [SavedWindow] = []
        for (trackedIndex, item) in tracked.enumerated() {
            guard let display = displays.first(where: { $0.key == item.displayKey }) else { continue }
            let relative = CGRect(
                x: item.frame.minX - display.bounds.minX,
                y: item.frame.minY - display.bounds.minY,
                width: item.frame.width,
                height: item.frame.height
            )
            let index = counters[item.bundleID, default: 0]
            counters[item.bundleID] = index + 1
            var saved = SavedWindow(
                bundleID: item.bundleID,
                appName: item.appName,
                title: item.title,
                index: index,
                displayKey: display.key,
                frame: CodableRect(relative),
                desktop: item.desktop,
                windowID: item.windowID,
                documentURL: item.live?.documentURL,
                chromeProfile: item.chromeProfile,
                minimized: item.isMinimized ? true : nil,
                fullScreen: item.isFullScreen ? true : nil
            )
            switch item.bundleID {
            case FinderBridge.bundleID:
                // La cartella la dice l'Accessibilità; AppleScript resta come riserva.
                if let raw = item.document, let url = URL(string: raw), url.isFileURL {
                    saved.folderPath = url.path
                    if saved.title.isEmpty { saved.title = FinderBridge.displayName(of: url.path) }
                } else if let match = Engine.folderIndex(title: item.title, frame: item.frame, in: unusedFolders) {
                    let folder = unusedFolders.remove(at: match)
                    saved.folderPath = folder.path
                    if saved.title.isEmpty { saved.title = FinderBridge.displayName(of: folder.path) }
                } else if let path = FinderBridge.folder(forTitle: item.title) {
                    saved.folderPath = path
                }
            case BrowserBridge.chromeID:
                if let session = sessionFor[trackedIndex] {
                    saved.tabs = session.tabs
                    if saved.chromeProfile == nil { saved.chromeProfile = session.profile }
                    if saved.title.isEmpty { saved.title = session.activeTitle }
                } else if let info = scriptFor[trackedIndex], !info.urls.isEmpty {
                    saved.tabs = info.urls
                    if saved.title.isEmpty { saved.title = info.title }
                }
            case BrowserBridge.safariID:
                if let match = BrowserBridge.match(title: item.title, frame: item.frame, in: safariInfos) {
                    let info = safariInfos.remove(at: match)
                    saved.tabs = info.urls
                    if saved.title.isEmpty { saved.title = info.title }
                }
            default:
                break
            }
            if item.bundleID == FinderBridge.bundleID, let path = saved.folderPath, FinderBridge.isTemporaryVolume(path) {
                Log.write("Non salvo la finestra del Finder \"\(saved.title)\": è un disco di passaggio (per esempio un'installazione)")
                continue
            }
            windows.append(saved)
        }

        // Profili di Chrome non riconosciuti: li chiedo all'utente.
        if profiles.count > 1, let ask = askChromeProfiles {
            let unknown = windows.indices.filter {
                windows[$0].bundleID == BrowserBridge.chromeID && windows[$0].chromeProfile == nil
            }
            if !unknown.isEmpty {
                let answers = ask(unknown.map { windows[$0].title }, profiles)
                for (offset, index) in unknown.enumerated() where offset < answers.count {
                    windows[index].chromeProfile = answers[offset]
                }
            }
        }

        let apps = running.compactMap { app -> SavedApp? in
            guard let bundleID = app.bundleIdentifier else { return nil }
            return SavedApp(bundleID: bundleID, name: app.localizedName ?? bundleID)
        }

        // Zoom di Chrome dei siti aperti, per profilo.
        let chromeZoom = Engine.chromeZoom(for: windows, profiles: profiles)

        return SavedScene(
            id: UUID(),
            name: name,
            fingerprint: DisplayManager.fingerprint(displays),
            autoApply: false,
            displays: savedDisplays,
            apps: apps,
            windows: windows,
            savedAt: Date(),
            chromeZoom: chromeZoom
        )
    }

    // MARK: Dove sono le finestre

    /// Trova le finestre aperte e su quale monitor e scrivania si trovano, senza cambiare scrivania.
    /// Le posizioni vengono dal server delle finestre di macOS; titoli ed elementi di Accessibilità
    /// si aggiungono per le finestre che macOS espone.
    /// strict: controlla anche le finestre sulle scrivanie non in vista per scartare quelle fantasma.
    /// Costa qualche decimo di secondo per app, quindi si usa solo dove serve precisione (salvataggio, scrivanie).
    private func inventory(displays: [LiveDisplay], profiles: [ChromeProfile],
                           knownProfiles: [CGWindowID: String] = [:],
                           excluding: Set<CGWindowID> = [],
                           strict: Bool = false,
                           detectGhosts: Bool = true) -> [TrackedWindow] {
        let layouts = SpacesManager.layouts(for: displays)
        let userSpaces = Set(layouts.values.flatMap(\.spaceIDs))
        let visibleSpaces = Set(layouts.values.compactMap { layout in layout.currentIndex.flatMap { layout.spaceIDs[safe: $0] } })
        var ghosts: [CGWindowID: String] = [:]
        var appsByPID: [pid_t: NSRunningApplication] = [:]
        var liveByID: [CGWindowID: LiveWindow] = [:]
        var liveWithoutID: [LiveWindow] = []
        var exposedIDs = Set<CGWindowID>()
        for app in WindowManager.regularApps() {
            appsByPID[app.processIdentifier] = app
            exposedIDs.formUnion(WindowManager.allWindowIDs(of: app))
            for window in WindowManager.windows(of: app) {
                if let id = window.windowID { liveByID[id] = window } else { liveWithoutID.append(window) }
            }
        }

        var result: [TrackedWindow] = []
        var seen = excluding
        // Titoli delle finestre di Chrome sulle altre scrivanie (servono per profilo e schede).
        var otherDesktopWindows: [pid_t: [CGWindowID: AXUIElement]] = [:]

        func add(id: CGWindowID?, app: NSRunningApplication, live: LiveWindow?, frame: CGRect, title: String, spaces: [Int], document: String? = nil) {
            guard let bundleID = app.bundleIdentifier,
                  let display = Engine.display(for: frame, in: displays) else { return }
            var desktop: Int?
            if spaces.count == 1, let index = layouts[display.id]?.spaceIDs.firstIndex(of: spaces[0]) {
                desktop = index + 1
            } else if spaces.isEmpty, live?.isMinimized != true {
                desktop = layouts[display.id]?.currentIndex.map { $0 + 1 }
            }
            var profile: String?
            if bundleID == BrowserBridge.chromeID {
                // Il titolo della finestra finisce con il nome del profilo: è l'indizio più affidabile.
                if let fromTitle = BrowserBridge.profile(fromTitle: title, profiles: profiles) {
                    profile = fromTitle
                } else if let id, let known = knownProfiles[id] {
                    profile = known
                } else if let live, !profiles.isEmpty {
                    profile = BrowserBridge.detectProfile(of: live, profiles: profiles)
                }
            }
            result.append(TrackedWindow(
                windowID: id,
                pid: app.processIdentifier,
                bundleID: bundleID,
                appName: app.localizedName ?? bundleID,
                title: title,
                frame: frame,
                live: live,
                displayKey: display.key,
                desktop: desktop,
                chromeProfile: profile,
                isMinimized: live?.isMinimized ?? false,
                isFullScreen: live?.isFullScreen ?? false,
                document: live?.documentURL ?? document
            ))
        }

        // 1. Tutte le finestre di tutte le scrivanie, dalla più in primo piano.
        for system in WindowManager.systemWindows() {
            guard !seen.contains(system.id), let app = appsByPID[system.pid] else { continue }
            let spaces = SpacesManager.spaceIDs(forWindow: system.id)
            if let live = liveByID[system.id] {
                seen.insert(system.id)
                add(id: system.id, app: app, live: live, frame: live.frame, title: live.title, spaces: spaces)
            } else {
                // Finestre che l'Accessibilità non mostra, di solito perché sono su un'altra scrivania.
                // Tengo solo quelle normali: su una sola scrivania, visibili e non minuscole.
                guard !exposedIDs.contains(system.id), spaces.count == 1, userSpaces.contains(spaces[0]),
                      system.alpha > 0, system.bounds.width >= 120, system.bounds.height >= 90 else { continue }
                // Finestre fantasma: chiuse ma tenute in memoria dall'app. Sulla scrivania in vista non sono
                // disegnate; sulle altre scrivanie l'app non le conosce. Non si vedono e non si spostano.
                let name = app.localizedName ?? "?"
                // Già riconosciuta come fantasma in un giro precedente e ancora non disegnata: resta fantasma.
                if ghostWindows[system.id] != nil && !system.onScreen {
                    ghosts[system.id] = name
                    continue
                }
                if detectGhosts, visibleSpaces.contains(spaces[0]) && !system.onScreen {
                    ghosts[system.id] = name
                    continue
                }
                if detectGhosts, strict, !visibleSpaces.contains(spaces[0]) {
                    let remote = remoteWindows(pid: app.processIdentifier)
                    if remote.complete && !remote.elements.isEmpty && remote.elements[system.id] == nil {
                        ghosts[system.id] = name
                        continue
                    }
                }
                seen.insert(system.id)
                var title = system.name ?? ""
                var document: String?
                if app.bundleIdentifier == BrowserBridge.chromeID || app.bundleIdentifier == FinderBridge.bundleID {
                    if otherDesktopWindows[app.processIdentifier] == nil {
                        otherDesktopWindows[app.processIdentifier] = elementsOnAllDesktops(pid: app.processIdentifier)
                    }
                    if let element = otherDesktopWindows[app.processIdentifier]?[system.id] {
                        if title.isEmpty { title = WindowManager.stringAttribute(element, kAXTitleAttribute) ?? "" }
                        document = WindowManager.stringAttribute(element, kAXDocumentAttribute)
                    }
                }
                add(id: system.id, app: app, live: nil, frame: system.bounds, title: title, spaces: spaces, document: document)
            }
        }

        if excluding.isEmpty {
            if ghosts != ghostWindows, !ghosts.isEmpty {
                Log.write("Finestre fantasma (chiuse ma tenute in memoria dall'app), le ignoro: " + ghosts.values.sorted().joined(separator: ", "))
            }
            ghostWindows = ghosts
        }

        // 2. Finestre dell'Accessibilità rimaste fuori (per esempio ridotte nel Dock).
        for (id, live) in liveByID where !seen.contains(id) {
            guard let app = appsByPID[live.pid] else { continue }
            seen.insert(id)
            add(id: id, app: app, live: live, frame: live.frame, title: live.title, spaces: SpacesManager.spaceIDs(forWindow: id))
        }
        for live in liveWithoutID {
            guard let app = appsByPID[live.pid] else { continue }
            add(id: nil, app: app, live: live, frame: live.frame, title: live.title, spaces: [])
        }
        return result
    }

    /// Riepilogo a schermo dopo il salvataggio, in parole semplici.
    private func reportSaved(_ scene: SavedScene) {
        var lines: [ActivityReport.Line] = []
        let windows = scene.windows.count
        let apps = Set(scene.windows.map(\.bundleID)).count
        lines.append(.init(text: "\(windows) \(windows == 1 ? "finestra" : "finestre") di \(apps) app, ognuna con il suo monitor e la sua scrivania"))
        for display in scene.displays {
            var parts: [String] = []
            if let count = display.spaceCount { parts.append("\(count) \(count == 1 ? "scrivania" : "scrivanie")") }
            if let mode = display.mode { parts.append("risoluzione \(mode.label)") }
            let label = Engine.label(display.name, builtin: display.isBuiltin)
            lines.append(.init(text: parts.isEmpty ? label : "\(label): " + parts.joined(separator: ", ")))
        }
        let chromeWindows = scene.windows.filter { $0.bundleID == BrowserBridge.chromeID }
        if !chromeWindows.isEmpty {
            let names = Dictionary(BrowserBridge.chromeProfiles().map { ($0.directory, $0.name) }, uniquingKeysWith: { first, _ in first })
            var perProfile: [String: Int] = [:]
            for window in chromeWindows { perProfile[window.chromeProfile.map { names[$0] ?? $0 } ?? "profilo non riconosciuto", default: 0] += 1 }
            let tabCount = chromeWindows.reduce(0) { $0 + ($1.tabs?.count ?? 0) }
            let profilesText = perProfile.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
            lines.append(.init(text: "Chrome: \(chromeWindows.count) \(chromeWindows.count == 1 ? "finestra" : "finestre") con \(tabCount) schede, per profilo: \(profilesText)"))
            lines.append(.init(text: Engine.chromeZoomSummary(scene.chromeZoom)))
            let withoutTabs = chromeWindows.filter { ($0.tabs ?? []).isEmpty }
            if withoutTabs.count == chromeWindows.count {
                lines.append(.init(text: "Non sono riuscito a leggere le schede di Chrome, quindi non ho salvato né le schede né lo zoom. Mandami la diagnostica: ci guardo io.", warning: true))
            } else if !withoutTabs.isEmpty {
                let names = withoutTabs.map { "“" + BrowserBridge.readableTitle($0.title, profiles: BrowserBridge.chromeProfiles()) + "”" }
                lines.append(.init(text: "Di \(Engine.shortList(names)) non ho letto le schede: la rimetto a posto, ma se la chiudi non potrò riaprirla.", tone: .info))
            }
            if BrowserBridge.chromeProfiles().count > 1 {
                let unknown = chromeWindows.filter { $0.chromeProfile == nil }.count
                if unknown > 0 {
                    lines.append(.init(text: "Di \(unknown) \(unknown == 1 ? "finestra" : "finestre") di Chrome non ho capito il profilo: il loro zoom potrebbe non tornare.", warning: true))
                }
            }
        }
        let finderWindows = scene.windows.filter { $0.bundleID == FinderBridge.bundleID }
        let unknownFolders = finderWindows.filter { $0.folderPath == nil }
        if !unknownFolders.isEmpty {
            let names = unknownFolders.map { $0.title.isEmpty ? "una finestra senza titolo" : "“\($0.title)”" }
            lines.append(.init(text: "Del Finder non so quale cartella mostra " + Engine.shortList(names) + ": la rimetto a posto, ma se la chiudi non potrò riaprirla.", tone: .info))
        }
        if windows == 0 {
            lines.append(.init(text: "Non ho trovato finestre: controlla il permesso di Accessibilità dal menu dell'ancora.", warning: true))
        }
        onActivity?(ActivityReport(
            kind: lines.contains(where: \.warning) ? .warning : .success,
            title: "Scena “\(scene.name)” salvata",
            subtitle: "Per richiamarla: clic sull'ancora in alto, poi sul suo nome",
            lines: lines
        ))
    }

    /// "Schermo del Mac" per il monitor integrato, il nome per gli altri.
    static func label(_ name: String, builtin: Bool) -> String {
        builtin ? "Schermo del Mac" : name
    }

    static func percent(_ level: Double) -> Int {
        Int((pow(1.2, level) * 100).rounded())
    }

    /// Zoom di Chrome salvati in una scena, in una riga.
    static func chromeZoomSummary(_ zoom: [String: [String: Double]]?) -> String {
        guard let zoom else { return "Zoom di Chrome: non salvato" }
        var custom: [String: Int] = [:]
        for hosts in zoom.values {
            for (host, level) in hosts where abs(level) > 0.01 { custom[host] = percent(level) }
        }
        guard !custom.isEmpty else { return "Zoom di Chrome: tutti i siti al 100%" }
        let items = custom.sorted { $0.key < $1.key }.map { "\($0.key) al \($0.value)%" }
        return "Zoom di Chrome: " + shortList(items)
    }

    /// Chrome scrive lo zoom nelle preferenze con qualche secondo di ritardo:
    /// poco dopo il salvataggio lo rileggo e aggiorno la scena se è cambiato.
    private func scheduleChromeZoomRefresh(id: UUID) {
        Task { @MainActor in
            await Input.pause(12)
            guard let scene = self.store.scene(id: id), !BrowserBridge.chromeDataBlocked() else { return }
            let profiles = BrowserBridge.chromeProfiles()
            let zoom = Engine.chromeZoom(for: scene.windows, profiles: profiles)
            guard zoom != scene.chromeZoom else { return }
            self.store.update(id: id) { $0.chromeZoom = zoom }
            Log.write("Zoom di Chrome della scena \"\(scene.name)\" aggiornato dopo il salvataggio")
            guard !self.isBusy else { return }
            self.onActivity?(ActivityReport(
                kind: .success,
                title: "Zoom di Chrome aggiornato in “\(scene.name)”",
                subtitle: "Chrome lo salva con qualche secondo di ritardo",
                lines: [.init(text: Engine.chromeZoomSummary(zoom))]
            ))
        }
    }

    /// Zoom di Chrome dei siti aperti nelle finestre, per profilo, letto dalle preferenze di Chrome.
    static func chromeZoom(for windows: [SavedWindow], profiles: [ChromeProfile]) -> [String: [String: Double]]? {
        var chromeZoom: [String: [String: Double]] = [:]
        var levelsByProfile: [String: (defaultLevel: Double, hosts: [String: Double])] = [:]
        for window in windows where window.bundleID == BrowserBridge.chromeID {
            let profile = window.chromeProfile ?? profiles.first?.directory ?? "Default"
            if levelsByProfile[profile] == nil { levelsByProfile[profile] = BrowserBridge.chromeZoomLevels(profile: profile) }
            guard let levels = levelsByProfile[profile] else { continue }
            for address in window.tabs ?? [] {
                guard let host = BrowserBridge.host(of: address) else { continue }
                chromeZoom[profile, default: [:]][host] = levels.hosts[host] ?? levels.defaultLevel
            }
        }
        return chromeZoom.isEmpty ? nil : chromeZoom
    }

    // MARK: Richiamo

    func recall(id: UUID, thorough: Bool = false) {
        guard let scene = store.scene(id: id) else { return }
        Task { @MainActor in await self.apply(scene, thorough: thorough) }
    }

    /// Richiama una scena.
    /// Veloce (di base): solo quello che si fa in un attimo, senza cambiare scrivania e senza Mission Control.
    /// Completo (thorough): aggiunge e toglie scrivanie e sposta le finestre tra le scrivanie, che costa
    /// mezzo secondo per ogni cambio di scrivania. Parte solo se la persona lo chiede dal riquadro.
    func apply(_ scene: SavedScene, thorough: Bool = false) async {
        var scene = scene
        // Le finestre fantasma già note non contano, neanche per decidere quante scrivanie servono.
        let knownGhosts = Set(ghostWindows.keys)
        scene.windows.removeAll { $0.windowID.map { knownGhosts.contains($0) } ?? false }
        guard !isBusy else { return }
        guard WindowManager.isTrusted(prompt: false) else {
            Log.write("Scena \"\(scene.name)\" non richiamata: manca il permesso di Accessibilità")
            refreshState()
            onActivity?(ActivityReport(
                kind: .failure,
                title: "Non posso richiamare “\(scene.name)”",
                subtitle: "Manca il permesso di Accessibilità",
                lines: [.init(text: "Clic sull'ancora in alto, poi \"Ripara il permesso di Accessibilità…\"", warning: true)]
            ))
            return
        }
        isBusy = true
        waitingShown = false
        refreshState()
        let started = Date()
        var notes: [ActivityReport.Line] = []
        let workingReport = ActivityReport(
            kind: .working,
            title: "Sto ripristinando “\(scene.name)”…",
            subtitle: "Non toccare mouse e tastiera: ci vuole qualche secondo"
        )
        onActivity?(workingReport)
        let mouse = Input.mouseLocation
        let clock = StepClock()
        remoteCache = [:]
        Log.write("Richiamo la scena \"\(scene.name)\"" + (thorough ? " (completo, con le scrivanie)" : " (veloce)"))
        SpacesManager.dragFailed = false

        // 1. Scala dei monitor
        var displays = DisplayManager.activeDisplays()
        var modeChanged = false
        for saved in scene.displays {
            guard let target = saved.mode else { continue }
            guard let live = displays.first(where: { $0.key == saved.key }) else {
                Log.write("Scala: \(saved.name) non è collegato")
                notes.append(.init(text: "\(saved.name) non è collegato: le finestre che stavano lì restano dove sono.", tone: .info))
                continue
            }
            let current = live.mode?.label ?? "?"
            if let mode = live.mode, mode.sameResolution(as: target) {
                Log.write("Scala di \(live.name): già \(current)")
                continue
            }
            let changed = DisplayManager.setMode(target, on: live.id)
            Log.write("Scala di \(live.name): da \(current) a \(target.label) \(changed ? "cambiata" : "NON cambiata")")
            if changed {
                modeChanged = true
                notes.append(.init(text: "\(Engine.label(live.name, builtin: live.isBuiltin)): risoluzione rimessa a \(target.label)"))
            } else {
                notes.append(.init(text: "\(Engine.label(live.name, builtin: live.isBuiltin)): non sono riuscito a rimettere la risoluzione \(target.label)", warning: true))
            }
        }
        if modeChanged {
            await Input.pause(1.2)
            displays = DisplayManager.activeDisplays()
        }
        clock.mark("scala")

        // Se durante il richiamo si collega o si stacca un monitor mi fermo: la scena non vale più
        // per i monitor nuovi, e continuare sposterebbe finestre e scrivanie nel posto sbagliato.
        let startPrint = DisplayManager.fingerprint(displays)
        func monitorsMoved() -> Bool {
            DisplayManager.fingerprint(DisplayManager.activeDisplays()) != startPrint
        }
        func stopForMonitors() {
            Log.write("Monitor cambiati durante il richiamo di \"\(scene.name)\": mi fermo")
            Input.moveMouse(to: mouse)
            remoteCache = [:]
            recheckWhenIdle = true
            onActivity?(ActivityReport(
                kind: .working,
                title: "Monitor cambiati: mi fermo",
                subtitle: "Aspetto che macOS finisca e rimetto la scena di questi monitor"
            ))
            isBusy = false
            refreshState()
        }

        // 2. Scrivanie: fanno parte della scena, anche quelle vuote. Quelle che mancano le ricreo,
        //    quelle in più le tolgo. Le aggiunte vanno in fondo, e tolgo solo quelle oltre il numero
        //    della scena: così le scrivanie della scena restano nel loro ordine.
        //    Nel veloce tolgo solo quelle in più vuote; quelle con finestre le toglie il completo,
        //    dopo aver messo a posto le finestre della scena.
        var spacesToFix: [String] = []
        var spacesBefore: [CGDirectDisplayID: DesktopLayout] = [:]
        var spacesWanted: [CGDirectDisplayID: Int] = [:]
        var spacesJustChanged = false
        if manageSpaces, SpacesManager.isAvailable {
            var wanted: [CGDirectDisplayID: Int] = [:]
            for saved in scene.displays {
                guard let count = saved.spaceCount, let live = displays.first(where: { $0.key == saved.key }) else { continue }
                wanted[live.id] = count
            }
            spacesWanted = wanted
            spacesBefore = SpacesManager.layouts(for: displays)
            let differs = wanted.contains { id, count in spacesBefore[id].map { $0.count != count } ?? false }
            if differs {
                let changed = await SpacesManager.adjustSpaces(wanted: wanted, displays: displays, allowRemove: true,
                                                               ignoring: knownGhosts)
                spacesJustChanged = changed.added + changed.removed > 0
            }
            if !thorough {
                let layouts = SpacesManager.layouts(for: displays)
                for saved in scene.displays {
                    guard let count = saved.spaceCount, let live = displays.first(where: { $0.key == saved.key }),
                          let have = layouts[live.id]?.count, have != count else { continue }
                    let label = Engine.label(live.name, builtin: live.isBuiltin)
                    if SpacesManager.missionControlUnreadable {
                        // Il pulsante per sistemarle non servirebbe: lo dico e basta.
                        notes.append(.init(text: "\(label) ha \(have) scrivanie, nella scena sono \(count). Su questa versione di macOS non riesco ancora ad aggiungerle o toglierle: le ho lasciate come sono.", tone: .info))
                    } else {
                        spacesToFix.append("\(label) ha \(have) scrivanie, nella scena sono \(count)")
                    }
                }
            }
        }
        clock.mark("scrivanie")
        // Il resoconto delle scrivanie lo scrivo dopo, quando ho tolto anche quelle in più.
        func reportSpaces() {
            guard !spacesWanted.isEmpty else { return }
            let before = spacesBefore
            do {
                let after = SpacesManager.layouts(for: displays)
                for saved in scene.displays {
                    guard let count = saved.spaceCount,
                          let live = displays.first(where: { $0.key == saved.key }),
                          let had = before[live.id]?.count, let have = after[live.id]?.count else { continue }
                    let label = Engine.label(live.name, builtin: live.isBuiltin)
                    if have == count, had != count {
                        let diff = abs(have - had)
                        let what = have > had
                            ? (diff == 1 ? "aggiunta 1 scrivania" : "aggiunte \(diff) scrivanie")
                            : (diff == 1 ? "tolta 1 scrivania" : "tolte \(diff) scrivanie")
                        notes.append(.init(text: "\(label): \(what), ora sono \(have) come nella scena"))
                    } else if have != count, !thorough {
                        continue
                    } else if have > count, let kept = SpacesManager.keptForUnknownWindows[live.id], kept > 0 {
                        notes.append(.init(text: "\(label): \(kept == 1 ? "ho lasciato 1 scrivania in più" : "ho lasciato \(kept) scrivanie in più"): ci sono finestre che non ho riconosciuto e macOS le avrebbe ammucchiate sulla prima scrivania.", tone: .info))
                    } else if have != count, SpacesManager.missionControlUnreadable {
                        notes.append(.init(text: "\(label): nella scena le scrivanie sono \(count), adesso sono \(have). Su questa versione di macOS non riesco ancora ad aggiungerle o toglierle.", tone: .info))
                    } else if have != count {
                        notes.append(.init(text: "\(label): nella scena le scrivanie sono \(count), adesso sono \(have). Non sono riuscito a sistemarle.", warning: true))
                    }
                }
            }
        }

        // 3. App chiuse da aprire e app nascoste da mostrare
        let wantedApps = Set(scene.windows.map(\.bundleID))
        let running = WindowManager.regularApps()
        for app in running where app.isHidden {
            if let bundleID = app.bundleIdentifier, wantedApps.contains(bundleID) { _ = app.unhide() }
        }
        let runningIDs = Set(running.compactMap(\.bundleIdentifier))
        var launched = 0
        var launchedNames: [String] = []
        var launchedIDs = Set<String>()
        for app in scene.apps where !runningIDs.contains(app.bundleID) {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleID) else {
                Log.write("App non trovata: \(app.name)")
                notes.append(.init(text: "\(app.name) non è installata su questo Mac.", tone: .info))
                continue
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            do {
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                launched += 1
                launchedNames.append(app.name)
                launchedIDs.insert(app.bundleID)
            } catch {
                Log.write("Non riesco ad aprire \(app.name): \(error.localizedDescription)")
            }
        }
        if launched > 0 {
            // Non aspetto: le loro finestre le prendo più avanti, appena compaiono.
            notes.append(.init(text: "Ho aperto " + Engine.shortList(launchedNames)))
        }
        clock.mark("app")

        if monitorsMoved() { stopForMonitors(); return }

        // 4. Dove sono adesso le finestre (senza cambiare scrivania)
        let usesChrome = scene.windows.contains { $0.bundleID == BrowserBridge.chromeID }
        let profiles = usesChrome ? BrowserBridge.chromeProfiles() : []
        var knownProfiles: [CGWindowID: String] = [:]
        for window in scene.windows {
            if let id = window.windowID, let profile = window.chromeProfile { knownProfiles[id] = profile }
        }
        // Subito dopo Mission Control le finestre per qualche istante non risultano disegnate:
        // aspetto un attimo e in questo giro non dichiaro fantasma nessuna finestra nuova.
        if spacesJustChanged { await Input.pause(0.8) }
        var tracked = inventory(displays: displays, profiles: profiles, knownProfiles: knownProfiles,
                                strict: thorough, detectGhosts: !spacesJustChanged)
        if usesChrome { Engine.attachChromeTabs(&tracked, profiles: profiles) }
        Log.write("Finestre trovate: \(tracked.count). " + Engine.describe(tracked))
        // Le finestre fantasma salvate in una scena (chiuse ma tenute in memoria dall'app) non si cercano più.
        let ghostIDs = Set(ghostWindows.keys)
        let ghostsInScene = scene.windows.filter { $0.windowID.map { ghostIDs.contains($0) } ?? false }
        if !ghostsInScene.isEmpty {
            scene.windows.removeAll { $0.windowID.map { ghostIDs.contains($0) } ?? false }
            Log.write("Nella scena ci sono finestre fantasma, le salto: " + ghostsInScene.map(\.appName).joined(separator: ", "))
        }
        clock.mark("inventario")

        // 5. Abbinamento tra finestre salvate e finestre aperte
        let first = match(scene.windows, with: tracked)
        var assignments = first.assignments
        Log.write("Abbinate \(assignments.count) finestre su \(scene.windows.count). Da riaprire: "
                  + first.unmatched.map { "\($0.appName) \"\($0.title)\"" }.joined(separator: ", "))

        // 6a. App appena aperte: aspetto le loro finestre (al massimo 2 secondi) e non riapro niente al posto loro.
        var unmatched = first.unmatched
        var known = Set(tracked.compactMap(\.windowID))
        if !launchedIDs.isEmpty, unmatched.contains(where: { launchedIDs.contains($0.bundleID) }) {
            for _ in 0..<8 {
                await Input.pause(0.25)
                var fresh = inventory(displays: displays, profiles: profiles, excluding: known)
                guard !fresh.isEmpty else { continue }
                if usesChrome { Engine.attachChromeTabs(&fresh, profiles: profiles) }
                let found = match(unmatched, with: fresh, strict: false)
                var more = found.assignments
                for index in more.indices { more[index].needsFrame = true }
                known.formUnion(more.compactMap(\.tracked.windowID))
                assignments += more
                unmatched = found.unmatched
                if !unmatched.contains(where: { launchedIDs.contains($0.bundleID) }) { break }
            }
        }

        // 6a-bis. Finestre della scena ancora aperte che l'inventario non vede: di solito ridotte nel Dock
        //         mentre i monitor cambiavano. Le riprendo per numero invece di riaprirle: niente doppioni.
        var recoveredFromDock: [String] = []
        if !unmatched.isEmpty {
            var alive: [CGWindowID: pid_t] = [:]
            for system in WindowManager.systemWindows() where alive[system.id] == nil { alive[system.id] = system.pid }
            var recovered: [SavedWindow] = []
            var rest: [SavedWindow] = []
            for saved in unmatched {
                guard let id = saved.windowID, let pid = alive[id], ghostWindows[id] == nil,
                      NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == saved.bundleID,
                      let element = elementsOnAllDesktops(pid: pid)[id] else {
                    rest.append(saved)
                    continue
                }
                if WindowManager.boolAttribute(element, kAXMinimizedAttribute) == true {
                    WindowManager.setMinimized(element, false)
                    recoveredFromDock.append(windowName(saved, profiles: profiles))
                }
                recovered.append(saved)
            }
            if !recovered.isEmpty {
                await Input.pause(0.5)
                var fresh = inventory(displays: displays, profiles: profiles, excluding: known)
                if usesChrome { Engine.attachChromeTabs(&fresh, profiles: profiles) }
                let found = match(recovered, with: fresh, strict: false)
                var more = found.assignments
                for index in more.indices { more[index].needsFrame = true }
                known.formUnion(more.compactMap(\.tracked.windowID))
                assignments += more
                Log.write("Finestre della scena ritrovate senza riaprirle: " + more.map { "\($0.saved.appName) \"\($0.saved.title)\"" }.joined(separator: ", "))
                rest += found.unmatched
            }
            unmatched = rest
        }

        // 6b. Finestre da riaprire: cartelle, documenti, finestre del browser con le schede.
        //     Mai un doppione: se le schede di una finestra di Chrome sono già aperte in un'altra finestra
        //     dello stesso profilo (anche su un'altra scrivania o nel Dock), non la riapro.
        let sessions = usesChrome ? ChromeSession.windows(profiles: profiles) : []
        var reopened: [SavedWindow] = []
        var alreadyOpen: [String] = []
        let chromeBlocked = usesChrome && BrowserBridge.chromeDataBlocked()
        for saved in unmatched {
            if launchedIDs.contains(saved.bundleID) { continue }
            if saved.bundleID == BrowserBridge.chromeID, chromeBlocked {
                // Senza poter vedere le schede aperte non so se questa finestra c'è già: riaprirla farebbe un doppione.
                Log.write("Non riapro \"\(saved.title)\": macOS non mi lascia vedere le schede di Chrome, rischierei un doppione")
                continue
            }
            if saved.bundleID == BrowserBridge.chromeID, let twin = Engine.chromeTwin(of: saved, in: sessions) {
                Log.write("Non riapro \"\(saved.title)\": le sue schede sono già aperte in un'altra finestra di Chrome (\(twin.tabs.count) schede, profilo \(twin.profile))")
                alreadyOpen.append(windowName(saved, profiles: profiles))
                continue
            }
            if reopen(saved) { reopened.append(saved) }
        }
        if !alreadyOpen.isEmpty {
            notes.append(.init(text: "Non ho duplicato " + Engine.shortList(alreadyOpen) + ": le sue schede sono già aperte in un'altra finestra.", tone: .info))
        }
        if !reopened.isEmpty {
            var remaining = reopened
            var placed: [String] = []
            for _ in 0..<10 {
                await Input.pause(0.25)
                let fresh = inventory(displays: displays, profiles: profiles, excluding: known)
                guard !fresh.isEmpty else { continue }
                let found = match(remaining, with: fresh, strict: false)
                var more = found.assignments
                for index in more.indices { more[index].needsFrame = true }
                known.formUnion(more.compactMap(\.tracked.windowID))
                placed += more.map { self.windowName($0.saved, profiles: profiles) }
                assignments += more
                remaining = found.unmatched
                if remaining.isEmpty { break }
            }
            if !placed.isEmpty {
                notes.append(.init(text: "Ho riaperto " + Engine.shortList(placed)))
            }
        }
        clock.mark("finestre riaperte")

        // 7. Finestre ridotte nel Dock: tornano tutte su (anche se al salvataggio erano nel Dock).
        //    Finestre a tutto schermo che nella scena non lo erano: tornano normali.
        var stateChanged = false
        var restoredFromDock: [String] = recoveredFromDock
        for index in assignments.indices {
            if assignments[index].tracked.live == nil, let id = assignments[index].tracked.windowID {
                assignments[index].tracked.live = WindowManager.resolve(windowID: id, pid: assignments[index].tracked.pid)
            }
            let assignment = assignments[index]
            guard let live = assignment.tracked.live else { continue }
            if assignment.tracked.isMinimized || live.isMinimized {
                WindowManager.setMinimized(live.element, false)
                assignments[index].needsFrame = true
                stateChanged = true
                restoredFromDock.append(windowName(assignment.saved, profiles: profiles))
            }
            if assignment.tracked.isFullScreen, assignment.saved.fullScreen != true {
                WindowManager.setFullScreen(live.element, false)
                assignments[index].needsFrame = true
                stateChanged = true
            }
        }
        if stateChanged {
            await Input.pause(0.5)
            refresh(&assignments, displays: displays)
        }
        if !restoredFromDock.isEmpty {
            notes.append(.init(text: "Ho riportato su dal Dock " + Engine.shortList(restoredFromDock)))
        }

        clock.mark("dal Dock")

        if monitorsMoved() { stopForMonitors(); return }

        // 8. Monitor e scrivania giusti. Nel richiamo veloce solo gli spostamenti istantanei.
        await relocate(&assignments, scene: scene, displays: displays, thorough: thorough)
        if monitorsMoved() { stopForMonitors(); return }
        if thorough, !spacesWanted.isEmpty {
            // Ora che le finestre della scena sono al loro posto tolgo le scrivanie in più, anche con finestre:
            // quelle finestre non sono della scena e macOS le sposta su un'altra scrivania.
            // Non quelle con finestre di un'app della scena che ha finestre non riconosciute: potrebbero essere
            // proprio quelle, e macOS le ammucchierebbe tutte sulla prima scrivania del monitor.
            let placedKeys = Set(assignments.map { Engine.windowKey($0.saved) })
            let unplacedApps = Set(scene.windows.filter { !placedKeys.contains(Engine.windowKey($0)) }.map(\.bundleID))
            let protectedApps = Set(WindowManager.regularApps()
                .filter { app in app.bundleIdentifier.map { unplacedApps.contains($0) } ?? false }
                .map(\.processIdentifier))
            _ = await SpacesManager.adjustSpaces(wanted: spacesWanted, displays: displays, allowRemove: true,
                                                 removeOccupied: true, ignoring: Set(ghostWindows.keys),
                                                 protecting: protectedApps)
            refresh(&assignments, displays: displays)
        }
        reportSpaces()
        clock.mark("monitor e scrivanie")
        let misplaced = assignments.filter { $0.saved.desktop != nil && $0.saved.desktop != $0.tracked.desktop }
        if !misplaced.isEmpty {
            Log.write("Finestre rimaste sulla scrivania sbagliata: " + misplaced.map {
                "\($0.saved.appName) (voluta \($0.saved.desktop ?? 0), attuale \($0.tracked.desktop ?? 0))"
            }.joined(separator: ", "))
        }

        if monitorsMoved() { stopForMonitors(); return }

        // 9. Posizione e dimensione
        await placeFrames(&assignments, scene: scene, displays: displays, thorough: thorough)
        clock.mark("posizioni")

        // 9b. Schede di Chrome che mancano nelle finestre già aperte: le apro in quella finestra.
        //     Una scheda già aperta in un'altra finestra dello stesso profilo non la riapro:
        //     per siti come WhatsApp Web una seconda copia stacca la prima.
        var openPages: [String: Set<String>] = [:]
        var openHosts: [String: Set<String>] = [:]
        for window in tracked where window.bundleID == BrowserBridge.chromeID {
            let profile = window.chromeProfile ?? "?"
            for address in window.tabs ?? [] {
                openPages[profile, default: []].insert(Engine.pageKey(address))
                if let host = BrowserBridge.host(of: address) { openHosts[profile, default: []].insert(host.lowercased()) }
            }
        }
        var tabsReopened: [String] = []
        // Se macOS blocca i dati di Chrome non so di che profilo è la finestra in primo piano:
        // Chrome potrebbe aprire le schede in una finestra nuova. Meglio non riaprirle.
        for index in assignments.indices where assignments[index].saved.bundleID == BrowserBridge.chromeID && !chromeBlocked {
            let saved = assignments[index].saved
            guard let openTabs = assignments[index].tracked.tabs else { continue }
            let profile = saved.chromeProfile ?? assignments[index].tracked.chromeProfile ?? "?"
            let present = Set(openTabs.map(Engine.pageKey)).union(openPages[profile] ?? [])
            var seen = Set<String>()
            let missingTabs = (saved.tabs ?? []).filter { address in
                let key = Engine.pageKey(address)
                if let host = BrowserBridge.host(of: address)?.lowercased(), Engine.singleSessionHosts.contains(host),
                   openHosts[profile]?.contains(host) == true {
                    return false
                }
                return !BrowserBridge.isMeeting(address) && !present.contains(key) && seen.insert(key).inserted
            }
            guard !missingTabs.isEmpty else { continue }
            // Nel richiamo veloce solo le finestre in vista: niente cambi di scrivania.
            let reachable: LiveWindow?
            if thorough {
                reachable = await liveWindow(for: &assignments[index].tracked, displays: displays)
            } else {
                reachable = isOnVisibleDesktop(assignments[index].tracked, displays: displays) ? assignments[index].tracked.live : nil
            }
            guard let live = reachable else { continue }
            WindowManager.raise(live)
            await Input.pause(0.25)
            guard BrowserBridge.focusedChromeWindow(pid: live.pid)?.id == live.windowID else {
                Log.write("Schede mancanti in \"\(saved.title)\": la finestra non è andata in primo piano")
                continue
            }
            // Chrome apre le schede nell'ultima finestra usata di quel profilo: se quella in primo piano
            // è di un altro profilo, aprirebbe una finestra nuova. In quel caso lascio stare.
            if profiles.count > 1, profile != "?",
               let front = BrowserBridge.frontChromeProfile(pid: live.pid, profiles: profiles), front != profile {
                Log.write("Schede mancanti in \"\(saved.title)\": la finestra in primo piano è del profilo \(front), non \(profile)")
                continue
            }
            BrowserBridge.openChromeTabs(profile: saved.chromeProfile ?? assignments[index].tracked.chromeProfile, urls: missingTabs)
            await Input.pause(0.3)
            // Nel registro solo i siti: gli indirizzi completi possono contenere codici di accesso.
            Log.write("Schede riaperte in \"\(saved.title)\": \(missingTabs.count) di " + Set(missingTabs.compactMap { BrowserBridge.host(of: $0) }).sorted().joined(separator: ", "))
            tabsReopened.append("\(windowName(saved, profiles: profiles)) (\(missingTabs.count))")
        }
        if !tabsReopened.isEmpty {
            notes.append(.init(text: "Ho riaperto le schede che mancavano in " + Engine.shortList(tabsReopened)))
        }
        clock.mark("schede")

        // 10. Pagina giusta di Impostazioni di Sistema
        for assignment in assignments where assignment.saved.bundleID == Engine.settingsID {
            let title = assignment.saved.title
            if !title.isEmpty, assignment.tracked.title != title, let live = assignment.tracked.live {
                WindowManager.selectSidebarItem(titled: title, in: live.element)
            }
        }

        // 11. Finestre che nella scena erano a tutto schermo (quelle nel Dock restano su)
        for assignment in assignments {
            guard let live = assignment.tracked.live else { continue }
            if assignment.saved.fullScreen == true, !assignment.tracked.isFullScreen {
                WindowManager.setFullScreen(live.element, true)
            }
        }

        // 11b. Finestre che non fanno parte della scena, sulle scrivanie dove la scena ha finestre:
        //      le riduco nel Dock, così su ogni scrivania restano su solo quelle della scena.
        if minimizeOthers {
            let reduced = minimizeOutsiders(assignments, scene: scene, displays: displays)
            if !reduced.isEmpty {
                notes.append(.init(text: "Ho ridotto nel Dock le finestre fuori dalla scena: " + Engine.countedList(reduced)))
            }
        }

        clock.mark("fuori scena")

        // 12. Zoom di Chrome, sito per sito
        let chromeZoom = await applyChromeZoom(scene, assignments: assignments, displays: displays, profiles: profiles)
        if usesChrome {
            if BrowserBridge.chromeDataBlocked() {
                notes.append(.init(text: "macOS non lascia più a Ormeggio leggere schede e zoom di Chrome: non riapro finestre di Chrome e non tocco lo zoom. Per riaverli: Impostazioni di Sistema, Privacy e sicurezza, Accesso completo al disco, accendi Ormeggio.", tone: .info))
            } else if scene.chromeZoom == nil {
                notes.append(.init(text: "Questa scena non contiene lo zoom di Chrome, quindi non l'ho toccato.", tone: .info))
            } else if !chromeZoom.applied.isEmpty {
                notes.append(.init(text: "Zoom di Chrome rimesso: " + Engine.shortList(chromeZoom.applied)))
            } else if chromeZoom.failed.isEmpty {
                notes.append(.init(text: "Zoom di Chrome già come nella scena"))
            }
            if !chromeZoom.failed.isEmpty {
                notes.append(.init(text: "Zoom di Chrome non rimesso su " + Engine.shortList(chromeZoom.failed) + ".", warning: true))
            }
            if !chromeZoom.notVisible.isEmpty {
                notes.append(.init(text: "Zoom di Chrome da rimettere su " + Engine.shortList(chromeZoom.notVisible) + ": nessuna scheda di quel sito è in vista. Lo sistemo al prossimo richiamo.", tone: .info))
            }
        }

        // 13. Zoom delle altre app, come scelto nella scena
        var appZoomDone: [String] = []
        for (bundleID, steps) in scene.appZoom ?? [:] {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { continue }
            if let live = assignments.first(where: { $0.saved.bundleID == bundleID })?.tracked.live {
                WindowManager.raise(live)
                await Input.pause(0.2)
            }
            let done = await ZoomManager.setZoom(pid: app.processIdentifier, steps: steps, appName: app.localizedName ?? bundleID)
            Log.write("Zoom di \(app.localizedName ?? bundleID): \(steps >= 0 ? "+" : "")\(steps) \(done ? "applicato" : "NON applicato")")
            if done {
                appZoomDone.append(app.localizedName ?? bundleID)
            } else {
                notes.append(.init(text: "Zoom di \(app.localizedName ?? bundleID) non rimesso: non trovo i comandi di zoom nel suo menu.", warning: true))
            }
        }
        if !appZoomDone.isEmpty {
            notes.append(.init(text: "Zoom rimesso in " + Engine.shortList(appZoomDone)))
        }

        clock.mark("zoom")

        // 14. Scrivanie visibili come al salvataggio (solo nel richiamo completo)
        if thorough, manageSpaces {
            for saved in scene.displays {
                guard let desktop = saved.currentDesktop, let live = displays.first(where: { $0.key == saved.key }) else { continue }
                await SpacesManager.switchDesktop(on: live, to: desktop - 1, displays: displays)
            }
        }
        Input.moveMouse(to: mouse)
        clock.mark("fine")
        remoteCache = [:]

        activeSceneID = scene.id
        lastFingerprint = DisplayManager.fingerprint(DisplayManager.activeDisplays())
        isBusy = false
        refreshState()
        Log.write("Scena \"\(scene.name)\" richiamata: \(assignments.count) finestre sistemate, \(launched) app aperte, \(reopened.count) finestre riaperte")

        // Riepilogo a schermo in parole semplici: cosa è a posto, cosa non è riuscito, cosa sapere.
        var lines: [ActivityReport.Line] = []
        let total = scene.windows.count
        let placedKeys = Set(assignments.map { Engine.windowKey($0.saved) })
        let reopenedKeys = Set(reopened.map { Engine.windowKey($0) })
        let missing = scene.windows.filter { !placedKeys.contains(Engine.windowKey($0)) }
        // Finestre riaperte ma non sistemate: questo è un problema.
        let notPlaced = missing.filter { reopenedKeys.contains(Engine.windowKey($0)) }
        // Finestre che non so o non devo riaprire. Se della stessa app ci sono finestre aperte che non ho abbinato,
        // probabilmente non è chiusa: non l'ho riconosciuta ed è rimasta dov'era. Va detto, non è normale.
        let notReopened = missing.filter { !reopenedKeys.contains(Engine.windowKey($0)) }
        let assignedIDs = Set(assignments.compactMap(\.tracked.windowID))
        let appsWithOthers = Set(tracked.filter { window in window.windowID.map { !assignedIDs.contains($0) } ?? true }.map(\.bundleID))
        let unrecognized = notReopened.filter { appsWithOthers.contains($0.bundleID) }
        // Finestre chiuse dopo il salvataggio: è normale.
        let closed = notReopened.filter { !appsWithOthers.contains($0.bundleID) }

        let wrongDesktop = assignments.filter { $0.saved.desktop != nil && $0.saved.desktop != $0.tracked.desktop }
        // Nel richiamo veloce le finestre sulla scrivania sbagliata non sono un errore: le sposta il richiamo completo.
        let toMove = thorough ? [] : wrongDesktop
        let inPlace = assignments.count - wrongDesktop.count
        if missing.isEmpty && wrongDesktop.isEmpty {
            lines.append(.init(text: "Tutte le \(total) finestre della scena sono al loro posto."))
        } else if assignments.isEmpty, unrecognized.isEmpty {
            lines.append(.init(text: "Nessuna finestra della scena è aperta in questo momento.", tone: .info))
        } else if inPlace > 0 {
            lines.append(.init(text: "\(inPlace) finestre su \(total) sono al loro posto."))
        }
        if !closed.isEmpty {
            let names = Engine.countedList(closed.map { self.windowName($0, profiles: profiles) })
            lines.append(.init(
                text: "\(closed.count == 1 ? "Una finestra della scena l'hai chiusa" : "\(closed.count) finestre della scena le hai chiuse") dopo il salvataggio e non la riapro: \(names).",
                tone: .info))
        }
        if !unrecognized.isEmpty {
            let names = Engine.countedList(unrecognized.map { self.windowName($0, profiles: profiles) })
            notes.append(.init(text: "Tra le finestre aperte non ho riconosciuto \(names): le ho lasciate dove sono.", warning: true))
        }
        if !notPlaced.isEmpty {
            notes.append(.init(text: "Ho riaperto " + Engine.countedList(notPlaced.map { self.windowName($0, profiles: profiles) }) + ", ma non sono riuscito a rimetterle al loro posto.", warning: true))
        }
        if thorough {
            for assignment in wrongDesktop.prefix(3) {
                notes.append(.init(text: "\(windowName(assignment.saved, profiles: profiles)): non sono riuscito a portarla sulla scrivania \(assignment.saved.desktop ?? 0).", warning: true))
            }
        } else {
            for line in spacesToFix {
                notes.append(.init(text: line + ".", tone: .info))
            }
            if !toMove.isEmpty {
                let names = Engine.countedList(toMove.map { self.windowName($0.saved, profiles: profiles) })
                notes.append(.init(text: (toMove.count == 1 ? "Una finestra è" : "\(toMove.count) finestre sono") + " su un'altra scrivania: \(names).", tone: .info))
            }
        }
        lines += notes.filter { $0.tone == .done } + notes.filter { $0.tone == .warning } + notes.filter { $0.tone == .info }

        // La scena è vecchia (finestre chiuse, zoom di Chrome mancante): propongo di aggiornarla con un clic.
        // Finestre di Chrome salvate senza schede (quando macOS le nascondeva): le riconosco solo dal numero
        // della finestra, ma da allora le schede possono essere passate da una finestra all'altra.
        let chromeBlind = assignments.contains { $0.saved.bundleID == BrowserBridge.chromeID && ($0.saved.tabs ?? []).isEmpty }
        let stale = !closed.isEmpty || (usesChrome && scene.chromeZoom == nil) || chromeBlind
        if chromeBlind {
            lines.append(.init(text: "Questa scena non sa cosa c'è nelle finestre di Chrome: è stata salvata quando macOS lo nascondeva. Se non sono al posto giusto, sistemale e aggiorna la scena: da lì in poi le riconosco da quello che mostrano.", tone: .info))
        } else if stale {
            lines.append(.init(text: "Se adesso il Mac è come lo vuoi, aggiorna la scena: Ormeggio dimentica le finestre chiuse e salva lo zoom di Chrome.", tone: .info))
        }
        let hasWarnings = lines.contains(where: \.warning)
        let sceneName = scene.name
        let sceneAuto = scene.autoApply
        var updateScene: (@MainActor () -> Void)?
        if stale {
            updateScene = { [weak self] in
                guard let self else { return }
                Task { @MainActor in await self.saveScene(name: sceneName, autoApply: sceneAuto) }
            }
        }
        // Scrivanie da sistemare: lo propongo con un pulsante, perché costa qualche secondo.
        let desktopWork = !toMove.isEmpty || !spacesToFix.isEmpty
        var actionTitle: String? = stale ? "Aggiorna “\(sceneName)” con il Mac com'è adesso" : nil
        var action = updateScene
        if desktopWork {
            let estimate = max(2, toMove.count + (spacesToFix.isEmpty ? 0 : 3))
            actionTitle = "Sposta ogni finestra sulla sua scrivania (circa \(estimate) secondi)"
            let sceneID = scene.id
            action = { [weak self] in
                guard let self, let fresh = self.store.scene(id: sceneID) else { return }
                Task { @MainActor in await self.apply(fresh, thorough: true) }
            }
        }
        let title: String
        if hasWarnings {
            title = "“\(sceneName)”: qualcosa non è tornato"
        } else if desktopWork {
            title = "“\(sceneName)”: qualche finestra è su un'altra scrivania"
        } else {
            title = "“\(sceneName)” è al suo posto"
        }
        Log.write("Richiamo finito in \(StepClock.seconds(clock.total))")
        onActivity?(ActivityReport(
            kind: hasWarnings ? .warning : .success,
            title: title,
            subtitle: "Fatto in \(StepClock.seconds(clock.total))",
            lines: lines,
            actionTitle: actionTitle,
            action: action
        ))
    }

    /// Elenco con i doppioni contati: "Finder (2), Chrome “Meet”".
    static func countedList(_ items: [String]) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for item in items {
            if counts[item] == nil { order.append(item) }
            counts[item, default: 0] += 1
        }
        let parts = order.map { counts[$0, default: 1] > 1 ? "\($0) (\(counts[$0, default: 1]))" : $0 }
        let shown = parts.prefix(4).joined(separator: ", ")
        return parts.count > 4 ? "\(shown) e altre \(parts.count - 4)" : shown
    }

    /// Nome leggibile di una finestra salvata: app e titolo, senza il profilo di Chrome.
    private func windowName(_ window: SavedWindow, profiles: [ChromeProfile]) -> String {
        let app = window.bundleID == BrowserBridge.chromeID ? "Chrome" : window.appName
        var title = window.title
        if window.bundleID == FinderBridge.bundleID, let path = window.folderPath {
            title = FinderBridge.displayName(of: path)
        }
        title = BrowserBridge.readableTitle(title, profiles: profiles)
        return title.isEmpty || title == app ? app : "\(app) “\(title)”"
    }

    /// Chiave per riconoscere la stessa finestra salvata.
    private static func windowKey(_ window: SavedWindow) -> String {
        "\(window.bundleID)|\(window.index)|\(window.displayKey)|\(window.title)"
    }

    /// Elenco breve: i primi tre nomi, poi "e altri N".
    static func shortList(_ items: [String]) -> String {
        var unique: [String] = []
        for item in items where !unique.contains(item) { unique.append(item) }
        let shown = unique.prefix(3).joined(separator: ", ")
        return unique.count > 3 ? "\(shown) e altri \(unique.count - 3)" : shown
    }

    /// Siti che reggono una sola copia aperta: aprirne una seconda stacca la prima.
    static let singleSessionHosts: Set<String> = ["web.whatsapp.com", "web.telegram.org", "messages.google.com"]

    /// App di riunione: le loro finestre non le riduco mai nel Dock.
    static let meetingApps: Set<String> = [
        "us.zoom.xos", "com.microsoft.teams", "com.microsoft.teams2", "com.apple.FaceTime",
        "Cisco-Systems.Spark", "com.cisco.webexmeetingsapp", "com.webex.meetingmanager"
    ]

    /// Riduce nel Dock le finestre aperte che non fanno parte della scena, ma solo sulle scrivanie
    /// (monitor e numero di scrivania) dove la scena ha almeno una finestra. Le riunioni restano su.
    /// Restituisce i nomi delle app delle finestre ridotte.
    private func minimizeOutsiders(_ assignments: [Assignment], scene: SavedScene, displays: [LiveDisplay]) -> [String] {
        // Pagine delle finestre di Chrome della scena: una finestra con le stesse schede è della scena
        // anche se non sono riuscito ad abbinarla, e non la tocco.
        let savedChrome = scene.windows.filter { $0.bundleID == BrowserBridge.chromeID }
            .map { (profile: $0.chromeProfile, pages: Set(($0.tabs ?? []).map(Engine.pageKey))) }
            .filter { !$0.pages.isEmpty }
        var sceneDesktops = Set<String>()
        var sceneIDs = Set<CGWindowID>()
        for assignment in assignments {
            if let id = assignment.tracked.windowID { sceneIDs.insert(id) }
            if let desktop = assignment.saved.desktop { sceneDesktops.insert("\(assignment.saved.displayKey)#\(desktop)") }
            // Anche la scrivania dove la finestra è davvero: conta quando c'è ancora una scrivania vuota in mezzo.
            if let desktop = assignment.tracked.desktop { sceneDesktops.insert("\(assignment.tracked.displayKey)#\(desktop)") }
        }
        guard !sceneDesktops.isEmpty else { return [] }
        let profiles = BrowserBridge.chromeProfiles()
        var current = inventory(displays: displays, profiles: profiles)
        Engine.attachChromeTabs(&current, profiles: profiles)
        var reduced: [String] = []
        for window in current {
            guard let id = window.windowID, !sceneIDs.contains(id),
                  !window.isMinimized, !window.isFullScreen,
                  let desktop = window.desktop, sceneDesktops.contains("\(window.displayKey)#\(desktop)") else { continue }
            if Engine.meetingApps.contains(window.bundleID) || (window.tabs ?? []).contains(where: BrowserBridge.isMeeting) {
                Log.write("Fuori dalla scena ma lasciata su (riunione): \(window.appName) \"\(window.title)\"")
                continue
            }
            if window.bundleID == BrowserBridge.chromeID {
                // Senza le schede non so se è della scena: nel dubbio la lascio su.
                guard let tabs = window.tabs, !tabs.isEmpty else { continue }
                let open = Set(tabs.map(Engine.pageKey))
                let belongs = savedChrome.contains { saved in
                    (saved.profile == nil || window.chromeProfile == nil || saved.profile == window.chromeProfile)
                        && Double(saved.pages.intersection(open).count) / Double(saved.pages.count) >= 0.5
                }
                if belongs {
                    Log.write("Fuori dall'abbinamento ma con le schede della scena, la lascio su: \"\(window.title)\"")
                    continue
                }
            }
            var element = window.live?.element
            if element == nil {
                element = elementsOnAllDesktops(pid: window.pid)[id]
            }
            guard let element else {
                Log.write("Fuori dalla scena, non raggiungibile: \(window.appName) \"\(window.title)\"")
                continue
            }
            WindowManager.setMinimized(element, true)
            reduced.append(window.appName)
            Log.write("Ridotta nel Dock perché fuori dalla scena: \(window.appName) \"\(window.title)\" (\(window.displayKey), scrivania \(desktop))")
        }
        return reduced
    }

    /// Rimette lo zoom di Chrome dei siti della scena, dove è diverso da quello che Chrome ha salvato.
    /// Lo zoom di Chrome vale per sito e per profilo e si cambia sulla scheda mostrata: uso una finestra
    /// della scena già in vista che mostra quel sito. Non apro mai finestre nuove (una seconda copia
    /// di un'app web come WhatsApp stacca la prima) e non cambio scrivania: il sito che non è in vista
    /// lo sistemo a un richiamo successivo.
    private func applyChromeZoom(_ scene: SavedScene, assignments: [Assignment], displays: [LiveDisplay],
                                 profiles: [ChromeProfile]) async -> (applied: [String], failed: [String], notVisible: [String]) {
        var applied: [String] = []
        var failed: [String] = []
        var notVisible: [String] = []
        guard let wanted = scene.chromeZoom,
              let chrome = NSRunningApplication.runningApplications(withBundleIdentifier: BrowserBridge.chromeID).first else { return (applied, failed, notVisible) }
        // Senza poter leggere lo zoom attuale lo rimetterei a ogni richiamo, sito per sito: lo lascio com'è.
        if BrowserBridge.chromeDataBlocked() {
            Log.write("Zoom di Chrome: macOS non mi lascia leggerlo, lo lascio com'è")
            return (applied, failed, notVisible)
        }
        for (profile, hosts) in wanted.sorted(by: { $0.key < $1.key }) {
            let current = BrowserBridge.chromeZoomLevels(profile: profile)
            for (host, level) in hosts.sorted(by: { $0.key < $1.key }) {
                let now = current.hosts[host] ?? current.defaultLevel
                guard abs(now - level) > 0.01 else { continue }
                let candidate = assignments.first { assignment in
                    assignment.saved.bundleID == BrowserBridge.chromeID
                        && (assignment.tracked.chromeProfile ?? assignment.saved.chromeProfile) == profile
                        && assignment.tracked.activeTab.flatMap { BrowserBridge.host(of: $0)?.lowercased() } == host.lowercased()
                        && assignment.tracked.live != nil
                        && isOnVisibleDesktop(assignment.tracked, displays: displays)
                }
                guard let live = candidate?.tracked.live else {
                    // Nessuna scheda di quel sito in vista: apro un attimo una scheda del sito, ci metto lo zoom
                    // (in Chrome vale per tutto il sito, anche per le schede sulle altre scrivanie) e la chiudo.
                    let steps = BrowserBridge.chromeSteps(from: current.defaultLevel, to: level)
                    switch await zoomWithTemporaryTab(host: host, profile: profile, steps: steps, pid: chrome.processIdentifier,
                                                      assignments: assignments, displays: displays) {
                    case .done:
                        Log.write("Zoom di Chrome su \(host) (profilo \(profile)): da \(Engine.percent(now))% a \(Engine.percent(level))% applicato con una scheda provvisoria")
                        applied.append("\(host) al \(Engine.percent(level))%")
                    case .noWindow:
                        Log.write("Zoom di Chrome su \(host) (profilo \(profile)): nessuna finestra di quel profilo in vista, lo lascio")
                        notVisible.append(host)
                    case .failed:
                        failed.append(host)
                    }
                    continue
                }
                WindowManager.raise(live)
                await Input.pause(0.15)
                guard BrowserBridge.focusedChromeWindow(pid: chrome.processIdentifier)?.id == live.windowID else {
                    Log.write("Zoom di Chrome su \(host): la finestra non è andata in primo piano")
                    failed.append(host)
                    continue
                }
                let steps = BrowserBridge.chromeSteps(from: current.defaultLevel, to: level)
                let done = await ZoomManager.setZoom(pid: chrome.processIdentifier, steps: steps, appName: "Chrome")
                Log.write("Zoom di Chrome su \(host) (profilo \(profile)): da \(Engine.percent(now))% a \(Engine.percent(level))% \(done ? "applicato" : "NON applicato")")
                if done {
                    applied.append("\(host) al \(Engine.percent(level))%")
                } else {
                    failed.append(host)
                }
            }
        }
        return (applied, failed, notVisible)
    }

    private enum TemporaryZoom { case done, noWindow, failed }

    /// Mette lo zoom di un sito aprendo per un attimo una scheda di quel sito in una finestra di Chrome in vista,
    /// dello stesso profilo. Se non c'è, apre per un attimo una finestra nuova di quel profilo.
    /// Prima di toccare lo zoom controlla che la scheda sia davvero su quel sito; alla fine la chiude.
    private func zoomWithTemporaryTab(host: String, profile: String, steps: Int, pid: pid_t,
                                      assignments: [Assignment], displays: [LiveDisplay]) async -> TemporaryZoom {
        guard BrowserBridge.isPlainHost(host), !Engine.singleSessionHosts.contains(host.lowercased()) else { return .noWindow }
        let window = assignments.first { assignment in
            let tracked = assignment.tracked
            return assignment.saved.bundleID == BrowserBridge.chromeID
                && (tracked.chromeProfile ?? assignment.saved.chromeProfile) == profile
                && tracked.live != nil && !tracked.isMinimized && !tracked.isFullScreen
                && tracked.frame.width >= 600 && tracked.frame.height >= 400
                && !(tracked.activeTab.map { BrowserBridge.isMeeting($0) } ?? false)
                && isOnVisibleDesktop(tracked, displays: displays)
        }?.tracked.live

        var tab: (previous: Int, id: Int)?
        var temporaryWindow: CGWindowID?
        if let window {
            WindowManager.raise(window)
            await Input.pause(0.15)
            guard BrowserBridge.focusedChromeWindow(pid: pid)?.id == window.windowID else {
                Log.write("Zoom di Chrome su \(host): la finestra non è andata in primo piano")
                return .failed
            }
            tab = BrowserBridge.openTemporaryTab(host: host)
            guard tab != nil else { return .failed }
        } else {
            let before = BrowserBridge.focusedChromeWindow(pid: pid)?.id
            BrowserBridge.openChromeWindow(profile: profile, urls: [BrowserBridge.zoomAddress(host)])
            for _ in 0..<40 {
                await Input.pause(0.1)
                if let id = BrowserBridge.focusedChromeWindow(pid: pid)?.id, id != before {
                    temporaryWindow = id
                    break
                }
            }
            guard temporaryWindow != nil else { return .noWindow }
        }

        // Aspetto che la pagina sia caricata e controllo che sia rimasta su quel sito.
        var onSite = false
        for _ in 0..<50 {
            await Input.pause(0.1)
            guard let state = BrowserBridge.frontTabState(), !state.loading else { continue }
            onSite = BrowserBridge.host(of: state.address)?.lowercased() == host.lowercased()
            break
        }
        var done = false
        if onSite {
            done = await ZoomManager.setZoom(pid: pid, steps: steps, appName: "Chrome")
            await Input.pause(0.3)
        } else {
            Log.write("Zoom di Chrome su \(host): la scheda provvisoria non è rimasta su quel sito, non tocco lo zoom")
        }
        if let tab { BrowserBridge.closeTemporaryTab(id: tab.id, previous: tab.previous) }
        if let temporaryWindow { _ = BrowserBridge.closeWindow(id: temporaryWindow, pid: pid) }
        return done ? .done : .failed
    }

    /// Una finestra di Chrome già aperta (su qualsiasi scrivania o nel Dock) con le stesse schede di quella salvata:
    /// almeno metà delle sue pagine, nello stesso profilo. Se c'è, riaprire la finestra farebbe un doppione.
    static func chromeTwin(of saved: SavedWindow, in sessions: [ChromeSessionWindow]) -> ChromeSessionWindow? {
        let pages = Set((saved.tabs ?? []).filter { !BrowserBridge.isMeeting($0) }.map(pageKey))
        guard !pages.isEmpty else { return nil }
        var best: (window: ChromeSessionWindow, share: Double)?
        for window in sessions {
            if let profile = saved.chromeProfile, window.profile != profile { continue }
            let open = Set(window.tabs.map(pageKey))
            let share = Double(pages.intersection(open).count) / Double(pages.count)
            if share >= 0.5, share > (best?.share ?? 0) { best = (window, share) }
        }
        return best?.window
    }

    func setAppZoom(id: UUID, _ values: [String: Int]) {
        store.update(id: id) { $0.appZoom = values.isEmpty ? nil : values }
    }

    /// Aggiorna posizione, monitor e scrivania delle finestre già abbinate.
    private func refresh(_ assignments: inout [Assignment], displays: [LiveDisplay]) {
        let current = inventory(displays: displays, profiles: [])
        var byID: [CGWindowID: TrackedWindow] = [:]
        for window in current {
            if let id = window.windowID { byID[id] = window }
        }
        for index in assignments.indices {
            guard let id = assignments[index].tracked.windowID, var fresh = byID[id] else { continue }
            fresh.chromeProfile = assignments[index].tracked.chromeProfile
            assignments[index].tracked = fresh
        }
    }

    // MARK: Abbinamento

    /// Abbina per identificativo (stessa finestra ancora aperta), poi per titolo, poi nell'ordine.
    /// Abbina le finestre salvate a quelle aperte: prima per numero di finestra, poi le finestre di Chrome
    /// per profilo e schede, poi per titolo, infine in ordine. Con strict, una finestra che si può riaprire
    /// (cartella, documento, finestra del browser con le sue schede) non viene data a una finestra qualsiasi.
    func match(_ saved: [SavedWindow], with tracked: [TrackedWindow], strict: Bool = true) -> (assignments: [Assignment], unmatched: [SavedWindow]) {
        Engine.matchWindows(saved, with: tracked, strict: strict)
    }

    static func matchWindows(_ saved: [SavedWindow], with tracked: [TrackedWindow], strict: Bool = true) -> (assignments: [Assignment], unmatched: [SavedWindow]) {
        var available = tracked
        var assignments: [Assignment] = []

        var pending: [SavedWindow] = []
        for window in saved {
            if let id = window.windowID,
               let found = available.firstIndex(where: { $0.windowID == id && $0.bundleID == window.bundleID }),
               !Engine.contentLivesElsewhere(window, sameID: available[found], among: available) {
                assignments.append(Assignment(saved: window, tracked: available.remove(at: found)))
            } else {
                pending.append(window)
            }
        }

        // Chrome: stesso profilo e schede in comune, dalla coppia più simile. Se le schede non si leggono,
        // conta almeno la pagina in primo piano, che l'Accessibilità dice sempre.
        var pairs: [(saved: Int, tracked: Int, score: Double)] = []
        for (savedIndex, window) in pending.enumerated() where window.bundleID == BrowserBridge.chromeID {
            var savedTabs = window.tabs ?? []
            if savedTabs.isEmpty, let page = Engine.webAddress(window.documentURL) { savedTabs = [page] }
            guard !savedTabs.isEmpty else { continue }
            for (trackedIndex, candidate) in available.enumerated() where candidate.bundleID == BrowserBridge.chromeID {
                var known = candidate.tabs
                if known == nil, let page = Engine.webAddress(candidate.document) { known = [page] }
                guard let openTabs = known, Engine.sameProfile(window, candidate) else { continue }
                let score = Engine.tabSimilarity(savedTabs, openTabs)
                if score > 0 { pairs.append((saved: savedIndex, tracked: trackedIndex, score: score)) }
            }
        }
        var usedSaved = Set<Int>()
        var usedTracked = Set<Int>()
        for pair in pairs.sorted(by: { $0.score > $1.score }) where !usedSaved.contains(pair.saved) && !usedTracked.contains(pair.tracked) {
            usedSaved.insert(pair.saved)
            usedTracked.insert(pair.tracked)
            assignments.append(Assignment(saved: pending[pair.saved], tracked: available[pair.tracked]))
        }
        pending = pending.enumerated().filter { !usedSaved.contains($0.offset) }.map(\.element)
        available = available.enumerated().filter { !usedTracked.contains($0.offset) }.map(\.element)

        var stillPending: [SavedWindow] = []
        for window in pending {
            if !window.title.isEmpty,
               let found = available.firstIndex(where: {
                   $0.bundleID == window.bundleID && $0.title == window.title && Engine.sameProfile(window, $0)
               }) {
                assignments.append(Assignment(saved: window, tracked: available.remove(at: found)))
            } else {
                stillPending.append(window)
            }
        }

        var unmatched: [SavedWindow] = []
        for window in stillPending.sorted(by: { $0.index < $1.index }) {
            // Cartelle, documenti e finestre del browser si riaprono: non li assegno a una finestra qualsiasi.
            let reopenable = Engine.isReopenable(window)
            // Tra le finestre aperte della stessa app scelgo la più adatta, non la prima: una finestrella
            // su tutte le scrivanie (un pannello, una mini finestra) non prende il posto della finestra principale.
            let candidates = available.indices.filter { available[$0].bundleID == window.bundleID && Engine.sameProfile(window, available[$0]) }
            let cost = { (index: Int) -> Double in
                let candidate = available[index]
                return Engine.fallbackCost(savedFrame: window.frame.cgRect, savedDesktop: window.desktop, savedDisplay: window.displayKey,
                                           frame: candidate.frame, desktop: candidate.desktop, display: candidate.displayKey,
                                           minimized: candidate.isMinimized)
            }
            if !(strict && reopenable), let found = candidates.min(by: { cost($0) < cost($1) }) {
                assignments.append(Assignment(saved: window, tracked: available.remove(at: found)))
            } else {
                unmatched.append(window)
            }
        }
        return (assignments, unmatched)
    }

    /// Quanto una finestra aperta è adatta a prendere il posto di una salvata della stessa app, quando numero,
    /// schede e titolo non bastano a dirlo. Più basso è meglio. Le finestre su tutte le scrivanie (pannelli,
    /// mini finestre) vengono per ultime; poi conta quanto somiglia la misura, poi il monitor.
    static func fallbackCost(savedFrame: CGRect, savedDesktop: Int?, savedDisplay: String,
                             frame: CGRect, desktop: Int?, display: String, minimized: Bool) -> Double {
        var cost = abs(savedFrame.width - frame.width) + abs(savedFrame.height - frame.height)
        if savedDesktop != nil, desktop == nil, !minimized { cost += 10_000 }
        if display != savedDisplay { cost += 500 }
        return cost
    }

    /// Una finestra che Ormeggio sa riaprire da sola: una cartella, una finestra del browser con le sue schede,
    /// un documento salvato sul Mac. Queste non vanno date a una finestra qualsiasi della stessa app.
    /// Per il browser conta anche la pagina in primo piano, come prima.
    static func isReopenable(_ window: SavedWindow) -> Bool {
        if window.folderPath != nil { return true }
        if BrowserBridge.isBrowser(window.bundleID) {
            let tabs = (window.tabs ?? []).filter { !BrowserBridge.isMeeting($0) }
            return !tabs.isEmpty || window.documentURL != nil
        }
        return reopenableDocument(window.documentURL) != nil
    }

    /// Il file del documento, se è un vero documento sul Mac. Non lo è un indirizzo web (Slack e altre app
    /// dichiarano così la pagina che mostrano), né un file dentro un'app o nei suoi dati di lavoro.
    nonisolated static func reopenableDocument(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), url.isFileURL else { return nil }
        let path = url.path
        if path.contains(".app/") || path.contains("/Library/Application Support/") || path.contains("/Library/Caches/") { return nil }
        return FileManager.default.fileExists(atPath: path) ? url : nil
    }

    /// Una pagina riconosciuta per sito e percorso, senza parametri e senza #: così la posta in arrivo
    /// e un messaggio aperto nella stessa casella contano come la stessa scheda.
    static func pageKey(_ address: String) -> String {
        guard let url = URL(string: address), let host = url.host?.lowercased() else { return address }
        var path = url.path
        while path.hasSuffix("/") { path.removeLast() }
        return host + path
    }

    /// Quanto si somigliano due elenchi di schede: pagine in comune, poi siti in comune.
    /// Chrome: la finestra con lo stesso numero adesso mostra altro, e le schede salvate sono più simili
    /// a quelle di un'altra finestra aperta. Le schede si spostano da una finestra all'altra: conta quello
    /// che la finestra mostra, non il suo numero. Se le schede non si vedono, vale il numero come prima.
    static func contentLivesElsewhere(_ saved: SavedWindow, sameID: TrackedWindow, among open: [TrackedWindow]) -> Bool {
        guard saved.bundleID == BrowserBridge.chromeID,
              let savedTabs = saved.tabs, !savedTabs.isEmpty,
              let here = sameID.tabs, !here.isEmpty else { return false }
        let scoreHere = tabSimilarity(savedTabs, here)
        let best = open
            .filter { $0.bundleID == saved.bundleID && $0.windowID != sameID.windowID }
            .compactMap { candidate in candidate.tabs.map { tabSimilarity(savedTabs, $0) } }
            .max() ?? 0
        return best > scoreHere
    }

    static func tabSimilarity(_ lhs: [String], _ rhs: [String]) -> Double {
        let leftPages = Set(lhs.map(pageKey))
        let rightPages = Set(rhs.map(pageKey))
        let leftHosts = Set(lhs.compactMap { BrowserBridge.host(of: $0) })
        let rightHosts = Set(rhs.compactMap { BrowserBridge.host(of: $0) })
        let pages = Double(leftPages.intersection(rightPages).count) / Double(max(leftPages.union(rightPages).count, 1))
        let hosts = Double(leftHosts.intersection(rightHosts).count) / Double(max(leftHosts.union(rightHosts).count, 1))
        return pages + hosts / 2
    }

    /// Aggiunge alle finestre di Chrome aperte le loro schede e il loro profilo, dai file di sessione.
    static func attachChromeTabs(_ tracked: inout [TrackedWindow], profiles: [ChromeProfile]) {
        let chromeIndices = tracked.indices.filter { tracked[$0].bundleID == BrowserBridge.chromeID }
        guard !chromeIndices.isEmpty else { return }
        let found = ChromeSession.assign(
            chromeIndices.map { (title: tracked[$0].title, frame: tracked[$0].frame, profile: tracked[$0].chromeProfile) },
            sessions: ChromeSession.windows(profiles: profiles)
        )
        for (position, index) in chromeIndices.enumerated() {
            guard let session = found[position] else { continue }
            tracked[index].tabs = session.tabs
            tracked[index].activeTab = session.tabs.indices.contains(session.selectedIndex) ? session.tabs[session.selectedIndex] : session.tabs.first
            if tracked[index].chromeProfile == nil { tracked[index].chromeProfile = session.profile }
        }

        // Finestre rimaste senza schede (da macOS 27 i file di Chrome possono essere bloccati):
        // le chiedo a Chrome con AppleScript, se la persona ha già dato il permesso Automazione.
        let missing = chromeIndices.filter { tracked[$0].tabs == nil }
        guard !missing.isEmpty,
              BrowserBridge.automationCode(bundleID: BrowserBridge.chromeID, ask: false) == 0 else { return }
        let infos = BrowserBridge.windows(bundleID: BrowserBridge.chromeID)
        let pairs = pairScriptWindows(missing.map { (title: tracked[$0].title, frame: tracked[$0].frame, document: tracked[$0].document) },
                                      with: infos)
        var paired = 0
        for (position, index) in missing.enumerated() {
            guard let found = pairs[position], !infos[found].urls.isEmpty else { continue }
            tracked[index].tabs = infos[found].urls
            tracked[index].activeTab = infos[found].activeURL ?? infos[found].urls.first
            paired += 1
        }
        Log.write("Schede di Chrome chieste a Chrome: \(infos.count) finestre lette, \(paired) di \(missing.count) riconosciute")
    }

    /// Abbina le finestre di Chrome viste dall'Accessibilità a quelle lette con AppleScript.
    /// Prima per indirizzo della scheda in primo piano, poi per titolo, infine per posizione,
    /// ma solo se non c'è un'altra finestra altrettanto vicina. Ogni finestra al massimo una volta.
    nonisolated static func pairScriptWindows(_ windows: [(title: String, frame: CGRect, document: String?)],
                                              with infos: [BrowserWindowInfo]) -> [Int?] {
        func gap(_ frame: CGRect, _ info: BrowserWindowInfo) -> CGFloat {
            abs(info.frame.minX - frame.minX) + abs(info.frame.minY - frame.minY)
                + abs(info.frame.width - frame.width) + abs(info.frame.height - frame.height)
        }
        var result = [Int?](repeating: nil, count: windows.count)
        var usedInfos = Set<Int>()

        func assign(_ candidates: [(window: Int, info: Int, cost: CGFloat)]) {
            for pair in candidates.sorted(by: { $0.cost < $1.cost }) where result[pair.window] == nil && !usedInfos.contains(pair.info) {
                result[pair.window] = pair.info
                usedInfos.insert(pair.info)
            }
        }

        // 1. Stessa pagina in primo piano.
        var byPage: [(window: Int, info: Int, cost: CGFloat)] = []
        for (windowIndex, window) in windows.enumerated() {
            guard let document = webAddress(window.document) else { continue }
            for (infoIndex, info) in infos.enumerated() where info.activeURL == document {
                byPage.append((windowIndex, infoIndex, gap(window.frame, info)))
            }
        }
        assign(byPage)

        // 2. Stesso titolo: macOS aggiunge in fondo "- Google Chrome - Profilo", AppleScript no.
        var byTitle: [(window: Int, info: Int, cost: CGFloat)] = []
        for (windowIndex, window) in windows.enumerated() where result[windowIndex] == nil && !window.title.isEmpty {
            for (infoIndex, info) in infos.enumerated() where !usedInfos.contains(infoIndex) && !info.title.isEmpty {
                if window.title == info.title || window.title.hasPrefix(info.title + " - ") {
                    byTitle.append((windowIndex, infoIndex, gap(window.frame, info)))
                }
            }
        }
        assign(byTitle)

        // 3. Solo la posizione: vale se una sola finestra letta è così vicina.
        for (windowIndex, window) in windows.enumerated() where result[windowIndex] == nil {
            let close = infos.indices.filter { !usedInfos.contains($0) && gap(window.frame, infos[$0]) < 80 }
            guard close.count == 1, let only = close.first else { continue }
            let rivals = windows.indices.filter { $0 != windowIndex && result[$0] == nil && gap(windows[$0].frame, infos[only]) < 80 }
            guard rivals.isEmpty else { continue }
            result[windowIndex] = only
            usedInfos.insert(only)
        }
        return result
    }

    /// L'indirizzo se è una pagina web (http o https), altrimenti nil.
    nonisolated static func webAddress(_ address: String?) -> String? {
        guard let address, let scheme = URL(string: address)?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return address
    }

    private static func sameProfile(_ saved: SavedWindow, _ tracked: TrackedWindow) -> Bool {
        guard let wanted = saved.chromeProfile, let found = tracked.chromeProfile else { return true }
        return wanted == found
    }

    /// Riapre una finestra che manca. Restituisce true se ha aperto qualcosa.
    private func reopen(_ saved: SavedWindow) -> Bool {
        if let path = saved.folderPath {
            // Un disco che non c'è più (per esempio il DMG di un'installazione): non c'è niente da riaprire.
            if FinderBridge.isTemporaryVolume(path) {
                Log.write("Non riapro \"\(saved.title)\": il disco non è più collegato")
                return false
            }
            FinderBridge.open(folder: path)
            return true
        }
        if BrowserBridge.isBrowser(saved.bundleID) {
            // Senza schede note aprirei una finestra vuota; le riunioni finite non le riapro.
            let tabs = (saved.tabs ?? []).filter { !BrowserBridge.isMeeting($0) }
            guard !tabs.isEmpty else { return false }
            if saved.bundleID == BrowserBridge.chromeID {
                BrowserBridge.openChromeWindow(profile: saved.chromeProfile, urls: tabs)
            } else {
                BrowserBridge.openSafariWindow(urls: tabs)
            }
            return true
        }
        if let url = Engine.reopenableDocument(saved.documentURL),
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: saved.bundleID) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration, completionHandler: nil)
            return true
        }
        return false
    }

    // MARK: Spostamenti

    /// Restituisce l'elemento di Accessibilità della finestra. Se macOS non lo espone,
    /// mostra la scrivania della finestra e lo cerca di nuovo.
    private func liveWindow(for tracked: inout TrackedWindow, displays: [LiveDisplay]) async -> LiveWindow? {
        if let live = tracked.live { return live }
        guard let id = tracked.windowID else { return nil }
        await reveal(tracked, displays: displays)
        await Input.pause(0.2)
        if let live = WindowManager.resolve(windowID: id, pid: tracked.pid) {
            tracked.live = live
            return live
        }
        Log.write("Finestra di \(tracked.appName) non raggiungibile")
        return nil
    }

    /// Porta ogni finestra sul monitor e sulla scrivania della scena.
    ///
    /// macOS non lascia alle app spostare una finestra su un'altra scrivania, ma quando una finestra
    /// passa a un altro monitor la mette sempre sulla scrivania visibile di quel monitor. Quindi:
    /// - finestra sul monitor sbagliato: porto il monitor giusto sulla scrivania giusta, poi ci sposto la finestra;
    /// - finestra sulla scrivania sbagliata dello stesso monitor: la appoggio un attimo sull'altro monitor,
    ///   porto il suo monitor sulla scrivania giusta e ce la rimetto.
    /// Con un monitor solo resta il trascinamento con ctrl + freccia.
    private func relocate(_ assignments: inout [Assignment], scene: SavedScene, displays: [LiveDisplay], thorough: Bool) async {
        // Richiamo completo con più monitor: prima a gruppi, un cambio di scrivania per gruppo.
        // Il giro una finestra alla volta qui sotto resta per quelle che non sono arrivate.
        let fallback = displays.first(where: \.isBuiltin) ?? displays.first
        let useDesktops = manageSpaces && SpacesManager.isAvailable
        // Prima provo a mandare ogni finestra sulla sua scrivania senza farla vedere: è istantaneo.
        // Quelle che non arrivano così le sposta il richiamo completo, come prima.
        if thorough, useDesktops {
            for index in assignments.indices {
                guard let target = displays.first(where: { $0.key == assignments[index].saved.displayKey }) ?? fallback,
                      let wanted = assignments[index].saved.desktop, !assignments[index].tracked.isFullScreen,
                      assignments[index].tracked.displayKey == target.key,
                      assignments[index].tracked.desktop != wanted else { continue }
                await sendToDesktop(&assignments[index], target: target, desktop: wanted, displays: displays)
                if SpacesManager.instantMovesWork == false { break }
            }
        }
        if thorough, displays.count > 1 {
            await relocateInGroups(&assignments, scene: scene, displays: displays)
        }
        let visibleDesktops = SpacesManager.layouts(for: displays).mapValues { $0.currentIndex.map { $0 + 1 } }
        let order = assignments.indices.sorted { lhs, rhs in
            let left = assignments[lhs].saved
            let right = assignments[rhs].saved
            if left.displayKey != right.displayKey { return left.displayKey < right.displayKey }
            return (left.desktop ?? 0) < (right.desktop ?? 0)
        }
        for index in order {
            guard let target = displays.first(where: { $0.key == assignments[index].saved.displayKey }) ?? fallback else { continue }
            let wanted = useDesktops ? assignments[index].saved.desktop : nil
            let sameDisplay = assignments[index].tracked.displayKey == target.key
            let sameDesktop = wanted == nil || assignments[index].tracked.desktop == wanted
            if sameDisplay && sameDesktop { continue }
            if assignments[index].tracked.isFullScreen { continue }
            if let wanted, let count = SpacesManager.layouts(for: displays)[target.id]?.count, wanted > count {
                Log.write("\(assignments[index].saved.appName): la scrivania \(wanted) di \(target.name) non c'è (sono \(count))")
                continue
            }

            // Richiamo veloce: solo il passaggio a un altro monitor quando la scrivania giusta è già quella in vista.
            // Tutto il resto vuol dire cambiare scrivania, e lo fa il richiamo completo.
            if !thorough {
                let visible = visibleDesktops[target.id] ?? nil
                if !sameDisplay {
                    // Sull'altro monitor arriva sulla scrivania in vista; se ne serve un'altra la mando lì dopo,
                    // solo se su questo Mac lo spostamento istantaneo funziona.
                    guard wanted == nil || wanted == visible || SpacesManager.instantMovesWork != false,
                          let live = assignments[index].tracked.live,
                          isOnVisibleDesktop(assignments[index].tracked, displays: displays) else { continue }
                    let frame = targetFrame(for: assignments[index].saved, on: target, scene: scene)
                    WindowManager.setFrame(live.element, to: frame)
                    assignments[index].tracked.frame = frame
                    assignments[index].tracked.displayKey = target.key
                    assignments[index].tracked.desktop = visible
                    assignments[index].needsFrame = true
                    Log.write("\(assignments[index].saved.appName) \"\(assignments[index].saved.title)\": portata su \(target.name)")
                    guard let wanted, wanted != visible else { continue }
                    await Input.pause(0.2)
                }
                if let wanted {
                    await sendToDesktop(&assignments[index], target: target, desktop: wanted, displays: displays)
                }
                continue
            }
            if DisplayManager.fingerprint(DisplayManager.activeDisplays()) != DisplayManager.fingerprint(displays) {
                Log.write("Monitor cambiati: smetto di spostare finestre")
                break
            }

            // La finestra deve essere raggiungibile: porto in vista la sua scrivania.
            if assignments[index].tracked.live == nil || !isOnVisibleDesktop(assignments[index].tracked, displays: displays) {
                await reveal(assignments[index].tracked, displays: displays)
                await Input.pause(0.2)
                if let id = assignments[index].tracked.windowID,
                   let live = WindowManager.resolve(windowID: id, pid: assignments[index].tracked.pid) {
                    assignments[index].tracked.live = live
                }
            }
            guard let live = assignments[index].tracked.live else {
                Log.write("\(assignments[index].saved.appName): finestra non raggiungibile, non la sposto")
                continue
            }
            let name = "\(assignments[index].saved.appName) \"\(assignments[index].saved.title)\""
            let frame = targetFrame(for: assignments[index].saved, on: target, scene: scene)

            let targetSpace = wanted.flatMap { desktop in SpacesManager.layouts(for: displays)[target.id]?.spaceIDs[safe: desktop - 1] }
            if !sameDisplay {
                if let wanted, !(await SpacesManager.switchDesktop(on: target, to: wanted - 1, displays: displays)) {
                    Log.write("\(name): non riesco a portare \(target.name) sulla scrivania \(wanted)")
                }
                WindowManager.setFrame(live.element, to: frame)
                if let id = assignments[index].tracked.windowID, let targetSpace {
                    _ = await SpacesManager.waitForWindow(id, onSpace: targetSpace)
                } else {
                    await Input.pause(0.4)
                }
                Log.write("\(name): portata su \(target.name)" + (wanted.map { ", scrivania \($0)" } ?? ""))
            } else if let wanted, let other = displays.first(where: { $0.id != target.id }) {
                // Passaggio per l'altro monitor.
                let size = CGSize(width: min(frame.width, other.bounds.width * 0.8), height: min(frame.height, other.bounds.height * 0.8))
                let parking = CGRect(x: other.bounds.midX - size.width / 2, y: other.bounds.midY - size.height / 2,
                                     width: size.width, height: size.height)
                WindowManager.setFrame(live.element, to: parking)
                await Input.pause(0.5)
                let switched = await SpacesManager.switchDesktop(on: target, to: wanted - 1, displays: displays)
                await Input.pause(0.2)
                WindowManager.setFrame(live.element, to: frame)
                if let id = assignments[index].tracked.windowID, let targetSpace {
                    _ = await SpacesManager.waitForWindow(id, onSpace: targetSpace)
                } else {
                    await Input.pause(0.5)
                }
                Log.write("\(name): passata per \(other.name) e rimessa su \(target.name), scrivania \(wanted)" + (switched ? "" : " (il cambio di scrivania non ha risposto)"))
            } else if let wanted {
                _ = await SpacesManager.moveWindow(live, on: target, to: wanted - 1, displays: displays)
            }

            // Controllo dove è finita davvero.
            assignments[index].tracked.frame = frame
            assignments[index].needsFrame = true
            if let id = assignments[index].tracked.windowID {
                let spaces = SpacesManager.spaceIDs(forWindow: id)
                let layouts = SpacesManager.layouts(for: displays)
                for display in displays {
                    guard let layout = layouts[display.id],
                          let position = layout.spaceIDs.firstIndex(where: { spaces.contains($0) }) else { continue }
                    assignments[index].tracked.displayKey = display.key
                    assignments[index].tracked.desktop = position + 1
                }
                let arrived = assignments[index].tracked.displayKey == target.key
                    && (wanted == nil || assignments[index].tracked.desktop == wanted)
                Log.write("\(name): ora su \(assignments[index].tracked.displayKey) scrivania \(assignments[index].tracked.desktop.map { "\($0)" } ?? "?")" + (arrived ? "" : " (NON al suo posto)"))
            }
        }
    }

    /// Manda una finestra sulla sua scrivania senza farla vedere, se su questo Mac funziona.
    @discardableResult
    private func sendToDesktop(_ assignment: inout Assignment, target: LiveDisplay, desktop: Int, displays: [LiveDisplay]) async -> Bool {
        guard SpacesManager.instantMovesWork != false, let id = assignment.tracked.windowID,
              let space = SpacesManager.layouts(for: displays)[target.id]?.spaceIDs[safe: desktop - 1] else { return false }
        guard await SpacesManager.sendWindow(id, toSpace: space) else { return false }
        assignment.tracked.displayKey = target.key
        assignment.tracked.desktop = desktop
        Log.write("\(assignment.saved.appName): mandata sulla scrivania \(desktop) di \(target.name)")
        return true
    }

    /// Sposta le finestre sulle scrivanie giuste a gruppi: per ogni scrivania di arrivo un solo cambio di scrivania.
    /// Le finestre su scrivanie non in vista le raggiungo senza mostrarle (elementi letti da tutte le scrivanie).
    /// Quelle che restano sullo stesso monitor passano un attimo dall'altro monitor.
    private func relocateInGroups(_ assignments: inout [Assignment], scene: SavedScene, displays: [LiveDisplay]) async {
        guard manageSpaces, SpacesManager.isAvailable else { return }
        let fallback = displays.first(where: \.isBuiltin) ?? displays.first
        let layouts = SpacesManager.layouts(for: displays)
        var groups: [String: [Int]] = [:]
        var destinations: [String: (display: LiveDisplay, desktop: Int)] = [:]
        for index in assignments.indices {
            let tracked = assignments[index].tracked
            guard let target = displays.first(where: { $0.key == assignments[index].saved.displayKey }) ?? fallback,
                  let wanted = assignments[index].saved.desktop,
                  !tracked.isFullScreen, tracked.windowID != nil,
                  let count = layouts[target.id]?.count, wanted <= count else { continue }
            if tracked.displayKey == target.key && tracked.desktop == wanted { continue }
            let key = "\(target.key)#\(wanted)"
            groups[key, default: []].append(index)
            destinations[key] = (target, wanted)
        }
        guard !groups.isEmpty else { return }
        Log.write("Spostamenti a gruppi: \(groups.values.map(\.count).reduce(0, +)) finestre su \(groups.count) scrivanie")

        for key in groups.keys.sorted() {
            if DisplayManager.fingerprint(DisplayManager.activeDisplays()) != DisplayManager.fingerprint(displays) {
                Log.write("Monitor cambiati: smetto di spostare finestre")
                break
            }
            guard let indices = groups[key], let destination = destinations[key],
                  let other = displays.first(where: { $0.id != destination.display.id }) else { continue }
            let target = destination.display
            var elements: [Int: AXUIElement] = [:]
            for index in indices {
                let tracked = assignments[index].tracked
                if let live = tracked.live, isOnVisibleDesktop(tracked, displays: displays) {
                    elements[index] = live.element
                } else if let id = tracked.windowID, let element = elementsOnAllDesktops(pid: tracked.pid)[id] {
                    elements[index] = element
                }
            }
            // Quelle già sul monitor di arrivo passano dall'altro monitor, così non restano sulla scrivania vecchia.
            // Una alla volta: se due finestre stanno una sopra l'altra, spostata la prima si vede la seconda.
            var parked = false
            for index in indices where assignments[index].tracked.displayKey == target.key {
                if elements[index] == nil { elements[index] = reachByPoint(assignments[index].tracked, displays: displays) }
                guard let element = elements[index] else { continue }
                let frame = targetFrame(for: assignments[index].saved, on: target, scene: scene)
                let size = CGSize(width: min(frame.width, other.bounds.width * 0.8), height: min(frame.height, other.bounds.height * 0.8))
                WindowManager.setFrame(element, to: CGRect(x: other.bounds.midX - size.width / 2, y: other.bounds.midY - size.height / 2,
                                                           width: size.width, height: size.height))
                parked = true
            }
            if parked { await Input.pause(0.3) }
            for index in indices where elements[index] == nil {
                elements[index] = reachByPoint(assignments[index].tracked, displays: displays)
            }
            let switched = await SpacesManager.switchDesktop(on: target, to: destination.desktop - 1, displays: displays)
            for index in indices {
                guard let element = elements[index] else { continue }
                WindowManager.setFrame(element, to: targetFrame(for: assignments[index].saved, on: target, scene: scene))
                assignments[index].needsFrame = true
            }
            await Input.pause(0.3)
            var arrived = 0
            for index in indices {
                locate(&assignments[index], displays: displays)
                if assignments[index].tracked.displayKey == target.key && assignments[index].tracked.desktop == destination.desktop {
                    arrived += 1
                } else {
                    Log.write("\(assignments[index].saved.appName) \"\(assignments[index].saved.title)\": non arrivata a gruppi" + (elements[index] == nil ? " (non raggiungibile)" : ""))
                }
            }
            Log.write("\(target.name), scrivania \(destination.desktop): arrivate \(arrived) di \(indices.count)" + (switched ? "" : " (il cambio di scrivania non ha risposto)"))
        }
    }

    /// Prende una finestra dal punto dello schermo in cui si vede, come farebbe il mouse.
    /// Funziona solo se la finestra è sulla scrivania in vista e almeno un suo punto non è coperto.
    private func reachByPoint(_ tracked: TrackedWindow, displays: [LiveDisplay]) -> AXUIElement? {
        guard let id = tracked.windowID, isOnVisibleDesktop(tracked, displays: displays),
              let bounds = WindowManager.systemWindows().first(where: { $0.id == id })?.bounds,
              bounds.width > 60, bounds.height > 60 else { return nil }
        let probes = [
            CGPoint(x: bounds.midX, y: bounds.midY),
            CGPoint(x: bounds.midX, y: bounds.minY + 12),
            CGPoint(x: bounds.minX + 40, y: bounds.minY + 40),
            CGPoint(x: bounds.maxX - 40, y: bounds.maxY - 40),
            CGPoint(x: bounds.minX + bounds.width * 0.25, y: bounds.midY),
            CGPoint(x: bounds.minX + bounds.width * 0.75, y: bounds.midY)
        ]
        for point in probes {
            if let found = WindowManager.windowElement(at: point, id: id) {
                let owner = NSRunningApplication(processIdentifier: found.pid)
                Log.write("\(tracked.appName): presa dal punto in cui si vede (gestita da \(owner?.localizedName ?? "?"), \(owner?.bundleIdentifier ?? "?"))")
                return found.element
            }
        }
        Log.write("\(tracked.appName): non riesco a prenderla nemmeno dal punto in cui si vede (ruolo al centro: \(WindowManager.roleAt(CGPoint(x: bounds.midX, y: bounds.midY))))")
        return nil
    }

    /// Aggiorna monitor e scrivania di una finestra con quello che dice il server delle finestre.
    private func locate(_ assignment: inout Assignment, displays: [LiveDisplay]) {
        guard let id = assignment.tracked.windowID else { return }
        let spaces = SpacesManager.spaceIDs(forWindow: id)
        let layouts = SpacesManager.layouts(for: displays)
        for display in displays {
            guard let layout = layouts[display.id],
                  let position = layout.spaceIDs.firstIndex(where: { spaces.contains($0) }) else { continue }
            assignment.tracked.displayKey = display.key
            assignment.tracked.desktop = position + 1
        }
    }

    /// Imposta posizione e dimensione solo dove serve, cambiando scrivania solo se indispensabile.
    private func placeFrames(_ assignments: inout [Assignment], scene: SavedScene, displays: [LiveDisplay], thorough: Bool) async {
        let fallback = displays.first(where: \.isBuiltin) ?? displays.first
        var targets: [Int: CGRect] = [:]
        for index in assignments.indices {
            guard let display = displays.first(where: { $0.key == assignments[index].saved.displayKey }) ?? fallback else { continue }
            let target = targetFrame(for: assignments[index].saved, on: display, scene: scene)
            if assignments[index].needsFrame || !Engine.close(assignments[index].tracked.frame, target) {
                targets[index] = target
            }
        }
        guard !targets.isEmpty else { return }

        // Prima senza cambiare scrivania: per le finestre che macOS espone spesso basta.
        var pending: [Int] = []
        for (index, target) in targets {
            guard let live = assignments[index].tracked.live else {
                pending.append(index)
                continue
            }
            WindowManager.setFrame(live.element, to: target)
            if isOnVisibleDesktop(assignments[index].tracked, displays: displays) { continue }
            pending.append(index)
        }
        await Input.pause(0.3)

        // Nel richiamo veloce non cambio scrivania: quelle che non si sono sistemate restano come sono.
        guard thorough, !pending.isEmpty else { return }
        // Verifico con il server delle finestre; dove non ha funzionato passo dalla scrivania.
        let actual = Dictionary(WindowManager.systemWindows().map { ($0.id, $0.bounds) }, uniquingKeysWith: { first, _ in first })
        let stillWrong = pending.filter { index in
            guard let id = assignments[index].tracked.windowID, let bounds = actual[id], let target = targets[index] else { return true }
            return !Engine.close(bounds, target)
        }
        let groups = Dictionary(grouping: stillWrong) { index in
            "\(assignments[index].tracked.displayKey)#\(assignments[index].tracked.desktop ?? 0)"
        }
        for key in groups.keys.sorted() {
            guard let indices = groups[key] else { continue }
            for index in indices {
                guard let target = targets[index],
                      let live = await liveWindow(for: &assignments[index].tracked, displays: displays) else { continue }
                if assignments[index].tracked.live != nil { await reveal(assignments[index].tracked, displays: displays) }
                WindowManager.setFrame(live.element, to: target)
            }
            await Input.pause(0.2)
        }
    }

    private func isOnVisibleDesktop(_ tracked: TrackedWindow, displays: [LiveDisplay]) -> Bool {
        guard let desktop = tracked.desktop,
              let display = displays.first(where: { $0.key == tracked.displayKey }),
              let current = SpacesManager.layouts(for: displays)[display.id]?.currentIndex else { return true }
        return desktop == current + 1
    }

    /// Mostra la scrivania su cui si trova la finestra.
    private func reveal(_ tracked: TrackedWindow, displays: [LiveDisplay]) async {
        guard let desktop = tracked.desktop,
              let display = displays.first(where: { $0.key == tracked.displayKey }) else { return }
        await SpacesManager.switchDesktop(on: display, to: desktop - 1, displays: displays)
    }

    private func targetFrame(for saved: SavedWindow, on display: LiveDisplay, scene: SavedScene) -> CGRect {
        let relative = saved.frame.cgRect
        let bounds = display.bounds
        var target: CGRect
        if display.key == saved.displayKey {
            target = CGRect(x: bounds.minX + relative.minX, y: bounds.minY + relative.minY,
                            width: relative.width, height: relative.height)
        } else {
            // Il monitor della scena non è collegato: porto la finestra in proporzione su quello disponibile.
            let original = scene.displays.first(where: { $0.key == saved.displayKey })?.bounds.cgRect ?? bounds
            let scaleX = bounds.width / max(original.width, 1)
            let scaleY = bounds.height / max(original.height, 1)
            target = CGRect(x: bounds.minX + relative.minX * scaleX, y: bounds.minY + relative.minY * scaleY,
                            width: relative.width * scaleX, height: relative.height * scaleY)
        }
        return Engine.clamp(target, to: bounds)
    }

    private static func close(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) < 3 && abs(lhs.minY - rhs.minY) < 3
            && abs(lhs.width - rhs.width) < 3 && abs(lhs.height - rhs.height) < 3
    }

    // MARK: Diagnostica

    func diagnostics() -> String {
        let displays = DisplayManager.activeDisplays()
        let layouts = SpacesManager.layouts(for: displays)
        var lines: [String] = []
        lines.append("Ormeggio \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")")
        lines.append("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("Accessibilità: \(WindowManager.isTrusted(prompt: false) ? "concessa" : "NON concessa")")
        lines.append("Notifiche: \(Notifier.shared.statusText)")
        lines.append("Automazione Chrome: \(BrowserBridge.automationStatus(bundleID: BrowserBridge.chromeID)) · Finder: \(BrowserBridge.automationStatus(bundleID: FinderBridge.bundleID))")
        let sessions = ChromeSession.windows(profiles: BrowserBridge.chromeProfiles())
        lines.append("Chrome dai file di sessione: \(sessions.count) finestre, \(sessions.reduce(0) { $0 + $1.tabs.count }) schede (" + Set(sessions.map(\.profile)).sorted().joined(separator: ", ") + ")")
        lines.append("Dati di Chrome (profili, schede, zoom): " + (BrowserBridge.chromeDataBlocked() ? "bloccati da macOS, serve l'accesso completo al disco" : "leggibili"))
        if BrowserBridge.automationCode(bundleID: BrowserBridge.chromeID, ask: false) == 0 {
            let infos = BrowserBridge.windows(bundleID: BrowserBridge.chromeID)
            lines.append("Chrome con AppleScript: \(infos.count) finestre, \(infos.reduce(0) { $0 + $1.urls.count }) schede, "
                         + "\(infos.filter { $0.activeURL != nil }.count) con la scheda in primo piano, \(infos.filter { $0.frame.width > 0 }.count) con la posizione")
        }
        lines.append("Lettura scrivanie: \(SpacesManager.isAvailable ? "disponibile" : "non disponibile")")
        lines.append("Mission Control: " + (SpacesManager.missionControlUnreadable ? "non riconosciuto su questo macOS" : "ok o non ancora usato"))
        lines.append("Scorciatoie ctrl + frecce: \(Engine.desktopShortcutsEnabled ? "attive" : "DISATTIVATE")")
        lines.append("Impronta monitor: \(DisplayManager.fingerprint(displays))")
        for display in displays {
            var line = "• \(display.name) [\(display.key)]"
            if let mode = display.mode {
                line += " · \(mode.width)×\(mode.height) punti, \(mode.pixelWidth)×\(mode.pixelHeight) pixel, \(Int(mode.refreshRate)) Hz"
            }
            if let layout = layouts[display.id] {
                line += " · \(layout.count) scrivanie"
                if let current = layout.currentIndex { line += ", visibile la \(current + 1)ª" }
                if let total = SpacesManager.totalSpaceCount(for: display, displays: displays), total > layout.count {
                    line += ", \(total - layout.count) app a tutto schermo"
                }
            }
            lines.append(line)
            lines.append("   scale disponibili: " + DisplayManager.availableScales(of: display.id).joined(separator: ", "))
        }
        var tracked = inventory(displays: displays, profiles: [], strict: true)
        Engine.attachChromeTabs(&tracked, profiles: BrowserBridge.chromeProfiles())
        let exposed = tracked.filter { $0.live != nil }.count
        lines.append("Finestre su tutte le scrivanie: \(tracked.count), viste dall'Accessibilità: \(exposed)")
        let visible = tracked.filter { isOnVisibleDesktop($0, displays: displays) || $0.isMinimized }
        let perApp = Dictionary(grouping: visible, by: \.appName).map { name, windows in
            "\(name) \(windows.filter { $0.live != nil }.count) di \(windows.count)"
        }.sorted()
        lines.append("Sulle scrivanie visibili, viste dall'Accessibilità: " + perApp.joined(separator: ", "))
        lines.append("Finestre per scrivania: " + Engine.describe(tracked))
        for window in tracked {
            var line = "   - \(window.appName)"
            if let id = window.windowID { line += " · id \(id)" }
            line += " · \(window.displayKey) · " + (window.isMinimized ? "Dock" : "scrivania \(window.desktop.map { "\($0)" } ?? "tutte")")
            if let display = displays.first(where: { $0.key == window.displayKey }) {
                line += " · \(Int(window.frame.minX - display.bounds.minX)),\(Int(window.frame.minY - display.bounds.minY))"
            }
            line += " \(Int(window.frame.width))×\(Int(window.frame.height))"
            if let tabs = window.tabs { line += " · \(tabs.count) schede" }
            lines.append(line)
        }
        if !ghostWindows.isEmpty {
            lines.append("Finestre fantasma ignorate (chiuse ma tenute in memoria dall'app): " + ghostWindows.values.sorted().joined(separator: ", "))
        }
        let profiles = BrowserBridge.chromeProfiles()
        if !profiles.isEmpty {
            lines.append("Profili Chrome: \(profiles.map { "\($0.name) (\($0.directory))" }.joined(separator: ", "))")
        }
        lines.append("Scene salvate: \(store.scenes.count)")
        if let scene = activeScene { lines.append("Scena attiva: \(scene.name)") }
        return lines.joined(separator: "\n")
    }

    /// Testo completo da mandare all'assistenza: diagnostica, scene (senza indirizzi web) e registro.
    /// Diagnostica per l'assistenza. Con maxCharacters è la versione breve per la mail:
    /// senza l'elenco delle risoluzioni e con le ultime righe del registro che ci stanno.
    func supportReport(maxCharacters: Int? = nil) -> String {
        var summary = diagnostics()
        if maxCharacters != nil {
            summary = summary.split(separator: "\n").filter { !$0.hasPrefix("   scale disponibili") }.joined(separator: "\n")
        }
        var parts = ["=== Diagnostica ===", summary, "", "=== Scene ==="]
        for scene in store.scenes {
            parts.append("• \(scene.name) [\(scene.fingerprint)] automatica: \(scene.autoApply ? "sì" : "no"), salvata \(scene.savedAt)")
            for display in scene.displays {
                let desktops = display.spaceCount.map { "\($0)" } ?? "?"
                let visible = display.currentDesktop.map { "\($0)" } ?? "?"
                parts.append("   monitor \(display.name) [\(display.key)] \(display.mode?.label ?? "?"), scrivanie \(desktops), visibile \(visible)")
            }
            for window in scene.windows {
                var line = "   - \(window.appName) · monitor \(window.displayKey) · scrivania \(window.desktop.map { "\($0)" } ?? "tutte o ?")"
                line += " · \(Int(window.frame.width))×\(Int(window.frame.height))"
                if let id = window.windowID { line += " · id \(id)" }
                if let tabs = window.tabs { line += " · \(tabs.count) schede" }
                if let profile = window.chromeProfile { line += " · profilo \(profile)" }
                if window.folderPath != nil { line += " · cartella" }
                if let document = window.documentURL {
                    // Solo il tipo, mai l'indirizzo: può contenere nomi o codici.
                    let kind = Engine.webAddress(document) != nil ? "web" : (URL(string: document)?.isFileURL == true ? "file" : "altro")
                    line += " · documento (\(kind))"
                }
                if window.minimized == true { line += " · nel Dock" }
                if window.fullScreen == true { line += " · tutto schermo" }
                parts.append(line)
            }
        }
        parts.append("")
        let logLines = (try? String(contentsOf: Paths.log, encoding: .utf8))?
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init) ?? []
        guard let maxCharacters else {
            parts.append("=== Registro (ultime 400 righe) ===")
            parts.append(logLines.suffix(400).joined(separator: "\n"))
            return parts.joined(separator: "\n")
        }
        parts.append("=== Registro (ultime righe) ===")
        var head = parts.joined(separator: "\n")
        if head.count > maxCharacters { head = String(head.prefix(maxCharacters)) }
        var budget = maxCharacters - head.count
        var tail: [String] = []
        for line in logLines.reversed() {
            let cost = line.count + 1
            if cost > budget { break }
            tail.insert(line, at: 0)
            budget -= cost
        }
        return head + "\n" + tail.joined(separator: "\n")
    }

    static func describe(_ tracked: [TrackedWindow]) -> String {
        let groups = Dictionary(grouping: tracked) { window -> String in
            let place = window.isMinimized ? "Dock" : "scrivania \(window.desktop.map { "\($0)" } ?? "tutte")"
            return "\(window.displayKey) \(place)"
        }
        return groups.keys.sorted().map { key in
            "[\(key): " + (groups[key] ?? []).map { $0.appName }.joined(separator: ", ") + "]"
        }.joined(separator: " ")
    }

    /// Le scorciatoie "Sposta a sinistra/destra di uno spazio" (ctrl + frecce) sono attive?
    static var desktopShortcutsEnabled: Bool {
        guard let hotkeys = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys") else {
            return true
        }
        for key in ["79", "81"] {
            if let entry = hotkeys[key] as? [String: Any], let enabled = entry["enabled"] as? Bool, !enabled { return false }
        }
        return true
    }

    func suggestedName() -> String {
        let externals = DisplayManager.activeDisplays().filter { !$0.isBuiltin }
        if externals.isEmpty { return "Mac da solo" }
        return externals.map(\.name).joined(separator: " + ")
    }

    // MARK: Geometria

    static func display(for frame: CGRect, in displays: [LiveDisplay]) -> LiveDisplay? {
        var best: LiveDisplay?
        var bestArea: CGFloat = 0
        for display in displays {
            let intersection = display.bounds.intersection(frame)
            let area = intersection.isNull ? 0 : intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                best = display
            }
        }
        if best != nil { return best }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        return displays.min { distance($0.bounds, center) < distance($1.bounds, center) }
    }

    private static func distance(_ rect: CGRect, _ point: CGPoint) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }

    private static func clamp(_ rect: CGRect, to bounds: CGRect) -> CGRect {
        var result = rect
        result.size.width = min(result.width, bounds.width)
        result.size.height = min(result.height, bounds.height)
        result.origin.x = max(bounds.minX, min(result.minX, bounds.maxX - result.width))
        result.origin.y = max(bounds.minY, min(result.minY, bounds.maxY - result.height))
        return result
    }

    /// Abbina una finestra del Finder alla cartella che mostra (per titolo, poi per posizione).
    private static func folderIndex(title: String, frame: CGRect, in folders: [FinderWindowInfo]) -> Int? {
        guard !folders.isEmpty else { return nil }
        func gap(_ folder: FinderWindowInfo) -> CGFloat {
            abs(folder.frame.minX - frame.minX) + abs(folder.frame.minY - frame.minY)
                + abs(folder.frame.width - frame.width) + abs(folder.frame.height - frame.height)
        }
        let sameTitle = folders.indices.filter { !title.isEmpty && FinderBridge.displayName(of: folders[$0].path) == title }
        if let best = sameTitle.min(by: { gap(folders[$0]) < gap(folders[$1]) }) { return best }
        guard let best = folders.indices.min(by: { gap(folders[$0]) < gap(folders[$1]) }) else { return nil }
        return gap(folders[best]) < 80 ? best : nil
    }
}
