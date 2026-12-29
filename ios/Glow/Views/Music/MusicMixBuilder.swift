import SwiftUI
#if canImport(FoundationModels)
import FoundationModels
#endif

struct MusicMixBuilder: View {
    @EnvironmentObject private var store: LocalStore
    @EnvironmentObject private var player: GlowPlayerManager
    @Environment(\.dismiss) private var dismiss
    @State private var prompt = ""
    @State private var selected = Set<String>()
    @State private var tracks: [VideoItem] = []
    @State private var title = ""
    @State private var status = ""
    @State private var request: UUID?
    private let languages = ["English", "Hindi", "Punjabi", "Haryanvi", "Urdu", "Tamil",
                             "Telugu", "Bengali", "Marathi", "Gujarati", "Malayalam", "Kannada"]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Late-night drive, mellow beats", text: $prompt, axis: .vertical)
                        .lineLimit(1...3)
                    Menu(selected.isEmpty ? "Any language" : languages.filter(selected.contains).joined(separator: ", ")) {
                        ForEach(languages, id: \.self) { language in
                            Toggle(language, isOn: Binding(get: { selected.contains(language) }, set: { enabled in
                                if enabled { selected.insert(language) } else { selected.remove(language) }
                            }))
                            .disabled(selected.count >= 4 && !selected.contains(language))
                        }
                    }
                    .menuActionDismissBehavior(.disabled)
                } header: {
                    Text("Describe your mix")
                } footer: {
                    Text("Pick up to four languages or type another in your prompt. Apple Intelligence plans searches when available. Search terms go to YouTube Music.")
                }
                .disabled(request != nil)
                Section {
                    if request != nil {
                        ProgressView("Finding songs…")
                        Button("Cancel") { request = nil }
                    } else {
                        Button("Generate playlist", systemImage: "sparkles") {
                            tracks = []
                            status = ""
                            request = UUID()
                        }
                        .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
                }
                if let first = tracks.first {
                    Section {
                        TextField("Playlist name", text: $title)
                        Button("Play mix", systemImage: "play.fill") {
                            player.playMusic(first, inQueue: tracks)
                            dismiss()
                        }
                        if !store.isIncognito {
                            Button("Save to library", systemImage: "plus") {
                                store.createPlaylist(name: title, items: tracks)
                                dismiss()
                            }
                            .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    Section("\(tracks.count) songs") {
                        ForEach(tracks) { track in
                            VStack(alignment: .leading) {
                                Text(track.title).lineLimit(2)
                                Text(track.channelName).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .onDelete { tracks.remove(atOffsets: $0) }
                    }
                }
            }
            .navigationTitle("Create playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Close") { dismiss() } }
            .onChange(of: store.activeProfileId) { dismiss() }
            .task(id: request) {
                guard let id = request else { return }
                await generate(id)
            }
        }
    }

    private func generate(_ id: UUID) async {
        let idea = String(prompt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
        let chosen = languages.filter(selected.contains)
        var terms: [String] = []
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), store.settings.appleAIEnabled, SystemLanguageModel.default.isAvailable {
            let session = LanguageModelSession(instructions: """
                Plan music catalog searches. Return only three distinct short search phrases, one per line.
                Preserve requested artists and mood. Use genres and styles appropriate to the languages.
                Do not number lines or include explanations.
                """)
            if let reply = try? await session.respond(to: "\(idea)\nLanguages: \(chosen.joined(separator: ", "))") {
                terms = reply.content.split(whereSeparator: \.isNewline).prefix(3).map { String($0.prefix(96)) }
            }
        }
        #endif
        let usedAI = !terms.isEmpty
        if terms.isEmpty { terms = [idea] }
        var groups: [[VideoItem]] = []
        var queries = Set<String>()
        for index in 0..<max(chosen.count, terms.count) {
            guard !Task.isCancelled, request == id else { return }
            let language = chosen.isEmpty ? "" : chosen[index % chosen.count]
            let query = "\(language) \(terms[index % terms.count]) songs"
            guard queries.insert(query).inserted else { continue }
            if let results = try? await InnerTubeService.shared.search(query: query, filter: .music) {
                groups.append(results.videos.filter { !$0.isShort && !$0.isLive && !$0.id.isEmpty })
            }
        }
        guard !Task.isCancelled, request == id else { return }
        var seen = Set<String>()
        var mix: [VideoItem] = []
        for row in 0..<(groups.map(\.count).max() ?? 0) {
            for group in groups where group.indices.contains(row) && mix.count < 24 {
                var track = group[row]
                guard seen.insert(track.id).inserted else { continue }
                track.isMusic = true
                mix.append(track)
            }
        }
        tracks = mix
        title = String(idea.prefix(60))
        status = usedAI ? "Planned with Apple Intelligence." : "Using catalog search without AI."
        if mix.isEmpty { status += " No songs found. Check your connection or try another description." }
        request = nil
    }
}
