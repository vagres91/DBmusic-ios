import SwiftUI

// MARK: Made for today (4.3.0)

extension Moods.Mix {
    /// Each mood has its own two colours, from the DotBase palette.
    var colors: [Color] {
        switch id {
        case "daily": return [Color(hex: 0xff5b37), Color(hex: 0x8b4af0)]
        case "chill": return [Color(hex: 0x19c0e6), Color(hex: 0x2f93d6)]
        case "energy": return [Color(hex: 0xffb020), Color(hex: 0xff5b37)]
        case "sad": return [Color(hex: 0x5d67ee), Color(hex: 0x1d2140)]
        case "love": return [Color(hex: 0xe254a8), Color(hex: 0xff5b37)]
        case "night": return [Color(hex: 0x8b4af0), Color(hex: 0x0e1030)]
        case "throwback": return [Color(hex: 0xc9a227), Color(hex: 0x6b4a1d)]
        default: return [Color(hex: 0x22c58b), Color(hex: 0x1a6b5a)]
        }
    }
}

/// Square gradient cover with the mood's symbol and name.
struct MoodArt: View {
    let mix: Moods.Mix
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: mix.colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: mix.symbol)
                .font(.system(size: 54, weight: .bold))
                .foregroundStyle(.white.opacity(0.22))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(14)
            Text(mix.title)
                .font(.dm(19, .heavy))
                .foregroundStyle(.white)
                .padding(12)
        }
    }
}

struct MoodCard: View {
    let mix: Moods.Mix
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MoodArt(mix: mix)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.a(0.4), radius: 10, y: 6)
            Text(mix.subtitle).font(.dm(12.5, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
            Text("\(mix.tracks.count) songs").font(.dm(12)).foregroundStyle(Theme.muted)
        }
    }
}

/// One mood list: plays like any other list, and can be kept as your own playlist.
struct MoodMixView: View {
    @EnvironmentObject var lib: Library
    let mix: Moods.Mix
    @State private var saved = false

    var body: some View {
        TrackPage(label: "MADE FOR TODAY", title: mix.title, tracks: mix.tracks) { MoodArt(mix: mix) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        lib.upsertPlaylist(named: name, ids: mix.tracks.map(\.id))
                        Haptic.success()
                        saved = true
                        lib.toast = "Saved to Playlists as “\(name)”"
                    } label: {
                        Label(saved ? "Saved" : "Add to Playlists", systemImage: saved ? "checkmark" : "text.badge.plus")
                    }
                    .disabled(saved)
                }
            }
            .onAppear { saved = lib.playlists.contains { $0.name == name } }
    }

    /// "Chill · 31 Dec": today's list stays as it is when tomorrow brings a new one.
    private var name: String {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("d MMM")
        return "\(mix.title) · \(f.string(from: Date()))"
    }
}
