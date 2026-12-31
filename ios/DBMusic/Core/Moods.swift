import Foundation

/// Home's "Made for today" (4.3.0): mood playlists made on the phone from your own songs,
/// new every day. There is no internet service and no listening of the audio: a song's mood
/// is guessed from what the library knows about it.
///
/// How a song gets a mood:
/// 1. Its genre tag (lo-fi, jazz → Chill; rock, rap, dance → Energy …).
/// 2. Words in its name and album, English and Turkish ("rain", "gece", "aşk" …).
/// 3. Its artist: when many of an artist's songs fit a mood, their other songs lean that way too,
///    so songs with no genre tag (YouTube rips) still find a place.
/// 4. Your listening: Daily Mix leans on favourites and songs you play, Throwback on songs you
///    haven't played for a month, Fresh Finds on songs you've never played.
/// Every day the order and the picks change: a small random nudge seeded by the date, so the
/// lists stay the same all day and change the next morning. At most 3 songs per artist.
/// The same rules run in DotBase on the computer and DB Music on Android.
enum Moods {
    struct Mix: Identifiable, Hashable {
        let id: String        // "chill", "energy" …
        let title: String
        let subtitle: String
        let symbol: String
        let tracks: [Track]
    }

    struct Rule {
        let id: String
        let title: String
        let subtitle: String
        let symbol: String
        let genres: [String]
        let words: [String]
    }

    static let rules: [Rule] = [
        Rule(id: "chill", title: "Chill", subtitle: "Slow down", symbol: "leaf.fill",
             genres: ["lo-fi", "lofi", "chill", "ambient", "jazz", "soul", "r&b", "rnb", "acoustic", "folk", "bossa", "downtempo", "neo soul", "indie", "dream pop", "bedroom"],
             words: ["chill", "slow", "calm", "easy", "sunday", "coffee", "lazy", "breeze", "ocean", "sea", "summer", "dream", "float", "sakin", "huzur", "deniz", "rüya", "yavaş"]),
        Rule(id: "energy", title: "Energy", subtitle: "Turn it up", symbol: "bolt.fill",
             genres: ["rock", "metal", "punk", "edm", "dance", "house", "techno", "trap", "drill", "phonk", "hip hop", "hip-hop", "rap", "electronic", "drum and bass", "dnb", "hardstyle", "grime"],
             words: ["fire", "run", "power", "wild", "money", "boss", "fight", "rage", "hype", "loud", "jump", "crazy", "ateş", "güç", "koş", "deli", "savaş"]),
        Rule(id: "sad", title: "Melancholy", subtitle: "For the heavy days", symbol: "cloud.rain.fill",
             genres: ["sad", "emo", "blues", "slowcore", "arabesk", "ballad", "piano"],
             words: ["sad", "cry", "tears", "alone", "lonely", "rain", "goodbye", "hurt", "broken", "lost", "miss", "sorry", "pain", "empty", "cold", "hüzün", "ağla", "gözyaşı", "yalnız", "ayrılık", "acı", "veda", "kırık", "hasret", "özledim", "yağmur", "keder"]),
        Rule(id: "love", title: "Love", subtitle: "Soft and close", symbol: "heart.fill",
             genres: ["romance", "love", "r&b", "rnb", "soul"],
             words: ["love", "heart", "baby", "kiss", "darling", "honey", "girl", "boy", "forever", "aşk", "sevgi", "kalp", "sevgilim", "bebeğim", "canım", "gül"]),
        Rule(id: "night", title: "Late Night", subtitle: "After midnight", symbol: "moon.stars.fill",
             genres: ["synthwave", "darkwave", "trip hop", "trip-hop", "night", "phonk", "city pop", "vaporwave"],
             words: ["night", "midnight", "moon", "dark", "star", "city", "neon", "late", "3am", "2am", "dusk", "shadow", "gece", "karanlık", "yıldız", "şehir", "gölge"]),
    ]

    private static let perMix = 25
    private static let minimum = 8
    private static let perArtist = 3

    /// Today's lists for this library. Same answer all day for the same songs.
    @MainActor static func today(_ lib: Library, date: Date = Date()) -> [Mix] {
        let tracks = lib.tracks
        guard tracks.count >= minimum else { return [] }
        let day = dayKey(date)
        let now = date.timeIntervalSince1970 * 1000
        let fav = lib.favorites
        let stat = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, lib.stat($0.id)) })
        var out: [Mix] = []

        // Daily Mix: your songs, a few you haven't played much in between.
        let mostPlays = Double(max(1, stat.values.map(\.n).max() ?? 1))
        let daily = pick(tracks, day: day + "daily") { t in
            let s = stat[t.id] ?? SongStat()
            let liked = (fav.contains(t.id) ? 1.5 : 0) + Double(s.n) / mostPlays * 2
            return liked > 0 ? liked + 0.5 : 0.6   // unplayed songs still get a chance
        }
        out.append(Mix(id: "daily", title: "Daily Mix", subtitle: "Yours, with a few surprises", symbol: "sparkles", tracks: daily))

        // The moods.
        for r in rules {
            let direct = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, match(r, $0)) })
            var byArtist: [String: [Double]] = [:]
            for t in tracks { byArtist[artistKey(t), default: []].append(direct[t.id] ?? 0) }
            let lean = byArtist.mapValues { v in v.filter { $0 > 0 }.count >= 2 ? Double(v.filter { $0 > 0 }.count) / Double(v.count) : 0 }
            let list = pick(tracks, day: day + r.id) { t in
                let d = direct[t.id] ?? 0
                let a = lean[artistKey(t)] ?? 0
                return d > 0 || a >= 0.34 ? d + a * 1.5 : 0
            }
            if list.count >= minimum { out.append(Mix(id: r.id, title: r.title, subtitle: r.subtitle, symbol: r.symbol, tracks: list)) }
        }

        // Throwback: played before, not in the last 30 days.
        let month = 30.0 * 24 * 3600 * 1000
        let back = pick(tracks, day: day + "back") { t in
            guard let s = stat[t.id], s.n > 0, let l = s.l, now - l > month else { return 0 }
            return 1 + Double(s.n) / mostPlays
        }
        if back.count >= minimum { out.append(Mix(id: "throwback", title: "Throwback", subtitle: "You used to love these", symbol: "clock.arrow.circlepath", tracks: back)) }

        // Fresh Finds: never played, newest first.
        let newest = tracks.map(\.added).max() ?? 0
        let fresh = pick(tracks, day: day + "fresh") { t in
            guard (stat[t.id]?.n ?? 0) == 0 else { return 0 }
            return 1 + max(0, 1 - (newest - t.added) / (90 * 24 * 3600))
        }
        if fresh.count >= minimum { out.append(Mix(id: "fresh", title: "Fresh Finds", subtitle: "Songs you haven't played yet", symbol: "wand.and.stars", tracks: fresh)) }

        // A different order every day, Daily Mix first.
        let rest = out.dropFirst().sorted { rand(day + $0.id) < rand(day + $1.id) }
        return [out[0]] + rest
    }

    /// How well a song fits a mood from its own tags: genre counts most, then words in the name.
    static func match(_ r: Rule, _ t: Track) -> Double {
        var score = 0.0
        let genre = (t.genre ?? "").lowercased()
        if !genre.isEmpty, r.genres.contains(where: { genre.contains($0) }) { score += 3 }
        let words = Set(tokens(t.title + " " + t.album))
        let hits = r.words.filter { words.contains($0) }.count
        score += Double(min(hits, 2)) * 2
        return score
    }

    /// Highest scores first, with a small daily nudge; at most 3 songs per artist.
    private static func pick(_ tracks: [Track], day: String, score: (Track) -> Double) -> [Track] {
        let scored = tracks.compactMap { t -> (Track, Double)? in
            let s = score(t)
            return s > 0 ? (t, s + rand(day + t.id) * 1.2) : nil
        }.sorted { $0.1 > $1.1 }
        var count: [String: Int] = [:]
        var out: [Track] = []
        for (t, _) in scored where out.count < perMix {
            let k = artistKey(t)
            if count[k, default: 0] >= perArtist { continue }
            count[k, default: 0] += 1
            out.append(t)
        }
        return out.sorted { rand(day + "o" + $0.id) < rand(day + "o" + $1.id) }
    }

    static func dayKey(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func artistKey(_ t: Track) -> String { t.artist.lowercased().trimmingCharacters(in: .whitespaces) }

    static func tokens(_ s: String) -> [String] {
        s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// 0…1 from a string (FNV-1a), the same number on every device.
    static func rand(_ s: String) -> Double {
        var h: UInt32 = 2166136261
        for b in s.utf8 { h ^= UInt32(b); h = h &* 16777619 }
        return Double(h) / Double(UInt32.max)
    }
}
