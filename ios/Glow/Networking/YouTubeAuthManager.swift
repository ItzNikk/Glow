import Foundation
import Security
import CryptoKit
import WebKit
import Combine

/// Optional, read-only YouTube session manager with strict privacy & safety guards:
/// - Session cookies live strictly in iOS Keychain (`WhenUnlockedThisDeviceOnly`).
/// - Only an allowlisted set of YouTube auth cookies is kept; WebKit data is wiped right after import & on sign-out.
/// - Auth headers (`Cookie` + `Authorization: SAPISIDHASH`) are pinned strictly to `youtube.com` / `music.youtube.com`
///   and ONLY on `WEB` / `WEB_REMIX` requests (never mobile client spoofing, never third-party APIs or video CDNs).
/// - Incognito mode instantaneously suppresses all account cookies & auth headers.
@MainActor
final class YouTubeAuthManager: ObservableObject {
    static let shared = YouTubeAuthManager()

    @Published private(set) var activeProfileId: String = GlowProfile.defaultID
    @Published private(set) var isSignedIn: Bool = false
    @Published private(set) var signedInAt: Date?
    @Published var useAccountForRequests: Bool = true {
        didSet {
            guard !isApplyingProfileState else { return }
            UserDefaults.standard.set(useAccountForRequests, forKey: Self.enabledDefaultsKey(for: activeProfileId))
            Self.updateSharedCache(
                cookies: Self.readSnapshot().cookies,
                enabled: useAccountForRequests,
                incognito: Self.readSnapshot().incognito
            )
        }
    }

    private var isApplyingProfileState = false
    private static let keychainService = "io.github.glow.youtube.auth"

    private static func keychainAccount(for profileId: String) -> String {
        "session_cookies_v1_\(profileId)"
    }

    private static func signedInAtKey(for profileId: String) -> String {
        "glow_yt_auth_signed_in_at_\(profileId)"
    }

    private static func enabledDefaultsKey(for profileId: String) -> String {
        "glow_yt_auth_enabled_\(profileId)"
    }

    // Minimal allowlist required for InnerTube WEB session & age-gate authorization.
    private static let allowedCookieNames: Set<String> = [
        "SID", "HSID", "SSID", "APISID", "SAPISID",
        "__Secure-1PSID", "__Secure-3PSID",
        "__Secure-1PAPISID", "__Secure-3PAPISID",
        "__Secure-1PSIDTS", "__Secure-3PSIDTS",
        "LOGIN_INFO"
    ]

    private nonisolated static let allowedOrigins: Set<String> = [
        "https://www.youtube.com",
        "https://music.youtube.com"
    ]

    private struct SharedCache: Sendable {
        var cookies: [String: String] = [:]
        var enabled: Bool = true
        var incognito: Bool = false
    }

    private nonisolated static let cacheLock = NSLock()
    private nonisolated(unsafe) static var sharedCache = SharedCache()

    private init() {
        switchToProfile(id: GlowProfile.defaultID)
    }

    /// Switches the active YouTube session to the given Glow profile's isolated Keychain slot.
    func switchToProfile(id profileId: String) {
        isApplyingProfileState = true
        activeProfileId = profileId

        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: Self.enabledDefaultsKey(for: profileId)) as? Bool ?? true
        useAccountForRequests = enabled

        let loaded = Self.loadCookiesFromKeychain(for: profileId)
        let valid = Self.hasRequiredAuthCookie(loaded) ? loaded : [:]
        if valid.isEmpty && !loaded.isEmpty {
            Self.deleteCookiesFromKeychain(for: profileId)
        }
        isSignedIn = !valid.isEmpty
        if !valid.isEmpty, let ts = defaults.object(forKey: Self.signedInAtKey(for: profileId)) as? Double {
            signedInAt = Date(timeIntervalSince1970: ts)
        } else {
            signedInAt = nil
        }

        let currentIncognito = Self.readSnapshot().incognito
        Self.updateSharedCache(cookies: valid, enabled: enabled, incognito: currentIncognito)
        isApplyingProfileState = false
    }

    /// Fast check for displaying a linked-account badge in the Profile Switcher.
    func isSignedIn(profileId: String) -> Bool {
        if profileId == activeProfileId { return isSignedIn }
        let loaded = Self.loadCookiesFromKeychain(for: profileId)
        return Self.hasRequiredAuthCookie(loaded)
    }

    /// Deletes a profile's isolated YouTube session cookies & preferences (called when deleting a profile).
    func deleteAccountData(forProfileId profileId: String) {
        Self.deleteCookiesFromKeychain(for: profileId)
        UserDefaults.standard.removeObject(forKey: Self.signedInAtKey(for: profileId))
        UserDefaults.standard.removeObject(forKey: Self.enabledDefaultsKey(for: profileId))
        if profileId == activeProfileId {
            isSignedIn = false
            signedInAt = nil
            Self.updateSharedCache(
                cookies: [:],
                enabled: useAccountForRequests,
                incognito: Self.readSnapshot().incognito
            )
        }
    }

    // MARK: - Thread-safe Read Path (called from actor InnerTubeService)

    nonisolated static func setIncognito(_ incognito: Bool) {
        cacheLock.lock()
        sharedCache.incognito = incognito
        cacheLock.unlock()
    }

    private nonisolated static func readSnapshot() -> SharedCache {
        cacheLock.lock()
        let snap = sharedCache
        cacheLock.unlock()
        return snap
    }

    private nonisolated static func updateSharedCache(cookies: [String: String], enabled: Bool, incognito: Bool) {
        cacheLock.lock()
        sharedCache.cookies = cookies
        sharedCache.enabled = enabled
        sharedCache.incognito = incognito
        cacheLock.unlock()
    }

    /// Returns pinned `Cookie` + `Authorization: SAPISIDHASH` headers ONLY when:
    /// - user is signed in with a valid SAPISID / __Secure-3PAPISID cookie
    /// - account usage toggle is ON
    /// - Incognito mode is OFF
    /// - target origin is strictly `https://www.youtube.com` or `https://music.youtube.com`
    nonisolated static func authHeaders(forOrigin origin: String) -> [String: String]? {
        guard allowedOrigins.contains(origin) else { return nil }
        let snap = readSnapshot()
        guard !snap.incognito, snap.enabled, !snap.cookies.isEmpty else { return nil }
        guard let sapisid = snap.cookies["SAPISID"] ?? snap.cookies["__Secure-3PAPISID"] ?? snap.cookies["__Secure-1PAPISID"],
              !sapisid.isEmpty else {
            return nil
        }

        var parts = snap.cookies
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
        // Always keep Restricted Mode OFF and consent accepted alongside session cookies.
        parts.append("PREF=f2=8000000")
        parts.append("SOCS=CAI")
        let cookieHeader = parts.joined(separator: "; ")

        let ts = Int(Date().timeIntervalSince1970)
        let hashInput = "\(ts) \(sapisid) \(origin)"
        let digest = Insecure.SHA1.hash(data: Data(hashInput.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let authHeader = "SAPISIDHASH \(ts)_\(hex)"

        return [
            "Cookie": cookieHeader,
            "Authorization": authHeader,
            "X-Goog-AuthUser": "0"
        ]
    }

    /// Returns ephemeral HTTPCookie objects for the non-persistent WKWebView fallback player
    /// (respecting both Incognito Mode and the per-profile account toggle).
    nonisolated static func sessionCookiesForWebFallback() -> [HTTPCookie] {
        let snap = readSnapshot()
        guard !snap.incognito, snap.enabled, !snap.cookies.isEmpty else { return [] }
        var list: [HTTPCookie] = []
        for (name, value) in snap.cookies {
            let props: [HTTPCookiePropertyKey: Any] = [
                .domain: ".youtube.com",
                .path: "/",
                .name: name,
                .value: value,
                .secure: "TRUE"
            ]
            if let cookie = HTTPCookie(properties: props) {
                list.append(cookie)
            }
        }
        for (name, value) in [("PREF", "f2=8000000"), ("SOCS", "CAI")] {
            let props: [HTTPCookiePropertyKey: Any] = [
                .domain: ".youtube.com",
                .path: "/",
                .name: name,
                .value: value,
                .secure: "TRUE"
            ]
            if let cookie = HTTPCookie(properties: props) {
                list.append(cookie)
            }
        }
        return list
    }

    // MARK: - Sign In / Sign Out

    /// Extracts only allowlisted YouTube auth cookies, stores them in iOS Keychain,
    /// and wipes WKWebsiteDataStore so no leftover browser tracking data stays on disk.
    func importCookies(_ rawCookies: [HTTPCookie], forProfileId targetProfileId: String? = nil) async -> Bool {
        let profileId = targetProfileId ?? activeProfileId
        var filtered: [String: String] = [:]
        for cookie in rawCookies {
            let domain = cookie.domain.lowercased()
            guard domain.hasSuffix("youtube.com") || domain.hasSuffix("google.com") else { continue }
            guard Self.allowedCookieNames.contains(cookie.name) else { continue }
            guard !cookie.value.isEmpty else { continue }
            // Prefer youtube.com domain cookies if duplicates exist across google.com & youtube.com.
            if filtered[cookie.name] == nil || domain.hasSuffix("youtube.com") {
                filtered[cookie.name] = cookie.value
            }
        }

        guard Self.hasRequiredAuthCookie(filtered) else { return false }

        guard Self.saveCookiesToKeychain(filtered, for: profileId) else { return false }
        let now = Date()
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.signedInAtKey(for: profileId))
        if profileId == activeProfileId {
            isSignedIn = true
            signedInAt = now
            Self.updateSharedCache(
                cookies: filtered,
                enabled: useAccountForRequests,
                incognito: Self.readSnapshot().incognito
            )
        }
        await Self.wipeWebViewDataStore()
        return true
    }

    func signOut() async {
        Self.deleteCookiesFromKeychain(for: activeProfileId)
        UserDefaults.standard.removeObject(forKey: Self.signedInAtKey(for: activeProfileId))
        isSignedIn = false
        signedInAt = nil
        Self.updateSharedCache(
            cookies: [:],
            enabled: useAccountForRequests,
            incognito: Self.readSnapshot().incognito
        )
        await Self.wipeWebViewDataStore()
    }

    func clearWebViewDataOnly() async {
        await Self.wipeWebViewDataStore()
    }

    static func hasRequiredAuthCookie(_ cookies: [String: String]) -> Bool {
        let hasSAPISID = !(cookies["SAPISID"] ?? "").isEmpty
            || !(cookies["__Secure-3PAPISID"] ?? "").isEmpty
            || !(cookies["__Secure-1PAPISID"] ?? "").isEmpty
        let hasSID = !(cookies["SID"] ?? "").isEmpty
            || !(cookies["__Secure-3PSID"] ?? "").isEmpty
            || !(cookies["__Secure-1PSID"] ?? "").isEmpty
        return hasSAPISID && hasSID
    }

    private static func wipeWebViewDataStore() async {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await withCheckedContinuation { continuation in
            store.fetchDataRecords(ofTypes: types) { records in
                store.removeData(ofTypes: types, for: records) {
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - Keychain Storage (WhenUnlockedThisDeviceOnly)

    private static func saveCookiesToKeychain(_ cookies: [String: String], for profileId: String) -> Bool {
        guard let data = try? JSONEncoder().encode(cookies) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount(for: profileId)
        ]
        SecItemDelete(query as CFDictionary)

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        return status == errSecSuccess
    }

    private static func loadCookiesFromKeychain(for profileId: String) -> [String: String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount(for: profileId),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    private static func deleteCookiesFromKeychain(for profileId: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount(for: profileId)
        ]
        SecItemDelete(query as CFDictionary)
    }
}
