import SwiftUI
import UIKit

@main
struct ProofApp: App {
    var body: some Scene { WindowGroup { ProofView() } }
}

enum Mode: String, CaseIterable {
    case clip = "Clip for Soras", speed = "Speed test"
}

@MainActor
final class ProofModel: ObservableObject {
    @Published var mode = Mode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .clip {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "mode"); if running { start() } }
    }
    @Published private(set) var speed = ProofSender.Status()
    @Published private(set) var clip = ClipPhone.Status()
    @Published private(set) var problem: String?
    /// When the app came and went, kept across launches: a restart shows as another "opened"
    @Published private(set) var events = UserDefaults.standard.stringArray(forKey: "events") ?? []
    private let sender = ProofSender()
    private var player: ClipPhone?
    private var running = false
    private var timer: Timer?

    init() { log("opened") }

    func log(_ what: String) {
        events = Array((events + [Date.now.formatted(date: .omitted, time: .standard) + "  " + what]).suffix(8))
        UserDefaults.standard.set(events, forKey: "events")
    }

    func appear() {
        // The design's requirement: the iPhone must not lock by itself while Soras is open.
        UIApplication.shared.isIdleTimerDisabled = true
        guard !running else { return }
        running = true
        log("on screen")
        start()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.speed = self.sender.status
                if let p = self.player { self.clip = p.status }
            }
        }
    }

    /// iOS may reclaim the sockets while the app is away, so they are closed now and opened again on return.
    func background() {
        guard running else { return }
        running = false
        log("left the screen")
        timer?.invalidate()
        sender.stop(); player?.stop()
    }

    private func start() {
        sender.stop(); player?.stop()
        if mode == .speed { problem = sender.start(); return }
        if player == nil, let file = Bundle.main.url(forResource: "clip", withExtension: "soras"), let clip = Clip(file: file) {
            player = ClipPhone(clip: clip)
        }
        problem = player.map { $0.start() } ?? "No clip in the app: run usbproof make-clip, then build again"
    }
}

struct ProofView: View {
    @StateObject private var model = ProofModel()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(spacing: 16) {
            Text("Soras USB proof").font(.title2.bold())
            Picker("Mode", selection: $model.mode) { ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) } }
                .pickerStyle(.segmented)
            if let problem = model.problem {
                Text(problem).foregroundStyle(.red)
            } else if model.mode == .clip {
                state(model.clip.streaming ? "Playing on the Mac" : model.clip.linked ? "Connected to Soras" : "Waiting for Soras", on: model.clip.linked)
                Text("\(model.clip.frames) frames sent, fell behind \(model.clip.skipped) times")
                Text("From the Mac: \(model.clip.keys) keys, \(model.clip.clicks) clicks, \(model.clip.moves) moves")
                Text(model.clip.last).foregroundStyle(.secondary)
            } else {
                state(model.speed.connected ? "Sending to the Mac" : "Waiting for the Mac", on: model.speed.connected)
                Text("\(model.speed.kbps / 1000) Mbps at \(model.speed.fps) fps, \(model.speed.frames) frames")
            }
            VStack(alignment: .leading) { ForEach(Array(model.events.enumerated()), id: \.offset) { Text($1) } }
                .font(.footnote).foregroundStyle(.secondary)
        }
        .monospacedDigit()
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .preferredColorScheme(.dark)
        .onChange(of: phase, initial: true) { _, now in
            if now == .active { model.appear() }
            if now == .background { model.background() }
        }
    }

    private func state(_ text: String, on: Bool) -> some View {
        Text(text).foregroundStyle(on ? .green : .secondary)
    }
}
