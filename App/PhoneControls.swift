import SwiftUI

enum SectionID: Hashable {
    case artists, albums, collection(MusicLibrary.CollectionKey)
    case added, neverPlayed, withoutCover, videos
    case home, recent, frequent, missing, withoutLyrics, all, playlists, liked, local, list(UUID), library, search
}

enum PhoneTab: String, CaseIterable {
    case home = "首页", library = "资料库", liked = "喜欢", search = "搜索"

    var root: SectionID {
        switch self {
        case .home: return .home
        case .library: return .library
        case .liked: return .liked
        case .search: return .search
        }
    }

    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .library: return "books.vertical.fill"
        case .liked: return "heart.fill"
        case .search: return "magnifyingglass"
        }
    }
}

/// Each tab keeps its own history. No player is owned by a navigation destination.
struct PhoneNavigation {
    private(set) var tab = PhoneTab.home
    private var paths: [PhoneTab: [SectionID]] = [:]
    var path: [SectionID] {
        get { paths[tab] ?? [] }
        set { paths[tab] = newValue }
    }

    mutating func select(_ next: PhoneTab) {
        if tab == next { path = [] }
        tab = next
    }

    mutating func showImport(_ id: UUID) {
        tab = .library
        path = [.list(id)]
    }

    mutating func removeList(_ id: UUID) {
        for key in PhoneTab.allCases {
            if let stack = paths[key], let index = stack.firstIndex(of: .list(id)) {
                paths[key] = Array(stack[..<index])
            }
        }
    }
}

enum PlayerSwipe {
    static func accepts(_ delta: CGSize, up: Bool) -> Bool {
        let distance = up ? -delta.height : delta.height
        return distance >= 38 && distance > abs(delta.width) * 1.4
    }
}

struct PhoneTabs: View {
    let selected: PhoneTab
    let select: (PhoneTab) -> Void
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 2) {
            ForEach(PhoneTab.allCases, id: \.self) { tab in
                let active = selected == tab
                Button { select(tab) } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.icon).font(.system(size: 19, weight: .medium))
                        Text(tab.rawValue).font(.caption2.weight(.semibold)).lineLimit(1)
                    }.frame(maxWidth: .infinity, minHeight: 46)
                        .foregroundStyle(active ? Color.muse : (scheme == .dark ? .white : .black))
                        .background(Color.muse.opacity(active ? 0.11 : 0), in: Capsule())
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(tab.rawValue)
                    .accessibilityAddTraits(active ? .isSelected : [])
            }
        }.padding(4).playerGlass().padding(.horizontal, 12).padding(.bottom, 4)
    }
}

// Read the current song inside the presentation so queue changes update the
// cover and lyrics even while the presenting library is off screen.
struct PhonePlayer: View {
    @ObservedObject var library: MusicLibrary
    let collapse: () -> Void
    var body: some View {
        if let song = library.current, library.video == nil {
            PlayerStage(library: library, song: song, collapse: collapse)
        }
    }
}

struct PhoneMiniPlayer: View {
    @ObservedObject var library: MusicLibrary
    let song: Track
    let expand: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 2) {
                Button(action: expand) {
                    HStack(spacing: 9) {
                        PlaylistArt(data: library.art(for: song), size: 42, seed: song.id)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(song.title).font(.subheadline.weight(.semibold))
                            Text(library.playbackNotice ?? song.artist).font(.caption).foregroundStyle(.secondary)
                        }.lineLimit(1)
                        Spacer(minLength: 0)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("展开播放器，\(song.title)")
                    .accessibilityHint("点按或向上轻扫")
                    .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { gesture in
                        if PlayerSwipe.accepts(gesture.translation, up: true) { expand() }
                    })
                Button(action: library.toggle) {
                    Image(systemName: library.playing ? "pause.fill" : "play.fill")
                        .font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(library.playing ? "暂停" : "播放")
                Button { library.step(forward: true) } label: {
                    Image(systemName: "forward.fill").font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("下一首").disabled(library.queue.neighbor(forward: true) == nil)
            }.foregroundStyle(scheme == .dark ? Color.white : .black)
            TimelineView(.animation(minimumInterval: 0.5, paused: !library.playing)) { _ in
                let progress = library.duration > 0 ? min(1, max(0, library.elapsed / library.duration)) : 0
                GeometryReader { proxy in
                    Capsule().fill(.secondary.opacity(0.18)).overlay(alignment: .leading) {
                        Capsule().fill(Color.muse).frame(width: proxy.size.width * progress)
                    }
                }.frame(height: 2).padding(.horizontal, 10).accessibilityHidden(true)
            }
        }.padding(.horizontal, 10).padding(.vertical, 6).playerGlass().padding(.horizontal, 12)
    }
}
