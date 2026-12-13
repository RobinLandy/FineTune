// FineTune/Views/Sheets/DeviceDetailSheet.swift
import AudioToolbox
import SwiftUI
import os

@MainActor
struct DeviceDetailSheet: View {
    let device: AudioDevice
    let transportType: TransportType
    let autoDetectedTier: VolumeControlTier
    let currentOverride: VolumeControlTier?
    let onOverrideChange: (VolumeControlTier?) -> Void
    let onApplyOutputDelays: (([String: Double], Double) -> Bool)?
    let onDismiss: () -> Void

    @State private var viewModel: DeviceInspectorViewModel

    private static let logger = Logger(subsystem: "com.finetuneapp.FineTune", category: "DeviceDetailSheet")

    init(
        device: AudioDevice,
        transportType: TransportType,
        autoDetectedTier: VolumeControlTier,
        currentOverride: VolumeControlTier?,
        onOverrideChange: @escaping (VolumeControlTier?) -> Void,
        onApplyOutputDelays: (([String: Double], Double) -> Bool)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.device = device
        self.transportType = transportType
        self.autoDetectedTier = autoDetectedTier
        self.currentOverride = currentOverride
        self.onOverrideChange = onOverrideChange
        self.onApplyOutputDelays = onApplyOutputDelays
        self.onDismiss = onDismiss
        self._viewModel = State(
            initialValue: DeviceInspectorViewModel(
                deviceID: device.id,
                uid: device.uid,
                transportType: transportType
            )
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            DeviceInspectorInfoGrid(
                info: viewModel.info,
                onSampleRateSelected: { rate in
                    viewModel.selectSampleRate(rate)
                }
            )

            if let error = viewModel.sampleRateError {
                errorBanner(error)
            }

            if let hogLine = DeviceInspectorInfo.formatHogModeOwner(
                viewModel.info.hogModeOwner,
                processName: viewModel.hogModeOwnerName
            ) {
                separator
                hogModeRow(hogLine)
            }

            if Self.shouldShowToggle(autoTier: autoDetectedTier) {
                separator
                softwareToggle
                calloutText
            }

            if let onApplyOutputDelays, device.id.isAggregateDevice() {
                MultiOutputDelayControls(device: device, onApply: onApplyOutputDelays)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(DesignTokens.Colors.recessedBackground)
        }
        .padding(.horizontal, 2)
        .padding(.top, DesignTokens.Spacing.xs)
        .padding(.bottom, DesignTokens.Spacing.xs)
        .onAppear { viewModel.start() }
        .onDisappear { viewModel.stop() }
    }

    // MARK: - Auto badge

    private var autoBadge: some View {
        Text("Auto: \(Self.tierDisplayName(autoDetectedTier))")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(DesignTokens.Colors.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(DesignTokens.Colors.glassFillStrong)
            )
            .accessibilityLabel("Auto-detected volume control: \(Self.tierDisplayName(autoDetectedTier))")
    }

    // MARK: - Separator

    private var separator: some View {
        Rectangle()
            .fill(DesignTokens.Colors.separator)
            .frame(height: 0.5)
    }

    // MARK: - Hog mode row

    private func hogModeRow(_ text: String) -> some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: "lock.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
            Text(text)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
    }

    // MARK: - Error banner

    private func errorBanner(_ text: String) -> some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.mutedIndicator)
            Text(text)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
    }

    // MARK: - Software Toggle

    @ViewBuilder
    private var softwareToggle: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            autoBadge

            Text("Use FineTune's software volume")
                .font(DesignTokens.Typography.pickerText)
                .foregroundStyle(DesignTokens.Colors.textPrimary)

            Spacer(minLength: DesignTokens.Spacing.sm)

            Toggle("", isOn: useSoftwareBinding)
                .toggleStyle(.switch)
                .scaleEffect(0.8)
                .labelsHidden()
        }
    }

    /// OFF writes `nil` (clears the pin, re-runs auto-detect); ON pins `.software`.
    private var useSoftwareBinding: Binding<Bool> {
        Binding(
            get: { currentOverride == .some(.software) },
            set: { newValue in
                Self.logger.debug("Toggle flipped: uid=\(device.uid, privacy: .public) useSoftware=\(newValue, privacy: .public)")
                onOverrideChange(newValue ? .some(.software) : nil)
            }
        )
    }

    // MARK: - Callout

    private var calloutText: some View {
        Text("Turn on only if the volume slider doesn't work. FineTune remembers this for each device.")
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Helpers

    static func tierDisplayName(_ tier: VolumeControlTier) -> String {
        switch tier {
        case .hardware: return "Hardware"
        case .ddc: return "DDC"
        case .software: return "Software"
        }
    }

    /// Hidden when auto-tier is already `.software` — no alternative backend to switch to.
    static func shouldShowToggle(autoTier: VolumeControlTier) -> Bool {
        autoTier != .software
    }
}

private struct MultiOutputDelayControls: View {
    let device: AudioDevice
    let onApply: ([String: Double], Double) -> Bool

    @State private var timing: MultiOutputTiming?
    @State private var sampleRate: Double = 0
    @State private var edits: [String: Double] = [:]
    @State private var applyFailed = false

    var body: some View {
        if let timing {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Speaker Synchronization").font(.subheadline.weight(.semibold))
                Text("Add delay to the speaker you hear first. Applying may briefly interrupt audio.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(timing.members) { member in
                    let current = member.delayFrames * 1_000 / sampleRate
                    let delay = Binding(
                        get: { edits[member.id] ?? current },
                        set: { edits[member.id] = $0 }
                    )
                    Stepper(value: delay, in: min(0, current)...max(200, current), step: 1) {
                        LabeledContent(member.name) {
                            Text("\(delay.wrappedValue, format: .number.precision(.fractionLength(0...1))) ms")
                                .monospacedDigit()
                        }
                    }
                }
                HStack {
                    Button("Reset Delays") {
                        edits = Dictionary(uniqueKeysWithValues: timing.members.map { ($0.id, 0.0) })
                    }
                    Spacer()
                    Button("Apply") {
                        let frames = edits.mapValues { ($0 * sampleRate / 1_000).rounded() }
                        applyFailed = !onApply(frames, sampleRate)
                        if !applyFailed {
                            edits = [:]
                            load()
                        }
                    }
                    .disabled(edits.isEmpty)
                }
                if applyFailed {
                    Text("Couldn’t apply the delays. Reopen the group details and try again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            Color.clear.frame(height: 0).task { load() }
        }
    }

    private func load() {
        guard let rate = try? device.id.readNominalSampleRate(), rate.isFinite, rate > 0,
              let composition = device.id.aggregateComposition() else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyComposition,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var writable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(device.id, &address, &writable) == noErr, writable.boolValue else { return }
        sampleRate = rate
        timing = MultiOutputTiming(composition: composition)
    }
}
