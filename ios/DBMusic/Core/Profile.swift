import SwiftUI
import UIKit

/// The DotBase profile on the computer this phone is signed in to: its name, email and picture,
/// shown on the Profile page and in Home's top bar. Kept on the phone, so they show offline too.
/// Only the same account can read them (the computer checks it, like profile sync).
@MainActor
final class ProfileStore: ObservableObject {
    static let shared = ProfileStore()

    @Published private(set) var name: String
    @Published private(set) var email: String
    @Published private(set) var picture: UIImage?
    private var pictureID: String
    private let file: URL

    private init() {
        let d = UserDefaults.standard
        name = d.string(forKey: "profile.name") ?? ""
        email = d.string(forKey: "profile.email") ?? ""
        pictureID = d.string(forKey: "profile.avatar") ?? ""
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("profile", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("avatar")
        picture = pictureID.isEmpty ? nil : UIImage(contentsOfFile: file.path)
    }

    /// The name to show: the computer profile's, else the account the phone signed in with.
    var shownName: String {
        guard !ComputerLink.shared.password.isEmpty else { return "" }
        let n = name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? ComputerLink.shared.account : n
    }

    /// Asks the computer for the profile. An older DotBase has no such page: keep what we had.
    func refresh() async {
        let link = ComputerLink.shared
        guard let d = try? await link.fetch("/api/profile/me"),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        name = j["name"] as? String ?? ""
        email = j["email"] as? String ?? ""
        let id = j["avatar"] as? String ?? ""
        if id.isEmpty {
            picture = nil
            try? FileManager.default.removeItem(at: file)
        } else if id != pictureID || picture == nil {
            // The file name changes with every new picture, so this downloads only a new one.
            guard let data = try? await link.fetch("/api/profile/avatar"), let img = UIImage(data: data) else { return }
            picture = img
            try? data.write(to: file, options: .atomic)
        }
        pictureID = id
        save()
    }

    /// Signed out: the phone forgets the profile.
    func clear() {
        name = ""; email = ""; picture = nil; pictureID = ""
        try? FileManager.default.removeItem(at: file)
        save()
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(name, forKey: "profile.name")
        d.set(email, forKey: "profile.email")
        d.set(pictureID, forKey: "profile.avatar")
    }
}

/// Round profile picture; the initials (or a person) when there is no picture.
struct ProfileAvatar: View {
    @ObservedObject private var profile = ProfileStore.shared
    var size: CGFloat

    var body: some View {
        ZStack {
            if let img = profile.picture {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Theme.accent.a(0.16)
                if initials.isEmpty {
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                } else {
                    Text(initials)
                        .font(.dm(size * 0.38, .heavy))
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private var initials: String {
        profile.shownName.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased()
    }
}
