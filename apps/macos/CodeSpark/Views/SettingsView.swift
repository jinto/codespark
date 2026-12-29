import AppKit
import SwiftUI

struct SettingsView: View {
    var remote: RemoteSessions?
    @AppStorage(StorageKeys.terminalFontFamily) private var fontFamily = ""
    @AppStorage(StorageKeys.terminalFontSize) private var fontSize: Double = 0
    @AppStorage(StorageKeys.worktreeRoot) private var worktreeRoot = GitWorktreeService.defaultWorktreeRoot
    @AppStorage(StorageKeys.keepsShellsRunning) private var keepsShellsRunning = true
    @State private var saved = false

    private var displayFamily: String {
        fontFamily.isEmpty ? "Auto (\(TerminalFontSettings.resolvedFontFamily()))" : fontFamily
    }
    private var displaySize: Double {
        fontSize > 0 ? fontSize : TerminalFontSettings.resolvedFontSize()
    }

    var body: some View {
        Form {
            Section("Worktrees") {
                HStack {
                    TextField("~/worktrees", text: $worktreeRoot)
                        .textFieldStyle(.roundedBorder)
                    Button("Choose…") {
                        chooseWorktreeRoot()
                    }
                }

                Text("New worktrees are created as <repo>-<branch>-<id> in this folder. Existing worktrees are not moved.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Sessions") {
                Toggle("Keep shells running when CodeSpark quits", isOn: $keepsShellsRunning)

                Text("New tabs go on running while CodeSpark is closed, updating or crashed, and are there when it opens again. On a server you are asked first. They keep using memory: “Quit and End All Sessions” stops them. macOS may ask once more for permissions such as folder access, for “CodeSpark Sessions”. A restart or logging out still ends them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let remote { RemoteServersSection(remote: remote) }

            Section("Terminal Font") {
                TextField("Font Family", text: $fontFamily, prompt: Text("Auto-detect by language"))
                    .textFieldStyle(.roundedBorder)

                HStack {
                    Text("Font Size")
                    Stepper(value: Binding(
                        get: { displaySize },
                        set: { fontSize = $0 }
                    ), in: 8...36, step: 1) {
                        Text("\(Int(displaySize)) pt")
                            .monospacedDigit()
                    }
                    if fontSize > 0 {
                        Button("Reset") { fontSize = 0 }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                }

                Text("Current: \(TerminalFontSettings.resolvedFontFamily()), \(Int(TerminalFontSettings.resolvedFontSize()))pt")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button("Save") {
                    saved = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { saved = false }
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)

                if saved {
                    Text("Saved. New sessions will use this font.")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else {
                    Text("New sessions will use the updated font.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 400)
        .padding()
    }

    private func chooseWorktreeRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder for new worktrees"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        worktreeRoot = url.path
    }
}

/// The servers the user has answered for. Nothing until there is one.
private struct RemoteServersSection: View {
    @ObservedObject var remote: RemoteSessions
    @State private var removing: Row?
    @State private var busy: String?
    @State private var failure: String?

    private struct Row: Identifiable {
        let server: String
        let answer: RemoteSessions.Answer
        var id: String { server + " " + answer.machine.id }
    }

    private var rows: [Row] {
        remote.answers.flatMap { server, answers in answers.map { Row(server: server, answer: $0) } }.sorted { $0.id < $1.id }
    }

    var body: some View {
        if !rows.isEmpty {
            Section("Servers") {
                ForEach(rows) { row in
                    let isShared = (remote.answers[row.server]?.count ?? 0) > 1
                    HStack {
                        Toggle(isShared ? "\(row.server) (\(row.answer.machine.id.prefix(4)))" : row.server, isOn: Binding(
                            get: { row.answer.isAllowed },
                            set: { remote.setAllowed($0, on: row.server, machine: row.answer.machine) }))
                        if busy == row.id { ProgressView().controlSize(.small) }
                        Menu {
                            Button("Remove from Server…") { removing = row }
                            Button("Forget") { remote.forget(row.server, machine: row.answer.machine) }
                        } label: { Image(systemName: "ellipsis") }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .disabled(busy != nil)
                            .accessibilityLabel("More for \(row.server)")
                    }
                }
                Text(failure ?? "Whether new tabs on a server keep running. Forget clears what this Mac remembers and changes nothing on the server.")
                    .font(.caption)
                    .foregroundStyle(failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
            }
            .alert("Remove from \(removing?.server ?? "")?",
                   isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                   presenting: removing) { row in
                Button("Remove", role: .destructive) { remove(row) }
                Button("Cancel", role: .cancel) {}
            } message: { row in
                let count = remote.runningCount(on: row.answer.machine)
                Text(count == 0 ? "This deletes the helper CodeSpark installed there."
                     : "This ends your \(count == 1 ? "shell" : "\(count) shells") there, with whatever is running, and deletes the helper CodeSpark installed.")
            }
        }
    }

    private func remove(_ row: Row) {
        busy = row.id
        failure = nil
        Task {
            do { try await remote.removeHelper(from: row.server, machine: row.answer.machine) } catch {
                failure = "Nothing was removed from \(row.server). \(error.localizedDescription)"
            }
            busy = nil
        }
    }
}
