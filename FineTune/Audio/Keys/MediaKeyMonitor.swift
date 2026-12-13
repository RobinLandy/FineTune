// FineTune/Audio/Keys/MediaKeyMonitor.swift
import AppKit
import AudioToolbox
import CoreGraphics
import os

/// View-layer collaborators MediaKeyMonitor drives. Abstracting them keeps the audio
/// layer free of concrete view types (HUDWindowController, MenuBarIconCoordinator);
/// the view layer supplies the conformances.
@MainActor
protocol MediaKeyHUDPresenting: AnyObject {
    func show(sliderFraction: Double, mute: Bool, deviceName: String)
    func swallowObserved()
}

@MainActor
protocol MediaKeyIconFlashing: AnyObject {
    func flashDevice()
}

/// Intercepts F10/F11/F12 via a `CGEventTap`, swallows them so the native HUD
/// does not double-fire, and drives the default output device.
@MainActor
final class MediaKeyMonitor {
    // MARK: - Collaborators

    private let decoder: any MediaKeyEventDecoding
    private let audioEngine: AudioEngine
    private let settingsManager: SettingsManager
    private let accessibility: any AccessibilityTrustProviding
    private let hudController: MediaKeyHUDPresenting
    private let popupVisibility: PopupVisibilityService
    private let mediaKeyStatus: MediaKeyStatus
    private let logger = Logger(subsystem: "com.finetuneapp.FineTune", category: "MediaKeyMonitor")

    // MARK: - Tap state

    private let installTap: @MainActor (UnsafeMutableRawPointer) -> MediaKeyEventTap?
    private var tap: MediaKeyEventTap?
    private var tapGeneration: UInt = 0
    private var isSleeping = false
    private var isSessionInactive = false
    private let trustCheckDelays: [Duration]
    private(set) var pendingTrustCheck: Task<Void, Never>?

    private enum RecoveryAttempt {
        case none, reenabled, reinstalled
    }
    private var recoveryAttempt = RecoveryAttempt.none
    private var recoveryWindow: Task<Void, Never>?

    /// 80 ms floor between DDC-tier repeats — DDC write queues saturate at key-repeat rate.
    var lastDDCRepeatTime: DispatchTime?

    private var ghostTapProbeTask: Task<Void, Never>?

    /// Replace taps across sleep and session transitions.
    private var workspaceObservers: [NSObjectProtocol] = []

    /// Optional coordinator notified on every volume/mute key event so the menu bar icon
    /// can flash the current device's transport symbol. Wired by FineTuneApp after init.
    var iconCoordinator: MediaKeyIconFlashing?

    /// Plays the system volume-feedback pop on volume key steps. Wired by FineTuneApp after init.
    var feedbackPlayer: VolumeFeedbackPlayer?

    init(
        decoder: any MediaKeyEventDecoding,
        audioEngine: AudioEngine,
        settingsManager: SettingsManager,
        accessibility: any AccessibilityTrustProviding,
        hudController: MediaKeyHUDPresenting,
        popupVisibility: PopupVisibilityService,
        mediaKeyStatus: MediaKeyStatus,
        trustCheckDelays: [Duration] = [.seconds(1), .seconds(3), .seconds(10), .seconds(30)],
        installTap: @escaping @MainActor (UnsafeMutableRawPointer) -> MediaKeyEventTap? = MediaKeyEventTap.install
    ) {
        self.decoder = decoder
        self.audioEngine = audioEngine
        self.settingsManager = settingsManager
        self.accessibility = accessibility
        self.hudController = hudController
        self.popupVisibility = popupVisibility
        self.mediaKeyStatus = mediaKeyStatus
        self.trustCheckDelays = trustCheckDelays
        self.installTap = installTap
        subscribeToWorkspaceLifecycle()
    }

    isolated deinit {
        // C callback holds an unretained pointer to self; runloop source must not outlive us.
        pendingTrustCheck?.cancel()
        recoveryWindow?.cancel()
        ghostTapProbeTask?.cancel()
        tap?.remove()
        let nc = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { nc.removeObserver(observer) }
    }

    // MARK: - Lifecycle

    private var shouldMonitor: Bool {
        !isSleeping && !isSessionInactive && settingsManager.appSettings.mediaKeyControlEnabled
    }

    /// Reconcile against one fresh permission check, including after wake/login.
    func reconcile() {
        guard shouldMonitor else {
            stop()
            return
        }
        guard accessibility.checkTrust() else {
            waitForTrust()
            return
        }
        pendingTrustCheck?.cancel()
        pendingTrustCheck = nil
        installIfNeeded()
    }

    /// A session transition can precede the final Accessibility decision.
    /// Check silently for a bounded time in case no change notification arrives.
    private func waitForTrust() {
        guard pendingTrustCheck == nil else { return }
        stop()
        logger.notice("Media keys waiting for Accessibility access")
        pendingTrustCheck = Task { @MainActor [weak self, trustCheckDelays] in
            for delay in trustCheckDelays {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                guard self.shouldMonitor else {
                    self.stop()
                    return
                }
                if self.accessibility.checkTrust() {
                    self.pendingTrustCheck = nil
                    self.installIfNeeded()
                    return
                }
            }
            self?.pendingTrustCheck = nil
            self?.logger.notice("Accessibility still unavailable. Waiting for an access change or session event")
        }
    }

    private func installIfNeeded() {
        guard tap == nil else { return }

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let newTap = installTap(userInfo) else {
            logger.error("CGEvent.tapCreate returned nil — media keys will not be intercepted")
            mediaKeyStatus.isOffline = true
            return
        }

        tapGeneration &+= 1
        self.tap = newTap
        mediaKeyStatus.receivedCommands = 0
        newTap.setEnabled(true)
        self.mediaKeyStatus.isOffline = false
        logger.info("Media key tap installed")
        armGhostTapProbe()
    }

    /// Explicitly replace a failed tap, including an installed but disabled one.
    func retry() {
        stop()
        reconcile()
    }

    // MARK: - Workspace lifecycle (sleep/wake, session)

    /// Re-enable on wake/session-activate; disable on sleep/deactivate.
    private func subscribeToWorkspaceLifecycle() {
        let nc = NSWorkspace.shared.notificationCenter
        func add(_ name: Notification.Name, _ handler: @escaping @MainActor () -> Void) {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { handler() }
            }
            workspaceObservers.append(token)
        }
        add(NSWorkspace.didWakeNotification) { [weak self] in
            self?.isSleeping = false
            self?.reconcile()
        }
        add(NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] in
            self?.isSessionInactive = false
            self?.reconcile()
        }
        add(NSWorkspace.willSleepNotification) { [weak self] in
            self?.isSleeping = true
            self?.stop()
        }
        add(NSWorkspace.sessionDidResignActiveNotification) { [weak self] in
            self?.isSessionInactive = true
            self?.stop()
        }
    }

    // MARK: - Ghost-tap probe

    /// Check that a newly installed or re-enabled tap stays enabled.
    private func armGhostTapProbe() {
        cancelGhostTapProbe()
        ghostTapProbeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self, let tap = self.tap else { return }
            self.ghostTapProbeTask = nil
            if !tap.isEnabled() {
                self.logger.warning("Media key tap is still disabled after activation")
                self.handleTapDisabled()
            }
        }
    }

    private func cancelGhostTapProbe() {
        ghostTapProbeTask?.cancel()
        ghostTapProbeTask = nil
    }

    /// Tears down the tap + runloop source. Must be called before dealloc.
    func stop() {
        pendingTrustCheck?.cancel()
        pendingTrustCheck = nil
        recoveryWindow?.cancel()
        recoveryWindow = nil
        recoveryAttempt = .none
        removeTap()
        mediaKeyStatus.isOffline = false
    }

    private func removeTap() {
        cancelGhostTapProbe()
        guard let tap else { return }
        self.tap = nil
        tapGeneration &+= 1
        tap.remove()
        logger.info("Media key tap removed")
    }

    // MARK: - Event handling

    /// Applies a decoded media key to the selected master or device volume control.
    func handle(_ event: MediaKeyEvent, shiftHeld: Bool = false, optionHeld: Bool = false) {
        if settingsManager.appSettings.masterVolumeEnabled {
            if case .muteToggle = event {
                audioEngine.toggleMasterMute()
                if !popupVisibility.isVisible {
                    hudController.show(
                        sliderFraction: VolumeMapping.gainToSlider(audioEngine.masterVolume),
                        mute: audioEngine.isMasterMuted,
                        deviceName: "Master Volume"
                    )
                }
                iconCoordinator?.flashDevice()
                return
            }
            handleCore(
                event: event,
                deviceID: .unknown,
                tier: .software,
                deviceName: "Master Volume",
                currentVolume: audioEngine.masterVolume,
                currentMute: audioEngine.isMasterMuted,
                setVolume: { _, gain in self.audioEngine.setMasterVolume(gain) },
                // The master level setter commits gain and mute together for volume steps.
                setMute: { _, _ in },
                playFeedback: { gain in
                    self.feedbackPlayer?.requestFeedback(
                        gain: gain, shiftHeld: shiftHeld, optionHeld: optionHeld
                    )
                }
            )
            return
        }

        let volumeMonitor = audioEngine.deviceVolumeMonitor
        let deviceID = volumeMonitor.defaultDeviceID
        guard deviceID.isValid else {
            logger.debug("Ignoring media key: no valid default output device")
            return
        }
        let tier = volumeMonitor.outputVolumeBackend(for: deviceID)
        let deviceName = audioEngine.deviceMonitor.outputDevices.first { $0.id == deviceID }?.name ?? ""
        handleCore(
            event: event,
            deviceID: deviceID,
            tier: tier,
            deviceName: deviceName,
            currentVolume: volumeMonitor.volumes[deviceID] ?? 0,
            currentMute: volumeMonitor.muteStates[deviceID] ?? false,
            setVolume: { id, vol in volumeMonitor.setVolume(for: id, to: vol) },
            setMute:   { id, mute in volumeMonitor.setMute(for: id, to: mute) },
            playFeedback: { gain in
                self.feedbackPlayer?.requestFeedback(
                    gain: gain,
                    shiftHeld: shiftHeld,
                    optionHeld: optionHeld
                )
            }
        )
    }

    /// The interactive HUD must write to the same control as the media keys.
    func writeHUDVolume(_ sliderFraction: Double) {
        if settingsManager.appSettings.masterVolumeEnabled {
            audioEngine.setMasterVolume(VolumeMapping.sliderToGain(sliderFraction))
            feedbackPlayer?.requestFeedback(
                gain: VolumeFeedback.gain(tier: .software, sliderFraction: sliderFraction)
            )
            return
        }

        let volumeMonitor = audioEngine.deviceVolumeMonitor
        let deviceID = volumeMonitor.defaultDeviceID
        guard deviceID.isValid else { return }
        let tier = volumeMonitor.outputVolumeBackend(for: deviceID)
        let currentMute = volumeMonitor.muteStates[deviceID] ?? false
        let willBeSilent = sliderFraction <= 0.001
        if currentMute != willBeSilent {
            volumeMonitor.setMute(for: deviceID, to: willBeSilent)
        }
        let gain = VolumeMapping.systemGain(forSliderFraction: sliderFraction, tier: tier)
        volumeMonitor.setVolume(for: deviceID, to: gain)
        feedbackPlayer?.requestFeedback(
            gain: VolumeFeedback.gain(tier: tier, sliderFraction: sliderFraction)
        )
    }

    /// `.ddc` tier coalesces repeats to an 80 ms floor; hardware/software pass them through.
    /// Mute repeats are dropped upstream. Stepping operates on slider-position; HUD receives
    /// the slider fraction so it always matches the popup device row.
    func handleCore(
        event: MediaKeyEvent,
        deviceID: AudioDeviceID,
        tier: VolumeControlTier,
        deviceName: String,
        currentVolume: Float,
        currentMute: Bool,
        setVolume: (AudioDeviceID, Float) -> Void,
        setMute: (AudioDeviceID, Bool) -> Void,
        playFeedback: (Float) -> Void = { _ in }
    ) {
        let shouldShowHUD = !popupVisibility.isVisible
        let sliderDelta = settingsManager.appSettings.volumeHotkeyStep.sliderDelta
        let currentSlider = VolumeMapping.sliderFraction(forSystemGain: currentVolume, tier: tier)

        switch event {
        case .volumeUp(let isRepeat):
            if isRepeat && tier == .ddc && isDDCRepeatCoalesced() {
                logger.debug("DDC repeat coalesced")
                return
            }
            let nextSlider = min(1.0, currentSlider + sliderDelta)
            let newVolume = VolumeMapping.systemGain(forSliderFraction: nextSlider, tier: tier)
            // Volume-up from muted unmutes (system HUD parity).
            if currentMute {
                setMute(deviceID, false)
            }
            setVolume(deviceID, newVolume)
            playFeedback(VolumeFeedback.gain(tier: tier, sliderFraction: nextSlider))
            if shouldShowHUD {
                hudController.show(sliderFraction: nextSlider, mute: false, deviceName: deviceName)
            }
            iconCoordinator?.flashDevice()

        case .volumeDown(let isRepeat):
            if isRepeat && tier == .ddc && isDDCRepeatCoalesced() {
                logger.debug("DDC repeat coalesced")
                return
            }
            let nextSlider = max(0, currentSlider - sliderDelta)
            let newVolume = VolumeMapping.systemGain(forSliderFraction: nextSlider, tier: tier)
            let willBeSilent = nextSlider <= 0.001
            // muted+audible → unmute; unmuted+silent → auto-mute (system HUD parity).
            if currentMute && !willBeSilent {
                setMute(deviceID, false)
            } else if !currentMute && willBeSilent {
                setMute(deviceID, true)
            }
            setVolume(deviceID, newVolume)
            playFeedback(VolumeFeedback.gain(tier: tier, sliderFraction: nextSlider))
            if shouldShowHUD {
                hudController.show(sliderFraction: nextSlider, mute: willBeSilent, deviceName: deviceName)
            }
            iconCoordinator?.flashDevice()

        case .muteToggle:
            let newMute = !currentMute
            setMute(deviceID, newMute)
            if shouldShowHUD {
                hudController.show(sliderFraction: currentSlider, mute: newMute, deviceName: deviceName)
            }
            iconCoordinator?.flashDevice()
        }
    }

    /// `true` if this repeat falls inside the 80 ms floor and should be dropped.
    private func isDDCRepeatCoalesced() -> Bool {
        let now = DispatchTime.now()
        if let last = lastDDCRepeatTime {
            let deltaNs = now.uptimeNanoseconds &- last.uptimeNanoseconds
            if deltaNs < 80 * 1_000_000 { return true }
        }
        lastDDCRepeatTime = now
        return false
    }

    // MARK: - Tap-disabled watchdog

    /// Try the existing tap once, then replace it once if it fails again soon.
    func handleTapDisabled() {
        guard let tap, shouldMonitor else { return }
        guard accessibility.checkTrust() else {
            waitForTrust()
            return
        }

        switch recoveryAttempt {
        case .none:
            recoveryAttempt = .reenabled
            logger.info("Media key tap disabled — re-enabling")
            tap.setEnabled(true)
            armGhostTapProbe()
        case .reenabled:
            recoveryAttempt = .reinstalled
            logger.warning("Media key tap disabled again — installing a fresh tap")
            removeTap()
            installIfNeeded()
        case .reinstalled:
            logger.error("Replacement media key tap disabled — manual retry required")
            stop()
            mediaKeyStatus.isOffline = true
            return
        }

        recoveryWindow?.cancel()
        recoveryWindow = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.recoveryAttempt = .none
            self?.recoveryWindow = nil
        }
    }

    // MARK: - Callback bridge

    fileprivate func scheduleTapRecovery() {
        let generation = tapGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.tapGeneration == generation else { return }
            self.handleTapDisabled()
        }
    }

    /// Returns `true` if the caller should swallow the event.
    func processSystemDefined(_ cgEvent: CGEvent) -> Bool {
        // Pass through if disabled mid-race; never silently eat another app's media keys.
        guard settingsManager.appSettings.mediaKeyControlEnabled else { return false }
        guard let nsEvent = NSEvent(cgEvent: cgEvent) else { return false }
        // Subtype 8 is the media-key channel; aux-button / brightness are pass-through.
        guard nsEvent.subtype.rawValue == 8 else { return false }
        let data1 = nsEvent.data1
        guard IOKitMediaKeyDecoder.isVolumeKey(data1: data1) else { return false }
        if let mediaEvent = decoder.decode(data1: data1) {
            let generation = tapGeneration
            let shiftHeld = cgEvent.flags.contains(.maskShift)
            let optionHeld = cgEvent.flags.contains(.maskAlternate)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.tapGeneration == generation, self.shouldMonitor else { return }
                self.mediaKeyStatus.receivedCommands &+= 1
                self.hudController.swallowObserved()
                self.handle(mediaEvent, shiftHeld: shiftHeld, optionHeld: optionHeld)
            }
        }
        return true
    }
}

@MainActor
struct MediaKeyEventTap {
    let isEnabled: () -> Bool
    let setEnabled: (Bool) -> Void
    let remove: () -> Void

    static func install(userInfo: UnsafeMutableRawPointer) -> Self? {
        // NX_SYSDEFINED = 14 (from <IOLLEvent.h>); CGEventType has no Swift case.
        guard let port = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << 14),
            callback: mediaKeyTapCallback,
            userInfo: userInfo
        ) else { return nil }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return Self(
            isEnabled: { CGEvent.tapIsEnabled(tap: port) },
            setEnabled: { CGEvent.tapEnable(tap: port, enable: $0) },
            remove: {
                CGEvent.tapEnable(tap: port, enable: false)
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                CFMachPortInvalidate(port)
            }
        )
    }
}

// MARK: - CGEventTap C callback

// The callback decides whether to consume the event on the tap's main run loop.
// Volume and HUD work is queued after the callback returns.
private let mediaKeyTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo = userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let monitor = Unmanaged<MediaKeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated {
            monitor.scheduleTapRecovery()
        }
        return nil
    }

    // NX_SYSDEFINED = 14; no Swift case in CGEventType.
    guard type.rawValue == 14 else {
        return Unmanaged.passUnretained(event)
    }

    // CGEvent is a CF type without Swift's Sendable conformance, so wrap it for
    // the synchronous hop into MainActor — assumeIsolated runs inline on the
    // current (main) thread, no real cross-actor send happens.
    struct EventBox: @unchecked Sendable { let event: CGEvent }
    let box = EventBox(event: event)
    let shouldSwallow = MainActor.assumeIsolated {
        monitor.processSystemDefined(box.event)
    }
    return shouldSwallow ? nil : Unmanaged.passUnretained(event)
}
