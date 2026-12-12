// Choosing the collection, in both apps.

import SwiftUI

struct CollectionSettingsView: View {
    @State var config: CollectionConfig
    /// What sorcery-mcp means on this device.
    let localDescription: String
    let onSave: (CollectionConfig) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var testResult: String?
    @State private var testing = false

    var body: some View {
        Form {
            Picker("Collection", selection: $config.kind) {
                ForEach(CollectionKind.allCases) { Text($0.title).tag($0) }
            }
            switch config.kind {
            case .sorceryMCP:
                Text(localDescription).font(.caption).foregroundStyle(.secondary)
            case .sorceryDB:
                TextField("URL", text: $config.sorceryDBURL, prompt: Text("http://10.8.0.1:5180"))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                Text("sorcery-db's address, over WireGuard. Shows how many copies there are and books scanned cards; sorcery-db's decks and wants aren't available.")
                    .font(.caption).foregroundStyle(.secondary)
                testButton
            case .web:
                TextField("URL", text: $config.webURL, prompt: Text("http://10.8.0.1:5180/api/collection"))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                Text("A collection app that offers the scanner interface (scanner/COLLECTIONS.md), e.g. sorcery-db. The phone or Mac must reach it, e.g. with the VPN on.")
                    .font(.caption).foregroundStyle(.secondary)
                testButton
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    onSave(config)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!config.isComplete)
            }
        }
        .padding()
        #if os(macOS)
        .frame(width: 460)
        #endif
    }

    private var testButton: some View {
        HStack {
            Button(testing ? "Testing…" : "Test connection") { test() }
                .disabled(!config.isComplete || testing)
            if let r = testResult { Text(r).font(.caption) }
        }
    }

    private func test() {
        guard let collection = config.remoteCollection() else { return }
        testing = true
        Task {
            do {
                if let db = collection as? SorceryDBCollection {
                    try await db.refresh()
                    testResult = "Connected: \(db.stock.count) printings in the collection."
                } else {
                    testResult = "Connected. Layers: \(try await collection.layers().joined(separator: ", "))"
                }
            } catch {
                testResult = "\(error)"
            }
            testing = false
        }
    }
}
