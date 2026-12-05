import SwiftUI

struct ProfileView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("playback.blurUnwatchedThumbnails") private var blurUnwatchedThumbnails = false
    @AppStorage("playback.skipFillerEpisodes") private var skipFillerEpisodes = true
    @State private var showingLogin = false
    @State private var showingRecovery = false
    @State private var showingAniList = false
    @State private var showingGemini = false
    @State private var showingHomePC = false

    var body: some View {
        NavigationStack {
            ZStack {
                CloudBackground()
                ScrollView {
                    VStack(spacing: 22) {
                        identity
                        stats
                        settings
                    }.padding(20).padding(.bottom, 100)
                }
            }
            .navigationTitle("You")
        }
        .sheet(isPresented: $showingLogin) { LoginView() }
        .sheet(isPresented: $showingRecovery) { PasswordRecoveryView() }
        .sheet(isPresented: $showingAniList) { AniListSetupView(sync: model.aniList) }
        .sheet(isPresented: $showingGemini) { GeminiSetupView(settings: model.gemini) }
        .sheet(isPresented: $showingHomePC) { HomePCSetupView() }
    }

    private var identity: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().fill(CloudTheme.heroGradient).frame(width: 92, height: 92)
                Text(model.session?.username.prefix(1).uppercased() ?? "☁︎").font(.system(size: 36, weight: .black))
            }
            Text(model.session?.username ?? "Guest dreamer").font(.title2.bold())
            Text(model.session?.email ?? "Sign in to sync your library and join discussions")
                .font(.subheadline).foregroundStyle(CloudTheme.muted).multilineTextAlignment(.center)
            if model.session == nil {
                Button("Sign in to Anime Cloud") { showingLogin = true }.buttonStyle(PrimaryCapsuleStyle())
            } else {
                Text("CLOUD MEMBER").font(.caption2.weight(.black)).tracking(1.6).foregroundStyle(CloudTheme.cyan)
            }
        }.frame(maxWidth: .infinity).padding(24).cloudPanel()
    }

    private var stats: some View {
        HStack(spacing: 10) {
            stat("Saved", value: model.library.favorites.count, icon: "heart.fill")
            stat("Watched", value: model.library.seenEpisodeIDs.count, icon: "checkmark.circle.fill")
            stat("Explored", value: model.library.recentAnime.count, icon: "safari.fill")
        }
    }

    private func stat(_ title: String, value: Int, icon: String) -> some View {
        VStack(spacing: 7) {
            Image(systemName: icon).foregroundStyle(CloudTheme.cyan)
            Text(String(value)).font(.title2.bold())
            Text(title).font(.caption2).foregroundStyle(CloudTheme.muted)
        }.frame(maxWidth: .infinity).padding(.vertical, 16).cloudPanel()
    }

    private var settings: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "arrow.triangle.2.circlepath.icloud").foregroundStyle(CloudTheme.cyan).frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Automatic cloud sync")
                    Text(model.cloudSyncStatus).font(.caption).foregroundStyle(CloudTheme.muted)
                }
                Spacer()
                if model.isCloudSyncing { ProgressView().controlSize(.small) }
                else { Image(systemName: model.session == nil ? "lock.fill" : "checkmark.circle.fill").foregroundStyle(CloudTheme.cyan) }
            }.padding(16)
            Divider().overlay(Color.white.opacity(0.08))
            setting("Sync library now", icon: "arrow.clockwise.icloud") { Task { await model.syncBackup() } }
            Divider().overlay(Color.white.opacity(0.08))
            AniListSettingsRow(sync: model.aniList) { showingAniList = true }
            Divider().overlay(Color.white.opacity(0.08))
            ClearAllResumePositionsRow(progress: model.playbackProgress)
            Divider().overlay(Color.white.opacity(0.08))
            Toggle(isOn: $skipFillerEpisodes) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Skip filler on tap", systemImage: "forward.end")
                    Text(skipFillerEpisodes
                         ? "Tap skips filler. Hold plays the immediate next episode, including filler."
                         : "Tap plays the immediate next episode, including filler. Hold skips filler.")
                        .font(.caption).foregroundStyle(CloudTheme.muted)
                }
            }
            .tint(CloudTheme.cyan)
            .padding(16)
            Divider().overlay(Color.white.opacity(0.08))
            Toggle(isOn: $blurUnwatchedThumbnails) {
                HStack(spacing: 14) {
                    Image(systemName: "eye.slash").frame(width: 24).accessibilityHidden(true)
                    Text("Blurred if not watched")
                }
            }
            .toggleStyle(.switch)
            .tint(CloudTheme.cyan)
            .padding(16)
            Divider().overlay(Color.white.opacity(0.08))
            setting("Recover password", icon: "key") { showingRecovery = true }
            Divider().overlay(Color.white.opacity(0.08))
            setting("Gemini watch planner", icon: "sparkle.magnifyingglass") { showingGemini = true }
            Divider().overlay(Color.white.opacity(0.08))
            setting("Home PC enhancement", icon: "desktopcomputer") { showingHomePC = true }
            if model.session != nil {
                Divider().overlay(Color.white.opacity(0.08))
                setting("Sign out", icon: "rectangle.portrait.and.arrow.right", role: .destructive) { model.logout() }
            }
        }.cloudPanel()
    }

    private func setting(_ title: String, icon: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            HStack(spacing: 14) { Image(systemName: icon).frame(width: 24); Text(title); Spacer(); Image(systemName: "chevron.right").foregroundStyle(CloudTheme.muted) }
                .padding(16).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private struct ClearAllResumePositionsRow: View {
    @ObservedObject var progress: PlaybackProgressStore
    @State private var confirmingClear = false

    var body: some View {
        Button {
            confirmingClear = true
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "clock.arrow.circlepath").frame(width: 24)
                Text("Clear All Resume Positions")
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(CloudTheme.muted)
            }
            .padding(16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(progress.entries.isEmpty)
        .opacity(progress.entries.isEmpty ? 0.5 : 1)
        .confirmationDialog("Clear all resume positions?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear All Resume Positions", role: .destructive) {
                progress.clearAll()
            }
        } message: {
            Text("Episodes with a saved position will start from the beginning. Watched checkmarks are kept.")
        }
    }
}

private struct AniListSettingsRow: View {
    @ObservedObject var sync: AniListSyncManager
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: "link.circle.fill").foregroundStyle(CloudTheme.cyan).frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text("AniList sync")
                    Text(sync.account.map { "Connected as \($0.name) • \(sync.status)" } ?? "Optional account and episode progress sync")
                        .font(.caption).foregroundStyle(CloudTheme.muted).lineLimit(2)
                }
                Spacer()
                if sync.isSyncing { ProgressView().controlSize(.small) }
                else { Image(systemName: sync.isConnected ? "checkmark.circle.fill" : "chevron.right").foregroundStyle(CloudTheme.cyan) }
            }
            .padding(16).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private struct AniListSetupView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var sync: AniListSyncManager
    @State private var isConnecting = false

    var body: some View {
        NavigationStack {
            ZStack {
                CloudBackground()
                ScrollView {
                    VStack(spacing: 18) {
                        Image(systemName: "link.circle.fill")
                            .font(.system(size: 58)).foregroundStyle(CloudTheme.cyan)
                        Text(sync.account.map { "Connected as \($0.name)" } ?? "Connect AniList")
                            .font(.title2.bold())
                        Text("Anime statuses and the highest watched episode can stay in sync. Anime Cloud keeps your detailed episode history locally.")
                            .font(.subheadline).foregroundStyle(CloudTheme.muted).multilineTextAlignment(.center)

                        if sync.isConnected { connectedControls }
                        else { setupControls }

                        VStack(alignment: .leading, spacing: 8) {
                            Label("Safe synchronization", systemImage: "shield.checkered")
                                .font(.headline).foregroundStyle(CloudTheme.cyan)
                            Text("Connecting syncs your library and episode progress automatically. Every sync downloads AniList first, then uploads pending local changes. Ambiguous title matches are skipped.")
                                .font(.caption).foregroundStyle(CloudTheme.muted)
                            Text("Favorites remain an Anime Cloud-only category. Watching, planning, completed, and episode progress synchronize with AniList.")
                                .font(.caption).foregroundStyle(CloudTheme.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(16).cloudPanel()
                    }
                    .padding(24)
                }
            }
            .navigationTitle("AniList")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
    }

    private var setupControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("One-time setup").font(.headline)
            Text("Create an AniList developer client and set its redirect URL to:")
                .font(.caption).foregroundStyle(CloudTheme.muted)
            Text(sync.callbackURL)
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .foregroundStyle(CloudTheme.cyan)
            Link("Open AniList developer settings", destination: URL(string: "https://anilist.co/settings/developer")!)
                .font(.subheadline.weight(.semibold))
            TextField("Numeric client ID", text: $sync.clientID)
                .keyboardType(.numberPad).textContentType(.none)
                .padding(14).background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
            Button {
                Task {
                    isConnecting = true
                    _ = await model.connectAniList()
                    isConnecting = false
                }
            } label: {
                Group {
                    if isConnecting { ProgressView() }
                    else { Label("Authorize with AniList", systemImage: "person.badge.key.fill") }
                }
                .frame(maxWidth: .infinity).frame(height: 48)
            }
            .buttonStyle(.borderedProminent).tint(CloudTheme.violet)
            .disabled(Int(sync.clientID.trimmingCharacters(in: .whitespacesAndNewlines)) == nil || isConnecting)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(18).cloudPanel()
    }

    private var connectedControls: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Automatic sync").font(.headline)
                    Text(sync.status).font(.caption).foregroundStyle(CloudTheme.muted)
                    if let error = sync.lastError {
                        Text(error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                if sync.isSyncing { ProgressView() }
                else if sync.lastError != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        .accessibilityLabel("Sync failed")
                } else { Image(systemName: "checkmark.seal.fill").foregroundStyle(CloudTheme.cyan) }
            }.padding(16)
            Divider().overlay(Color.white.opacity(0.08))
            Button { Task { await model.syncAniListNow() } } label: {
                Label("Sync AniList now", systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity).padding(16)
            }.buttonStyle(.plain).disabled(sync.isSyncing)
            Divider().overlay(Color.white.opacity(0.08))
            Button(role: .destructive) { model.disconnectAniList() } label: {
                Label("Disconnect AniList", systemImage: "link.badge.minus").frame(maxWidth: .infinity).padding(16)
            }.buttonStyle(.plain)
        }.cloudPanel()
    }
}

private struct LoginView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            ZStack {
                CloudBackground()
                VStack(spacing: 20) {
                    CloudLogo(size: 72)
                    Text("Return to your cloud").font(.title.bold())
                    TextField("Email", text: $email).textContentType(.emailAddress).keyboardType(.emailAddress).textInputAutocapitalization(.never).padding(15).cloudPanel()
                    SecureField("Password", text: $password).textContentType(.password).padding(15).cloudPanel()
                    Button { Task { await login() } } label: {
                        Group { if isLoading { ProgressView() } else { Text("Sign in").font(.headline) } }.frame(maxWidth: .infinity).frame(height: 50)
                    }.buttonStyle(.borderedProminent).tint(CloudTheme.violet).clipShape(Capsule()).disabled(email.isEmpty || password.isEmpty || isLoading)
                    Text("Your password goes only to the legacy Anime Cloud login server and is never stored by this app.")
                        .font(.caption).foregroundStyle(CloudTheme.muted).multilineTextAlignment(.center)
                    Spacer()
                }.padding(24)
            }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Cancel") { dismiss() } } }
        }
        .alert(item: $model.message) { message in
            Alert(title: Text(message.title), message: Text(message.detail), dismissButton: .default(Text("OK")))
        }
    }

    private func login() async {
        isLoading = true
        if await model.login(email: email, password: password) { dismiss() }
        isLoading = false
    }
}

private struct PasswordRecoveryView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            ZStack {
                CloudBackground()
                VStack(spacing: 18) {
                    Image(systemName: "key.fill").font(.system(size: 44)).foregroundStyle(CloudTheme.cyan)
                    Text("Recover your account").font(.title2.bold())
                    TextField("Email", text: $email).keyboardType(.emailAddress).textInputAutocapitalization(.never).padding(15).cloudPanel()
                    Button("Send recovery request") { Task { await recover() } }.buttonStyle(.borderedProminent).tint(CloudTheme.violet).disabled(email.isEmpty || isLoading)
                    Spacer()
                }.padding(24)
            }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Cancel") { dismiss() } } }
        }
    }

    private func recover() async {
        isLoading = true
        do {
            try await model.api.recoverPassword(email: email)
            model.message = AppMessage(title: "Request sent", detail: "Check your email for recovery instructions.")
            dismiss()
        } catch { model.message = AppMessage(error: error) }
        isLoading = false
    }
}
