import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: LibraryStore
    @AppStorage("gridStyle") private var gridStyle: GridStyle = .compact
    @AppStorage("sortOrder") private var sortOrder: SortOrder = .dateAdded
    @AppStorage("grouping") private var grouping: Grouping = .series
    @State private var moving = false  // books are being moved to a new folder

    var body: some View {
        Form {
            Section {
                Picker("Grid style", selection: $gridStyle) {
                    Text("Compact").tag(GridStyle.compact)
                    Text("Covers").tag(GridStyle.covers)
                }
                Picker("Sort by", selection: $sortOrder) {
                    ForEach(SortOrder.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Grouping", selection: $grouping) {
                    ForEach(Grouping.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }

            Section {
                LabeledContent("Library Location") {
                    PathControl(path: store.booksDir)
                        .help("Click to open in Finder")
                }
                HStack {
                    Button("Change…") { chooseFolder() }
                    Button("Reset") { change(to: nil) }
                    if moving { ProgressView().controlSize(.small) }
                    Spacer()
                }
                .disabled(moving)
            }

            Section {
                Toggle("Keep library folder organized", isOn: bind(\.keepOrganized))
                    .disabled(!store.copyOnImport)
                Text("Places files into author and title folders.")
                    .font(.caption).foregroundStyle(.secondary)

                Toggle("Copy files to library when adding", isOn: bind(\.copyOnImport))
                Text("When off, the library references files where they are.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .navigationTitle("Settings")
    }

    // macOS 13 has no @Bindable for ObservableObject; make bindings by hand.
    private func bind(_ key: ReferenceWritableKeyPath<LibraryStore, Bool>) -> Binding<Bool> {
        Binding(get: { store[keyPath: key] }, set: { store[keyPath: key] = $0 })
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.directoryURL = URL(fileURLWithPath: store.booksDir)
        if panel.runModal() == .OK, let url = panel.url { change(to: url) }
    }

    /// Switch the library folder (nil = default), first asking what to do with
    /// the books already in the current one.
    private func change(to url: URL?) {
        guard (url?.path ?? LibraryStore.defaultBooksDir) != store.booksDir else { return }
        var move = false
        if store.books.contains(where: store.isManaged) {
            let alert = NSAlert()
            alert.messageText = "Move existing books to the new location?"
            alert.informativeText = "Books left in place stay in the library, but Katalog no longer organizes their files or moves them to the Trash."
            alert.addButton(withTitle: "Move Books")
            alert.addButton(withTitle: "Leave in Place")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: move = true
            case .alertSecondButtonReturn: break
            default: return
            }
        }
        moving = true
        Task {
            let failed = await store.changeBooksDir(to: url, moveBooks: move)
            moving = false
            guard !failed.isEmpty else { return }
            let alert = NSAlert()
            alert.messageText = failed.count == 1 ? "1 book couldn't be moved"
                                                  : "\(failed.count) books couldn't be moved"
            alert.informativeText = (failed.prefix(5) + (failed.count > 5 ? ["…and \(failed.count - 5) more."] : []))
                .joined(separator: "\n") + "\nThey stay in the old folder."
            alert.runModal()
        }
    }
}
