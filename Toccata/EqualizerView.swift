import SwiftUI
import ToccataCore

struct EqualizerView: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize

    @State private var presetEditorMode: EqualizerPresetEditorSheet.Mode?
    @State private var presetErrorMessage: String?

    private var equalizer: EqualizerSettingsController { music.equalizer }

    var body: some View {
        NavigationStack {
            Form {
                gainSection
                presetsSection
                equalizerSection
                actionsSection
            }
            .formStyle(.grouped)
            .navigationTitle("Equalizer")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $presetEditorMode) { mode in
                EqualizerPresetEditorSheet(mode: mode) { committedName in
                    switch mode {
                    case let .create(bands, gainDB):
                        try equalizer.saveNewPreset(named: committedName, bands: bands, gainDB: gainDB)
                        presetErrorMessage = nil
                    case let .rename(preset):
                        try equalizer.updatePreset(id: preset.id, name: committedName)
                        presetErrorMessage = nil
                    }
                }
            }
        }
        #if os(macOS)
        .frame(width: 500, height: 640)
        #endif
    }

    // MARK: - Gain & Jellyfin Track Normalization

    private var gainSection: some View {
        Section {
            Toggle("Jellyfin Track Normalization", isOn: useTrackNormalizationBinding)

            if let trackGain = music.activeTrackNormalizationGainDB {
                LabeledContent("Active Track Gain") {
                    Text(
                        "\(EqualizerBandDescriptor.formatDB(trackGain)) · \(equalizer.useTrackNormalizationGain ? String(localized: "Applied") : String(localized: "Off"))"
                    )
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
            } else {
                Text("No Jellyfin normalization gain metadata for the current track.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            gainSlider(
                title: String(localized: "Preamp"), accessibilityTitle: String(localized: "Preamp Gain"),
                value: preampGainBinding, range: EqualizerBandDescriptor.preampGainRange,
                step: EqualizerBandDescriptor.preampStepDB
            )

            LabeledContent("Effective Engine Gain") {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(EqualizerBandDescriptor.formatDB(effectiveGainDB))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if isEffectiveGainClamped {
                        Text("Clamped to engine range (-24 to +12 dB)")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }
        } header: {
            Text("Gain & Normalization")
        } footer: {
            Text("Track normalization uses Jellyfin loudness metadata and applies independently of the 6-band equalizer.")
        }
    }

    // MARK: - Named Presets

    private var presetHeaderLayout: AnyLayout {
        textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
    }

    private var presetsSection: some View {
        Section {
            presetHeaderLayout {
                VStack(alignment: .leading, spacing: 2) {
                    Text(equalizer.selectedPreset?.name ?? String(localized: "Custom"))
                        .font(.subheadline.weight(.semibold))
                    if let selected = equalizer.selectedPreset {
                        Text(
                            equalizer.isSelectedPresetModified
                                ? "Modified from saved preset"
                                : "Active preset · Preamp \(EqualizerBandDescriptor.formatDB(selected.gainDB))"
                        )
                        .font(.caption)
                        .foregroundStyle(equalizer.isSelectedPresetModified ? .orange : .secondary)
                    } else {
                        Text(equalizer.presets.isEmpty ? "No saved presets" : "Select a preset or save current levels")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if !textSize.isAccessibilitySize { Spacer(minLength: 0) }
                Button("Save Preset…") {
                    presetErrorMessage = nil
                    presetEditorMode = .create(bands: equalizer.bands, gainDB: equalizer.gainDB)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let selected = equalizer.selectedPreset, equalizer.isSelectedPresetModified {
                Button {
                    updatePresetWithCurrentValues(selected)
                } label: {
                    Label("Update \"\(selected.name)\"", systemImage: "arrow.triangle.2.circlepath")
                }
            }

            if let errorMessage = presetErrorMessage ?? equalizer.lastPersistenceError {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if !equalizer.presets.isEmpty {
                ForEach(equalizer.presets) { preset in
                    presetRow(preset)
                }
            }
        } header: {
            Text("Presets")
        } footer: {
            Text("Presets store the six EQ bands and preamp. Jellyfin track normalization stays independent.")
        }
    }

    private func presetRow(_ preset: EqualizerPreset) -> some View {
        let isSelected = equalizer.selectedPresetID == preset.id
        return HStack(spacing: 10) {
            Button {
                selectPreset(preset)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        presetHeaderLayout {
                            Text(preset.name)
                                .foregroundStyle(.primary)
                                .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                            if isSelected && equalizer.isSelectedPresetModified {
                                Text("Modified")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.orange.opacity(0.16), in: .capsule)
                                    .foregroundStyle(.orange)
                            }
                        }
                        Text(presetSubtitle(preset))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Select preset \(preset.name)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            Menu {
                Button("Apply Preset", systemImage: "checkmark") {
                    selectPreset(preset)
                }
                Button("Update with Current Levels", systemImage: "arrow.triangle.2.circlepath") {
                    updatePresetWithCurrentValues(preset)
                }
                Button("Rename…", systemImage: "pencil") {
                    presetErrorMessage = nil
                    presetEditorMode = .rename(preset: preset)
                }
                Divider()
                Button("Delete Preset", systemImage: "trash", role: .destructive) {
                    deletePreset(preset)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Actions for \(preset.name)")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button("Delete", systemImage: "trash", role: .destructive) {
                deletePreset(preset)
            }
        }
    }

    // MARK: - 6-Band Equalizer

    private var equalizerSection: some View {
        Section {
            Toggle("Enable Equalizer", isOn: eqEnabledBinding)

            if !equalizer.eqEnabled {
                Text("Equalizer bands are bypassed. Preamp and Jellyfin track normalization remain active.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(EqualizerBandDescriptor.allBands) { band in
                gainSlider(
                    title: band.label, accessibilityTitle: band.label, value: bandBinding(at: band.index),
                    range: EqualizerBandDescriptor.bandGainRange, step: EqualizerBandDescriptor.bandStepDB
                )
                .disabled(!equalizer.eqEnabled)
            }
        } header: {
            Text("6-Band Equalizer")
        }
    }

    private func gainSlider(
        title: String, accessibilityTitle: String, value: Binding<Double>,
        range: ClosedRange<Double>, step: Double
    ) -> some View {
        let formatted = EqualizerBandDescriptor.formatDB(value.wrappedValue)
        let slider = Slider(value: value, in: range, step: step, neutralValue: 0) {
            EmptyView()
        }
        .sliderThumbVisibility(.hidden)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(formatted)
        let level = Text(formatted).foregroundStyle(.secondary).monospacedDigit()

        return ViewThatFits(in: .horizontal) {
            HStack {
                Text(title).fixedSize().frame(minWidth: 64, alignment: .leading)
                slider.frame(minWidth: 120)
                level.fixedSize().frame(minWidth: 68, alignment: .trailing)
            }
            VStack(alignment: .leading) {
                LabeledContent(title) { level }
                slider
            }
        }
    }

    // MARK: - Actions

    private var actionsSection: some View {
        Section {
            Button("Reset Bands & Preamp to Flat", systemImage: "arrow.counterclockwise") {
                resetToFlat()
            }
        }
    }

    // MARK: - Bindings & Actions (single source: music.equalizer)

    private var eqEnabledBinding: Binding<Bool> {
        Binding(
            get: { equalizer.eqEnabled },
            set: { equalizer.setEQEnabled($0) }
        )
    }

    private var preampGainBinding: Binding<Double> {
        Binding(
            get: { equalizer.gainDB },
            set: { equalizer.setGainDB($0) }
        )
    }

    private var useTrackNormalizationBinding: Binding<Bool> {
        Binding(
            get: { equalizer.useTrackNormalizationGain },
            set: { equalizer.setUseTrackNormalizationGain($0) }
        )
    }

    private func bandBinding(at index: Int) -> Binding<Double> {
        Binding(
            get: { bandValue(at: index) },
            set: { equalizer.setBand(at: index, gainDB: $0) }
        )
    }

    private func bandValue(at index: Int) -> Double {
        equalizer.bands.indices.contains(index) ? equalizer.bands[index] : 0
    }

    private var effectiveGainDB: Double {
        equalizer.effectiveGainDB(trackNormalizationGainDB: music.activeTrackNormalizationGainDB)
    }

    private var isEffectiveGainClamped: Bool {
        equalizer.isEffectiveGainClamped(trackNormalizationGainDB: music.activeTrackNormalizationGainDB)
    }

    private func selectPreset(_ preset: EqualizerPreset) {
        do {
            try equalizer.selectPreset(id: preset.id)
            presetErrorMessage = nil
        } catch {
            presetErrorMessage = error.localizedDescription
        }
    }

    private func updatePresetWithCurrentValues(_ preset: EqualizerPreset) {
        do {
            try equalizer.updatePreset(id: preset.id, captureCurrentControls: true)
            presetErrorMessage = nil
        } catch {
            presetErrorMessage = error.localizedDescription
        }
    }

    private func deletePreset(_ preset: EqualizerPreset) {
        do {
            try equalizer.deletePreset(id: preset.id)
            presetErrorMessage = nil
        } catch {
            presetErrorMessage = error.localizedDescription
        }
    }

    private func resetToFlat() {
        equalizer.resetToFlat(disableEqualizer: false, preserveNormalizationSetting: true)
        presetErrorMessage = nil
    }

    private func presetSubtitle(_ preset: EqualizerPreset) -> String {
        let bandText = preset.bands
            .map { EqualizerBandDescriptor.formatGain($0) }
            .joined(separator: " / ")
        return String(localized: "Preamp \(EqualizerBandDescriptor.formatDB(preset.gainDB)) · Bands \(bandText) dB")
    }
}
