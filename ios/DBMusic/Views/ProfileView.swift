import SwiftUI

// MARK: - Profile (the round picture at the top of Home)

/// Who you are in DotBase: signed in to the same profile as the computer, the page shows that
/// profile's picture, name and email. Below it the Account, the computer, and at the very
/// bottom the Settings button (appearance, playback, library).
struct ProfileView: View {
    @EnvironmentObject var player: Player
    @EnvironmentObject var lib: Library
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var link = ComputerLink.shared
    @ObservedObject private var profile = ProfileStore.shared

    private var signedIn: Bool { !link.password.isEmpty }

    var body: some View {
        NavigationStack {
            List {
                Section { header }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))

                Section {
                    if signedIn {
                        HStack {
                            row("person.crop.circle", "Account", link.account)
                            Button("Sign out", role: .destructive) { link.signOut() }
                                .font(.dm(14, .semibold))
                                .buttonStyle(.borderless)
                        }
                    } else {
                        NavigationLink { ComputerView() } label: {
                            row("person.crop.circle", "Sign in", "")
                        }
                    }
                } header: {
                    Text("Account")
                } footer: {
                    if !signedIn {
                        Text("Sign in with the same profile as DotBase on your computer, and its picture and name show here.")
                    }
                }
                .listRowBackground(Theme.panel)

                Section("Computer") {
                    NavigationLink { ComputerView() } label: {
                        row("laptopcomputer", "DotBase on your computer", link.state == .on ? "Connected" : "")
                    }
                }
                .listRowBackground(Theme.panel)

                Section {
                    NavigationLink { SettingsView() } label: {
                        row("gearshape.fill", "Settings", "")
                    }
                }
                .listRowBackground(Theme.panel)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .font(.dm(.body))
            .navigationTitle("Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            // A picture changed on the computer shows up the next time the page opens.
            .task { if link.state == .on { await profile.refresh() } }
        }
        .themed()
    }

    private var header: some View {
        VStack(spacing: 10) {
            ProfileAvatar(size: 96)
                .overlay(Circle().stroke(Theme.line, lineWidth: 1))
                .shadow(color: .black.a(0.35), radius: 14, y: 8)
            Text(signedIn ? profile.shownName : "Not signed in")
                .font(.dm(24, .heavy))
                .foregroundStyle(Theme.text)
            if signedIn, !profile.email.isEmpty {
                Text(profile.email).font(.dm(14)).foregroundStyle(Theme.muted)
            }
            HStack(spacing: 6) {
                Circle().fill(link.state == .on ? Color.green : Theme.muted).frame(width: 7, height: 7)
                Text(link.state == .on ? "Same profile as \(link.name)" : (signedIn ? "Computer not connected" : "Not connected"))
                    .font(.dm(12.5, .semibold))
                    .foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.panel, in: Capsule())
        }
        .frame(maxWidth: .infinity)
    }

    private func row(_ icon: String, _ title: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 28)
            Text(title).foregroundStyle(Theme.text)
            Spacer()
            Text(value).foregroundStyle(Theme.muted)
        }
    }
}
