import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var neuro: GlowNeuroEngine
    @ObservedObject private var ytAuth = YouTubeAuthManager.shared

    @State private var showExporter = false
    @State private var showImporter = false
    @State private var showWipeConfirm = false
    @State private var showProfileSwitcher = false
    @State private var showYouTubeSignIn = false
    @State private var showSignOutConfirm = false
    @State private var backupDocument: GlowJSONDocument?
    @State private var statusMessage: String?

    private var appVersionText: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "3.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(short) (build \(build))"
    }

    var body: some View {
        List {
            // Hero overview card (flat native surface)
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.red)
                                .frame(width: 52, height: 52)
                            Image(systemName: "play.fill")
                                .font(.title2.bold())
                                .foregroundStyle(.white)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Glow for iOS")
                                .font(.title3.bold())
                            Text("Version \(appVersionText)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 0) {
                        statCell(value: "\(store.subscriptions.count)", label: "Subs")
                        Divider().frame(height: 28)
                        statCell(value: "\(store.history.count)", label: "History")
                        Divider().frame(height: 28)
                        statCell(value: "\(store.playlists.count)", label: "Playlists")
                        Divider().frame(height: 28)
                        statCell(value: "\(neuro.state.totalInteractions)", label: "Signals")
                    }
                }
                .padding(.vertical, 6)
            }

            if let statusMessage {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(statusMessage)
                            .font(.footnote)
                        Spacer()
                        Button {
                            self.statusMessage = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section("Profiles & Incognito") {
                Button {
                    showProfileSwitcher = true
                } label: {
                    HStack {
                        settingsLabel(
                            store.isIncognito ? "Incognito Active" : store.activeProfile.name,
                            icon: store.isIncognito ? "eyeglasses" : "person.crop.circle.fill",
                            color: store.isIncognito ? .gray : GlowProfile.swiftUIColor(for: store.activeProfile.colorName)
                        )
                        .foregroundStyle(.primary)
                        Spacer()
                        Text("\(store.profiles.count) profiles")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }

                Toggle(isOn: Binding(
                    get: { store.isIncognito },
                    set: { store.setIncognito($0) }
                )) {
                    settingsLabel("Incognito Mode", icon: "eyeglasses", color: .secondary)
                }
            }

            Section {
                if ytAuth.isSignedIn {
                    HStack {
                        settingsLabel("YouTube Session Active", icon: "checkmark.shield.fill", color: .green)
                        Spacer()
                        Text(store.activeProfile.name)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        if let date = ytAuth.signedInAt {
                            Text("• \(date.formatted(.dateTime.month(.abbreviated).day()))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $ytAuth.useAccountForRequests) {
                        settingsLabel("Use Account (non-Incognito)", icon: "key.fill", color: .blue)
                    }

                    Button {
                        showYouTubeSignIn = true
                    } label: {
                        settingsLabel("Refresh Sign-In", icon: "arrow.clockwise", color: .orange)
                            .foregroundStyle(.primary)
                    }

                    Button(role: .destructive) {
                        showSignOutConfirm = true
                    } label: {
                        settingsLabel("Sign Out & Wipe Cookies", icon: "rectangle.portrait.and.arrow.right", color: .red)
                    }
                } else {
                    Button {
                        showYouTubeSignIn = true
                    } label: {
                        HStack {
                            settingsLabel("Sign In to YouTube", icon: "lock.shield.fill", color: .green)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            } header: {
                Text("YouTube Account • \(store.activeProfile.name)")
            } footer: {
                Text("Each Glow profile stores its own isolated YouTube session in iOS Keychain (This Device Only). Auth headers are sent strictly to youtube.com/music.youtube.com WEB calls, never synced back to Google, and paused automatically in Incognito Mode. Switching profiles switches accounts cleanly; deleting a profile wipes its Keychain cookies.")
            }

            Section("Playback & Quality") {
                Picker(selection: $store.settings.preferredQuality) {
                    ForEach(VideoQualityCap.allCases) { cap in
                        Text(cap.displayName).tag(cap)
                    }
                } label: {
                    settingsLabel("Default Quality", icon: "tv", color: .blue)
                }

                Toggle(isOn: $store.settings.preferHLS) {
                    settingsLabel("Adaptive HLS (up to 1080p+)", icon: "waveform.path.ecg", color: .cyan)
                }

                Toggle(isOn: $store.settings.autoplayEnabled) {
                    settingsLabel("Autoplay Next Video", icon: "play.circle", color: .indigo)
                }

                Toggle(isOn: $store.settings.backgroundAudioEnabled) {
                    settingsLabel("Background Audio", icon: "headphones", color: .purple)
                }

                Toggle(isOn: $store.settings.autoPiPEnabled) {
                    settingsLabel("Picture in Picture on Exit", icon: "pip.enter", color: .teal)
                }

                Picker(selection: $store.settings.resumePlaybackMode) {
                    ForEach(ResumePlaybackMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                } label: {
                    settingsLabel("Continue Playing", icon: "clock.arrow.circlepath", color: .red)
                }

                Picker(selection: $store.settings.defaultPlaybackSpeed) {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { speed in
                        Text(String(format: "%.2gx", speed)).tag(speed)
                    }
                } label: {
                    settingsLabel("Default Speed", icon: "speedometer", color: .orange)
                }
            }

            Section("Appearance & Region") {
                Picker(selection: $store.settings.theme) {
                    ForEach(GlowThemeID.allCases) { theme in
                        HStack {
                            Circle()
                                .fill(GlowPalette.forTheme(theme).accent)
                                .frame(width: 12, height: 12)
                            Text(theme.displayName)
                        }
                        .tag(theme)
                    }
                } label: {
                    settingsLabel("Theme", icon: "paintpalette.fill", color: GlowPalette.forTheme(store.settings.theme, accentChoice: store.settings.accentChoice).accent)
                }

                Picker(selection: $store.settings.accentChoice) {
                    ForEach(GlowAccentChoice.allCases) { choice in
                        HStack {
                            Circle()
                                .fill(choice.overrideColor ?? GlowPalette.forTheme(store.settings.theme).accent)
                                .frame(width: 12, height: 12)
                            Text(choice.displayName)
                        }
                        .tag(choice)
                    }
                } label: {
                    settingsLabel("Accent Color", icon: "drop.fill", color: GlowPalette.forTheme(store.settings.theme, accentChoice: store.settings.accentChoice).accent)
                }

                Picker(selection: $store.settings.defaultTab) {
                    ForEach(GlowDefaultTab.allCases) { tab in
                        Text(tab.displayName).tag(tab)
                    }
                } label: {
                    settingsLabel("Launch Tab", icon: "square.grid.2x2.fill", color: .indigo)
                }

                Picker(selection: $store.settings.feedDensity) {
                    ForEach(FeedDensity.allCases) { density in
                        Text(density.displayName).tag(density)
                    }
                } label: {
                    settingsLabel("Feed Density", icon: "rectangle.grid.1x2.fill", color: .teal)
                }

                Toggle(isOn: $store.settings.showShortsShelfOnHome) {
                    settingsLabel("Shorts Shelf on Home", icon: "play.square.stack.fill", color: .red)
                }

                Toggle(isOn: $store.settings.showContinueWatchingOnHome) {
                    settingsLabel("Continue Watching Shelf", icon: "clock.fill", color: .orange)
                }

                Toggle(isOn: $store.settings.showWatchProgressBars) {
                    settingsLabel("Watch Progress Bars", icon: "chart.bar.xaxis", color: .pink)
                }

                Toggle(isOn: $store.settings.progressiveBlurEnabled) {
                    settingsLabel("Progressive Edge Blur", icon: "aqi.medium", color: .cyan)
                }

                Toggle(isOn: $store.settings.hapticsEnabled) {
                    settingsLabel("Haptic Feedback", icon: "waveform", color: .purple)
                }

                Picker(selection: Binding(
                    get: { store.settings.regionCode.uppercased() },
                    set: { newCode in
                        store.settings.regionCode = newCode
                        store.save()
                        Task {
                            await InnerTubeService.shared.updateLocale(
                                gl: newCode,
                                hl: store.settings.languageCode
                            )
                        }
                        store.profileRevision += 1
                    }
                )) {
                    ForEach(GlowRegions.all, id: \.code) { region in
                        Text("\(region.name) (\(region.code))").tag(region.code)
                    }
                } label: {
                    settingsLabel("Content Region", icon: "globe", color: .blue)
                }
            }

            Section("Ad-Free & Community") {
                Toggle(isOn: $store.settings.sponsorBlockEnabled) {
                    settingsLabel("SponsorBlock", icon: "shield.checkmark.fill", color: .green)
                }

                if store.settings.sponsorBlockEnabled {
                    NavigationLink {
                        SponsorBlockSettingsView()
                    } label: {
                        settingsLabel("SponsorBlock Categories", icon: "slider.horizontal.3", color: .mint)
                    }
                }

                Toggle(isOn: $store.settings.deArrowEnabled) {
                    settingsLabel("DeArrow Titles & Thumbs", icon: "textformat.abc", color: .teal)
                }

                Toggle(isOn: $store.settings.returnYouTubeDislikeEnabled) {
                    settingsLabel("Return YouTube Dislike", icon: "hand.thumbsdown.fill", color: .red)
                }
            }

            Section("Intelligence & Alerts") {
                Toggle(isOn: $store.settings.neuroEnabled) {
                    settingsLabel("GlowNeuro Engine", icon: "brain.head.profile", color: .pink)
                }

                Toggle(isOn: $store.settings.appleAIEnabled) {
                    settingsLabel("Apple On-Device AI", icon: "sparkles", color: .purple)
                }

                Toggle(isOn: Binding(
                    get: { store.settings.subscriptionNotificationsEnabled },
                    set: { enabled in
                        store.settings.subscriptionNotificationsEnabled = enabled
                        store.save()
                        if enabled {
                            Task {
                                let granted = await SubscriptionNotificationManager.shared.requestPermissionAndEnable()
                                statusMessage = granted
                                    ? "Upload alerts enabled. Checking subscriptions…"
                                    : "Notification permission denied in iOS Settings."
                                if granted {
                                    await SubscriptionNotificationManager.shared.checkForNewUploads(sendLocalAlerts: false)
                                }
                            }
                        }
                    }
                )) {
                    settingsLabel("Upload Notifications", icon: "bell.badge.fill", color: .red)
                }

                NavigationLink(value: AppRoute.tasteDashboard) {
                    settingsLabel("Your Taste Dashboard", icon: "chart.bar.fill", color: .indigo)
                }

                NavigationLink(value: AppRoute.notifications) {
                    settingsLabel("Notifications Inbox", icon: "tray.full.fill", color: .blue)
                }
            }

            Section {
                Toggle(isOn: $store.settings.faceIDLockEnabled) {
                    settingsLabel("Face ID App Lock", icon: "faceid", color: .green)
                }

                Button {
                    showImporter = true
                } label: {
                    settingsLabel("Import Google Takeout (.zip)", icon: "square.and.arrow.down.fill", color: .blue)
                        .foregroundStyle(.primary)
                }

                Button {
                    if let data = store.exportBackupJSON() {
                        backupDocument = GlowJSONDocument(data: data)
                        showExporter = true
                    }
                } label: {
                    settingsLabel("Export Full Backup (JSON)", icon: "square.and.arrow.up.fill", color: .teal)
                        .foregroundStyle(.primary)
                }

                Button(role: .destructive) {
                    showWipeConfirm = true
                } label: {
                    settingsLabel("Wipe All Local Data", icon: "trash.fill", color: .red)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Privacy & Data")
            } footer: {
                Text("Drop your entire Google Takeout .zip (YouTube and YouTube Music) to import subscriptions, full watch history, search history, and playlists in one go. All data stays on your iPhone.")
            }

            Section {
                LabeledContent("Version", value: appVersionText)
                LabeledContent("Player", value: "AVPlayer (HLS / MP4 / M4A)")
                LabeledContent("Distribution", value: "Sideloadly (Unsigned IPA)")
                LabeledContent("License", value: "GPL-3.0")
                if let flowURL = URL(string: "https://github.com/Flow-Tube/Flow") {
                    Link(destination: flowURL) {
                        HStack {
                            Text("Original Project")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("Flow (Flow-Tube/Flow)")
                                .foregroundStyle(.secondary)
                            Image(systemName: "arrow.up.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            } header: {
                Text("About & Credits")
            } footer: {
                Text("Glow for iOS is an independent native SwiftUI port inspired by Flow. All credit for the original Flow project belongs to its author and contributors.")
            }
        }
        .listStyle(.insetGrouped)
        .glowProgressiveEdgeBlur([.top, .bottom], enabled: store.settings.progressiveBlurEnabled)
        .enableInteractivePopGesture()
        .navigationTitle("Settings")
        .sheet(isPresented: $showProfileSwitcher) {
            ProfileSwitcherSheet()
                .environmentObject(store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showYouTubeSignIn) {
            YouTubeSignInSheet { ok in
                if ok {
                    statusMessage = "YouTube session saved securely in Keychain."
                }
            }
            .environmentObject(store)
        }
        .confirmationDialog(
            "Sign out of YouTube and wipe all session cookies from Keychain and WebKit?",
            isPresented: $showSignOutConfirm,
            titleVisibility: .visible
        ) {
            Button("Sign Out & Wipe Cookies", role: .destructive) {
                Task {
                    await ytAuth.signOut()
                    statusMessage = "YouTube cookies wiped from Keychain and WebKit."
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: store.settings) { _, _ in
            store.save()
        }
        .fileExporter(
            isPresented: $showExporter,
            document: backupDocument,
            contentType: .json,
            defaultFilename: "glow-ios-backup.json"
        ) { result in
            if case .success = result {
                statusMessage = "Backup exported successfully."
            }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.zip, .json, .commaSeparatedText, .plainText]
        ) { result in
            switch result {
            case .success(let url):
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else {
                    statusMessage = "Could not read selected file."
                    return
                }
                let summary = YouTubeDataImporter.importFile(
                    data: data,
                    fileName: url.lastPathComponent,
                    store: store,
                    neuro: neuro
                )
                statusMessage = summary.message
            case .failure(let error):
                statusMessage = error.localizedDescription
            }
        }
        .confirmationDialog(
            "Wipe all local history, playlists, downloads, and taste data?",
            isPresented: $showWipeConfirm,
            titleVisibility: .visible
        ) {
            Button("Wipe Everything", role: .destructive) {
                store.wipeAllData()
                statusMessage = "All local data deleted."
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func settingsLabel(_ title: String, icon: String, color: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            Text(title)
        }
    }

    private func statCell(value: String, label: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.headline.monospacedDigit())
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

struct SponsorBlockSettingsView: View {
    @EnvironmentObject private var store: LocalStore

    var body: some View {
        List {
            Section {
                ForEach(SponsorBlockCategory.allCases) { cat in
                    Picker(selection: Binding(
                        get: { store.settings.action(for: cat.rawValue) },
                        set: { newAction in
                            store.settings.sponsorBlockActions[cat.rawValue] = newAction
                            store.save()
                        }
                    )) {
                        ForEach(SponsorBlockAction.allCases) { act in
                            Text(act.displayName).tag(act)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(GlowPalette.sponsorColor(for: cat.rawValue))
                                .frame(width: 10, height: 10)
                            Text(cat.displayName)
                        }
                    }
                }
            } footer: {
                Text("SponsorBlock queries send only the first 4 characters of each video ID's SHA-256 hash.")
            }
        }
        .navigationTitle("SponsorBlock")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct GlowJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
