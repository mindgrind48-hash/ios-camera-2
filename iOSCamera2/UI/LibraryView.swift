import SwiftUI

public struct LibraryView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var library: PhotoLibraryEngine
    @Environment(\.dismiss) private var dismiss

    @State private var selectedItem: VaultItem? = nil

    private let columns = [GridItem(.adaptive(minimum: 104, maximum: 140), spacing: 4)]

    public init() {}

    public var body: some View {
        NavigationStack {
            ZStack {
                CamTheme.obsidian.ignoresSafeArea()
                if library.items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 38))
                            .foregroundStyle(CamTheme.muted)
                        Text("No captures yet")
                            .font(.headline)
                            .foregroundStyle(CamTheme.bone)
                        Text("Shoot Photo, Native Portrait, or 0-Process Bayer RAW.")
                            .font(.caption)
                            .foregroundStyle(CamTheme.muted)
                    }
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 4) {
                            ForEach(library.items) { item in
                                Button {
                                    selectedItem = item
                                } label: {
                                    LibraryThumbCell(item: item, library: library)
                                }
                            }
                        }
                        .padding(4)
                    }
                }
            }
            .navigationTitle("Vault")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(CamTheme.amber)
                }
            }
            .sheet(item: $selectedItem) { item in
                VaultDetailView(item: item)
                    .environmentObject(appState)
                    .environmentObject(library)
            }
        }
    }
}

private struct LibraryThumbCell: View {
    let item: VaultItem
    let library: PhotoLibraryEngine

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let img = library.loadImage(for: item, maxPixelSize: 280) {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(1, contentMode: .fill)
                    .clipped()
            } else {
                Color.white.opacity(0.08).aspectRatio(1, contentMode: .fit)
            }

            HStack(spacing: 3) {
                if item.isProcessZero {
                    badge("0-PROC", color: CamTheme.amber)
                } else if item.hasNativeDepth {
                    badge("DEPTH", color: .cyan)
                }
                if item.styles3Unlocked {
                    badge("S3", color: .white)
                }
            }
            .padding(4)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 7, weight: .bold))
            .foregroundStyle(.black)
            .padding(.horizontal, 4)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.92), in: Capsule())
    }
}

private struct VaultDetailView: View {
    let item: VaultItem
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var library: PhotoLibraryEngine
    @Environment(\.dismiss) private var dismiss

    @State private var showingOriginal = false
    @State private var isWorking = false
    @State private var statusMessage: String? = nil

    private var liveItem: VaultItem {
        library.items.first(where: { $0.id == item.id }) ?? item
    }

    var body: some View {
        NavigationStack {
            ZStack {
                CamTheme.obsidian.ignoresSafeArea()
                VStack(spacing: 14) {
                    if let uiImage = library.loadImage(for: liveItem, maxPixelSize: 1600, useOriginal: showingOriginal) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .padding(.horizontal, 10)
                            .onLongPressGesture(minimumDuration: 0.08, pressing: { pressing in
                                showingOriginal = pressing
                            }, perform: {})
                    }

                    HStack(spacing: 8) {
                        Text(liveItem.modeLabel)
                        Text("·")
                        Text(liveItem.lensLabel)
                        if liveItem.isProcessZero {
                            Text("· 0-PROCESS RAW").foregroundStyle(CamTheme.amber)
                        }
                        if liveItem.hasNativeDepth {
                            Text("· Native Depth").foregroundStyle(.cyan)
                        }
                        if liveItem.isLivePhoto {
                            Text("· LIVE")
                        }
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(CamTheme.bone)

                    if let note = liveItem.styles3Note {
                        Text(note)
                            .font(.caption2)
                            .foregroundStyle(CamTheme.muted)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 20)
                    }

                    if let msg = statusMessage {
                        Text(msg)
                            .font(.caption.bold())
                            .foregroundStyle(CamTheme.amber)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 20)
                    }

                    HStack(spacing: 12) {
                        Button {
                            Task {
                                isWorking = true
                                do {
                                    statusMessage = try await library.unlockStyles3(
                                        for: liveItem,
                                        bridge: appState.styles3Bridge,
                                        renderer: appState.renderer
                                    )
                                } catch {
                                    statusMessage = "Styles 3 error: \(error.localizedDescription)"
                                }
                                isWorking = false
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if isWorking { ProgressView().tint(.black) }
                                Text(liveItem.styles3Unlocked ? "Re-run Styles 3" : "Unlock Styles 3 (Photos)")
                                    .font(.system(size: 12, weight: .bold))
                            }
                            .foregroundStyle(.black)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(liveItem.isLivePhoto ? Color.gray : CamTheme.amber, in: Capsule())
                        }
                        .disabled(isWorking || liveItem.isLivePhoto)

                        Button(role: .destructive) {
                            try? library.delete(item: liveItem)
                            dismiss()
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(CamTheme.danger)
                                .padding(10)
                                .background(Color.white.opacity(0.10), in: Circle())
                        }
                    }
                    .padding(.bottom, 12)

                    Text("Press & hold photo to compare original.")
                        .font(.system(size: 10))
                        .foregroundStyle(CamTheme.muted)
                }
            }
            .navigationTitle(showingOriginal ? "Original" : "Capture")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { dismiss() }.foregroundStyle(CamTheme.amber)
                }
            }
        }
    }
}
