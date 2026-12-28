import SwiftUI
import WebKit

/// Ephemeral, non-persistent WKWebView fallback used ONLY when YouTube blocks direct AVPlayer
/// streams (e.g., cipher-only age-restricted videos). Cookies live strictly in memory for the
/// duration of this single video and are wiped automatically when the view is dismantled.
struct WebFallbackPlayerView: UIViewRepresentable {
    let videoId: String

    func makeCoordinator() -> Coordinator {
        Coordinator(videoId: videoId)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        // Clean full-bleed player styling inside our native viewport
        let css = "html, body { margin: 0 !important; padding: 0 !important; background: #000 !important; overflow: hidden !important; }"
        let js = """
        (function() {
            var style = document.createElement('style');
            style.textContent = '\(css)';
            document.head && document.head.appendChild(style);
        })();
        """
        let script = WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        config.userContentController.addUserScript(script)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.backgroundColor = .black
        webView.isOpaque = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.backgroundColor = .black
        webView.customUserAgent = YouTubeClientConfig.webUserAgent
        webView.navigationDelegate = context.coordinator

        loadVideo(videoId, into: webView, coordinator: context.coordinator)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.currentVideoId != videoId {
            context.coordinator.currentVideoId = videoId
            loadVideo(videoId, into: uiView, coordinator: context.coordinator)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.stopLoading()
        uiView.loadHTMLString("", baseURL: nil)
        uiView.configuration.userContentController.removeAllUserScripts()
    }

    private func loadVideo(_ id: String, into webView: WKWebView, coordinator: Coordinator) {
        guard let url = URL(string: "https://www.youtube.com/embed/\(id)?autoplay=1&playsinline=1&rel=0&modestbranding=1&iv_load_policy=3") else {
            return
        }
        let cookies = YouTubeAuthManager.sessionCookiesForWebFallback()
        guard !cookies.isEmpty else {
            var req = URLRequest(url: url)
            req.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
            webView.load(req)
            return
        }

        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        let group = DispatchGroup()
        for cookie in cookies {
            group.enter()
            cookieStore.setCookie(cookie) {
                group.leave()
            }
        }
        group.notify(queue: .main) {
            var req = URLRequest(url: url)
            req.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
            webView.load(req)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var currentVideoId: String

        init(videoId: String) {
            self.currentVideoId = videoId
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let host = navigationAction.request.url?.host?.lowercased() else {
                decisionHandler(.allow)
                return
            }
            // Keep navigation strictly scoped to YouTube / Google static assets required for playback.
            let allowed = host.hasSuffix("youtube.com")
                || host.hasSuffix("youtube-nocookie.com")
                || host.hasSuffix("googlevideo.com")
                || host.hasSuffix("ytimg.com")
                || host.hasSuffix("ggpht.com")
                || host.hasSuffix("gstatic.com")
                || host.hasSuffix("google.com")
            decisionHandler(allowed ? .allow : .cancel)
        }
    }
}
