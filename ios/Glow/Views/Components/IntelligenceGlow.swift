import SwiftUI
import UIKit
import Combine

// Adapted from Jacob Mobin's AppleIntelligenceGlowEffect / IOS_LowPowerMode.swift.
// https://github.com/jacobamobin/AppleIntelligenceGlowEffect
/*
MIT License

Copyright (c) 2025 Jacob Mobin

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/

extension View {
    func intelligenceGlow(active: Bool, radius: CGFloat = 100) -> some View {
        overlay {
            if active {
                IntelligenceBorder(radius: radius)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct IntelligenceBorder: View {
    let radius: CGFloat
    var screen = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        let animate = (screen || phase == .active) && !reduceMotion && !lowPower
        TimelineView(.animation(minimumInterval: 1.0 / 15, paused: !animate)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            let period = screen ? 3.0 : 9.0
            let angle = animate ? time.truncatingRemainder(dividingBy: period) * 360 / period : 0
            let gradient = AngularGradient(
                colors: [.purple, .pink, .orange, .pink, .indigo, .cyan, .purple],
                center: .center, angle: .degrees(angle)
            )
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            ZStack {
                if animate {
                    shape.strokeBorder(gradient, lineWidth: screen ? 20 : 3).blur(radius: screen ? 12 : 4)
                }
                shape.strokeBorder(gradient, lineWidth: screen ? 6 : 1.5)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }
}


extension View {
    func screenGlow(active: Bool) -> some View {
        modifier(ActiveScreenGlow(active: active))
    }
}

private struct ActiveScreenGlow: ViewModifier {
    @Environment(\.scenePhase) private var phase
    let active: Bool

    func body(content: Content) -> some View {
        content.background {
            if active && phase == .active {
                ScreenGlowAnchor()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

// Present above sheets without taking keyboard focus or intercepting touches.
private struct ScreenGlowAnchor: UIViewRepresentable {
    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) {}
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.detach() }

    final class Anchor: UIView {
        private var glowWindow: UIWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window, let scene = window.windowScene else { return }
            let overlay = UIWindow(windowScene: scene)
            overlay.frame = window.frame
            overlay.windowLevel = UIWindow.Level(rawValue: window.windowLevel.rawValue + 1)
            overlay.backgroundColor = .clear
            overlay.isUserInteractionEnabled = false
            overlay.accessibilityElementsHidden = true
            let border = IntelligenceBorder(radius: window.safeAreaInsets.bottom > 0 ? 48 : 12, screen: true)
                .ignoresSafeArea()
            let controller = UIHostingController(rootView: border)
            controller.view.backgroundColor = .clear
            overlay.rootViewController = controller
            glowWindow = overlay
            overlay.alpha = 0
            overlay.isHidden = false
            UIView.animate(withDuration: 0.2) { overlay.alpha = 1 }
        }

        func detach() {
            guard let overlay = glowWindow else { return }
            glowWindow = nil
            UIView.animate(withDuration: 0.18, animations: {
                overlay.alpha = 0
            }, completion: { _ in overlay.isHidden = true })
        }
    }
}

@MainActor
final class FeedAIActivity: ObservableObject {
    static let shared = FeedAIActivity()
    @Published private(set) var count = 0
    func begin() { count += 1 }
    func end() { count = max(0, count - 1) }
}
