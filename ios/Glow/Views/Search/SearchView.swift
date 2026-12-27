import SwiftUI
import UIKit

struct SearchView: View {
    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var neuro: GlowNeuroEngine
    @EnvironmentObject private var player: GlowPlayerManager

    @State private var query: String = ""
    @State private var submittedQuery: String = ""
    @State private var isSearchPresented: Bool = false
    @State private var didAutoFocus: Bool = false
    @State private var filter: SearchFilter = .all
    @State private var suggestions: [String] = []
    @State private var results = SearchResultsBundle(videos: [], channels: [], playlists: [])
    @State private var continuationToken: String?
    @State private var isLoading: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var errorMessage: String?

    @State private var suggestionTask: Task<Void, Never>?
    @State private var searchTask: Task<Void, Never>?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                filterBar

                if !suggestions.isEmpty && submittedQuery.isEmpty && !query.isEmpty {
                    suggestionsList
                } else if isLoading {
                    ProgressView("Searching…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                } else if let errorMessage {
                    ContentUnavailableView {
                        Label("Search Failed", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("Retry") {
                            runSearch(submittedQuery.isEmpty ? query : submittedQuery)
                        }
                        .glowGlassProminentButtonStyle()
                    }
                } else if submittedQuery.isEmpty {
                    recentSearchesSection
                } else {
                    resultsList
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 110)
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Search")
        .searchable(
            text: $query,
            isPresented: $isSearchPresented,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Videos, music, channels…"
        )
        .onAppear {
            if !didAutoFocus {
                didAutoFocus = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    isSearchPresented = true
                }
            }
        }
        .onDisappear {
            suggestionTask?.cancel()
            searchTask?.cancel()
        }
        .onSubmit(of: .search) {
            runSearch(query)
        }
        .onChange(of: query) { _, newValue in
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            suggestionTask?.cancel()

            if trimmed.isEmpty {
                searchTask?.cancel()
                submittedQuery = ""
                suggestions = []
                results = SearchResultsBundle(videos: [], channels: [], playlists: [])
                continuationToken = nil
                errorMessage = nil
                isLoading = false
            } else if trimmed != submittedQuery {
                submittedQuery = ""
                suggestionTask = Task {
                    try? await Task.sleep(nanoseconds: 220_000_000)
                    guard !Task.isCancelled,
                          query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed,
                          submittedQuery.isEmpty else { return }
                    let fetched = await InnerTubeService.shared.searchSuggestions(query: trimmed)
                    guard !Task.isCancelled,
                          query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed,
                          submittedQuery.isEmpty else { return }
                    suggestions = fetched
                }
            }
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SearchFilter.allCases) { item in
                    Button {
                        filter = item
                        let active = submittedQuery.isEmpty ? query : submittedQuery
                        if !active.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            runSearch(active)
                        }
                    } label: {
                        Text(item.rawValue)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .foregroundStyle(filter == item ? Color.white : Color.primary)
                            .background(filter == item ? AnyShapeStyle(.tint) : AnyShapeStyle(Color(.secondarySystemBackground)), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
    }

    private var suggestionsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(suggestions, id: \.self) { text in
                Button {
                    query = text
                    runSearch(text)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        Text(text)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "arrow.up.left")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 44)
            }
        }
    }

    private var recentSearchesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.recentSearches.isEmpty {
                ContentUnavailableView(
                    "Search YouTube & Music",
                    systemImage: "magnifyingglass",
                    description: Text("Ad-free, private, zero Google account required.")
                )
                .padding(.top, 48)
            } else {
                HStack {
                    Text("Recent")
                        .font(.headline)
                    Spacer()
                    Button("Clear") {
                        store.clearRecentSearches()
                    }
                    .font(.subheadline)
                }
                .padding(.horizontal)

                ForEach(store.recentSearches, id: \.self) { item in
                    Button {
                        query = item
                        runSearch(item)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "clock.arrow.circlepath")
                                .foregroundStyle(.secondary)
                            Text(item)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var resultsList: some View {
        VStack(alignment: .leading, spacing: 14) {
            if results.videos.isEmpty && results.channels.isEmpty && results.playlists.isEmpty {
                ContentUnavailableView.search(text: submittedQuery)
            } else {
                if !results.channels.isEmpty {
                    ForEach(results.channels) { ch in
                        NavigationLink(value: AppRoute.channel(ch.id, ch.name)) {
                            HStack(spacing: 12) {
                                ChannelAvatarView(
                                    channelId: ch.id,
                                    channelName: ch.name,
                                    avatarURL: ch.avatarURL,
                                    size: 52
                                )
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(ch.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if !ch.subscriberCountText.isEmpty {
                                        Text(ch.subscriberCountText)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if !results.playlists.isEmpty {
                    ForEach(results.playlists) { pl in
                        NavigationLink(value: AppRoute.playlist(pl.id, pl.title)) {
                            HStack(spacing: 12) {
                                AsyncThumbView(url: URL(string: pl.thumbnailURL), cornerRadius: 10)
                                    .frame(width: 96, height: 54)
                                    .clipped()
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(pl.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Text([pl.author, pl.videoCountText].filter { !$0.isEmpty }.joined(separator: " • "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.horizontal)
                        }
                        .buttonStyle(.plain)
                    }
                }

                ForEach(Array(results.videos.enumerated()), id: \.element.id) { idx, video in
                    Group {
                        if filter == .music {
                            Button {
                                player.playMusic(video, inQueue: results.videos)
                            } label: {
                                HStack(spacing: 12) {
                                    AsyncThumbView(url: video.highResThumbnailURL, cornerRadius: 10)
                                        .frame(width: 56, height: 56)
                                        .clipped()
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(video.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(video.channelName)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text(video.durationText)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal)
                            }
                            .buttonStyle(.plain)
                        } else {
                            VideoCardView(video: video)
                                .padding(.horizontal)
                        }
                    }
                    .onAppear {
                        if idx >= max(0, results.videos.count - 3) {
                            loadMoreIfNeeded()
                        }
                    }
                }

                if isLoadingMore {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
            }
        }
    }

    private func runSearch(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        suggestionTask?.cancel()
        searchTask?.cancel()
        resignKeyboard()

        submittedQuery = trimmed
        suggestions = []
        errorMessage = nil
        isLoading = true
        isLoadingMore = false
        continuationToken = nil
        store.addRecentSearch(trimmed)
        neuro.recordSearch(query: trimmed)

        let activeFilter = filter
        searchTask = Task {
            do {
                let page = try await InnerTubeService.shared.fetchSearchPage(
                    query: trimmed,
                    filter: activeFilter,
                    continuation: nil
                )
                guard !Task.isCancelled, submittedQuery == trimmed, filter == activeFilter else { return }
                results = page.bundle
                continuationToken = page.continuation
                isLoading = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                if (error as NSError).code == NSURLErrorCancelled { return }
                errorMessage = error.localizedDescription
                isLoading = false
            }
        }
    }

    private func loadMoreIfNeeded() {
        guard !isLoading, !isLoadingMore, let token = continuationToken, !token.isEmpty else { return }
        let activeQuery = submittedQuery
        let activeFilter = filter
        isLoadingMore = true
        Task {
            defer { isLoadingMore = false }
            guard let page = try? await InnerTubeService.shared.fetchSearchPage(
                query: activeQuery,
                filter: activeFilter,
                continuation: token
            ), submittedQuery == activeQuery, filter == activeFilter else { return }

            let existingIDs = Set(results.videos.map(\.id))
            let newVideos = page.bundle.videos.filter { !existingIDs.contains($0.id) }
            results.videos.append(contentsOf: newVideos)
            continuationToken = page.continuation
        }
    }

    private func resignKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
