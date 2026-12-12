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
                testResult = "Connected. Layers: \(try await collection.layers().joined(separator: ", "))"
            } catch {
                testResult = "\(error)"
            }
            testing = false
        }
    }
}
