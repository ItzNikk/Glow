import SwiftUI
import Combine

struct SkeletonCardView: View {
    var edgeToEdge: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var visible = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var pulsing: Bool { visible && !lowPower && !reduceMotion && phase == .active }
    @State private var dimmed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RoundedRectangle(cornerRadius: edgeToEdge ? 0 : 14, style: .continuous)
                .fill(Color.secondary.opacity(dimmed ? 0.12 : 0.24))
                .aspectRatio(16.0 / 9.0, contentMode: .fill)

            HStack(alignment: .top, spacing: 11) {
                Circle()
                    .fill(Color.secondary.opacity(dimmed ? 0.12 : 0.24))
                    .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 7) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.secondary.opacity(dimmed ? 0.12 : 0.24))
                        .frame(height: 14)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.secondary.opacity(dimmed ? 0.10 : 0.20))
                        .frame(width: 180, height: 11)
                }
                Spacer(minLength: 16)
            }
            .padding(.horizontal, edgeToEdge ? 14 : 0)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .onChange(of: pulsing) { _, active in
            withAnimation(active ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : nil) {
                dimmed = active
            }
        }
        .accessibilityHidden(true)
    }
}
