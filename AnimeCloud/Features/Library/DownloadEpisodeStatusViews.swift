import SwiftUI

struct MissingEpisodeDownloadRow: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var downloads: EpisodeDownloads
    let anime: Anime
    let episode: Episode
    let catalog: [Episode]
    var compact = false

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 13) {
                RoundedRectangle(cornerRadius: compact ? 8 : 13)
                    .fill(Color.white.opacity(0.035))
                    .overlay { Image(systemName: "film").font(.title2).foregroundStyle(CloudTheme.muted.opacity(0.6)) }
                    .frame(width: compact ? 36 : 120, height: compact ? 50 : 72)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 7) {
                    Text(episode.name).font(compact ? .subheadline.weight(.semibold) : .headline)
                    Text(episode.isFiller ? "Not downloaded · Filler" : "Not downloaded")
                        .font(.caption).foregroundStyle(CloudTheme.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            Button {
                downloads.enqueue(anime: anime, catalog: catalog, selected: [episode.id])
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(CloudTheme.cyan)
                    .frame(width: 44, height: compact ? 44 : 52).contentShape(Rectangle())
            }
            .buttonStyle(.plain).tint(CloudTheme.cyan).disabled(model.isOffline)
            .accessibilityLabel("Download \(episode.name) of \(anime.name)")
            .accessibilityHint(model.isOffline ? "Connect to the internet to download" : "Not saved on this device")
        }
        .padding(10)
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
    @State private var showingOptions = false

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
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    DisclosureGroup(isExpanded: $showingOptions) {
                        VStack(alignment: .leading, spacing: 10) {
                            Stepper("Batch size: \(batchSize)", value: $batchSize, in: 1...100)
                            Toggle("Include fillers", isOn: $includeFillers).tint(CloudTheme.cyan)
                            Text("Continues after the latest saved episode; saved and active downloads are skipped.")
                                .font(.caption).foregroundStyle(CloudTheme.muted)
                        }
                        .font(.subheadline).padding(.top, 8)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(candidates.isEmpty ? "Next batch" : "Download next \(candidates.count)")
                                .font(.subheadline.weight(.semibold))
                            Text(candidates.isEmpty ? "Include fillers to continue" : "\(DownloadEpisodeCatalog.rangeSummary(candidates)) · Fillers \(includeFillers ? "on" : "off")")
                                .font(.caption).foregroundStyle(CloudTheme.muted)
                        }
                        .frame(minHeight: 44, alignment: .leading)
                    }
                    Button {
                        let batch = candidates
                        downloads.enqueue(anime: anime, catalog: catalog, selected: Set(batch.map(\.id)))
                        queuedMessage = "Queued \(batch.count) episodes: \(DownloadEpisodeCatalog.rangeSummary(batch))"
                    } label: {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title2).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).tint(CloudTheme.cyan)
                    .disabled(model.isOffline || candidates.isEmpty)
                    .accessibilityLabel("Download next \(candidates.count) episodes")
                    .accessibilityHint(model.isOffline ? "Connect to the internet to download" : "Uses the displayed batch and filler choice")
                }
                if let queuedMessage {
                    Label(queuedMessage, systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(CloudTheme.cyan)
                }
            }
            .padding(12).cloudPanel()
        }
    }
}
