import SwiftUI
import WebKit

struct YouTubeSignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: LocalStore
    @ObservedObject private var auth = YouTubeAuthManager.shared

    @State private var acceptedNotice = false
    @State private var isCapturing = false
    @State private var statusMessage: String?
    @State private var captureTask: Task<Void, Never>?
    @State private var didCompleteSignIn = false

    let onComplete: (Bool) -> Void

    var body: some View {
        NavigationStack {
            Group {
                if !acceptedNotice {
                    safetyNoticeView
                } else {
                    ZStack(alignment: .bottom) {
                        YouTubeLoginWebView {
                            attemptCookieCapture()
                        }
                        .ignoresSafeArea(edges: .bottom)

                        if isCapturing {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .tint(.white)
                                Text("Securing session in Keychain…")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                            .background(Color.black.opacity(0.82), in: Capsule())
                            .padding(.bottom, 20)
                        } else if let statusMessage {
                            Text(statusMessage)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.black.opacity(0.78), in: Capsule())
                                .padding(.bottom, 16)
                        }
                    }
                }
            }
            .navigationTitle(acceptedNotice ? "Sign In • \(store.activeProfile.name)" : "Account Safety")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        cancelAndClose()
                    }
                }
                if acceptedNotice {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            attemptCookieCapture(manual: true)
                        }
                        .disabled(isCapturing)
                    }
                }
            }
        }
        .onDisappear {
            captureTask?.cancel()
            if !didCompleteSignIn {
                Task { await auth.clearWebViewDataOnly() }
            }
        }
    }

    private var safetyNoticeView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.green)
                    Text("Use a Secondary Account")
                        .font(.title2.bold())
                    Text("This session will be linked only to profile \"\(store.activeProfile.name)\". Each Glow profile has its own isolated iOS Keychain slot. For your safety, we recommend using a secondary Google account rather than your primary one.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 14) {
                    protectionRow(
                        icon: "key.fill",
                        color: .blue,
                        title: "iOS Keychain only",
                        detail: "Only the minimal session cookies are kept, encrypted in Keychain (This Device Only). Never saved in plain files or logs."
                    )
                    protectionRow(
                        icon: "trash.fill",
                        color: .orange,
                        title: "WebView wiped immediately",
                        detail: "All WebKit browsing data and extra cookies are cleared the instant sign-in finishes or is canceled."
                    )
                    protectionRow(
                        icon: "network.badge.shield.half.filled",
                        color: .green,
                        title: "Strict host & client pinning",
                        detail: "Auth headers are sent only to youtube.com and music.youtube.com WEB calls — never to SponsorBlock, DeArrow, Lyrics, RYD, or video CDNs."
                    )
                    protectionRow(
                        icon: "eyeglasses",
                        color: .secondary,
                        title: "Incognito pauses account auth",
                        detail: "Turning on Incognito Mode instantly stops sending account cookies on every request."
                    )
                    protectionRow(
                        icon: "hand.raised.fill",
                        color: .purple,
                        title: "Read-only — no silent syncing",
                        detail: "Glow never writes likes, comments, subscriptions, or watch history back to Google's servers."
                    )
                }
                .padding(16)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                Button {
                    GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                    acceptedNotice = true
                } label: {
                    Text("Continue to Google Sign-In")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(20)
        }
    }

    private func protectionRow(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 24)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func attemptCookieCapture(manual: Bool = false) {
        guard !isCapturing else { return }
        captureTask?.cancel()
        captureTask = Task { @MainActor in
            let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            guard !Task.isCancelled else { return }
            let filteredCheck = cookies.filter {
                let d = $0.domain.lowercased()
                return d.hasSuffix("youtube.com") || d.hasSuffix("google.com")
            }
            let hasAuth = filteredCheck.contains { $0.name == "SAPISID" || $0.name == "__Secure-3PAPISID" }
                && filteredCheck.contains { $0.name == "SID" || $0.name == "__Secure-3PSID" }

            guard hasAuth else {
                if manual {
                    statusMessage = "Sign-in not detected yet. Finish logging into YouTube first."
                }
                return
            }

            isCapturing = true
            let ok = await auth.importCookies(filteredCheck, forProfileId: store.activeProfileId)
            isCapturing = false
            if ok {
                didCompleteSignIn = true
                GlowHaptics.success(enabled: store.settings.hapticsEnabled)
                onComplete(true)
                dismiss()
            } else {
                statusMessage = "Could not save session securely to Keychain."
            }
        }
    }

    private func cancelAndClose() {
        captureTask?.cancel()
        Task { await auth.clearWebViewDataOnly() }
        onComplete(false)
        dismiss()
    }
}

private struct YouTubeLoginWebView: UIViewRepresentable {
    let onPageLoaded: () -> Void

    private static let loginURL = URL(
        string: "https://accounts.google.com/AccountChooser?service=youtube&continue=https%3A%2F%2Fwww.youtube.com%2F"
    )!

    func makeCoordinator() -> Coordinator {
        Coordinator(onPageLoaded: onPageLoaded)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore.default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = YouTubeClientConfig.webUserAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: Self.loginURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onPageLoaded: () -> Void

        init(onPageLoaded: @escaping () -> Void) {
            self.onPageLoaded = onPageLoaded
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let host = webView.url?.host?.lowercased() else { return }
            if host.hasSuffix("youtube.com") {
                onPageLoaded()
            }
        }
    }
}
