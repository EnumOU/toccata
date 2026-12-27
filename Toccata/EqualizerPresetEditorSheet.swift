import SwiftUI
import ToccataCore

/// Compact modal sheet for creating or renaming a named equalizer preset with inline validation.
struct EqualizerPresetEditorSheet: View {
    enum Mode: Identifiable {
        case create(bands: [Double], gainDB: Double)
        case rename(preset: EqualizerPreset)

        var id: String {
            switch self {
            case .create: return "create"
            case let .rename(preset): return "rename:\(preset.id.uuidString)"
            }
        }

        var title: String {
            switch self {
            case .create: return String(localized: "Save Equalizer Preset")
            case .rename: return String(localized: "Rename Preset")
            }
        }

        var confirmTitle: String {
            switch self {
            case .create: return String(localized: "Save")
            case .rename: return String(localized: "Rename")
            }
        }

        var initialName: String {
            switch self {
            case .create: return ""
            case let .rename(preset): return preset.name
            }
        }
    }

    let mode: Mode
    let onCommit: (String) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var errorMessage: String?
    @FocusState private var nameFocused: Bool

    init(mode: Mode, onCommit: @escaping (String) throws -> Void) {
        self.mode = mode
        self.onCommit = onCommit
        _name = State(initialValue: mode.initialName)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Preset Name") {
                    TextField("For example, Warm Headphones", text: $name)
                        .focused($nameFocused)
                        .onChange(of: name) { errorMessage = nil }
                        .onSubmit(submit)
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                if case let .create(bands, gainDB) = mode {
                    Section("Values to Save") {
                        LabeledContent("Preamp", value: EqualizerBandDescriptor.formatDB(gainDB))
                            .monospacedDigit()
                        LabeledContent("Bands", value: bandSummary(bands))
                            .font(.caption)
                            .monospacedDigit()
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(mode.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(mode.confirmTitle, action: submit)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                nameFocused = true
            }
        }
        #if os(macOS)
        .frame(width: 380, height: 240)
        #else
        .presentationDetents([.medium])
        #endif
    }

    private func submit() {
        do {
            try onCommit(name)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func bandSummary(_ bands: [Double]) -> String {
        let sanitized = EqualizerBandDescriptor.sanitizeBands(bands)
        return zip(EqualizerBandDescriptor.allBands, sanitized)
            .map { "\($0.shortLabel) \(EqualizerBandDescriptor.formatDB($1))" }
            .joined(separator: " · ")
    }
}
