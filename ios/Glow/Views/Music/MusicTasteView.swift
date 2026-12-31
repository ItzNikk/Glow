import SwiftUI
import UIKit

struct MusicTasteView: View {
    var onApply: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var store: LocalStore
    @ObservedObject private var tasteStore = MusicTasteStore.shared

    @State private var artistQuery = ""
    @State private var artistMatches: [ChannelInfo] = []
    @State private var isSearchingArtists = false
    @State private var muteArtistText = ""
    @State private var customLanguageText = ""
    @State private var statusBanner: String?
    @State private var showResetConfirm = false
    @State private var artistSearchTask: Task<Void, Never>?

    private var suggestedArtists: [(name: String, channelId: String, avatarURL: String)] {
        guard !store.isIncognito else { return [] }
        var seen = Set<String>()
        var out: [(String, String, String)] = []
        let candidates = store.favorites.filter(\.isMusic) + store.history.prefix(60).map(\.video).filter(\.isMusic)
        for track in candidates {
            let raw = track.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = MusicTaste.normalizedArtist(raw)
            guard !key.isEmpty,
                  tasteStore.artistPreference(forName: raw, channelId: track.channelId) == nil,
                  seen.insert(key).inserted else { continue }
            out.append((raw, track.channelId, track.channelAvatarURL))
            if out.count >= 10 { break }
        }
        return out
    }

    var body: some View {
        List {
            if store.isIncognito {
                incognitoNoticeSection
            }

            if let statusBanner {
                statusSection(statusBanner)
            }

            artistsSection
                .disabled(store.isIncognito)

            mutedArtistsSection
                .disabled(store.isIncognito)

            languagesSection
                .disabled(store.isIncognito)

            summarySection
        }
        .glowProgressiveEdgeBlur([.top, .bottom], enabled: store.settings.progressiveBlurEnabled)
        .navigationTitle("Music Taste")
        .navigationBarTitleDisplayMode(.inline)
        .keyboardControls()
        .enableInteractivePopGesture()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                EditButton()
                    .disabled(store.isIncognito || tasteStore.preferredLanguages.count < 2)
            }
        }
        .onChange(of: artistQuery) { _, newValue in
            scheduleArtistSearch(for: newValue)
        }
        .onDisappear {
            artistSearchTask?.cancel()
        }
        .confirmationDialog(
            "Reset all Music artists and languages?",
            isPresented: $showResetConfirm,
            titleVisibility: .visible
        ) {
            Button("Reset Music Taste", role: .destructive) {
                GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                tasteStore.resetAll()
                announce("Music taste reset.")
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Sections

    private var incognitoNoticeSection: some View {
        Section {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Incognito Mode is Active")
                        .font(.subheadline.weight(.semibold))
                    Text("Personalized Music taste recommendations and edits are paused until you turn off Incognito.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "eyeglasses")
                    .foregroundStyle(.orange)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func statusSection(_ message: String) -> some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.caption)
                Spacer()
                Button {
                    statusBanner = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss status message")
            }
        }
    }

    private var artistsSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("Search or add artist…", text: $artistQuery)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { addTypedArtist() }
                    .accessibilityLabel("Search or add preferred artist")

                if isSearchingArtists {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Searching artists")
                }

                Button("Add") { addTypedArtist() }
                    .font(.subheadline.weight(.bold))
                    .disabled(artistQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityHint("Adds this artist to your preferred Music taste")
            }

            if !artistMatches.isEmpty {
                ForEach(artistMatches) { match in
                    artistMatchRow(match)
                }
            }

            if !suggestedArtists.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("From your listening")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(suggestedArtists, id: \.name) { item in
                                Button {
                                    GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                                    tasteStore.addOrBoostArtist(
                                        name: item.name,
                                        channelId: item.channelId,
                                        avatarURL: item.avatarURL
                                    )
                                    announce("Added \(item.name) to preferred artists.")
                                } label: {
                                    Label(item.name, systemImage: "plus")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(Color(.secondarySystemBackground), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Add \(item.name)")
                                .accessibilityHint("Boosts songs by \(item.name) in recommendations")
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            if tasteStore.preferredArtists.isEmpty {
                Text("No preferred artists yet. Search above or add from your listening to boost them in Music shelves, Smart Play, and Discovery Radio.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(tasteStore.preferredArtists) { artist in
                    preferredArtistRow(artist)
                }
            }
        } header: {
            Text("Preferred Artists")
        } footer: {
            Text("Boosted artists shape Music home shelves, Smart Play, Discovery Radio, and infinite play.")
        }
    }

    private func artistMatchRow(_ match: ChannelInfo) -> some View {
        let existing = tasteStore.artistPreference(forName: match.name, channelId: match.id)
        let isPreferred = existing != nil && existing?.isMuted == false
        return Button {
            GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
            tasteStore.addOrBoostArtist(
                name: match.name,
                channelId: match.id,
                avatarURL: match.avatarURL
            )
            artistQuery = ""
            artistMatches = []
            announce("Added \(match.name) to preferred artists.")
        } label: {
            HStack(spacing: 10) {
                ChannelAvatarView(
                    channelId: match.id,
                    channelName: match.name,
                    avatarURL: match.avatarURL,
                    size: 34
                )
                Text(match.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                Text(isPreferred ? "Boosted" : "Add")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isPreferred ? .green : .red)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPreferred ? "\(match.name), already boosted" : "Add \(match.name)")
        .accessibilityHint("Saves \(match.name) to your preferred artists")
    }

    private func preferredArtistRow(_ artist: MusicArtistPreference) -> some View {
        let levelText = weightDescription(artist.weight)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                artistAvatar(artist)

                VStack(alignment: .leading, spacing: 2) {
                    Text(artist.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    Text("\(Int(artist.weight.rounded()))/10 · \(levelText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                Button {
                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                    tasteStore.setArtistWeight(id: artist.id, weight: artist.weight - 1.0)
                } label: {
                    Image(systemName: "minus.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 36, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(artist.weight <= MusicTasteStore.minWeight)
                .accessibilityLabel("Decrease \(artist.name) influence")

                Button {
                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                    tasteStore.setArtistWeight(id: artist.id, weight: artist.weight + 1.0)
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.red)
                        .frame(minWidth: 36, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(artist.weight >= MusicTasteStore.maxWeight)
                .accessibilityLabel("Increase \(artist.name) influence")

                Menu {
                    Button("Mute artist", systemImage: "hand.raised.slash") {
                        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                        tasteStore.muteArtist(
                            name: artist.name,
                            channelId: artist.channelId,
                            avatarURL: artist.avatarURL
                        )
                        announce("Muted \(artist.name).")
                    }
                    Button("Remove", systemImage: "trash", role: .destructive) {
                        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                        tasteStore.removeArtist(id: artist.id)
                        announce("Removed \(artist.name).")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 36, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More actions for \(artist.name)")
            }

            Slider(
                value: Binding(
                    get: { artist.weight },
                    set: { tasteStore.setArtistWeight(id: artist.id, weight: $0) }
                ),
                in: MusicTasteStore.minWeight...MusicTasteStore.maxWeight,
                step: 1.0
            )
            .tint(.red)
            .accessibilityLabel("\(artist.name) recommendation weight")
            .accessibilityValue("\(Int(artist.weight.rounded())) out of 10, \(levelText)")
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                tasteStore.removeArtist(id: artist.id)
                announce("Removed \(artist.name).")
            } label: {
                Label("Remove", systemImage: "trash")
            }
            Button {
                tasteStore.muteArtist(
                    name: artist.name,
                    channelId: artist.channelId,
                    avatarURL: artist.avatarURL
                )
                announce("Muted \(artist.name).")
            } label: {
                Label("Mute", systemImage: "hand.raised.slash")
            }
            .tint(.orange)
        }
    }

    private var mutedArtistsSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("Mute an artist…", text: $muteArtistText)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { muteTypedArtist() }
                    .accessibilityLabel("Mute artist by name")

                Button("Mute") { muteTypedArtist() }
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.orange)
                    .disabled(muteArtistText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityHint("Hides this artist from Music recommendations")
            }

            if tasteStore.mutedArtists.isEmpty {
                Text("Muted artists are filtered out of Smart Play, Discovery Radio, and Music shelves.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(tasteStore.mutedArtists) { artist in
                    HStack(spacing: 10) {
                        Image(systemName: "hand.raised.slash.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(artist.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                        Spacer()
                        Button("Unmute") {
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            tasteStore.unmuteArtist(id: artist.id)
                            announce("Unmuted \(artist.name).")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.blue)
                        .buttonStyle(.plain)
                        .accessibilityHint("Restores \(artist.name) as a preferred artist")

                        Button(role: .destructive) {
                            GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                            tasteStore.removeArtist(id: artist.id)
                            announce("Removed \(artist.name) from muted artists.")
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .frame(minWidth: 32, minHeight: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(artist.name) from muted list")
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            tasteStore.removeArtist(id: artist.id)
                            announce("Removed \(artist.name) from muted list.")
                        } label: {
                            Label("Remove", systemImage: "trash")
                        }
                    }
                }
            }
        } header: {
            Text("Muted Artists")
        }
    }

    private var languagesSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("Add custom language…", text: $customLanguageText)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { addCustomLanguage() }
                    .accessibilityLabel("Add custom song language")

                Button("Add") { addCustomLanguage() }
                    .font(.subheadline.weight(.bold))
                    .disabled(customLanguageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 108), spacing: 8)],
                alignment: .leading,
                spacing: 8
            ) {
                ForEach(MusicTasteStore.supportedLanguages, id: \.self) { language in
                    let isSelected = tasteStore.isLanguageSelected(language)
                    Button {
                        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                            tasteStore.toggleLanguage(language)
                        }
                        announce(isSelected ? "Removed \(language)." : "Added \(language).")
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "plus.circle")
                                .font(.caption.weight(.semibold))
                            Text(language)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(isSelected ? Color(.systemBackground) : .primary)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            isSelected ? Color.red : Color(.secondarySystemBackground),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(language)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityHint(isSelected ? "Double-tap to remove from preferred languages" : "Double-tap to add to preferred languages")
                }
            }
            .padding(.vertical, 4)

            if tasteStore.preferredLanguages.isEmpty {
                Text("Select one or more languages to bring tailored language shelves and boost matching tracks in Smart Play & Discovery Radio.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(tasteStore.preferredLanguages.enumerated()), id: \.element.id) { index, language in
                    languageRow(language, index: index, total: tasteStore.preferredLanguages.count)
                }
                .onMove { source, destination in
                    tasteStore.moveLanguages(from: source, to: destination)
                }
                .onDelete { offsets in
                    let ids = offsets.map { tasteStore.preferredLanguages[$0].id }
                    for id in ids { tasteStore.removeLanguage(id: id) }
                }
            }
        } header: {
            Text("Song Languages")
        } footer: {
            Text("Higher-ranked and higher-weighted languages drive your Music home shelves and boost matching tracks across mixes and radio.")
        }
    }

    private func languageRow(_ language: MusicLanguagePreference, index: Int, total: Int) -> some View {
        let levelText = weightDescription(language.weight)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("#\(index + 1)")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(language.name)
                        .font(.subheadline.weight(.semibold))
                    Text("Priority \(index + 1) of \(total) · \(Int(language.weight.rounded()))/10 · \(levelText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                Button {
                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                    tasteStore.setLanguageWeight(id: language.id, weight: language.weight - 1.0)
                } label: {
                    Image(systemName: "minus.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 34, minHeight: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(language.weight <= MusicTasteStore.minWeight)
                .accessibilityLabel("Decrease \(language.name) weight")

                Button {
                    GlowHaptics.light(enabled: store.settings.hapticsEnabled)
                    tasteStore.setLanguageWeight(id: language.id, weight: language.weight + 1.0)
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.red)
                        .frame(minWidth: 34, minHeight: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(language.weight >= MusicTasteStore.maxWeight)
                .accessibilityLabel("Increase \(language.name) weight")

                Menu {
                    if index > 0 {
                        Button("Move up", systemImage: "arrow.up") {
                            tasteStore.moveLanguage(id: language.id, direction: -1)
                        }
                    }
                    if index + 1 < total {
                        Button("Move down", systemImage: "arrow.down") {
                            tasteStore.moveLanguage(id: language.id, direction: 1)
                        }
                    }
                    Button("Remove", systemImage: "trash", role: .destructive) {
                        tasteStore.removeLanguage(id: language.id)
                        announce("Removed \(language.name).")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 34, minHeight: 34)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Order and remove options for \(language.name)")
            }

            Slider(
                value: Binding(
                    get: { language.weight },
                    set: { tasteStore.setLanguageWeight(id: language.id, weight: $0) }
                ),
                in: MusicTasteStore.minWeight...MusicTasteStore.maxWeight,
                step: 1.0
            )
            .tint(.red)
            .accessibilityLabel("\(language.name) recommendation weight")
            .accessibilityValue("Priority \(index + 1) of \(total), \(Int(language.weight.rounded())) out of 10")
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                tasteStore.removeLanguage(id: language.id)
                announce("Removed \(language.name).")
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }

    private var summarySection: some View {
        Section {
            LabeledContent("Profile", value: store.activeProfile.name)
            LabeledContent("Preferred Artists", value: "\(tasteStore.preferredArtists.count)")
            LabeledContent("Muted Artists", value: "\(tasteStore.mutedArtists.count)")
            LabeledContent("Preferred Languages", value: "\(tasteStore.preferredLanguages.count)")

            Button {
                GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
                onApply?()
                dismiss()
            } label: {
                Label("Apply & Refresh Music", systemImage: "arrow.clockwise")
                    .fontWeight(.semibold)
            }
            .disabled(store.isIncognito)

            Button("Reset Music Taste", role: .destructive) {
                showResetConfirm = true
            }
            .disabled(store.isIncognito || !tasteStore.hasCustomTaste)
        } header: {
            Text("Saved On Device")
        } footer: {
            Text("Music artists and languages are stored per profile on your device and never uploaded to any account.")
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func artistAvatar(_ artist: MusicArtistPreference) -> some View {
        if !artist.channelId.isEmpty || !artist.avatarURL.isEmpty {
            ChannelAvatarView(
                channelId: artist.channelId,
                channelName: artist.name,
                avatarURL: artist.avatarURL,
                size: 36
            )
        } else {
            ZStack {
                Circle()
                    .fill(Color(.secondarySystemBackground))
                    .frame(width: 36, height: 36)
                Image(systemName: "music.mic")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
        }
    }

    private func weightDescription(_ weight: Double) -> String {
        switch weight {
        case ..<4: return "Subtle"
        case ..<7: return "Balanced"
        case ..<9: return "Strong"
        default: return "Top pick"
        }
    }

    private func addTypedArtist() {
        let trimmed = artistQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
        tasteStore.addOrBoostArtist(name: trimmed)
        artistQuery = ""
        artistMatches = []
        announce("Added \(trimmed) to preferred artists.")
    }

    private func muteTypedArtist() {
        let trimmed = muteArtistText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        GlowHaptics.light(enabled: store.settings.hapticsEnabled)
        tasteStore.muteArtist(name: trimmed)
        muteArtistText = ""
        announce("Muted \(trimmed) from Music recommendations.")
    }

    private func addCustomLanguage() {
        let trimmed = customLanguageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        GlowHaptics.selection(enabled: store.settings.hapticsEnabled)
        tasteStore.addLanguage(trimmed)
        customLanguageText = ""
        announce("Added \(trimmed) to song languages.")
    }

    private func scheduleArtistSearch(for rawQuery: String) {
        artistSearchTask?.cancel()
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            artistMatches = []
            isSearchingArtists = false
            return
        }
        artistSearchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            isSearchingArtists = true
            let matches = await InnerTubeService.shared.searchMusicArtists(query: trimmed)
            guard !Task.isCancelled else { return }
            isSearchingArtists = false
            artistMatches = matches
        }
    }

    private func announce(_ message: String) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            statusBanner = message
        }
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}
