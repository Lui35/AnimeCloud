import SwiftUI

struct MissingEpisodeDownloadRow: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var downloads: EpisodeDownloads
    let anime: Anime
    let episode: Episode
    let catalog: [Episode]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "arrow.down.circle")
                    .font(.title2).foregroundStyle(CloudTheme.muted)
                    .frame(width: 44, height: 44).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(episode.name).font(.headline)
                    Text("Not downloaded").font(.subheadline).foregroundStyle(CloudTheme.muted)
                    Label(episode.isFiller ? "Filler" : "Non-filler", systemImage: episode.isFiller ? "sparkles" : "checkmark.seal")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(episode.isFiller ? .orange : CloudTheme.cyan)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button {
                downloads.enqueue(anime: anime, catalog: catalog, selected: [episode.id])
            } label: {
                Label(model.isOffline ? "Connect to download" : "Download episode", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered).tint(CloudTheme.cyan).disabled(model.isOffline)
            .accessibilityLabel("Download \(episode.name) of \(anime.name)")
        }
        .padding(16)
        .background(CloudTheme.panel.opacity(0.35), in: RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22).strokeBorder(CloudTheme.muted.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [6, 5]))
                .allowsHitTesting(false)
        }
    }
}

struct DownloadNextBatchCard: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var downloads: EpisodeDownloads
    let anime: Anime
    @State private var batchSize = 20
    @State private var includeFillers = false
    @State private var queuedMessage: String?

    private var catalog: [Episode] { downloads.episodeCatalog(for: anime.id) }
    private var records: [EpisodeDownload] { downloads.records.values.filter { $0.anime.id == anime.id } }
    private var candidates: [Episode] {
        DownloadEpisodeCatalog.nextBatch(in: catalog, records: records, count: batchSize, includeFillers: includeFillers)
    }
    private var hasMore: Bool {
        !DownloadEpisodeCatalog.nextBatch(in: catalog, records: records, count: 1, includeFillers: true).isEmpty
    }

    var body: some View {
        if hasMore {
            VStack(alignment: .leading, spacing: 14) {
                Label("Download the next episodes", systemImage: "arrow.down.forward.circle")
                    .font(.headline)
                Text("Continue after your latest saved episode. Episodes already saved or downloading are skipped.")
                    .font(.subheadline).foregroundStyle(CloudTheme.muted)
                Stepper("Batch size: \(batchSize)", value: $batchSize, in: 1...100, step: 1)
                Toggle("Include filler episodes", isOn: $includeFillers).tint(CloudTheme.cyan)
                if candidates.isEmpty {
                    Text("Only filler episodes remain after your saved episodes. Include fillers to download them.")
                        .font(.subheadline).foregroundStyle(CloudTheme.muted)
                } else {
                    Text("Episodes: \(DownloadEpisodeCatalog.rangeSummary(candidates))")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(CloudTheme.cyan)
                }
                Button {
                    let batch = candidates
                    downloads.enqueue(anime: anime, catalog: catalog, selected: Set(batch.map(\.id)))
                    queuedMessage = "Queued \(batch.count) episodes: \(DownloadEpisodeCatalog.rangeSummary(batch))"
                } label: {
                    Label(model.isOffline ? "Connect to download" : (candidates.count == 1 ? "Download next episode" : "Download next \(candidates.count) episodes"), systemImage: "arrow.down.circle.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(model.isOffline || candidates.isEmpty)
                if let queuedMessage {
                    Label(queuedMessage, systemImage: "checkmark.circle.fill")
                        .font(.footnote.weight(.semibold)).foregroundStyle(CloudTheme.cyan)
                }
            }
            .padding(16).cloudPanel()
        }
    }
}
