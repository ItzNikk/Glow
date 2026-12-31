import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import ObjectiveC

// MARK: - Native iOS 26 Liquid Glass & Progressive Scroll Edge Blur Helpers (with iOS 18-25 fallback)

extension View {
    /// Applies real Liquid Glass on iOS 26+, falling back to system ultraThinMaterial on iOS 18-25.
    @ViewBuilder
    func glowGlassCapsule(interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if interactive {
                self.glassEffect(.regular.interactive(), in: Capsule())
            } else {
                self.glassEffect(.regular, in: Capsule())
            }
        } else {
            self
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
        }
    }

    @ViewBuilder
    func glowGlassRounded(cornerRadius: CGFloat = 18, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if interactive {
                self.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        } else {
            self
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
                )
        }
    }

    /// Standard native flat button style (keeps Liquid Glass reserved for navigation chrome).
    @ViewBuilder
    func glowGlassButtonStyle() -> some View {
        self
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
    }

    /// Standard native prominent button style (Subscribe, Retry, Primary actions).
    @ViewBuilder
    func glowGlassProminentButtonStyle() -> some View {
        self
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
    }

    /// Uses Apple's native iOS 26+ progressive scroll edge blur (`scrollEdgeEffectStyle`).
    @ViewBuilder
    func glowProgressiveEdgeBlur(_ edges: Edge.Set = [.top, .bottom], enabled: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(enabled ? .soft : .hard, for: edges)
        } else {
            self
        }
    }

    @ViewBuilder
    func glowTabBarMinimize() -> some View {
        if #available(iOS 26.0, *) {
            self.tabBarMinimizeBehavior(.never)
        } else {
            self
        }
    }

    /// Re-enables Apple's native interactive/predictive swipe-back gesture on NavigationStack
    /// screens even when `.toolbar(.hidden, for: .navigationBar)` is used.
    func enableInteractivePopGesture() -> some View {
        self.background(InteractivePopGestureEnabler())
    }
}

private var glowPopDelegateKey: UInt8 = 0

private final class GlowPopGestureCoordinator: NSObject, UIGestureRecognizerDelegate {
    weak var navigationController: UINavigationController?

    private func isNativePopRecognizer(_ gestureRecognizer: UIGestureRecognizer, in nav: UINavigationController) -> Bool {
        if gestureRecognizer === nav.interactivePopGestureRecognizer {
            return true
        }
        if #available(iOS 26.0, *) {
            if gestureRecognizer === nav.interactiveContentPopGestureRecognizer {
                return true
            }
        }
        return false
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav = navigationController,
              nav.viewControllers.count > 1,
              nav.transitionCoordinator == nil else {
            return false
        }
        if gestureRecognizer !== nav.interactivePopGestureRecognizer,
           let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let velocity = pan.velocity(in: pan.view)
            guard velocity.x > 0, abs(velocity.x) > abs(velocity.y) * 1.05 else {
                return false
            }
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let nav = navigationController, nav.viewControllers.count > 1 else {
            return false
        }
        if gestureRecognizer !== nav.interactivePopGestureRecognizer {
            var currentView: UIView? = touch.view
            while let view = currentView {
                if view is UISlider {
                    return false
                }
                if let scrollView = view as? UIScrollView,
                   scrollView.contentSize.width > scrollView.bounds.width + 1,
                   scrollView.contentOffset.x > 1 {
                    return false
                }
                currentView = view.superview
            }
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let nav = navigationController else { return false }
        guard isNativePopRecognizer(gestureRecognizer, in: nav) else { return false }
        if otherGestureRecognizer.name == "GlowChannelTabSwipe" {
            return gestureRecognizer === nav.interactivePopGestureRecognizer
        }
        if gestureRecognizer === nav.interactivePopGestureRecognizer {
            return otherGestureRecognizer.view is UIScrollView
        }
        // For iOS 26+ full-width predictive content pop, require vertical scroll views
        // to defer so slightly diagonal back swipes on Home/feeds/detail feel reliable.
        if let scrollView = otherGestureRecognizer.view as? UIScrollView,
           scrollView.contentSize.width <= scrollView.bounds.width + 1 || scrollView.contentOffset.x <= 1 {
            return true
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let nav = navigationController else { return false }
        if gestureRecognizer !== nav.interactivePopGestureRecognizer {
            return otherGestureRecognizer.name == "GlowChannelTabSwipe"
        }
        return false
    }
}

private struct InteractivePopGestureEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PopGestureHostViewController {
        PopGestureHostViewController()
    }

    func updateUIViewController(_ uiViewController: PopGestureHostViewController, context: Context) {
        uiViewController.enableGestures()
    }

    final class PopGestureHostViewController: UIViewController {
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            enableGestures()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            enableGestures()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enableGestures()
        }

        func enableGestures() {
            guard let nav = navigationController else { return }
            let coordinator: GlowPopGestureCoordinator
            if let existing = objc_getAssociatedObject(nav, &glowPopDelegateKey) as? GlowPopGestureCoordinator {
                coordinator = existing
            } else {
                let created = GlowPopGestureCoordinator()
                objc_setAssociatedObject(nav, &glowPopDelegateKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                coordinator = created
            }
            coordinator.navigationController = nav

            // Keep recognizers enabled; `gestureRecognizerShouldBegin` safely gates on viewControllers.count > 1.
            nav.interactivePopGestureRecognizer?.isEnabled = true
            nav.interactivePopGestureRecognizer?.delegate = coordinator
            if #available(iOS 26.0, *) {
                nav.interactiveContentPopGestureRecognizer?.isEnabled = true
                nav.interactiveContentPopGestureRecognizer?.delegate = coordinator
            }
        }
    }
}

/// Button style that only triggers when the user taps cleanly without dragging/swiping,
/// preventing accidental video opens while scrolling or swiping horizontally.
struct GlowScrollSafeButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .overlay(ScrollSafeTapOverlay(action: { configuration.trigger() }))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { configuration.trigger() }
    }
}

extension PrimitiveButtonStyle where Self == GlowScrollSafeButtonStyle {
    static var glowScrollSafe: GlowScrollSafeButtonStyle { GlowScrollSafeButtonStyle() }
}

private final class StrictTapGestureRecognizer: UIGestureRecognizer {
    private var startPoint: CGPoint = .zero
    private let maxMovement: CGFloat = 10

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard touches.count == 1, let touch = touches.first else {
            state = .failed
            return
        }
        startPoint = touch.location(in: view)
        state = .possible
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard state == .possible, let touch = touches.first else { return }
        let current = touch.location(in: view)
        if hypot(current.x - startPoint.x, current.y - startPoint.y) > maxMovement {
            state = .failed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard state == .possible, let touch = touches.first else {
            state = .failed
            return
        }
        let current = touch.location(in: view)
        if hypot(current.x - startPoint.x, current.y - startPoint.y) <= maxMovement {
            state = .recognized
        } else {
            state = .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        state = .cancelled
    }

    override func reset() {
        super.reset()
        startPoint = .zero
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }
}

private struct ScrollSafeTapOverlay: UIViewRepresentable {
    let action: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeUIView(context: Context) -> TapHostView {
        let view = TapHostView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        let recognizer = StrictTapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = context.coordinator
        view.addGestureRecognizer(recognizer)
        return view
    }

    func updateUIView(_ uiView: TapHostView, context: Context) {
        context.coordinator.action = action
    }

    final class TapHostView: UIView {}

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func handleTap(_ recognizer: StrictTapGestureRecognizer) {
            guard recognizer.state == .recognized else { return }
            action()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}

enum GlowHaptics {
    @MainActor
    static func light(enabled: Bool) {
        guard enabled else { return }
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.impactOccurred()
    }

    @MainActor
    static func selection(enabled: Bool) {
        guard enabled else { return }
        let gen = UISelectionFeedbackGenerator()
        gen.selectionChanged()
    }

    @MainActor
    static func success(enabled: Bool) {
        guard enabled else { return }
        let gen = UINotificationFeedbackGenerator()
        gen.notificationOccurred(.success)
    }
}

/// Shared YouTube-style persistent Incognito bar across Home, Search, Music & Library.
struct GlowIncognitoBar: View {
    var compact: Bool = false
    let onTurnOff: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "eyeglasses")
                .font((compact ? Font.caption : Font.subheadline).weight(.semibold))
                .foregroundStyle(.white)
            VStack(alignment: .leading, spacing: 1) {
                Text("You're incognito")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                if !compact {
                    Text("History, searches & taste learning are paused")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button("Turn off", action: onTurnOff)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.18), in: Capsule())
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, compact ? 7 : 10)
        .background(Color.black.opacity(0.90))
    }
}

struct GlowGlassGroup<Content: View>: View {
    let spacing: CGFloat
    let content: () -> Content

    init(spacing: CGFloat = 12, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

// Track horizontal pans independently from the pager, scroll views and player tap controls.
struct PlayerBackPan: UIGestureRecognizerRepresentable {
    let changed: (CGFloat) -> Void
    let ended: (Bool) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let dx = max(0, pan.translation(in: nil).x)
        switch pan.state {
        case .began, .changed:
            changed(dx)
        case .ended:
            let width = pan.view?.bounds.width ?? 390
            ended(dx > width * 0.26 || (dx > 26 && pan.velocity(in: nil).x > 540))
        case .cancelled, .failed:
            ended(false)
        default: break
        }
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: nil)
            return v.x > abs(v.y) * 1.2
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
