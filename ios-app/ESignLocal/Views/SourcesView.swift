import SwiftUI

struct SourcesView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showAddRepo = false
    @State private var newRepoURL = ""
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(appState.sources) { repo in
                    NavigationLink(destination: RepoDetailView(repo: repo)) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(repo.name)
                                .font(.headline)
                            Text(repo.url)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if !repo.apps.isEmpty {
                                Text("\(repo.apps.count) apps")
                                    .font(.caption2)
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    appState.sources.remove(atOffsets: offsets)
                    appState.saveAll()
                }
            }
            .navigationTitle("App Sources")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAddRepo = true
                    } label: {
                        Image(systemName: "plus.circle.fill")
                    }
                }
            }
            .alert("Add Repo URL", isPresented: $showAddRepo) {
                TextField("https://example.com/apps.json", text: $newRepoURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Add") {
                    Task { await addRepo() }
                }
                Button("Cancel", role: .cancel) {}
            }
            .overlay {
                if isLoading {
                    ProgressView("Fetching repo...")
                        .padding()
                        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    private func addRepo() async {
        let raw = newRepoURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let repo = try await RepoSourceService.shared.fetchRepo(urlString: raw)
            appState.sources.insert(repo, at: 0)
            appState.saveAll()
            appState.log("Added repo \(repo.name) (\(repo.apps.count) apps)", level: .success)
            newRepoURL = ""
        } catch {
            appState.log("Failed to load repo: \(error.localizedDescription)", level: .error)
        }
    }
}

struct RepoDetailView: View {
    @EnvironmentObject private var appState: AppState
    @State var repo: AppSourceRepo
    @State private var isRefreshing = false
    @State private var downloadingID: String?

    var body: some View {
        List {
            if repo.apps.isEmpty {
                Button("Fetch Apps from Repo") {
                    Task { await refreshRepo() }
                }
            } else {
                ForEach(repo.apps) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.name)
                                .font(.headline)
                            Text("\(entry.bundleIdentifier) • v\(entry.version)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let desc = entry.localizedDescription {
                                Text(desc)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer()
                        if downloadingID == entry.id {
                            ProgressView()
                        } else {
                            Button("Get") {
                                Task { await downloadApp(entry) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .navigationTitle(repo.name)
        .task {
            if repo.apps.isEmpty {
                await refreshRepo()
            }
        }
        .refreshable {
            await refreshRepo()
        }
    }

    private func refreshRepo() async {
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let updated = try await RepoSourceService.shared.fetchRepo(urlString: repo.url)
            repo.apps = updated.apps
            repo.lastFetchedAt = updated.lastFetchedAt
            if let idx = appState.sources.firstIndex(where: { $0.id == repo.id }) {
                appState.sources[idx] = repo
                appState.saveAll()
            }
        } catch {
            appState.log("Repo refresh failed: \(error.localizedDescription)", level: .error)
        }
    }

    private func downloadApp(_ entry: RepoAppEntry) async {
        downloadingID = entry.id
        defer { downloadingID = nil }
        do {
            let fileURL = try await RepoSourceService.shared.downloadIPA(from: entry.downloadURL, suggestedName: "\(entry.name)_\(entry.version)")
            await appState.addIPA(from: fileURL)
        } catch {
            appState.log("Download failed for \(entry.name): \(error.localizedDescription)", level: .error)
        }
    }
}
