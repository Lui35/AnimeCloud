import SwiftUI

struct DownloadActivityView: View {
    @ObservedObject var downloads: EpisodeDownloads

    private var groups: [(anime: Anime, records: [EpisodeDownload])] {
        Dictionary(grouping: downloads.records.values, by: { $0.anime.id }).values.compactMap { values in
            values.first.map { ($0.anime, Array(values)) }
        }.sorted {
            let leftFailed = $0.records.contains { $0.status == .failed }
            let rightFailed = $1.records.contains { $0.status == .failed }
            if leftFailed != rightFailed { return leftFailed }
            return $0.anime.name.localizedStandardCompare($1.anime.name) == .orderedAscending
        }
    }

    var body: some View {
        ZStack {
            CloudBackground()
            if groups.isEmpty {
                EmptyCloud(title: "No download activity", detail: "Choose episodes from an anime to start downloading.", systemImage: "arrow.down.circle")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        Text("Downloads by anime").font(.title2.bold())
                        Text("Open a series to see its saved episodes, gaps, and failed downloads.")
                            .font(.subheadline).foregroundStyle(CloudTheme.muted)
                        ForEach(groups, id: \.anime.id) { group in
                            NavigationLink {
                                AnimeDownloadActivityView(anime: group.anime, downloads: downloads)
                            } label: {
                                animeCard(group.anime, records: group.records)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .navigationTitle("Download activity")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func animeCard(_ anime: Anime, records: [EpisodeDownload]) -> some View {
        let failed = records.filter { $0.status == .failed }.count
        let ready = records.filter { $0.status == .ready }.count
        let active = records.count - failed - ready
        return HStack(alignment: .top, spacing: 14) {
            RemoteArtwork(url: nil, fallbackFileURL: downloads.artworkURL(for: anime.id))
                .frame(width: 68, height: 96).clipShape(RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text(anime.name).font(.headline)
                if failed > 0 {
                    Label("\(failed) failed", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(CloudTheme.coral)
                }
                Text("\(ready) saved · \(active) active").font(.subheadline).foregroundStyle(CloudTheme.muted)
                ProgressView(value: Double(ready), total: Double(max(1, records.count)))
                    .tint(CloudTheme.cyan)
                    .accessibilityLabel("\(ready) of \(records.count) episodes ready")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.subheadline).foregroundStyle(CloudTheme.muted).accessibilityHidden(true)
        }
        .foregroundStyle(.white).padding(16).cloudPanel()
        .overlay {
            if failed > 0 { RoundedRectangle(cornerRadius: 22).stroke(CloudTheme.coral.opacity(0.5)).allowsHitTesting(false) }
        }
    }
}

struct AnimeDownloadActivityView: View {
    private enum Filter: String, CaseIterable, Identifiable {
        case all = "All", active = "Active", missing = "Not downloaded", failed = "Failed", ready = "Saved"
        var id: Self { self }
        func includes(_ status: EpisodeDownload.Status?) -> Bool {
            switch self {
            case .all: true
            case .active: status == .preparing || status == .downloading
            case .missing: status == nil
            case .failed: status == .failed
            case .ready: status == .ready
            }
        }
    }

    let anime: Anime
    @EnvironmentObject private var model: AppModel
    @ObservedObject var downloads: EpisodeDownloads
    @State private var filter: Filter = .all
    @State private var showAllEpisodes = false
    @State private var errorDownload: EpisodeDownload?
    @State private var removing: EpisodeDownload?
    @State private var catalogError: String?

    private var records: [EpisodeDownload] { downloads.records.values.filter { $0.anime.id == anime.id } }
    private var catalog: [Episode] { downloads.episodeCatalog(for: anime.id) }
    private var episodes: [Episode] { showAllEpisodes ? catalog : DownloadEpisodeCatalog.savedSpan(in: catalog, records: records) }
    private var failedCount: Int { records.filter { $0.status == .failed }.count }
    private var filteredEpisodes: [Episode] { episodes.filter { filter.includes(downloads.records[$0.id]?.status) } }

    private func count(for filter: Filter) -> Int {
        episodes.filter { filter.includes(downloads.records[$0.id]?.status) }.count
    }

    private func refreshCatalog(forceRefresh: Bool = false) async {
        guard !model.isOffline else { return }
        do { try await downloads.refreshCatalog(for: anime.id, forceRefresh: forceRefresh); catalogError = nil }
        catch is CancellationError { }
        catch { catalogError = "Couldn’t refresh the episode list. Existing download activity is still shown." }
    }

    var body: some View {
        ZStack {
            CloudBackground()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    overview
                    Toggle("Show full episode list", isOn: $showAllEpisodes).tint(CloudTheme.cyan)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Filter.allCases) { option in
                                Button { filter = option } label: {
                                    Text("\(option.rawValue) (\(count(for: option)))")
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 16).frame(minHeight: 44)
                                        .background(filter == option ? CloudTheme.cyan : CloudTheme.panel, in: Capsule())
                                        .foregroundStyle(filter == option ? CloudTheme.ink : .white)
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(filter == option ? .isSelected : [])
                            }
                        }
                    }
                    if filteredEpisodes.isEmpty {
                        Text("No episodes in this filter.").foregroundStyle(CloudTheme.muted).padding(.vertical, 24)
                    }
                    ForEach(filteredEpisodes) { episode in
                        if let record = downloads.records[episode.id] {
                            CompactDownloadActivityRow(record: record, downloads: downloads,
                                                       onRemove: { removing = $0 }, onShowError: { errorDownload = $0 })
                                .cloudPanel()
                        } else {
                            MissingEpisodeDownloadRow(downloads: downloads, anime: anime, episode: episode, catalog: catalog, compact: true)
                        }
                    }
                }
                .padding(16)
            }
        }
        .navigationTitle("Series downloads")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: model.isOffline) { await refreshCatalog() }
        .refreshable { await refreshCatalog(forceRefresh: true) }
        .safeAreaInset(edge: .bottom) {
            if failedCount > 0 {
                Button { downloads.retryAllFailed(forAnimeID: anime.id) } label: {
                    Label(model.isOffline ? "Connect to retry downloads" : "Retry all failed (\(failedCount))", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(PrimaryCapsuleStyle()).disabled(model.isOffline)
                .padding().background(.regularMaterial)
            }
        }
        .alert(item: $errorDownload) { record in
            Alert(title: Text("Download failed"), message: Text(record.failure ?? "The download couldn’t finish. Try again."), dismissButton: .default(Text("OK")))
        }
        .confirmationDialog("Remove download?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { record in
            Button(record.status == .preparing || record.status == .downloading ? "Cancel download" : "Remove download", role: .destructive) {
                do { try downloads.remove(record.id) }
                catch { model.message = AppMessage(error: error) }
                removing = nil
            }
        } message: { record in
            Text("\(record.episode.name). Your watched status and resume position will stay saved.")
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(anime.name).font(.title2.bold())
            Text("Saved: \(DownloadEpisodeCatalog.rangeSummary(records.filter { $0.status == .ready }.map(\.episode)))")
                .font(.subheadline.weight(.semibold)).foregroundStyle(CloudTheme.cyan)
            Text("\(count(for: .missing)) not downloaded · \(failedCount) failed · \(count(for: .active)) active")
                .font(.subheadline).foregroundStyle(CloudTheme.muted)
            if downloads.catalogs[anime.id] == nil {
                Text("Connect to load the full episode list and reveal skipped episodes.").font(.footnote).foregroundStyle(CloudTheme.muted)
            }
            if let catalogError { Text(catalogError).font(.footnote).foregroundStyle(CloudTheme.muted) }

        }
        .padding(16).cloudPanel()
    }

}

struct CompactDownloadActivityRow: View {
    @EnvironmentObject private var model: AppModel
    let record: EpisodeDownload
    @ObservedObject var downloads: EpisodeDownloads
    let onRemove: (EpisodeDownload) -> Void
    let onShowError: (EpisodeDownload) -> Void

    var body: some View {
        HStack(spacing: 10) {
            RemoteArtwork(url: nil, fallbackFileURL: downloads.artworkURL(for: record.anime.id))
                .frame(width: 36, height: 50).clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(record.episode.name).font(.subheadline.weight(.semibold))
                status
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if record.status == .failed {
                Button { downloads.retry(record.id) } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).tint(CloudTheme.cyan).disabled(model.isOffline)
                .accessibilityLabel("Retry \(record.episode.name)")
            }
            Menu {
                if record.status == .failed {
                    Button("Error details", systemImage: "info.circle") { onShowError(record) }
                }
                Button(record.status == .preparing || record.status == .downloading ? "Cancel download" : "Remove download", role: .destructive) {
                    onRemove(record)
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Options for \(record.episode.name)")
        }
        .padding(10)
        .foregroundStyle(.white)
    }

    @ViewBuilder private var status: some View {
        switch record.status {
        case .preparing:
            Text("Preparing…").font(.caption).foregroundStyle(CloudTheme.muted)
        case .downloading:
            if let fraction = downloads.progress[record.id] {
                HStack(spacing: 8) {
                    ProgressView(value: fraction).tint(CloudTheme.cyan)
                        .accessibilityLabel("Download progress for \(record.episode.name)")
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.caption.monospacedDigit()).foregroundStyle(CloudTheme.muted)
                }
            } else {
                Text("Downloading…").font(.caption).foregroundStyle(CloudTheme.muted)
            }
        case .failed:
            Label("Failed", systemImage: "exclamationmark.circle.fill")
                .font(.caption).foregroundStyle(CloudTheme.coral)
            Text(record.failure ?? "Couldn’t finish downloading")
                .font(.caption2).foregroundStyle(CloudTheme.muted).lineLimit(1)
        case .ready:
            Label("Saved", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(CloudTheme.cyan)
        }
    }
}
