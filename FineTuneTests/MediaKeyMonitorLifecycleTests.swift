// FineTuneTests/MediaKeyMonitorLifecycleTests.swift
// Tests for MediaKeyMonitor lifecycle contract (R8):
//   - stop() removes the runloop source before tap/source refs are nilled.
//   - reconcile() when mediaKeyControlEnabled=false does not install tap.
//   - reconcile() when accessibility is not trusted does not install tap.

import Testing
import Foundation
import AudioToolbox
import CoreGraphics
@testable import FineTune

@Suite("MediaKeyMonitor — lifecycle (R8)")
@MainActor
struct MediaKeyMonitorLifecycleTests {

    private func makeMonitor(
        mediaKeyControlEnabled: Bool = true,
        accessibility: MockAccessibilityTrustProviding = MockAccessibilityTrustProviding(),
        installTap: @escaping @MainActor (UnsafeMutableRawPointer) -> MediaKeyEventTap? = { _ in nil }
    ) -> (MediaKeyMonitor, MediaKeyStatus, SettingsManager, HUDWindowController) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let settings = SettingsManager(directory: tempDir)
        var appSettings = settings.appSettings
        appSettings.mediaKeyControlEnabled = mediaKeyControlEnabled
        settings.updateAppSettings(appSettings)

        let deviceMonitor = MockAudioDeviceMonitor()
        let mockVolume = MockDeviceVolumeProviding(deviceMonitor: deviceMonitor)
        let engine = AudioEngine(
            permission: AudioRecordingPermission(),
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: deviceMonitor,
            deviceVolumeMonitor: mockVolume,
            startMonitorsAutomatically: false
        )

        let status = MediaKeyStatus()
        let popup = PopupVisibilityService()
        let hud = HUDWindowController(settingsManager: settings, mediaKeyStatus: status, popupVisibility: popup)
        hud.frameProvider = { NSRect(x: 0, y: 0, width: 1440, height: 900) }

        let monitor = MediaKeyMonitor(
            decoder: StubMediaKeyDecoder(),
            audioEngine: engine,
            settingsManager: settings,
            accessibility: accessibility,
            hudController: hud,
            popupVisibility: popup,
            mediaKeyStatus: status,
            trustCheckDelays: [.zero],
            installTap: installTap
        )
        return (monitor, status, settings, hud)
    }

    @Test("Stop removes an installed tap exactly once")
    func stopRemovesTapOnce() {
        var removeCount = 0
        let (monitor, _, _, _) = makeMonitor { _ in
            MediaKeyEventTap(isEnabled: { true }, setEnabled: { _ in }, remove: { removeCount += 1 })
        }
        monitor.reconcile()
        monitor.stop()
        monitor.stop()
        #expect(removeCount == 1)
    }

    @Test("reconcile() with mediaKeyControlEnabled=false does not set isOffline (no tap attempted)")
    func startDisabledDoesNotGoOffline() {
        let (monitor, status, _, _) = makeMonitor(mediaKeyControlEnabled: false)
        monitor.reconcile()
        // isOffline is only set by tapCreate failure, not by a guarded early return.
        #expect(status.isOffline == false)
    }

    @Test("stop() is idempotent — calling twice does not crash")
    func stopIdempotent() {
        let (monitor, _, _, _) = makeMonitor()
        monitor.stop()
        monitor.stop()
        // No assertion needed — test passes if no crash / precondition failure.
    }

    @Test("reconcile() is idempotent — calling twice does not install duplicate tap")
    func startIdempotent() {
        var installCount = 0
        let (monitor, _, _, _) = makeMonitor { _ in
            installCount += 1
            return MediaKeyEventTap(isEnabled: { true }, setEnabled: { _ in }, remove: {})
        }
        monitor.reconcile()
        monitor.reconcile()
        #expect(installCount == 1)
    }

    @Test("Turning off Media Keys Control blocks a pending install even before the UI reconciles")
    func disabledWhileWaiting() async throws {
        let trust = MockAccessibilityTrustProviding(isTrusted: false)
        var installs = 0
        let (monitor, _, settings, _) = makeMonitor(accessibility: trust) { _ in
            installs += 1
            return nil
        }
        monitor.reconcile()
        let pending = try #require(monitor.pendingTrustCheck)
        settings.appSettings.mediaKeyControlEnabled = false
        trust.isTrustedValue = true
        await pending.value
        #expect(installs == 0)
        #expect(monitor.pendingTrustCheck == nil)
    }

    // MARK: - Repeat-driven HUD count (AC #7)

    @Test("10 handle(.volumeUp(isRepeat: true)) calls produce showCallCount == 10")
    func tenRepeatsTenShowCalls() {
        let (monitor, _, _, hud) = makeMonitor()
        // Invoke handleCore directly so we don't depend on a wired-up AudioEngine
        // default device — this is equivalent to 10 `handle(.volumeUp(isRepeat: true))`
        // calls with popup hidden and no fullscreen app, on a hardware-tier device
        // (no DDC coalescing).
        var currentVolume: Float = 0.0
        for _ in 0..<10 {
            monitor.handleCore(
                event: .volumeUp(isRepeat: true),
                deviceID: AudioDeviceID(1),
                tier: .hardware,
                deviceName: "Test Device",
                currentVolume: currentVolume,
                currentMute: false,
                setVolume: { _, v in currentVolume = v },
                setMute: { _, _ in }
            )
        }
        #expect(hud.showCallCount == 10)
    }
}
