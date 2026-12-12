// Selucid: the first screen. The app is three things in one (a fourth has its place kept):
//   - Moonlight: moonlight-macos-enhanced, the program this code is loaded into (moonlight.swift), connects to the PC directly;
//   - Android: the picture a phone running Soras passes on over USB (most of this folder);
//   - scrcpy: mirrors and controls any Android phone over adb (scrcpy.swift);
//   - Sunshine: the host, to come (its card is there, nothing behind it yet).
// This window asks which one to start, with as few words as possible: the app's name and four cards
// (a sign and a name each) in two columns: Moonlight over Sunshine, Soras over scrcpy. Between the
// two phone cards is the switch for starting one of them by itself as soon as its phone is found:
// switched on it becomes one block with the card it starts (the card grows over it, and the screen in
// the card's sign lights in the switch's blue), and an arrow moves it to the other.

import AppKit
import Combine
import SwiftUI

enum LaunchChoice { case moonlight, phone, scrcpy }

final class LauncherModel: ObservableObject {
    /// The Soras app on a phone answers over USB
    @Published var phoneFound = false
    /// Start the Android side by itself when the phone app is found
    @Published var autoStart = UserDefaults.standard.bool(forKey: "autoStartPhone") {
        didSet { UserDefaults.standard.set(autoStart, forKey: "autoStartPhone"); if autoStart != oldValue { autoChanged() } }
    }
    /// Which one starts by itself (the switch is joined to that card): the Soras side or scrcpy
    @Published var autoTarget: LaunchChoice = UserDefaults.standard.string(forKey: "autoStartTarget") == "scrcpy" ? .scrcpy : .phone {
        didSet {
            UserDefaults.standard.set(autoTarget == .scrcpy ? "scrcpy" : "phone", forKey: "autoStartTarget")
            if autoTarget != oldValue { autoChanged() }
        }
    }
    /// With "start by itself": straight into the stream (Soras: the picture, scrcpy: the mirror) instead of
    /// the screen where it is picked (Soras: the computers, scrcpy: its options)
    @Published var autoStream = UserDefaults.standard.bool(forKey: "autoStartStream") {
        didSet { UserDefaults.standard.set(autoStream, forKey: "autoStartStream"); if autoStream != oldValue { autoChanged() } }
    }
    /// The switch or its side was changed (by hand: nothing else changes them)
    var autoChanged: () -> Void = {}
    /// A word for a card that does nothing yet; goes by itself
    @Published var notice = ""
    /// The one that is being opened right now (the window is about to go)
    @Published var starting: LaunchChoice?
    @Published var problem = ""
    /// The window is growing into the Android picture: everything on it goes, black comes
    @Published var leaving = false
    /// … or into the scrcpy screen, which is glass like this one: everything goes, nothing comes
    @Published var leavingDark = true
    /// A phone that scrcpy can use is there (adb sees it): 0 none, 1 over USB, 2 wireless, 3 not allowed on the phone yet
    @Published var adbPhone = 0
    /// The phone that is plugged in or reachable (adb sees it ready); nil = none
    @Published var link: LauncherLink?
    /// The strip under the cards that says how the phone is connected is out (the window grew down for it)
    @Published var linkShown = false
    var choose: (LaunchChoice) -> Void = { _ in }
}

/// How the phone is connected, as the first screen shows it
struct LauncherLink: Equatable {
    var model: String
    var wireless: Bool
    /// "USB 2.0 (High Speed) · 480 Mbps"; "" = not known
    var cable: String
    /// What the phone still has to do before the Mac can use it ("" = nothing)
    var problem = ""
}

extension LauncherLink {
    static let debuggingOff = T("휴대폰에서 USB 디버깅을 켜 주세요")
    static let notAllowed = T("휴대폰에서 이 Mac을 허용해 주세요")
    /// The steps, for where there is room for them
    static let debuggingSteps = T("휴대폰의 설정 › 개발자 옵션에서 USB 디버깅을 켜 주세요. 개발자 옵션이 없으면 설정 › 휴대전화 정보 › 소프트웨어 정보에서 빌드번호를 7번 눌러 먼저 켜 주세요.")
    static let allowSteps = T("휴대폰 화면에 뜬 “USB 디버깅을 허용하시겠습니까?” 창에서 허용을 눌러 주세요.")
}

/// Preview copies only, for measuring: SELUCID_OFF=glass,capture,still turns the glass / the screen capture / the still picture off
let DEBUG_OFF: Set<String> = PREVIEW ? Set((ProcessInfo.processInfo.environment["SELUCID_OFF"] ?? "").split(separator: ",").map(String.init)) : []

extension View {
    /// Liquid Glass; preview copies with SELUCID_OFF=glass draw a flat translucent shape instead (for measuring)
    @ViewBuilder func selGlass<S: Shape>(_ g: Glass = .regular, in shape: S) -> some View {
        if DEBUG_OFF.contains("glass") { self.background(shape.fill(Color.ink.opacity(0.1))) } else { self.glassEffect(g, in: shape) }
    }
}

extension Color {
    /// Behind every screen of Selucid (and Moonlight's pages): plain tinted grey. Nothing behind the
    /// window is captured or blurred, so it costs nothing to draw.
    static let selucidGrey = Color(nsColor: .selucidGrey)   // (light in light mode: theme.swift)
}

struct LauncherView: View {
    @ObservedObject var m: LauncherModel
    @ObservedObject private var update = UpdateCheck.shared
    /// Close / minimize, from the window's own three buttons (drawn here, like the video window's)
    var windowAction: (WindowAction) -> Void = { _ in }
    @State private var shown = false
    /// The two signs draw themselves, once the window is there
    @State private var signs = false

    /// Two columns of cards
    static let cardWidth: CGFloat = 300
    /// The right column: the two phone cards, and between them the room the switch lives in
    /// (the switch and a gap on each side of it)
    static let phoneCard: CGFloat = 224
    static let pillHeight: CGFloat = 50
    /// The second row the switch grows when it is one block with a card ("straight to the stream");
    /// the other card gives up that much height
    static let extraRow: CGFloat = 46
    static let pillGap: CGFloat = 14
    static let columnHeight = phoneCard * 2 + pillHeight + pillGap * 2
    /// The left column's two cards fill the same height
    static let tallCard = (columnHeight - 20) / 2
    static let size = CGSize(width: cardWidth * 2 + 20 + 36 * 2, height: 158 + columnHeight)
    /// The switch's blue, for the screens in the signs of the card it is joined to
    static let blue = Color.accentColor
    /// How much taller the window is with the connection strip under the cards
    static let linkExtra: CGFloat = 50 + 20 - 12
    private static let moonlightSource = URL(string: "https://github.com/skyhua0224/moonlight-macos-enhanced")!
    private static let sunshineSource = URL(string: "https://github.com/LizardByte/Sunshine")!

    /// The card the switch is one block with; nil = it stands alone between the two
    private var joined: LaunchChoice? { m.autoStart ? (m.autoTarget == .scrcpy ? .scrcpy : .phone) : nil }
    /// Where the switch is, from the top of the right column: between the cards, or right against
    /// the card it is one block with (that card has grown over it)
    private var pillY: CGFloat {
        switch joined {
        case .scrcpy: return Self.phoneCard - Self.extraRow + Self.pillGap * 2
        case .phone: return Self.phoneCard
        default: return Self.phoneCard + Self.pillGap
        }
    }
    /// The phone cards' heights: the one not joined gives the joined block room for its second row
    private func cardHeight(_ c: LaunchChoice) -> CGFloat {
        joined != nil && joined != c ? Self.phoneCard - Self.extraRow : Self.phoneCard
    }
    private var switchHeight: CGFloat { Self.pillHeight + (joined != nil ? Self.extraRow : 0) }
    /// The middle of the block (card and switch), in the switch's own frame: what happens to the card
    /// (it lifts under the pointer, it wobbles) happens to the switch about the same point
    private var blockMiddle: UnitPoint {
        let half = (Self.phoneCard + switchHeight) / 2
        switch joined {
        case .scrcpy: return UnitPoint(x: 0.5, y: half / switchHeight)
        case .phone: return UnitPoint(x: 0.5, y: (half - Self.phoneCard) / switchHeight)
        default: return .center
        }
    }
    /// The block is soft: squeezed for a moment when it forms, and it wobbles back (0 = at rest)
    @State private var squeeze: CGFloat = 0
    @State private var overPhone = false
    @State private var overScrcpy = false
    private func wobble() {
        guard joined != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        withAnimation(paced(.easeOut(duration: 0.11))) { squeeze = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11 * SLOW) {
            withAnimation(paced(.spring(response: 0.42, dampingFraction: 0.3))) { squeeze = 0 }
        }
    }
    /// The block's shape while it is squeezed (wider and flatter), for the card or the switch of it
    private func soft<V: View>(_ v: V, _ c: LaunchChoice?, anchor: UnitPoint = .center) -> some View {
        let on = c != nil && c == joined
        return v.scaleEffect(x: on ? 1 + 0.03 * squeeze : 1, y: on ? 1 - 0.045 * squeeze : 1, anchor: anchor)
    }
    /// Sunshine's card: nothing behind it yet
    private func sunshineSoon() {
        m.notice = T("Sunshine은 아직 준비 중입니다")
        let said = m.notice
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { if m.notice == said { m.notice = "" } }
    }

    /// What is on the screen comes in, and the signs draw themselves a moment later
    private func comeIn() {
        withAnimation(.spring(response: 0.55, dampingFraction: 0.82).delay(0.05)) { shown = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34 * SLOW) { signs = true }
    }

    // (made again when the language changes: this view's own texts, and everything under it)
    @ObservedObject var language = Lang.shared
    var body: some View { languageBody.followsLanguage() }

    @ViewBuilder private var languageBody: some View {
        ZStack(alignment: .topLeading) {
            // plain tinted grey: nothing behind the window is captured or blurred (the window itself is this colour)
            VStack(spacing: 0) {
                Text("Soras").font(.system(size: 30, weight: .bold, design: .rounded))
                    .padding(.top, 44).padding(.bottom, 30)
                    .opacity(shown ? 1 : 0).offset(y: shown ? 0 : -8)

                // (the glass of two pieces runs together only when they all but touch: a card that
                // grows under the pointer stays itself, the switch joined to a card is one piece with it)
                GlassEffectContainer(spacing: 6) {
                    HStack(alignment: .top, spacing: 20) {
                        VStack(spacing: 20) {
                            ModeCard(title: "Moonlight macOS Enhanced", height: Self.tallCard,
                                     enabled: m.starting == nil) { m.choose(.moonlight) } icon: {
                                MoonlightMark(play: signs).frame(width: 44, height: 44)
                            } footer: {
                                SourceLink(url: Self.moonlightSource, name: "Moonlight macOS Enhanced")
                            }
                            .keyboardShortcut("1", modifiers: [])
                            ModeCard(title: "Sunshine", note: T("준비 중"), height: Self.tallCard,
                                     enabled: m.starting == nil) { sunshineSoon() } icon: {
                                SunMark(play: signs)
                            } footer: {
                                SourceLink(url: Self.sunshineSource, name: "Sunshine")
                            }
                            .keyboardShortcut("4", modifiers: [])
                        }
                        ZStack(alignment: .top) {
                            soft(ModeCard(title: T("Android Soras와 연결"), height: cardHeight(.phone),
                                          grow: joined == .phone ? switchHeight : 0,
                                          enabled: m.starting == nil, onHover: { overPhone = $0 }) { m.choose(.phone) } icon: {
                                PhoneMark(play: signs, blue: joined == .phone)
                            } footer: {
                                PhoneLinkSign(found: m.phoneFound, busy: m.starting == .phone)
                            }
                            .keyboardShortcut("2", modifiers: []), .phone)
                            soft(ModeCard(title: "scrcpy", height: cardHeight(.scrcpy),
                                          grow: joined == .scrcpy ? switchHeight : 0, growUp: true,
                                          enabled: m.starting == nil, onHover: { overScrcpy = $0 }) { m.choose(.scrcpy) } icon: {
                                MirrorMark(play: signs, blue: joined == .scrcpy)
                            } footer: {
                                // the link sign in the middle like the Soras card's, GitHub in the corner
                                ZStack {
                                    AdbLinkSign(state: m.adbPhone)
                                    SourceLink(url: ScrcpyModel.source, name: "scrcpy")
                                        .frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 18)
                                }
                                .frame(width: Self.cardWidth, height: 26)
                            }
                            .keyboardShortcut("3", modifiers: []), .scrcpy)
                            .offset(y: joined == .scrcpy ? Self.phoneCard - Self.extraRow + Self.pillGap * 2
                                    : Self.phoneCard + Self.pillGap * 2 + Self.pillHeight + (joined == .phone ? Self.extraRow : 0))
                            // the switch: on its own piece of glass between the cards, or in the part of a
                            // card that has grown over it (its own glass is then inside the card's: one block)
                            soft(AutoStartRow(on: $m.autoStart, stream: $m.autoStream, joined: joined)
                                .scaleEffect((joined == .phone && overPhone) || (joined == .scrcpy && overScrcpy) ? 1.025 : 1,
                                             anchor: blockMiddle), joined, anchor: blockMiddle)
                                .offset(y: pillY)
                            // in the room the switch left on its other side: the way over to the other card
                            if m.autoStart {
                                AutoSideArrow(target: $m.autoTarget)
                                    .offset(y: m.autoTarget == .scrcpy ? Self.phoneCard - Self.extraRow
                                            : Self.phoneCard + Self.pillHeight + Self.extraRow)
                                    .transition(.opacity)
                            }
                        }
                        .frame(width: Self.cardWidth, height: Self.columnHeight, alignment: .top)
                        // soft and springy: the card grows over the switch and settles with a wobble
                        .animation(paced(.spring(response: 0.5, dampingFraction: 0.5)), value: m.autoStart)
                        .animation(paced(.spring(response: 0.5, dampingFraction: 0.5)), value: m.autoTarget)
                        .animation(.spring(response: 0.32, dampingFraction: 0.7), value: overPhone)
                        .animation(.spring(response: 0.32, dampingFraction: 0.7), value: overScrcpy)
                        .onChange(of: joined) { wobble() }
                    }
                }
                .padding(.horizontal, 36)
                .opacity(shown ? 1 : 0).scaleEffect(shown ? 1 : 0.96)

                if m.linkShown, let link = m.link {
                    LinkStrip(link: link)
                        .padding(.horizontal, 36).padding(.top, 20)
                        .transition(.opacity.combined(with: .offset(y: -12)))
                }
                Spacer(minLength: 0)
                if !m.problem.isEmpty {
                    Text(m.problem).font(.system(size: 11.5)).foregroundStyle(.orange)
                        .padding(.bottom, 14)
                } else if !m.notice.isEmpty {
                    Text(m.notice).font(.system(size: 11.5)).foregroundStyle(Color.ink.opacity(0.7))
                        .padding(.bottom, 14)
                } else if update.macNewer || update.phoneOlder {
                    UpdateLine(u: update).padding(.bottom, 10)
                        .opacity(shown && !m.leaving ? 1 : 0)
                        .transition(.opacity)
                }
            }
            // the size it always has (taller with the connection strip); from the top, in the middle while
            // the window grows into the picture
            .frame(width: Self.size.width, height: Self.size.height + (m.linkShown ? Self.linkExtra : 0))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: m.leaving ? .center : .top)
            .opacity(m.leaving ? 0 : 1).scaleEffect(m.leaving ? 1.08 : 1)
            // (while the window turns into another one, the window itself shows them in its corner: LauncherWindow)
            TrafficLights(canFullscreen: false, action: windowAction)
                .padding(.leading, 14).padding(.top, 13)
                .opacity(m.leaving && !m.leavingDark ? 0 : 1).animation(nil, value: m.leaving)
            // the language of the whole app, across from the window's buttons
            HStack(spacing: 6) { LookPicker(); LanguagePicker() }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, 14).padding(.top, 8)
                .opacity(shown && !m.leaving ? 1 : 0)
            // what the window turns into: the black of a picture that has not come yet
            Color.black.opacity(m.leaving && m.leavingDark ? 1 : 0).allowsHitTesting(m.leaving)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        // Coming back from the computers' window or Moonlight, this screen is made hidden (m.leaving) inside the
        // other window's frame and only shows once it has sprung to its own size: the signs wait for that,
        // or they would have drawn themselves where nobody saw it.
        .onAppear { if !m.leaving { comeIn() } }
        .onChange(of: m.leaving) { _, leaving in if !leaving && !shown { comeIn() } }
        .animation(.easeInOut(duration: 0.25), value: m.phoneFound)
        .animation(.easeInOut(duration: 0.25), value: m.adbPhone)
        .animation(.easeInOut(duration: 0.25), value: m.link)
        .animation(.easeInOut(duration: 0.2), value: m.problem)
        .animation(.easeInOut(duration: 0.2), value: m.notice)
        .animation(paced(.easeIn(duration: 0.2)), value: m.leaving)
    }
}

// MARK: - The signs

/// Waits between the steps of a sign's drawing (SLOW is 1 outside a preview copy, main.swift)
private func pause(_ ms: Double) async { try? await Task.sleep(nanoseconds: UInt64(ms * 1_000_000 * SLOW)) }
private func paced(_ a: Animation) -> Animation { SLOW == 1 ? a : a.speed(1 / SLOW) }

/// One of the eight slices of Moonlight's sign: number 0 starts at 12 o'clock, they go clockwise.
/// The slices stand a little apart (the four cuts of the sign); `inset` moves the edge inwards
/// by that much, for a line drawn along it.
private struct MoonSlices: Shape {
    var range: Range<Int>
    var inset: CGFloat = 0
    func path(in rect: CGRect) -> Path {
        let d = min(rect.width, rect.height)
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = d / 2 - inset
        let gap = d * 0.0275 + inset          // half a cut
        let lean = asin(gap / r)              // how far the cut pushes the slice's corner along the rim
        func at(_ a: CGFloat, _ dist: CGFloat) -> CGPoint { CGPoint(x: c.x + dist * sin(a), y: c.y - dist * cos(a)) }
        var p = Path()
        for i in range {
            let a0 = CGFloat(i) * .pi / 4, a1 = a0 + .pi / 4
            p.move(to: at(a0 + .pi / 8, gap / sin(.pi / 8)))
            p.addLine(to: at(a0 + lean, r))
            p.addArc(center: c, radius: r, startAngle: .radians(a0 + lean - .pi / 2),
                     endAngle: .radians(a1 - lean - .pi / 2), clockwise: false)
            p.closeSubpath()
        }
        return p
    }
}

/// Moonlight's own sign (the disc cut into eight by four lines), without its colours.
/// It draws itself: the slices come as outlines one after the other from 12 o'clock, then all
/// of them fill at once and the sign swells and settles.
private struct MoonlightMark: View {
    var play: Bool
    @State private var outlined = 0
    @State private var filled = false
    @State private var swell: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        ZStack {
            ForEach(0..<8, id: \.self) { i in
                MoonSlices(range: i..<(i + 1), inset: 0.75)
                    .stroke(Color.ink, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                    .opacity(i < outlined && !filled ? 1 : 0)
                    .scaleEffect(i < outlined ? 1 : 0.55)
            }
            MoonSlices(range: 0..<8).fill(Color.ink).opacity(filled ? 1 : 0)
        }
        .scaleEffect(swell)
        .task(id: play) {
            guard play, !filled else { return }
            if still { filled = true; return }
            for i in 1...8 {
                withAnimation(paced(.spring(response: 0.15, dampingFraction: 0.6))) { outlined = i }
                await pause(30)
            }
            await pause(40)
            withAnimation(paced(.easeOut(duration: 0.08))) { filled = true; swell = 1.22 }
            await pause(85)
            withAnimation(paced(.spring(response: 0.3, dampingFraction: 0.38))) { swell = 1 }
        }
    }
}

/// The waves beside the phone: one arc on each side
private struct PhoneWaves: Shape {
    var center: CGPoint
    var radius: CGFloat
    func path(in rect: CGRect) -> Path {
        var p = Path()
        for mid in [0.0, 180.0] {
            p.move(to: CGPoint(x: center.x + radius * cos((mid - 32) * .pi / 180),
                               y: center.y + radius * sin((mid - 32) * .pi / 180)))
            p.addArc(center: center, radius: radius, startAngle: .degrees(mid - 32),
                     endAngle: .degrees(mid + 32), clockwise: false)
        }
        return p
    }
}

/// The phone, on the round glass (84 pt). It draws itself: the bare outline of a phone comes up
/// from below, a USB-C cable comes up after it and goes in, the screen lights and the waves
/// jump out on both sides.
private struct PhoneMark: View {
    var play: Bool
    /// "Start by itself" is joined to this card: the screen is lit in the switch's blue
    var blue = false
    @State private var risen = false
    @State private var plugged = false
    @State private var lit = false
    @State private var waves = 0
    @Environment(\.accessibilityReduceMotion) private var still

    private static let box: CGFloat = 84
    private static let body = CGSize(width: 26, height: 43)
    /// The middle of the phone: a little above the middle of the glass, the cable needs the room below
    private static let middle = CGPoint(x: 42, y: 36)

    var body: some View {
        let ink = Color.ink.opacity(0.94)
        let bottom = Self.middle.y + Self.body.height / 2
        ZStack {
            // the cable: a plug, and the wire down out of the glass
            Path { p in
                p.addRoundedRect(in: CGRect(x: Self.middle.x - 5.5, y: bottom + 1.4, width: 11, height: 6.4),
                                 cornerSize: CGSize(width: 2.4, height: 2.4))
                p.addRect(CGRect(x: Self.middle.x - 1.1, y: bottom + 7.4, width: 2.2, height: 40))
            }
            .fill(ink)
            .offset(y: plugged ? 0 : 26).opacity(plugged ? 1 : 0)

            // the phone: its outline, and the screen in it
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(ink, lineWidth: 2.4)
                // lit, but not as bright as the outline: it is still a screen in a frame
                RoundedRectangle(cornerRadius: 3.4, style: .continuous).fill(Color.ink).padding(4.4)
                    .opacity(lit && !blue ? 0.5 : 0)
                RoundedRectangle(cornerRadius: 3.4, style: .continuous).fill(LauncherView.blue).padding(4.4)
                    .opacity(lit && blue ? 1 : 0)
            }
            .frame(width: Self.body.width, height: Self.body.height)
            .position(Self.middle)
            .offset(y: risen ? 0 : 72)

            ForEach(0..<2, id: \.self) { k in
                PhoneWaves(center: Self.middle, radius: 20 + CGFloat(k) * 6.5)
                    .stroke(ink, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                    .opacity(k < waves ? 1 : 0)
                    .scaleEffect(k < waves ? 1 : 0.62,
                                 anchor: UnitPoint(x: Self.middle.x / Self.box, y: Self.middle.y / Self.box))
            }
        }
        .frame(width: Self.box, height: Self.box)
        .clipShape(Circle())
        // the screens turn blue, and back, slowly
        .animation(.easeInOut(duration: 0.5), value: blue)
        .task(id: play) {
            guard play, !lit else { return }
            if still { risen = true; plugged = true; lit = true; waves = 2; return }
            withAnimation(paced(.spring(response: 0.24, dampingFraction: 0.82))) { risen = true }
            await pause(130)
            withAnimation(paced(.spring(response: 0.2, dampingFraction: 0.7))) { plugged = true }
            await pause(170)
            withAnimation(paced(.easeOut(duration: 0.1))) { lit = true }
            withAnimation(paced(.spring(response: 0.2, dampingFraction: 0.5))) { waves = 1 }
            await pause(60)
            withAnimation(paced(.spring(response: 0.2, dampingFraction: 0.5))) { waves = 2 }
        }
    }
}

/// scrcpy's sign, on the round glass (84 pt): a Mac window with a phone in front of its corner.
/// It draws itself: the window's outline comes, the phone comes up from below into its place, the
/// phone's screen lights and then, a moment later, the window's: the phone's picture has arrived.
struct MirrorMark: View {
    var play: Bool
    /// "Start by itself" is joined to this card: the two screens are lit in the switch's blue
    var blue = false
    @State private var framed = false
    @State private var risen = false
    @State private var lit = 0
    @Environment(\.accessibilityReduceMotion) private var still

    private static let box: CGFloat = 84
    private static let screen = CGRect(x: 16, y: 21, width: 44, height: 32)
    private static let phone = CGRect(x: 49, y: 33, width: 19, height: 31)

    var body: some View {
        let ink = Color.ink.opacity(0.94)
        let drop: CGFloat = risen ? 0 : 60
        ZStack {
            // the window: its outline, the line under its title bar, and what it shows
            ZStack {
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(Color.ink).padding(4.4).opacity(lit >= 2 && !blue ? 0.5 : 0)
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(LauncherView.blue).padding(4.4).opacity(lit >= 2 && blue ? 1 : 0)
                RoundedRectangle(cornerRadius: 6.5, style: .continuous).strokeBorder(ink, lineWidth: 2.4)
            }
            .frame(width: Self.screen.width, height: Self.screen.height)
            .position(x: Self.screen.midX, y: Self.screen.midY)
            .scaleEffect(framed ? 1 : 0.7).opacity(framed ? 1 : 0)
            // nothing of the window shows through the phone, or right beside it
            .mask {
                Rectangle()
                    .overlay {
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .frame(width: Self.phone.width + 6, height: Self.phone.height + 6)
                            .position(x: Self.phone.midX, y: Self.phone.midY)
                            .offset(y: drop)
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
            }

            ZStack {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(Color.ink).padding(4.2).opacity(lit >= 1 && !blue ? 0.5 : 0)
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(LauncherView.blue).padding(4.2).opacity(lit >= 1 && blue ? 1 : 0)
                RoundedRectangle(cornerRadius: 5.5, style: .continuous).strokeBorder(ink, lineWidth: 2.4)
            }
            .frame(width: Self.phone.width, height: Self.phone.height)
            .position(x: Self.phone.midX, y: Self.phone.midY)
            .offset(y: drop)
        }
        .frame(width: Self.box, height: Self.box)
        .clipShape(Circle())
        // the screens turn blue, and back, slowly
        .animation(.easeInOut(duration: 0.5), value: blue)
        .task(id: play) {
            guard play, lit < 2 else { return }
            if still { framed = true; risen = true; lit = 2; return }
            withAnimation(paced(.spring(response: 0.22, dampingFraction: 0.72))) { framed = true }
            await pause(120)
            withAnimation(paced(.spring(response: 0.24, dampingFraction: 0.78))) { risen = true }
            await pause(180)
            withAnimation(paced(.easeOut(duration: 0.1))) { lit = 1 }
            await pause(90)
            withAnimation(paced(.spring(response: 0.22, dampingFraction: 0.5))) { lit = 2 }
        }
    }
}

/// The rays of the sun: eight short lines round the middle; `count` of them, clockwise from 12 o'clock
private struct SunRays: Shape {
    var count: Int
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        var p = Path()
        for i in 0..<min(count, 8) {
            let a = CGFloat(i) * .pi / 4
            p.move(to: CGPoint(x: c.x + 19.5 * sin(a), y: c.y - 19.5 * cos(a)))
            p.addLine(to: CGPoint(x: c.x + 26.5 * sin(a), y: c.y - 26.5 * cos(a)))
        }
        return p
    }
}

/// Sunshine's place on the first screen, on the round glass (84 pt): a sun. It draws itself:
/// the disc comes, the rays jump out one after the other from 12 o'clock, and it swells and settles.
private struct SunMark: View {
    var play: Bool
    @State private var disc = false
    @State private var rays = 0
    @State private var swell: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let ink = Color.ink.opacity(0.94)
        ZStack {
            Circle().fill(ink).frame(width: 25, height: 25)
                .scaleEffect(disc ? 1 : 0.2).opacity(disc ? 1 : 0)
            ForEach(0..<8, id: \.self) { i in
                SunRays(count: 1)
                    .stroke(ink, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                    .rotationEffect(.degrees(Double(i) * 45))
                    .opacity(i < rays ? 1 : 0)
                    .scaleEffect(i < rays ? 1 : 0.6)
            }
        }
        .frame(width: 84, height: 84)
        .scaleEffect(swell)
        .task(id: play) {
            guard play, rays < 8 else { return }
            if still { disc = true; rays = 8; return }
            withAnimation(paced(.spring(response: 0.24, dampingFraction: 0.7))) { disc = true }
            await pause(120)
            for i in 1...8 {
                withAnimation(paced(.spring(response: 0.15, dampingFraction: 0.6))) { rays = i }
                await pause(30)
            }
            await pause(40)
            withAnimation(paced(.easeOut(duration: 0.08))) { swell = 1.14 }
            await pause(85)
            withAnimation(paced(.spring(response: 0.3, dampingFraction: 0.38))) { swell = 1 }
        }
    }
}

/// GitHub's mark, drawn from its outline on a 16 × 16 grid
struct GitHubMark: Shape {
    // the outline up to its one arc (the round outer edge), and after it
    private static let first = "M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38"
    private static let last = "c0-4.42-3.58-8-8-8z"

    func path(in rect: CGRect) -> Path {
        var p = Path()
        var at = CGPoint.zero
        Self.run(Self.first, &p, &at)
        // the outer edge: round the middle (8, 8) to the point (16, 8)
        let from = atan2(at.y - 8, at.x - 8), far = hypot(at.x - 8, at.y - 8)
        for k in 1...14 {
            let t = CGFloat(k) / 14, a = from * (1 - t), r = far + (8 - far) * t
            p.addLine(to: CGPoint(x: 8 + r * cos(a), y: 8 + r * sin(a)))
        }
        at = CGPoint(x: 16, y: 8)
        Self.run(Self.last, &p, &at)
        let s = min(rect.width, rect.height) / 16
        return p.applying(CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: rect.midX - 8 * s, ty: rect.midY - 8 * s))
    }

    /// The few SVG path commands the mark needs: M, C, c, z
    private static func run(_ d: String, _ p: inout Path, _ at: inout CGPoint) {
        var command: Character = " "
        var numbers: [CGFloat] = []
        var digits = ""
        func endNumber() {
            if let v = Double(digits) { numbers.append(CGFloat(v)) }
            digits = ""
        }
        func endCommand() {
            endNumber()
            switch command {
            case "M":
                if numbers.count >= 2 { at = CGPoint(x: numbers[0], y: numbers[1]); p.move(to: at) }
            case "C", "c":
                let o = command == "c"
                var i = 0
                while i + 5 < numbers.count {
                    let b = o ? at : .zero
                    let end = CGPoint(x: b.x + numbers[i + 4], y: b.y + numbers[i + 5])
                    p.addCurve(to: end,
                               control1: CGPoint(x: b.x + numbers[i], y: b.y + numbers[i + 1]),
                               control2: CGPoint(x: b.x + numbers[i + 2], y: b.y + numbers[i + 3]))
                    at = end
                    i += 6
                }
            case "z", "Z": p.closeSubpath()
            default: break
            }
            numbers = []
        }
        for ch in d {
            if ch.isLetter { endCommand(); command = ch }
            else if ch == "-" { endNumber(); digits = "-" }
            else if ch == "." { if digits.contains(".") { endNumber() }; digits.append(ch) }
            else if ch.isNumber { digits.append(ch) }
            else { endNumber() }
        }
        endCommand()
    }
}

/// Where Moonlight's source is: GitHub's mark on a small piece of glass. Under the pointer the
/// same piece grows a little to the right and shows the arrow of a link that leaves the app.
struct SourceLink: View {
    var url: URL
    /// Whose source it is (read out by VoiceOver)
    var name: String
    @State private var hover = false
    var body: some View {
        Button { NSWorkspace.shared.open(url) } label: {
            HStack(spacing: 5) {
                GitHubMark().fill(Color.ink.opacity(0.94)).frame(width: 18, height: 18)
                if hover {
                    Image(systemName: "arrow.up.right").font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(Color.ink.opacity(0.94))
                        .padding(.trailing, 3)
                        .transition(.opacity.combined(with: .scale(scale: 0.4, anchor: .leading)))
                }
            }
            .padding(.horizontal, 8).frame(height: 34)
            .background(Capsule().fill(Color.ink.opacity(hover ? 0.16 : 0.05)))
            .selGlass(.regular, in: .capsule)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { hover = inside } }
        .help(url.absoluteString)
        .accessibilityLabel(name + " GitHub")
    }
}

/// Is the phone app there: a link, or a link struck through
private struct PhoneLinkSign: View {
    var found: Bool
    var busy: Bool
    var body: some View {
        Group {
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: found ? "personalhotspot" : "personalhotspot.slash")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(Color.ink.opacity(found ? 0.95 : 0.4))
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityLabel(found ? T("스마트폰 연결됨") : T("스마트폰 연결 안 됨"))
            }
        }
        .frame(height: 26)
        .allowsHitTesting(false)   // the card under it takes the click
    }
}

/// Is a phone there that scrcpy can mirror (adb sees it): the same sign as the Soras card's
/// (orange: the phone has not allowed this Mac yet)
private struct AdbLinkSign: View {
    var state: Int
    var body: some View {
        Image(systemName: state == 0 || state == 4 ? "personalhotspot.slash" : "personalhotspot")
            .font(.system(size: 19, weight: .medium))
            .foregroundStyle(state >= 3 ? Color.orange.opacity(0.9) : Color.ink.opacity(state == 0 ? 0.4 : 0.95))
            .contentTransition(.symbolEffect(.replace))
            .frame(height: 26)
            .allowsHitTesting(false)
            .accessibilityLabel(state == 0 ? T("휴대폰 연결 안 됨") : state == 3 ? T("휴대폰에서 USB 디버깅 허용 필요")
                                : state == 4 ? LauncherLink.debuggingOff : T("휴대폰 연결됨"))
    }
}

/// One of the big choices: a piece of glass that lifts a little under the pointer.
/// A colourless sign on its own round piece of glass, a name, and one small thing at the bottom.
private struct ModeCard<Icon: View, Footer: View>: View {
    var title: String
    /// A small word under the name ("not yet")
    var note: String? = nil
    var height: CGFloat
    /// The card's glass is that much taller than what is on it (the switch that is one block with it
    /// lies there): below it, or above it
    var grow: CGFloat = 0
    var growUp = false
    var enabled: Bool
    /// The pointer came over the card or left it (the switch that is one block with it lifts along)
    var onHover: (Bool) -> Void = { _ in }
    var action: () -> Void
    @ViewBuilder var icon: () -> Icon
    @ViewBuilder var footer: () -> Footer
    @State private var hover = false

    var body: some View {
        ZStack(alignment: .bottom) {
            Button(action: action) {
                VStack(spacing: 0) {
                    // from the top, so the two cards' signs and names line up whatever their heights
                    // a card that gave room to the other's switch block is a little more compact
                    let compact = height < LauncherView.phoneCard
                    icon()
                        .foregroundStyle(Color.ink.opacity(0.94))
                        .frame(width: 84, height: 84)
                        .background(Circle().fill(Color.ink.opacity(hover ? 0.13 : 0.05)))
                        .selGlass(.regular, in: .circle)
                        .scaleEffect((hover && enabled ? 1.06 : 1) * (compact ? 0.8 : 1))
                        .frame(width: compact ? 68 : 84, height: compact ? 68 : 84)
                        .padding(.bottom, compact ? 12 : 18)
                    // one line if it fits (a little smaller if need be: English and German names are long),
                    // else two lines, centred
                    ViewThatFits(in: .horizontal) {
                        Text(title).font(.system(size: 18, weight: .semibold)).lineLimit(1).fixedSize()
                        Text(title).font(.system(size: 16, weight: .semibold)).lineLimit(1).fixedSize()
                        Text(title).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    }
                    if let note {
                        Text(note).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color.ink.opacity(0.5))
                            .padding(.top, 5)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 22).padding(.top, height < LauncherView.phoneCard ? 22 : 38)
                .frame(width: LauncherView.cardWidth, height: height)
                .contentShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .accessibilityLabel(title)
            // beside the button, not inside it: it can be a button of its own
            footer().padding(.bottom, 20)
        }
        .padding(growUp ? .top : .bottom, grow)
        // the glass belongs to the whole card: what is in the card is drawn on it, the footer too
        .selGlass(.regular.interactive(), in: .rect(cornerRadius: 30))
        .scaleEffect(hover && enabled ? 1.025 : 1)
        .opacity(enabled ? 1 : 0.6)
        .onHover { hover = $0; onHover($0 && enabled) }
        .animation(.spring(response: 0.32, dampingFraction: 0.7), value: hover)
    }
}

/// Under the cards: the phone that is there, and how (cable or wireless, which USB)
private struct LinkStrip: View {
    var link: LauncherLink
    var body: some View {
        HStack(spacing: 14) {
            item("iphone", link.model)
            bar
            if !link.problem.isEmpty {
                // the phone is on the cable but cannot be used yet: what to do on it
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12, weight: .semibold))
                    Text(link.problem).lineLimit(1)
                }
                .foregroundStyle(.orange)
                .help(link.problem == LauncherLink.notAllowed ? LauncherLink.allowSteps : LauncherLink.debuggingSteps)
            } else {
            item(link.wireless ? "wifi" : "cable.connector", link.wireless ? T("무선") : T("유선"))
            }
            if link.problem.isEmpty && !link.wireless && !link.cable.isEmpty {
                bar
                item("bolt.horizontal", link.cable)
            }
        }
        .font(.system(size: 12.5, weight: .medium))
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
        .frame(height: 50)
        .selGlass(.regular, in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .combine)
    }
    private var bar: some View { Rectangle().fill(Color.ink.opacity(0.18)).frame(width: 1, height: 16) }
    private func item(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.ink.opacity(0.7))
            Text(text).lineLimit(1)
        }
    }
}

/// Between the two phone cards: start one of them by itself when its phone is found.
/// Off it stands alone between them; on it is joined to the card it starts.
private struct AutoStartRow: View {
    @Binding var on: Bool
    /// "Straight to the stream": the row that appears between the switch and the card it is joined to
    @Binding var stream: Bool
    /// The card it is one block with: its glass lies inside the card's (the same corners, so nothing of it shows)
    var joined: LaunchChoice?
    var body: some View {
        VStack(spacing: 0) {
            if joined == .phone { streamRow; line }
            HStack(spacing: 10) {
                Text(T("연결 시 즉시 실행")).font(.system(size: 12.5, weight: .medium))
                Spacer(minLength: 6)
                Toggle("", isOn: $on).toggleStyle(.switch).controlSize(.small).labelsHidden()
                    .accessibilityLabel(T("연결 시 즉시 실행"))
            }
            .padding(.horizontal, 18)
            .frame(height: LauncherView.pillHeight)
            if joined == .scrcpy { line; streamRow }
        }
        .frame(width: LauncherView.cardWidth)
        .help(T("다음에 앱을 켤 때 휴대폰이 연결되어 있으면 바로 실행합니다"))
        .selGlass(.regular, in: .rect(cornerRadius: joined != nil ? 25 : 18))
    }
    private var line: some View {
        Rectangle().fill(Color.ink.opacity(0.1)).frame(height: 1).padding(.horizontal, 18)
            .transition(.opacity)
    }
    private var streamRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(T("스트리밍 화면 즉시 실행")).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.ink.opacity(0.85))
                Text(joined == .scrcpy ? T("가장 최근에 실행한 옵션으로 실행됩니다.") : T("가장 최근에 실행한 화면이 실행됩니다."))
                    .font(.system(size: 10)).foregroundStyle(Color.ink.opacity(0.5))
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
            Spacer(minLength: 6)
            Toggle("", isOn: $stream).toggleStyle(.switch).controlSize(.mini).labelsHidden()
                .accessibilityLabel(T("스트리밍 화면 즉시 실행"))
        }
        .padding(.horizontal, 18)
        .frame(height: LauncherView.extraRow - 1)
        .help(joined == .scrcpy ? T("켜면 scrcpy 설정 화면을 건너뛰고 바로 미러링을 시작합니다")
                                : T("켜면 PC 고르는 화면을 건너뛰고 바로 스트리밍을 시작합니다"))
        .transition(.opacity)
    }
}

/// In the room between the switch and the card it is not joined to: an arrow that takes it there
private struct AutoSideArrow: View {
    @Binding var target: LaunchChoice
    @State private var hover = false
    var body: some View {
        let toScrcpy = target != .scrcpy
        Button { target = toScrcpy ? .scrcpy : .phone } label: {
            Image(systemName: toScrcpy ? "chevron.compact.down" : "chevron.compact.up")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(Color.ink.opacity(hover ? 0.95 : 0.45))
                .frame(width: 96, height: LauncherView.pillGap * 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
        .help(toScrcpy ? T("scrcpy를 즉시 실행") : T("Soras를 즉시 실행"))
        .accessibilityLabel(toScrcpy ? T("scrcpy를 즉시 실행") : T("Soras를 즉시 실행"))
    }
}

/// The window of the first screen: no title bar of its own, see-through, moved by dragging anywhere.
/// Its three buttons are the glass ones drawn by the view (colour only under the pointer).
final class LauncherWindow: NSWindow {
    init(model: LauncherModel) {
        super.init(contentRect: NSRect(origin: .zero, size: LauncherView.size),
                   styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        // plain tinted grey (the colour the phone settings in the pill turn into): nothing captured, nothing blurred
        isOpaque = true
        backgroundColor = LauncherWindow.grey
        isReleasedWhenClosed = false
        title = "Soras"
        self.model = model
        for b: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(b)?.isHidden = true
        }
        let view = LauncherView(m: model) { [weak self] action in
            switch action {
            case .close: self?.close()
            case .minimize: self?.miniaturize(nil)
            case .fullscreen: break
            }
        }
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        // after its first animations the screen is shown as a still picture of itself (backdrop.swift)
        let box = StillContent(live: host)
        box.quiet = 1.6
        box.follow(model.objectWillChange)
        contentView = box
        // turning into another window (or back from one): what is on the screen is hidden then, and keeps
        // its size while the window springs (StillContent.hold); the three buttons stay in the corner
        leavingWatch = model.$leaving.sink { [weak self, weak box, weak model] leaving in
            guard let box, let model else { return }
            guard leaving, !model.leavingDark else { box.hold(false); return }
            let lights = NSHostingView(rootView: TrafficLights(canFullscreen: false) { [weak self] action in
                switch action {
                case .close: self?.close()
                case .minimize: self?.miniaturize(nil)
                case .fullscreen: break
                }
            }.padding(.leading, 14).padding(.top, 13).padding(.trailing, 14).padding(.bottom, 13))
            lights.frame.size = lights.fittingSize
            box.hold(true, over: lights)
        }
        center()
        // the connection strip comes once the screen has drawn itself; later it follows the phone
        // (any change: the phone came or went, or the window has just finished turning back into this screen)
        linkWatch = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.followLink() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75 * SLOW) { [weak self] in
            self?.settled = true
            self?.followLink()
        }
    }
    static let grey = NSColor.selucidGrey   // (light in light mode: theme.swift)
    private weak var model: LauncherModel?
    private var linkWatch: AnyCancellable?
    private var leavingWatch: AnyCancellable?
    private var settled = false

    /// The window grows down for the connection strip (its top stays where it is), or takes it back in
    func followLink() {
        guard settled, let model, isVisible, !isMiniaturized, !model.leaving, model.starting == nil else { return }
        let on = model.link != nil
        guard on != model.linkShown else { return }
        let d = LauncherView.linkExtra * (on ? 1 : -1)
        let target = NSRect(x: frame.minX, y: frame.minY - d, width: frame.width, height: frame.height + d)
        withAnimation(.spring(response: 0.44 * SLOW, dampingFraction: 0.84)) { model.linkShown = on }
        FrameSpring.run(self, to: target)
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    /// A key wakes the live screen first (its shortcuts belong to the live views)
    override func sendEvent(_ e: NSEvent) {
        if e.type == .keyDown || e.type == .flagsChanged { (contentView as? StillContent)?.wake() }
        super.sendEvent(e)
    }
}

/// Looks for the phone while the first screen is up: keeps the USB ports forwarded, and tells when the
/// Soras app has really answered (a link that only just opened may be nothing but adb's own end of it).
final class PhoneWatch {
    private var timer: Timer?
    private var linkedTicks = 0
    private var forwarding = false
    /// (found, the link is up at all)
    var onChange: (Bool, Bool) -> Void = { _, _ in }
    /// The phone sent its settings over this link: it is the app for sure
    var gotConfig = false

    func start() {
        guard timer == nil else { return }
        linkedTicks = 0
        tick()
        let t = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    func stop() { timer?.invalidate(); timer = nil }

    private func tick() {
        let linked = InputSender.shared.linked
        if linked { linkedTicks += 1 } else { linkedTicks = 0; gotConfig = false; forward() }
        onChange(linked && (gotConfig || linkedTicks >= 4), linked)
    }

    /// adb forward for the three ports (in the background; adb can take a moment to start its server)
    private func forward() {
        guard !forwarding else { return }
        forwarding = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            IPhoneOnCable.shared.look()
            PhoneWatch.adbForward()
            Thread.sleep(forTimeInterval: 1.5)
            DispatchQueue.main.async { self?.forwarding = false }
        }
    }

    static func adbForward() {
        guard !TEST_PORTS, !PhoneTransport.onIPhone, let adb = ADB_CANDIDATES.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        for port in [PORT, AUDIO_PORT, INPUT_PORT] {
            let p = Process(); p.executableURL = URL(fileURLWithPath: adb)
            p.arguments = ["forward", "tcp:\(port)", "tcp:\(port)"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
    }

    /// Quits the Soras app on the phone completely (am force-stop). A stream that runs ends with it on the
    /// phone; the session on the PC is not ended (that is "세션 종료"). Next time it is opened fresh.
    static func quitApp() {
        guard !PhoneTransport.onIPhone else { return }   // (iOS: only the user can)
        guard let adb = ADB_CANDIDATES.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        for pkg in ["app.selenite", "app.selenite.debug"] {
            let p = Process(); p.executableURL = URL(fileURLWithPath: adb)
            p.arguments = ["shell", "am", "force-stop", pkg]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil { p.waitUntilExit() }
        }
    }

    /// Brings the Soras app to the front of the phone's screen (it is started if it was not running).
    /// A phone whose screen was switched off is woken first; locked, the app shows over the lock screen
    /// by itself while the Mac is linked (artemis MacLock.java), so no code has to be typed on the phone.
    static func openApp() {
        guard !PhoneTransport.onIPhone else { return }   // (iOS: only the user can)
        guard let adb = ADB_CANDIDATES.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        let wake = Process(); wake.executableURL = URL(fileURLWithPath: adb)
        wake.arguments = ["shell", "input", "keyevent", "KEYCODE_WAKEUP"]
        wake.standardOutput = FileHandle.nullDevice; wake.standardError = FileHandle.nullDevice
        if (try? wake.run()) != nil { wake.waitUntilExit() }
        for pkg in ["app.selenite", "app.selenite.debug"] {
            let p = Process(); p.executableURL = URL(fileURLWithPath: adb)
            p.arguments = ["shell", "monkey", "-p", pkg, "-c", "android.intent.category.LAUNCHER", "1"]
            let pipe = Pipe()
            p.standardOutput = pipe; p.standardError = pipe
            guard (try? p.run()) != nil else { return }
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            p.waitUntilExit()
            if !out.contains("No activities found") && !out.contains("aborted") { return }
        }
    }
}

// MARK: - Update check

/// "업데이트 확인": the newest Soras on GitHub (at most once a day), and the version of the Soras app on the
/// phone adb sees, each against this Mac app's. Only says so (the first screen, the menu); installs nothing.
/// It asks GitHub's public API with nothing about the user (no account, no device).
final class UpdateCheck: ObservableObject {
    static let shared = UpdateCheck()
    static let api = URL(string: "https://api.github.com/repos/Maroso0321/soras/releases/latest")!

    /// The user's switch (menu: "자동으로 업데이트 확인"), on unless turned off
    @Published var on = UserDefaults.standard.object(forKey: "updateCheck") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(on, forKey: "updateCheck")
            if on && !oldValue { check(force: false) }
        }
    }
    /// The newest release's version ("1.0.2", without the v); "" = not known yet
    @Published private(set) var latest = UserDefaults.standard.string(forKey: "updateLatest") ?? ""
    /// The phone app's versionCode (58 = 1.0.0, 59 = 1.0.1, …); 0 = no phone, or not known
    @Published private(set) var phoneApp = 0
    /// The phone app's versionCode that goes with this Mac app (build.sh writes it from artemis/app/build.gradle)
    static var phoneMine: Int { (Bundle.main.infoDictionary?["SorasPhoneVersionCode"] as? String).flatMap(Int.init) ?? 0 }

    /// This Mac app's version
    static var mine: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }
    /// A newer Mac app is out
    var macNewer: Bool { on && Self.newer(latest, than: Self.mine) }
    /// The phone's app is older than this Mac app (they change together: codecs, settings, messages)
    var phoneOlder: Bool { on && phoneApp > 0 && phoneApp < Self.phoneMine }

    static func parts(_ v: String) -> [Int] {
        v.trimmingCharacters(in: CharacterSet(charactersIn: "vV ")).split(separator: ".")
            .map { Int($0.prefix { $0.isNumber }) ?? 0 }
    }
    /// a > b, by numbers ("1.0.10" > "1.0.9"); false if either is not known
    static func newer(_ a: String, than b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    /// Asks GitHub; by itself only when a day has passed since the last answer. done(ok) on the main thread.
    func check(force: Bool, done: ((Bool) -> Void)? = nil) {
        guard on || force else { return }
        let now = Date().timeIntervalSince1970
        guard force || now - UserDefaults.standard.double(forKey: "updateCheckedAt") > 20 * 3600 else { return }
        var r = URLRequest(url: Self.api, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("Soras", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: r) { data, _, _ in
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let tag = (json?["tag_name"] as? String).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "vV ")) }
            DispatchQueue.main.async {
                if let tag, !tag.isEmpty {
                    self.latest = tag
                    UserDefaults.standard.set(tag, forKey: "updateLatest")
                    UserDefaults.standard.set(now, forKey: "updateCheckedAt")
                }
                done?(tag?.isEmpty == false)
            }
        }.resume()
    }

    private var askedSerial = ""
    /// The phone adb sees now ("" = none): reads its Soras app's version once
    func readPhone(serial: String) {
        guard serial != askedSerial else { return }
        askedSerial = serial
        guard !serial.isEmpty else { phoneApp = 0; return }
        DispatchQueue.global().async {
            // (the version code: asked in a moment. The version name is only in "dumpsys package", which takes ~9 s)
            let r = Adb.run(["-s", serial, "shell", "cmd", "package", "list", "packages", "--show-versioncode", "app.selenite"], timeout: 8)
            let line = r.out.components(separatedBy: "\n").first { $0.hasPrefix("package:app.selenite ") } ?? ""
            let code = line.components(separatedBy: "versionCode:").last.flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
            DispatchQueue.main.async { if self.askedSerial == serial { self.phoneApp = code } }
        }
    }
    /// Read the phone's version again next time (it may have been updated meanwhile)
    func forgetPhone() { askedSerial = "" }

    /// "업데이트 확인…" from the menu: asks at once and says what it found
    func checkNow() {
        check(force: true) { ok in
            let a = NSAlert()
            if !ok {
                a.messageText = T("업데이트를 확인하지 못했습니다")
                a.informativeText = T("인터넷 연결을 확인해 주세요.")
            } else if Self.newer(self.latest, than: Self.mine) {
                a.messageText = String(format: T("새 버전이 있습니다 (%@)"), self.latest)
                a.informativeText = String(format: T("지금 버전은 %@입니다. Mac 앱과 휴대폰 앱을 함께 업데이트해 주세요."), Self.mine)
                a.addButton(withTitle: T("받기"))
                a.addButton(withTitle: T("나중에"))
            } else {
                a.messageText = T("최신 버전입니다")
                a.informativeText = "Soras " + Self.mine
            }
            if a.runModal() == .alertFirstButtonReturn, ok, Self.newer(self.latest, than: Self.mine) {
                NSWorkspace.shared.open(SorasLinks.android)
            }
        }
    }
}

/// At the foot of the first screen: a newer Soras, or a phone app older than this Mac app. Opens the release page.
private struct UpdateLine: View {
    @ObservedObject var u: UpdateCheck
    @State private var hover = false
    var body: some View {
        Button { NSWorkspace.shared.open(SorasLinks.android) } label: {
            HStack(spacing: 7) {
                Image(systemName: "arrow.down.circle.fill").font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(text).lineLimit(1)
                Text(T("받기")).fontWeight(.semibold).foregroundStyle(Color.accentColor)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 14).frame(height: 30)
            .selGlass(.regular.interactive(), in: .capsule)
            .scaleEffect(hover ? 1.03 : 1)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: hover)
        .accessibilityLabel(text)
    }
    private var text: String {
        if u.macNewer && u.phoneOlder { return String(format: T("새 버전이 있습니다 (%@). 휴대폰 앱도 함께 업데이트해 주세요."), u.latest) }
        if u.macNewer { return String(format: T("새 버전이 있습니다 (%@)"), u.latest) }
        return String(format: T("휴대폰 앱도 업데이트해 주세요 (%@)"), UpdateCheck.mine)
    }
}
