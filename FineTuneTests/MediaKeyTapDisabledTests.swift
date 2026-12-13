import Testing
import Foundation
@testable import FineTune

@Suite("MediaKeyMonitor — tap recovery")
@MainActor
struct MediaKeyTapDisabledTests {
    @MainActor
    private final class Tap {
        var enabled = false
        var enableCount = 0
        var removed = false

        var handle: MediaKeyEventTap {
            MediaKeyEventTap(
                isEnabled: { self.enabled },
                setEnabled: {
                    self.enabled = $0
                    if $0 { self.enableCount += 1 }
                },
                remove: {
                    self.enabled = false
                    self.removed = true
                }
            )
        }
    }

    @MainActor
    private final class TapFactory {
        var installed: [Tap] = []
        var canInstall = true

        func install() -> MediaKeyEventTap? {
            guard canInstall else { return nil }
            let tap = Tap()
            installed.append(tap)
            return tap.handle
        }
    }

    private func makeMonitor(
        initiallyTrusted: Bool = true
    ) -> (MediaKeyMonitor, MediaKeyStatus, MockAccessibilityTrustProviding, TapFactory) {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsManager(directory: tempDir)
        var appSettings = settings.appSettings
        appSettings.mediaKeyControlEnabled = true
        settings.updateAppSettings(appSettings)

        let deviceMonitor = MockAudioDeviceMonitor()
        let engine = AudioEngine(
            permission: AudioRecordingPermission(),
            settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(),
            deviceProvider: deviceMonitor,
            deviceVolumeMonitor: MockDeviceVolumeProviding(deviceMonitor: deviceMonitor),
            startMonitorsAutomatically: false
        )

        let status = MediaKeyStatus()
        let popup = PopupVisibilityService()
        let hud = HUDWindowController(settingsManager: settings, mediaKeyStatus: status, popupVisibility: popup)
        let accessibility = MockAccessibilityTrustProviding(isTrusted: initiallyTrusted)
        let factory = TapFactory()
        let monitor = MediaKeyMonitor(
            decoder: StubMediaKeyDecoder(),
            audioEngine: engine,
            settingsManager: settings,
            accessibility: accessibility,
            hudController: hud,
            popupVisibility: popup,
            mediaKeyStatus: status,
            trustCheckDelays: [.zero, .zero, .zero],
            installTap: { _ in factory.install() }
        )
        monitor.reconcile()
        return (monitor, status, accessibility, factory)
    }

    @Test("The first disable re-enables the installed tap")
    func firstDisableReenablesTap() throws {
        let (monitor, status, _, factory) = makeMonitor()
        let original = try #require(factory.installed.first)
        original.enabled = false
        monitor.handleTapDisabled()

        #expect(!status.isOffline)
        #expect(factory.installed.count == 1)
        #expect(original.enableCount == 2)
        #expect(original.enabled)
    }

    @Test("A second disable replaces the tap instead of leaving media keys offline")
    func secondDisableReplacesTap() throws {
        let (monitor, status, _, factory) = makeMonitor()
        let original = try #require(factory.installed.first)
        monitor.handleTapDisabled()
        monitor.handleTapDisabled()

        #expect(!status.isOffline)
        #expect(original.removed)
        #expect(factory.installed.count == 2)
        #expect(factory.installed.last?.enabled == true)
    }

    @Test("A third disable stops automatic recovery and Retry installs a fresh tap")
    func repeatedDisableStopsUntilRetry() {
        let (monitor, status, _, factory) = makeMonitor()
        monitor.handleTapDisabled()
        monitor.handleTapDisabled()
        monitor.handleTapDisabled()
        #expect(status.isOffline)
        #expect(factory.installed.count == 2)
        #expect(factory.installed.allSatisfy { $0.removed })

        monitor.retry()
        #expect(!status.isOffline)
        #expect(factory.installed.count == 3)
        #expect(factory.installed.last?.enabled == true)
        monitor.handleTapDisabled()
        #expect(factory.installed.count == 3)
        #expect(factory.installed.last?.enableCount == 2)
    }

    @Test("If replacement fails, Retry tries a fresh installation when available")
    func failedReplacementCanBeRetried() {
        let (monitor, status, _, factory) = makeMonitor()
        factory.canInstall = false
        monitor.handleTapDisabled()
        monitor.handleTapDisabled()
        #expect(status.isOffline)
        #expect(factory.installed.first?.removed == true)

        factory.canInstall = true
        monitor.retry()
        #expect(!status.isOffline)
        #expect(factory.installed.count == 2)
    }

    @Test("Retry replaces an installed listener even when it is disabled")
    func retryReplacesDisabledTap() throws {
        let (monitor, status, _, factory) = makeMonitor()
        let original = try #require(factory.installed.first)
        status.receivedCommands = 7
        original.enabled = false
        status.isOffline = true
        monitor.retry()

        #expect(status.receivedCommands == 0)
        #expect(original.removed)
        #expect(factory.installed.count == 2)
        #expect(factory.installed.last?.enabled == true)
        #expect(!status.isOffline)
    }

    @Test("Revoked Accessibility stops recovery and refreshes permission status")
    func revocationStopsRecovery() {
        let (monitor, status, accessibility, factory) = makeMonitor()
        accessibility.isTrustedValue = false
        monitor.handleTapDisabled()
        monitor.retry()

        #expect(!status.isOffline)
        #expect(accessibility.checkCount == 3) // Initial install, disable, explicit retry
        #expect(factory.installed.count == 1)
        #expect(factory.installed.first?.removed == true)
    }

    @Test("A delayed login grant installs one tap without a notification or a settings visit")
    func lateTrustAtLaunch() async throws {
        let (monitor, status, accessibility, factory) = makeMonitor(initiallyTrusted: false)
        #expect(factory.installed.isEmpty)
        let pending = try #require(monitor.pendingTrustCheck)
        accessibility.isTrustedValue = true
        await pending.value
        #expect(factory.installed.count == 1)
        #expect(factory.installed.first?.enabled == true)
        #expect(monitor.pendingTrustCheck == nil)
        #expect(!status.isOffline)
    }

    @Test("A persistent denial exhausts the bounded checks without installing a tap")
    func permanentDenial() async throws {
        let (monitor, status, accessibility, factory) = makeMonitor(initiallyTrusted: false)
        let pending = try #require(monitor.pendingTrustCheck)
        await pending.value
        #expect(accessibility.checkCount == 4)
        #expect(monitor.pendingTrustCheck == nil)
        #expect(factory.installed.isEmpty)
        #expect(!status.isOffline)
        accessibility.isTrustedValue = true
        monitor.reconcile()
        #expect(factory.installed.count == 1)
    }

    @Test("A late grant cannot resurrect a stopped listener")
    func stopCancelsPendingCheck() async throws {
        let (monitor, _, accessibility, factory) = makeMonitor(initiallyTrusted: false)
        let pending = try #require(monitor.pendingTrustCheck)
        monitor.stop()
        accessibility.isTrustedValue = true
        await pending.value
        #expect(monitor.pendingTrustCheck == nil)
        #expect(factory.installed.isEmpty)
    }

    @Test("A notification during recovery cancels pending checks and does not duplicate the tap")
    func notificationDuringRecovery() async throws {
        let (monitor, _, accessibility, factory) = makeMonitor()
        accessibility.isTrustedValue = false
        monitor.handleTapDisabled()
        #expect(factory.installed.first?.removed == true)
        let pending = try #require(monitor.pendingTrustCheck)
        accessibility.isTrustedValue = true
        monitor.reconcile()
        await pending.value
        #expect(pending.isCancelled)
        #expect(factory.installed.count == 2)
        #expect(factory.installed.last?.enabled == true)
    }

    @Test("Silent checks update Settings without recursively notifying the monitor")
    func trustCache() {
        var allowed = true
        let service = AccessibilityPermissionService(readTrust: { allowed })
        var changes: [Bool] = []
        service.onTrustChanged = { changes.append($0) }
        allowed = false
        #expect(!service.checkTrust())
        #expect(!service.isTrustedCached)
        #expect(changes.isEmpty)
        allowed = true
        service.refresh()
        service.refresh()
        #expect(service.isTrustedCached)
        #expect(changes == [true])
    }
}
