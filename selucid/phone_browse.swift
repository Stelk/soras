import AppKit
import Combine
import SwiftUI

// MARK: - The phone's computers, seen from the Mac
//
// "휴대폰의 Soras와 연결" opens this window first: the computers and apps the Soras app on the
// phone knows (its own list, pairing and settings), drawn like Moonlight's main window. A stream is
// started from here, and it runs on the phone as always: only once it is running does the picture
// window (main.swift startPhoneMode) take this window's place. The phone answers over the input
// link (message 13, artemis MacBrowse.java).

struct BrowseHost: Identifiable, Equatable {
    let id: String
    var name: String
    /// ONLINE / OFFLINE / UNKNOWN (still being looked for)
    var state: String
    var paired: Bool
    /// The app running on it (0 = none)
    var running: Int
    var online: Bool { state == "ONLINE" }
}

struct BrowseApp: Identifiable, Equatable {
    let id: Int
    let name: String
}

/// "Another app is running on the PC: quit it and start this one?"
struct BrowseAsk: Identifiable {
    let id = UUID()
    let host: String
    let app: BrowseApp
    let running: String
}

final class PhoneBrowseModel: ObservableObject {
    /// The USB link to the phone is up
    @Published var linked = false
    /// The phone has answered at least once over this link
    @Published private(set) var heard = false
    /// The Soras app is open on the phone's screen (a stream can only be started from there)
    @Published private(set) var ready = false
    @Published private(set) var hosts: [BrowseHost] = []
    /// The computer the last stream was of. With the phone unplugged the list is only what was last heard, and
    /// this is what it says of that computer then (not "online": nobody knows)
    var recentHost: String? {
        (UserDefaults.standard.dictionary(forKey: Self.lastStartKey)?["host"] as? String).flatMap { id in hosts.contains { $0.id == id } ? id : nil }
            ?? selected ?? hosts.first?.id
    }
    func unlinkedText(_ h: BrowseHost) -> String { h.id == recentHost ? T("가장 최근 세션") : T("휴대폰 연결 안 됨") }
    @Published var selected: String?
    @Published private(set) var apps: [String: [BrowseApp]] = [:]
    @Published private(set) var appsProblem: [String: String] = [:]
    @Published private(set) var art: [String: NSImage] = [:]
    /// The app being started (until its picture window opens or it fails)
    @Published var starting: (host: String, app: Int)?
    @Published var problem = ""
    @Published var ask: BrowseAsk?
    /// The phone app did not answer, even after it was opened (not running, or too old to know the question)
    @Published private(set) var tooOld = false
    /// The Soras app is being opened on the phone (it was not answering)
    @Published private(set) var opening = false
    private var triedOpen = false
    /// The phone's Soras screen was brought up once for this window (its screen may have been off)
    private var wokeOnce = false
    /// A stream is running on the phone right now (its picture window was left): the button goes back to it
    @Published var streamLive = false
    /// How the phone is plugged in (the first screen's strip: model, cable, USB speed)
    @Published var link: LauncherLink?
    /// "Phone screen off while connected" (the phone app's own setting, as it last said)
    @Published private(set) var screenOff = true
    /// The phone is locked and its owner has not allowed connecting over the lock screen (a switch only on the phone)
    @Published private(set) var lockedOut = false
    /// The phone's owner allowed connecting while it is locked (switched on only on the phone; the Mac may switch it off)
    @Published private(set) var lockOk = false
    /// The switch on the phone card: off here only takes effect with "적용"
    @Published var lockDraft = false
    @Published private(set) var lockApplying = false
    static let unlockHint = T("휴대폰 잠금을 풀어 주세요. 잠긴 채로도 연결하려면 휴대폰의 Soras 설정 › Mac 연결에서 “잠긴 휴대폰에서도 연결”을 켜 주세요.")
    /// Where the gear is in the window (the settings grow out of it, and go back into it)
    var gearFrame = CGRect.zero
    /// The window is turning into the picture: what is on it goes, the start button flies up into the pill
    @Published var launching = false
    /// While a session is being fetched (the window is glass with the pill on it): the bar of glass along
    /// its top is there. It slides up and away when the picture comes.
    @Published var loadingBar = false
    /// It comes down from the top / slides up and away
    func showLoadingBar(_ on: Bool) {
        guard on != loadingBar else { return }
        withAnimation(on ? .easeOut(duration: 0.45 * SLOW) : .easeIn(duration: 0.32 * SLOW)) { loadingBar = on }
    }
    /// Size of the picture window's pill, which the start button turns into
    var pillSize = CGSize(width: 340, height: 38)
    /// Opened by "start by itself" with "straight to the stream": the main app starts as soon as it can
    var autoGo = false
    /// "End session" was asked (the card that asks once more is up) / sent and not answered yet
    @Published var askEnd = false
    @Published private(set) var ending = false
    /// A good word under the buttons (the session was ended)
    @Published var note = ""
    /// Sends "end session" to the phone (stop streaming, quit the app on the PC)
    var onEndSession: () -> Void = {}

    /// Sends a request to the phone (false: no link)
    var send: ([String: Any]) -> Bool = { _ in false }
    /// The phone has begun to start a stream: the picture window waits for it
    var onStarted: () -> Void = {}
    /// Brings the Soras app to the front of the phone's screen (adb)
    var openOnPhone: () -> Void = {}
    /// Back to the picture of the stream that is running
    var onBackToStream: () -> Void = {}

    private var asking = Set<String>()
    /// A start that waits for the phone's Soras screen to come up (it was brought forward for it)
    private var pendingStart: (app: BrowseApp, host: String, quitOther: Bool)?
    private var askedHostsAt: Date?
    private var answeredSinceAsk = false

    var host: BrowseHost? { hosts.first { $0.id == selected } }

    /// The computer list (and every later change of it, which the phone sends by itself)
    /// force: the link has just come up (a fresh phone app), not a repeat of a question still open
    func refresh(force: Bool = false) {
        guard linked else { return }
        // a question still open keeps its own clock (adb takes and drops connections while the app is not running)
        let open = askedHostsAt != nil && !answeredSinceAsk
        if !force, open, let at = askedHostsAt, Date().timeIntervalSince(at) < 6 { return }
        if !send(["op": "hosts"]) { return }
        if open { return }
        askedHostsAt = Date()
        answeredSinceAsk = false
        // no answer: the app is not running on the phone (adb still takes the connection), or it is an
        // older one that does not know the question. It is opened once; after that, it is said.
        let at = askedHostsAt
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.askedHostsAt == at, !self.answeredSinceAsk, !self.heard else { return }
            self.askedHostsAt = nil
            self.noAnswer()
        }
    }

    /// The window opens: a phone whose Soras app is not running gets it opened
    func arrive(adbPhone: Bool) {
        triedOpen = false
        wokeOnce = false
        tooOld = false
        askedHostsAt = nil
        if !linked && adbPhone { noAnswer() }
    }

    func retry() {
        triedOpen = false
        tooOld = false
        askedHostsAt = nil
        refresh(force: true)
        if !linked { noAnswer() }
    }

    private func noAnswer() {
        guard !heard else { return }
        if triedOpen {
            opening = false
            tooOld = true
            return
        }
        triedOpen = true
        opening = true
        openOnPhone()
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
            guard let self, self.opening, !self.heard else { return }
            self.opening = false
            self.tooOld = true
        }
    }

    func linkChanged(_ up: Bool) {
        guard up != linked else { return }
        linked = up
        if up {
            refresh()
        } else {
            heard = false
            ready = false
            pendingStart = nil
            asking.removeAll()
            if starting != nil { starting = nil }
        }
    }

    func select(_ id: String) {
        selected = id
        problem = ""
        loadApps(id)
    }

    func loadApps(_ id: String, again: Bool = false) {
        guard !asking.contains(id), again || apps[id] == nil else { return }
        if send(["op": "apps", "host": id]) { asking.insert(id) }
    }

    /// The app the big button starts: the one running, else the desktop, else the first
    func mainApp(_ h: BrowseHost) -> BrowseApp? {
        guard let list = apps[h.id] else { return nil }
        return list.first { $0.id == h.running && h.running != 0 }
            ?? list.first { $0.name.lowercased() == "desktop" } ?? list.first
    }

    func runningName(_ h: BrowseHost) -> String? {
        guard h.running != 0 else { return nil }
        return apps[h.id]?.first { $0.id == h.running }?.name ?? T("앱")
    }

    func start(_ app: BrowseApp, on host: String, quitOther: Bool = false) {
        guard starting == nil else { return }
        problem = ""
        if !ready {
            // the phone's Soras screen is not up: bring it forward first, and start once it is there
            guard linked else { problem = PhoneSettingsModel.notLinked; return }
            pendingStart = (app, host, quitOther)
            starting = (host, app.id)
            openOnPhone()
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, self.pendingStart != nil else { return }
                self.pendingStart = nil
                self.starting = nil
                self.problem = self.lockedOut ? PhoneBrowseModel.unlockHint : T("휴대폰에서 Soras 앱을 열어 둔 채로 다시 눌러 주세요")
            }
            return
        }
        if send(["op": "start", "host": host, "app": app.id, "name": app.name, "quitOther": quitOther]) {
            starting = (host, app.id)
            UserDefaults.standard.set(["host": host, "app": app.id, "name": app.name], forKey: Self.lastStartKey)
        } else {
            problem = PhoneSettingsModel.notLinked
        }
    }

    func endSession() {
        guard streamLive, !ending else { return }
        problem = ""
        note = ""
        ending = true
        onEndSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.ending else { return }
            self.ending = false
            self.problem = T("PC가 세션 종료에 답하지 않았습니다")
        }
    }

    /// The phone's answer to "end session": 0 no stream, 1 ending now, 2 quit on the PC, 3 stopped but not confirmed
    func endResult(_ code: Int) {
        switch code {
        case 1: return
        case 2: note = T("세션을 종료했습니다")
        case 3: problem = T("스트리밍은 끝났지만 PC의 세션 종료는 확인하지 못했습니다")
        default: problem = T("종료할 세션이 없습니다")
        }
        ending = false
        let said = note
        if !said.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in if self?.note == said { self?.note = "" } }
        }
    }

    /// The start button flies up into the pill (into the picture window), or back down from it
    func fly(_ up: Bool) {
        if !up { hush() }
        withAnimation(.spring(response: 0.5, dampingFraction: 0.86)) { launching = up }
    }
    /// What is on the window is coming back as a whole (from the glass): its pieces do not also come in one
    /// by one (CascadeIn) for a moment
    private(set) var quiet = false
    private func hush() {
        quiet = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.quiet = false }
    }
    /// The same at once, nothing moving (while the window is not on the screen)
    func setLaunching(_ on: Bool) {
        var t = Transaction()
        t.disablesAnimations = true
        if !on { hush() }
        withTransaction(t) { launching = on }
    }

    /// "Connect while the phone is locked" off on the phone (it can be switched on again only there)
    func applyLockOff() {
        guard !lockApplying, send(["op": "lockOff"]) else { return }
        lockApplying = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.lockApplying = false }
    }

    func setScreenOff(_ on: Bool) {
        guard send(["op": "screenOff", "on": on]) else { return }
        screenOff = on
    }

    /// The computer and app started last (kept across launches): "straight to the stream" opens these again
    static let lastStartKey = "phoneLastStart"
    private var lastStart: (host: String, app: Int, name: String)? {
        guard let d = UserDefaults.standard.dictionary(forKey: Self.lastStartKey),
              let h = d["host"] as? String, let a = d["app"] as? Int else { return nil }
        return (h, a, d["name"] as? String ?? "")
    }

    /// "Straight to the stream": the computer and app started last (else the selected computer's main app),
    /// once the phone has said enough
    private func goIfAsked() {
        guard autoGo, starting == nil, !streamLive else { return }
        if let last = lastStart, let h = hosts.first(where: { $0.id == last.host }), h.online, h.paired {
            if selected != h.id { select(h.id) }
            guard let list = apps[h.id] else { return }   // (its apps are on their way)
            let app = list.first { $0.id == last.app } ?? list.first { !last.name.isEmpty && $0.name == last.name } ?? mainApp(h)
            guard let app else { return }
            autoGo = false
            start(app, on: h.id)
            return
        }
        guard let h = host, h.online, h.paired, let app = mainApp(h) else { return }
        autoGo = false
        start(app, on: h.id)
    }

    /// The stream did not come (main.swift gives up waiting)
    func startFailed(_ why: String) {
        starting = nil
        problem = why
    }

    func receive(_ data: Data) {
        guard let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        answeredSinceAsk = true
        heard = true
        tooOld = false
        opening = false
        switch j["type"] as? String {
        case "hosts":
            let wasReady = ready
            ready = j["ready"] as? Bool ?? false
            if ready && !wasReady {
                // the app lists the phone could not fetch without its screen: again now
                for id in appsProblem.keys { loadApps(id, again: true) }
            } else if !ready && !streamLive && !wokeOnce {
                // the app runs on the phone but its screen is not up (switched off, locked, or another app):
                // woken and brought forward once, over the lock screen while the Mac is linked
                wokeOnce = true
                openOnPhone()
            }
            if let s = j["screenOff"] as? Bool, s != screenOff { screenOff = s }
            let ok = j["lockOk"] as? Bool ?? false
            if ok != lockOk { lockOk = ok; lockDraft = ok; lockApplying = false }
            let out = (j["locked"] as? Bool ?? false) && !ok && !ready
            if out != lockedOut { lockedOut = out }
            if ready, let p = pendingStart {
                pendingStart = nil
                starting = nil
                DispatchQueue.main.async { self.start(p.app, on: p.host, quitOther: p.quitOther) }
            }
            let list = (j["hosts"] as? [[String: Any]] ?? []).compactMap { o -> BrowseHost? in
                guard let id = o["uuid"] as? String else { return nil }
                return BrowseHost(id: id, name: o["name"] as? String ?? "", state: o["state"] as? String ?? "UNKNOWN",
                                  paired: o["paired"] as? Bool ?? false, running: o["running"] as? Int ?? 0)
            }
            .sorted { ($0.online ? 0 : 1, $0.name.lowercased()) < ($1.online ? 0 : 1, $1.name.lowercased()) }
            let before = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
            if list != hosts { hosts = list }
            if selected == nil || !list.contains(where: { $0.id == selected }) {
                // the computer used last, if it is there and online; else the first one that can stream
                let last = lastStart.flatMap { l in list.first { $0.id == l.host && $0.online } }
                if let first = last ?? list.first(where: { $0.online && $0.paired }) ?? list.first { select(first.id) }
            }
            for h in list where h.online {
                // came online, or another app runs there now: its list may have changed
                let was = before[h.id]
                if apps[h.id] == nil || (was != nil && (!was!.online || was!.running != h.running)) {
                    loadApps(h.id, again: true)
                }
            }
            goIfAsked()
        case "apps":
            guard let id = j["host"] as? String else { return }
            asking.remove(id)
            if let why = j["error"] as? String {
                appsProblem[id] = why
                if apps[id] == nil { apps[id] = [] }
                return
            }
            appsProblem[id] = nil
            let list = (j["apps"] as? [[String: Any]] ?? []).compactMap { o -> BrowseApp? in
                guard let a = o["id"] as? Int else { return nil }
                return BrowseApp(id: a, name: o["name"] as? String ?? "")
            }
            apps[id] = list
            for a in list where art["\(id)/\(a.id)"] == nil {
                _ = send(["op": "art", "host": id, "app": a.id])
            }
            goIfAsked()
        case "art":
            guard let id = j["host"] as? String, let a = j["app"] as? Int,
                  let b64 = j["jpeg"] as? String, let d = Data(base64Encoded: b64), let img = NSImage(data: d) else { return }
            art["\(id)/\(a)"] = img
        case "start":
            switch j["result"] as? String {
            case "started":
                onStarted()
            case "busy":
                starting = nil
                if let id = j["host"] as? String, let a = j["app"] as? Int,
                   let app = apps[id]?.first(where: { $0.id == a }) {
                    ask = BrowseAsk(host: id, app: app, running: j["running"] as? String ?? "")
                }
            case "notReady":
                starting = nil
                problem = T("휴대폰에서 Soras 앱을 열어 둔 채로 다시 눌러 주세요")
            case "offline":
                starting = nil
                problem = T("PC가 오프라인입니다")
            case "notPaired":
                starting = nil
                problem = T("이 PC는 아직 페어링되지 않았습니다. 휴대폰에서 페어링해 주세요")
            default:
                starting = nil
                problem = T("PC를 찾지 못했습니다")
            }
        case "error":
            starting = nil
            problem = j["message"] as? String ?? ""
        default:
            break
        }
    }
}

// MARK: - Window

final class PhoneBrowseWindow: NSWindow {
    static let size = NSSize(width: 980, height: 640)
    /// Set while it starts over a picture that covers the whole screen (notch strip included): macOS would push it below the menu bar
    var unconstrained = false
    override func constrainFrameRect(_ r: NSRect, to s: NSScreen?) -> NSRect {
        unconstrained ? r : super.constrainFrameRect(r, to: s)
    }

    init(model: PhoneBrowseModel, settings: ChromeModel, back: @escaping () -> Void) {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isOpaque = true
        backgroundColor = BrowseColors.page
        isReleasedWhenClosed = false
        title = "Soras"
        contentMinSize = NSSize(width: 760, height: 520)
        // Soras's own window buttons (grey, coloured under the pointer), drawn by the view
        for b: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] { standardWindowButton(b)?.isHidden = true }
        let view = PhoneBrowseView(m: model, settings: settings, back: back) { [weak self] a in
            switch a {
            case .close: self?.performClose(nil)
            case .minimize: self?.miniaturize(nil)
            case .fullscreen: self?.zoom(nil)   // fills the screen (the picture window is the one that goes full screen)
            }
        }
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        contentView = host
        center()
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// A piece of the page that comes in a moment after the one before it, from a little below (the computer's
/// name, its button, its apps: when the phone has told about it, or another computer is picked)
struct CascadeIn: ViewModifier {
    let index: Int
    /// (read when the piece appears: off, it is simply there)
    let on: Bool
    @State private var shown = false
    func body(content: Content) -> some View {
        content.opacity(shown ? 1 : 0).offset(y: shown ? 0 : 16)
            .onAppear {
                guard !shown else { return }
                guard on, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { shown = true; return }
                let wait = index < 14 ? 0.03 + Double(index) * 0.05 : 0
                withAnimation(.spring(response: 0.5, dampingFraction: 0.84).delay(wait)) { shown = true }
            }
    }
}

enum BrowseColors {
    /// Moonlight's sidebar
    static let sidebar = NSColor.selucidGrey
    /// The page beside it, a little deeper
    static let page = NSColor(name: "selumenBrowsePage") {
        $0.selucidDark ? NSColor(red: 0.098, green: 0.098, blue: 0.106, alpha: 1)
                       : NSColor(red: 0.955, green: 0.955, blue: 0.962, alpha: 1)
    }
    static let runGreen = Color(red: 0.19, green: 0.82, blue: 0.35)
}

// MARK: - Views

/// The bar of glass along the top of the window while a session is being fetched: the same as the stream
/// window's own title bar (solid at the very top, thinning out downwards), so the picture's window is
/// already half there. Nothing is on it and it takes no clicks.
struct BrowseLoadingBar: View {
    var body: some View {
        let solid: CGFloat = 30, height: CGFloat = 64
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .glassEffect(.regular, in: .rect)
            .mask(LinearGradient(stops: [
                .init(color: .black, location: 0),
                .init(color: .black.opacity(0.85), location: solid / height * 0.7),
                .init(color: .clear, location: 1),
            ], startPoint: .top, endPoint: .bottom))
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: GlassStage.radius, topTrailingRadius: GlassStage.radius, style: .continuous))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct PhoneBrowseView: View {
    @ObservedObject var m: PhoneBrowseModel
    @ObservedObject var settings: ChromeModel
    let back: () -> Void
    let windowAction: (WindowAction) -> Void
    /// The start button turns into the picture window's pill
    @Namespace private var ns
    /// The settings: in the window at all / how far they have grown out of the gear (0 = the gear, 1 = the whole
    /// window) / what is on them is there
    @State private var settingsUp = false
    @State private var reveal: CGFloat = 0
    @State private var settingsShown = false
    /// … and has slid into its place / what was on the window before has slid away to the left
    @State private var settingsPlaced = false
    @State private var pushed = false
    /// Where the gear of "설정 닫기" is in the window
    @State private var closeGear = CGRect.zero
    static let sidebarWidth: CGFloat = 240
    /// How what slides in or back lands: a little past its place and back, like jelly
    static var jelly: Animation { .spring(response: 0.5 * SLOW, dampingFraction: 0.55) }

    var body: some View {
        ZStack(alignment: .top) {
            // (taken out entirely while the window turns into the picture or back: it moves lightly then)
            if !m.launching {
                HStack(spacing: 0) {
                    // (for the settings what is in the two blocks slides away to the left, each inside its block)
                    BrowseSidebar(m: m)
                        .frame(width: Self.sidebarWidth)
                        .modifier(PushedAway(on: pushed))
                        .clipped()
                        .background(Color(nsColor: BrowseColors.sidebar))
                    BrowsePage(m: m, settings: settings, ns: ns)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .modifier(PushedAway(on: pushed))
                        .clipped()
                        .background(Color(nsColor: BrowseColors.page))
                }
                // fades away and in (the window is glass meanwhile: glass_stage.swift)
                .transition(.opacity.animation(.easeInOut(duration: 0.4 * SLOW)))
                // (under the settings: not there for the keyboard or VoiceOver either)
                .accessibilityHidden(settingsShown)
            }
            if m.launching && m.loadingBar {
                BrowseLoadingBar().transition(.move(edge: .top).combined(with: .opacity))
            }
            if m.launching {
                BrowseGhostPill()
                    .matchedGeometryEffect(id: "launch", in: ns)
                    .frame(width: m.pillSize.width, height: m.pillSize.height)
                    .padding(.top, 6)
            }
            if settingsUp {
                settingsLayer
                // the way out, at the top right: the gear that was pressed flies up into it, and back out of it
                SettingsCloseButton(shown: settingsShown, progress: reveal, close: { closeSettings() }, gear: $closeGear)
                    .padding(.top, 10).padding(.trailing, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .allowsHitTesting(settingsShown)
                    .accessibilityHidden(!settingsShown)
                FlyingGear(from: m.gearFrame, to: closeGear, progress: reveal)
            }
            // window buttons and the way back to the first screen, as on Moonlight's window
            MoonlightCorner(canFullscreen: true, action: windowAction, back: back, top: 11)
                .opacity(m.launching ? 0 : 1)
        }
        .coordinateSpace(name: "browse")
        .ignoresSafeArea()
        .onAppear {
            if settings.open == .settings { settingsUp = true; reveal = 1; settingsShown = true; settingsPlaced = true; pushed = true }
            // the settings' views are made a moment after the window is there, unseen (nothing of them shows at
            // reveal 0), and kept from then on: made at the press of the gear, they held its motion back
            // (70 ms and more on a slow Mac)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if !settingsUp { settingsUp = true } }
        }
        .onChange(of: settings.open) { _, now in if now == .settings { growSettings() } else { shrinkSettings() } }
        .alert(T("PC에서 다른 앱이 실행 중입니다"), isPresented: Binding(get: { m.ask != nil }, set: { if !$0 { m.ask = nil } }),
               presenting: m.ask) { a in
            Button(T("종료하고 시작")) { m.start(a.app, on: a.host, quitOther: true) }
            Button(T("취소"), role: .cancel) {}
        } message: { a in
            Text(T("%@을(를) 종료하고 %@을(를) 시작합니다.", a.running.isEmpty ? T("실행 중인 앱") : a.running, a.app.name))
        }
        .alert(T("세션을 종료할까요?"), isPresented: $m.askEnd) {
            Button(T("세션 종료"), role: .destructive) { m.endSession() }
            Button(T("취소"), role: .cancel) {}
        } message: {
            Text(T("스트리밍을 끝내고 PC에서 실행 중인 앱도 종료합니다."))
        }
    }

    private func closeSettings() { withAnimation(ChromeModel.spring) { settings.open = nil } }

    /// The gear was pressed: the settings' surface grows out of it until it is the whole window (the sidebar's
    /// part and the page's part of it land exactly on those), and what is on it comes in on the way
    private func growSettings() {
        settingsUp = true
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            reveal = 1
            settingsPlaced = true
            pushed = true
            withAnimation(.easeOut(duration: 0.18)) { settingsShown = true }
            return
        }
        reveal = 0
        settingsShown = false
        settingsPlaced = false
        DispatchQueue.main.async {
            // what is there slides away to the left; the surface grows out of the gear; what is on the settings
            // slides in from the right and lands like jelly
            withAnimation(.easeIn(duration: 0.2 * SLOW)) { pushed = true }
            withAnimation(.spring(response: 0.5 * SLOW, dampingFraction: 0.86)) { reveal = 1 }
            withAnimation(.easeOut(duration: 0.2 * SLOW).delay(0.12 * SLOW)) { settingsShown = true }
            withAnimation(Self.jelly.delay(0.12 * SLOW)) { settingsPlaced = true }
        }
    }

    /// … and the same backwards: what is on it goes, the surface goes back into the gear
    private func shrinkSettings() {
        guard settingsUp else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            pushed = false
            withAnimation(.easeOut(duration: 0.15)) { settingsShown = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                if settings.open != .settings { reveal = 0; settingsPlaced = false }   // (the views stay, unseen)
            }
            return
        }
        // what is on the settings slides away to the right, the surface goes back into the gear, and what was
        // there before slides back from the left, landing like jelly too
        withAnimation(.easeIn(duration: 0.18 * SLOW)) { settingsShown = false; settingsPlaced = false }
        withAnimation(Self.jelly.delay(0.1 * SLOW)) { pushed = false }
        withAnimation(.spring(response: 0.44 * SLOW, dampingFraction: 0.9)) { reveal = 0 }   // (the views stay, unseen)
    }

    /// The phone app's settings, as the whole window: categories where the computers were, the chosen one where
    /// the computer's page was
    private var settingsLayer: some View {
        let shape = RevealShape(from: m.gearFrame, progress: reveal)
        return SettingsFill(m: settings, p: settings.phone, sidebarWidth: Self.sidebarWidth, shown: settingsShown,
                            placed: settingsPlaced, closeRoom: 112)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { shape.stroke(Color.ink.opacity(0.14), lineWidth: 1).allowsHitTesting(false) }
            .clipShape(shape)
            .shadow(color: .black.opacity(reveal < 1 ? 0.35 : 0), radius: 18, y: 6)
            .modifier(RevealFade(progress: reveal))
            .allowsHitTesting(settingsShown)
            .accessibilityHidden(!settingsShown)   // (kept while closed: not there for VoiceOver then)
    }
}

/// What is on the window, slid away to the left for the settings (and small, so that it lands like jelly on its way back)
private struct PushedAway: ViewModifier {
    var on: Bool
    func body(content: Content) -> some View {
        content
            .scaleEffect(on ? SettingsFill.small : 1)
            .offset(x: on ? -48 : 0)
            .opacity(on ? 0 : 1)
    }
}

/// What the start button turns into on its way to the picture window: the pill at the top
struct BrowseGhostPill: View {
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(Color.orange).frame(width: 8, height: 8)
            Text(T("연결 중…")).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
            Spacer(minLength: 0)
            Image(systemName: "speaker.wave.2.fill").font(.system(size: 13, weight: .medium))
            Image(systemName: "gearshape.fill").font(.system(size: 13, weight: .medium))
            Image(systemName: "power").font(.system(size: 13, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Capsule().fill(Color.white.opacity(0.14)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        .clipShape(Capsule())
    }
}

/// Moonlight's host icon: a rounded square in the host's colour, its symbol on it
struct BrowseHostIcon: View {
    var size: CGFloat
    var muted = false
    var onAccent = false
    var body: some View {
        let tint = Color.blue
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
                .fill(onAccent ? Color.white.opacity(0.9) : tint.opacity(0.16))
            Image(systemName: "pc").font(.system(size: size * 0.5, weight: .medium)).foregroundStyle(tint)
        }
        .frame(width: size, height: size)
        .saturation(muted ? 0.35 : 1)
        .opacity(muted ? 0.8 : 1)
    }
}

struct BrowseSidebar: View {
    @ObservedObject var m: PhoneBrowseModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 50)   // the window's buttons and the way back
            Text(T("휴대폰의 PC")).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 18).padding(.bottom, 6)
            ScrollView(.vertical) {
                VStack(spacing: 2) {
                    ForEach(m.hosts) { h in
                        BrowseHostRow(h: h, m: m, selected: h.id == m.selected) {
                            withAnimation(.smooth(duration: 0.2)) { m.select(h.id) }
                        }
                    }
                }
                .padding(.horizontal, 10)
            }
            .scrollIndicators(.never)
            Spacer(minLength: 0)
            BrowsePhoneCard(m: m).padding(10)
        }
    }
}

/// Bottom of the sidebar: the phone, how it is plugged in, its Soras app, and its screen
struct BrowsePhoneCard: View {
    @ObservedObject var m: PhoneBrowseModel

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                Image(systemName: m.linked ? "iphone.gen3" : "iphone.slash")
                    .font(.system(size: 15, weight: .medium)).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(m.link?.model ?? (m.linked ? T("휴대폰") : T("휴대폰 연결 안 됨")))
                        .font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    HStack(spacing: 5) {
                        Circle().fill(state.color).frame(width: 6, height: 6)
                        Text(state.text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                    }
                    .help(state.help)
                }
                Spacer(minLength: 0)
            }
            if let l = m.link {
                line(l.wireless ? "wifi" : "cable.connector",
                     l.wireless ? T("무선") : (l.cable.isEmpty ? T("유선") : T("유선") + " · " + l.cable))
            }
            if m.linked && m.heard {
                Divider().opacity(0.6)
                HStack(spacing: 9) {
                    Image(systemName: m.screenOff ? "iphone.slash" : "iphone.gen3")
                        .font(.system(size: 12, weight: .medium)).frame(width: 18)
                        .contentTransition(.symbolEffect(.replace))
                    Text(T("휴대폰 화면 끄기")).font(.system(size: 12, weight: .medium))
                    Spacer(minLength: 4)
                    Toggle("", isOn: Binding(get: { m.screenOff }, set: { m.setScreenOff($0) }))
                        .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                        .accessibilityLabel(T("휴대폰 화면 끄기"))
                }
                .help(T("Mac과 연결된 동안 휴대폰 화면을 검게 끕니다(배터리·발열 절약). 끄면 휴대폰 화면이 바로 다시 켜집니다."))
                if m.lockOk {
                    lockRow.transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.ink.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.ink.opacity(0.08), lineWidth: 0.5))
        .animation(.easeInOut(duration: 0.2), value: m.screenOff)
        .animation(.easeInOut(duration: 0.25), value: m.lockOk)
    }

    /// Only while the phone allows connecting when locked: it can be switched off here, never on
    private var lockRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                Image(systemName: m.lockDraft ? "lock.open.fill" : "lock.fill")
                    .font(.system(size: 12, weight: .medium)).frame(width: 18)
                    .contentTransition(.symbolEffect(.replace))
                Text(T("잠긴 휴대폰에서도 연결")).font(.system(size: 12, weight: .medium))
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(get: { m.lockDraft }, set: { m.lockDraft = $0 }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                    .disabled(m.lockApplying)
                    .accessibilityLabel(T("잠긴 휴대폰에서도 연결"))
            }
            .help(T("휴대폰이 잠겨 있어도 Mac이 깨워서 잠금 화면 위에서 연결합니다. 다시 켜는 것은 휴대폰에서만 할 수 있습니다."))
            if !m.lockDraft {
                HStack(spacing: 8) {
                    Text(T("적용하면 다시 켜는 것은 휴대폰에서만 할 수 있습니다"))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    SoftButton { m.applyLockOff() } label: {
                        Group {
                            if m.lockApplying { ProgressView().controlSize(.mini) } else { Text(T("적용")) }
                        }
                        .font(.system(size: 11.5, weight: .semibold)).padding(.horizontal, 12).frame(height: 24)
                    }
                    .disabled(m.lockApplying)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: m.lockDraft)
    }

    private func line(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).font(.system(size: 11.5, weight: .medium)).frame(width: 18)
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
        }
    }

    private var state: (text: String, color: Color, help: String) {
        if !m.linked, let p = m.link?.problem, !p.isEmpty {
            return (p, .orange, p == LauncherLink.notAllowed ? LauncherLink.allowSteps : LauncherLink.debuggingSteps)
        }
        if !m.linked { return (T("USB 케이블을 연결해 주세요"), .gray, "") }
        if !m.heard { return (T("Soras 앱 응답 기다리는 중"), .orange, "") }
        if m.streamLive { return (T("스트리밍 중"), .green, "") }
        if m.ready { return (T("Soras 앱 준비됨"), .green, "") }
        if m.lockedOut { return (T("휴대폰이 잠겨 있음"), .orange, PhoneBrowseModel.unlockHint) }
        return (T("Soras 앱 대기 중"), .yellow,
                T("휴대폰에서 Soras 앱이 화면 뒤에 있습니다. 스트리밍을 시작하면 자동으로 앞으로 꺼냅니다."))
    }
}

struct BrowseHostRow: View {
    let h: BrowseHost
    @ObservedObject var m: PhoneBrowseModel
    let selected: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                BrowseHostIcon(size: 32, muted: !h.online, onAccent: selected)
                VStack(alignment: .leading, spacing: 1) {
                    Text(h.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(subtitle).font(.system(size: 11)).lineLimit(1)
                        .foregroundStyle(selected ? Color.white.opacity(0.8) : Color.secondary)
                }
                Spacer(minLength: 0)
                if h.online && h.running != 0 {
                    ZStack {
                        Circle().fill(selected ? Color(red: 28 / 255, green: 128 / 255, blue: 58 / 255) : Color.green)
                        Image(systemName: "play.fill").font(.system(size: 7, weight: .bold)).foregroundStyle(.white)
                    }
                    .frame(width: 15, height: 15)
                } else if h.online && !h.paired {
                    Image(systemName: "link.badge.plus").foregroundStyle(selected ? Color.white : .orange)
                }
            }
            .foregroundStyle(selected ? Color.white : Color.primary)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Color.accentColor : Color.ink.opacity(hover ? 0.07 : 0)))
            .opacity(h.online || selected ? 1 : 0.62)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }

    private var subtitle: String {
        if !m.linked { return m.unlinkedText(h) }
        switch h.state {
        case "ONLINE":
            if !h.paired { return T("페어링 필요") }
            if let r = m.runningName(h) { return T("실행 중: %@", r) }
            return T("온라인")
        case "OFFLINE": return T("오프라인")
        default: return T("확인 중…")
        }
    }
}

struct BrowsePage: View {
    @ObservedObject var m: PhoneBrowseModel
    @ObservedObject var settings: ChromeModel
    let ns: Namespace.ID

    /// Which of the things below is shown (one fades into the next when this changes)
    private var phase: String {
        if m.opening && !m.heard { return "opening" }
        if m.tooOld && !m.heard { return "old" }
        if !m.linked, let p = m.link?.problem, !p.isEmpty { return "problem" }
        if !m.linked { return "unlinked" }
        if !m.heard { return "loading" }
        if m.lockedOut && !m.streamLive { return "locked" }
        if m.hosts.isEmpty { return "empty" }
        return "host"
    }

    var body: some View {
        ZStack {
            content.transition(.opacity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.smooth(duration: 0.35), value: phase)
        .font(.system(size: 13))
    }

    @ViewBuilder private var content: some View {
        Group {
            if m.opening && !m.heard {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(T("휴대폰에서 Soras 앱을 여는 중…")).foregroundStyle(.secondary)
                }
            } else if m.tooOld && !m.heard {
                notice(symbol: "exclamationmark.arrow.circlepath", T("휴대폰의 Soras 앱이 응답하지 않습니다"),
                       T("휴대폰에서 Soras 앱을 열거나 최신 버전을 설치해 주세요"), github: true, retry: true)
            } else if !m.linked, let p = m.link?.problem, !p.isEmpty {
                notice(symbol: "exclamationmark.triangle", p,
                       p == LauncherLink.notAllowed ? LauncherLink.allowSteps : LauncherLink.debuggingSteps)
            } else if !m.linked {
                notice(symbol: "iphone.slash", PhoneSettingsModel.notLinked, T("휴대폰에서 Soras를 실행해 주세요"), github: true, retry: true)
            } else if !m.heard {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(T("휴대폰에서 PC 목록을 불러오는 중…")).foregroundStyle(.secondary)
                }
            } else if m.lockedOut && !m.streamLive {
                notice(symbol: "lock.iphone", T("휴대폰이 잠겨 있습니다"), PhoneBrowseModel.unlockHint)
            } else if m.hosts.isEmpty {
                notice(symbol: "desktopcomputer", T("휴대폰에 등록된 PC가 없습니다"), T("휴대폰의 Soras 앱에서 PC를 추가해 주세요"))
            } else if let h = m.host {
                BrowseHostPage(m: m, settings: settings, h: h, ns: ns)
                    .id(h.id)
            }
        }
    }

    private func notice(symbol: String, _ title: String, _ sub: String, github: Bool = false, retry: Bool = false) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.system(size: 15, weight: .semibold))
            Text(sub).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            HStack(spacing: 8) {
                if retry {
                    SoftButton { m.retry() } label: {
                        Text(T("다시 시도")).font(.system(size: 12, weight: .medium)).padding(.horizontal, 14).frame(height: 26)
                    }
                }
                if github {
                    SoftButton { NSWorkspace.shared.open(SorasLinks.android) } label: {
                        HStack(spacing: 6) {
                            GitHubMark().fill(Color.ink.opacity(0.94)).frame(width: 13, height: 13)
                            Text(T("Android 앱 받기")).font(.system(size: 12, weight: .medium))
                        }
                        .padding(.horizontal, 12).frame(height: 26)
                    }
                }
            }
            .padding(.top, 4)
        }
        .multilineTextAlignment(.center)
        .padding(40)
    }
}

/// One computer: Moonlight's hero (big name, the start button) and its apps as posters
struct BrowseHostPage: View {
    @ObservedObject var m: PhoneBrowseModel
    @ObservedObject var settings: ChromeModel
    let h: BrowseHost
    let ns: Namespace.ID

    var body: some View {
        GeometryReader { g in
            let column = min(g.size.width - 80, 1160)
            let heroHeight = min(500, max(340, g.size.width * 0.36))
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 34) {
                    hero(width: g.size.width, height: heroHeight, column: column)
                    appsSection(column: column)
                        .frame(width: column, alignment: .leading)
                        .frame(maxWidth: .infinity)
                }
                .padding(.bottom, 60)
            }
            .scrollIndicators(.automatic)
        }
    }

    // MARK: hero

    private func hero(width: CGFloat, height: CGFloat, column: CGFloat) -> some View {
        ZStack(alignment: .bottomLeading) {
            backdrop(width: width, height: height)
            VStack(alignment: .leading, spacing: 12) {
                BrowseHostIcon(size: 60, muted: !h.online)
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                    .modifier(CascadeIn(index: 0, on: !m.quiet))
                Text(h.name).font(.system(size: 46, weight: .heavy)).foregroundStyle(.white).lineLimit(2)
                    .shadow(color: .black.opacity(0.45), radius: 8)
                    .modifier(CascadeIn(index: 1, on: !m.quiet))
                Text(status).font(.system(size: 15, weight: .medium)).foregroundStyle(.white.opacity(0.82))
                    .contentTransition(.opacity)
                    .modifier(CascadeIn(index: 2, on: !m.quiet))
                // the start button and the gear fly up into the picture window's pill together
                ZStack(alignment: .leading) {
                    if m.launching {
                        controls.hidden()
                    } else {
                        controls.matchedGeometryEffect(id: "launch", in: ns)
                    }
                }
                .padding(.top, 8)
                .modifier(CascadeIn(index: 3, on: !m.quiet))
                if !m.problem.isEmpty {
                    Label(m.problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.orange)
                        .transition(.opacity)
                } else if !m.note.isEmpty {
                    Label(m.note, systemImage: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.green)
                        .transition(.opacity)
                }
            }
            .padding(.leading, max(40, (width - column) / 2)).padding(.trailing, 40).padding(.bottom, 44)
        }
        .frame(width: width, height: height)
        .clipped()
        .environment(\.colorScheme, .dark)
        .animation(.smooth(duration: 0.2), value: m.problem)
        .animation(.smooth(duration: 0.2), value: m.note)
        .animation(.smooth(duration: 0.2), value: m.streamLive)
        .animation(.smooth(duration: 0.3), value: h.state)
        .animation(.smooth(duration: 0.3), value: h.paired)
    }

    private func backdrop(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            Color(white: 0.09)
            if let a = runningArt {
                Image(nsImage: a).resizable().scaledToFill()
                    .frame(width: width, height: height)
                    .blur(radius: 28).opacity(0.55)
                    .transition(.opacity)
            } else {
                LinearGradient(colors: [.white.opacity(0.14), .white.opacity(0.04)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "pc").font(.system(size: 220, weight: .ultraLight)).foregroundStyle(.white.opacity(0.22))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .padding(.trailing, 90)
            }
            RadialGradient(stops: [.init(color: .black.opacity(h.online ? 0.5 : 0.55), location: 0),
                                   .init(color: .black.opacity(h.online ? 0.32 : 0.38), location: 0.45),
                                   .init(color: .black.opacity(0.08), location: 0.8),
                                   .init(color: .clear, location: 1)],
                           center: UnitPoint(x: 0.18, y: 0.62), startRadius: 0, endRadius: min(width * 0.42, 720))
        }
        .frame(width: width, height: height)
        .animation(.easeInOut(duration: 0.3), value: runningArt != nil)
    }

    private var runningArt: NSImage? { h.running != 0 ? m.art["\(h.id)/\(h.running)"] : nil }

    private var status: String {
        if !m.linked { return m.unlinkedText(h) }
        switch h.state {
        case "ONLINE":
            var s = T("온라인")
            if let r = m.runningName(h) { s += " · " + T("실행 중: %@", r) }
            if !h.paired { s += " · " + T("페어링 필요") }
            return s
        case "OFFLINE": return T("오프라인")
        default: return T("확인 중…")
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            primary
            // a session is running on the phone: it can be ended from here too (asked once more first)
            if m.streamLive || m.ending {
                Button { m.askEnd = true } label: {
                    HStack(spacing: 7) {
                        if m.ending { ProgressView().controlSize(.small).tint(.white) } else { Image(systemName: "power") }
                        Text(m.ending ? T("종료 중…") : T("세션 종료"))
                    }
                }
                .buttonStyle(BrowseSecondaryStyle())
                .disabled(m.ending)
                .help(T("스트리밍을 끝내고 PC에서 실행 중인 앱도 종료합니다"))
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
            gear
        }
    }

    /// The phone app's settings; they grow out of this button until they fill the window (PhoneBrowseView)
    private var gear: some View {
        let open = settings.open == .settings
        return Button { withAnimation(.spring(response: 0.4, dampingFraction: 0.7)) { settings.open = .settings } } label: {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .rotationEffect(.degrees(open ? 90 : 0))
                .frame(width: 46, height: 46)
                .background {
                    Circle().fill(.white.opacity(0.09))
                        .overlay(Circle().strokeBorder(.white.opacity(0.1), lineWidth: 0.5))
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("browse")) } action: { m.gearFrame = $0 }
        .help(T("Soras 전체 설정"))
        .accessibilityLabel(T("Soras 전체 설정"))
    }

    @ViewBuilder private var primary: some View {
        let app = m.mainApp(h)
        let busy = m.starting?.host == h.id
        Button {
            if m.streamLive { m.onBackToStream() } else if let app { m.start(app, on: h.id) }
        } label: {
            HStack(spacing: 8) {
                if m.streamLive {
                    Image(systemName: "play.rectangle.fill")
                    Text(T("스트리밍 화면으로 돌아가기"))
                } else if busy {
                    ProgressView().controlSize(.small).tint(.black)
                    Text(T("연결 중…"))
                } else if !h.online {
                    Image(systemName: h.state == "OFFLINE" ? "moon.zzz.fill" : "hourglass")
                    Text(h.state == "OFFLINE" ? T("오프라인") : T("확인 중…"))
                } else if !h.paired {
                    Image(systemName: "link")
                    Text(T("페어링 필요"))
                } else if h.running != 0, let r = m.runningName(h) {
                    Image(systemName: "play.fill")
                    Text(T("%@ 이어하기", r))
                } else {
                    Image(systemName: "play.fill")
                    Text(T("스트리밍 시작"))
                }
            }
        }
        .buttonStyle(BrowsePrimaryStyle())
        .disabled(!m.streamLive && (busy || !h.online || !h.paired || app == nil || m.starting != nil))
    }

    // MARK: apps

    @ViewBuilder private func appsSection(column: CGFloat) -> some View {
        let list = m.apps[h.id]
        VStack(alignment: .leading, spacing: 16) {
            Text(T("앱")).font(.system(size: 22, weight: .bold))
                .modifier(CascadeIn(index: 4, on: !m.quiet))
            if !h.online {
                Text(T("PC가 켜지면 앱 목록이 나타납니다")).foregroundStyle(.secondary)
            } else if let why = m.appsProblem[h.id], list?.isEmpty ?? true {
                HStack(spacing: 10) {
                    Text(T("앱 목록을 받지 못했습니다: %@", why)).foregroundStyle(.secondary)
                    SoftButton { m.loadApps(h.id, again: true) } label: {
                        Text(T("다시 시도")).font(.system(size: 12, weight: .medium)).padding(.horizontal, 14).frame(height: 26)
                    }
                }
            } else if let list {
                let factor = 1 + 0.35 * min(max((column - 800) / 360, 0), 1)
                let tile = 132 * factor
                LazyVGrid(columns: [GridItem(.adaptive(minimum: tile, maximum: tile), spacing: 24, alignment: .top)],
                          alignment: .leading, spacing: 28) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, a in
                        BrowsePoster(app: a, art: m.art["\(h.id)/\(a.id)"], running: h.running == a.id,
                                     starting: m.starting?.host == h.id && m.starting?.app == a.id, width: tile) {
                            m.start(a, on: h.id)
                        }
                        .disabled(!h.paired || m.starting != nil || m.streamLive)
                        .modifier(CascadeIn(index: 5 + i, on: !m.quiet))
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }
}

struct BrowsePoster: View {
    let app: BrowseApp
    let art: NSImage?
    let running: Bool
    let starting: Bool
    let width: CGFloat
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    if let art {
                        Image(nsImage: art).resizable().scaledToFill()
                    } else {
                        Color(white: 0.18)
                        Text(String(app.name.prefix(1))).font(.system(size: 34, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    if starting {
                        Color.black.opacity(0.45)
                        ProgressView().controlSize(.regular).tint(.white)
                    }
                }
                .frame(width: width, height: width / 0.75)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(hover && enabled ? 0.30 : 0.16), radius: hover && enabled ? 14 : 7, y: hover && enabled ? 8 : 3)
                .offset(y: hover && enabled ? -2 : 0)
                HStack(spacing: 5) {
                    if running {
                        Image(systemName: "play.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(BrowseColors.runGreen)
                    }
                    Text(app.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                }
                .frame(width: width)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.smooth(duration: 0.18), value: hover)
        .help(running ? T("%@ 이어하기", app.name) : T("%@ 시작", app.name))
    }
}

/// The see-through capsules beside it
struct BrowseSecondaryStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 20).frame(height: 46)
            .background(Capsule().fill(.white.opacity(configuration.isPressed ? 0.16 : 0.09)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.1), lineWidth: 0.5))
            .opacity(enabled ? 1 : 0.6)
            .contentShape(Capsule())
    }
}

/// Moonlight's white capsule
struct BrowsePrimaryStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 26).frame(height: 46)
            .background(Capsule().fill(.white))
            .opacity(configuration.isPressed ? 0.78 : enabled ? 1 : 0.5)
            .contentShape(Capsule())
    }
}
