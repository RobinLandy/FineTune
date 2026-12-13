// FineTune/Coordination/AccessibilityPermissionService.swift
import AppKit
import ApplicationServices
import os

@MainActor
protocol AccessibilityTrustProviding: AnyObject {
    /// Read current trust without prompting. Keep Settings in sync without
    /// recursively notifying the monitor that's already handling the change.
    func checkTrust() -> Bool
}

/// Tracks AX trust via `AXIsProcessTrusted()` plus the
/// `com.apple.accessibility.api` distributed notification (250ms debounce).
@Observable
@MainActor
final class AccessibilityPermissionService: AccessibilityTrustProviding {
    private(set) var isTrustedCached: Bool

    /// Invoked when an external refresh detects a change. Global path —
    /// `.onChange` in a view is insufficient because the popup may not be mounted.
    var onTrustChanged: ((Bool) -> Void)?

    private var trustObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    private var debounceTask: Task<Void, Never>?

    private let logger = Logger(subsystem: "com.finetuneapp.FineTune", category: "AccessibilityPermissionService")

    private let readTrust: () -> Bool

    init(readTrust: @escaping () -> Bool = { AXIsProcessTrusted() }) {
        self.readTrust = readTrust
        self.isTrustedCached = readTrust()
    }

    func checkTrust() -> Bool {
        let current = readTrust()
        if current != isTrustedCached {
            isTrustedCached = current
            logger.info("Accessibility trust changed: \(current ? "granted" : "unavailable", privacy: .public)")
        }
        return current
    }

    func refresh() {
        let previous = isTrustedCached
        let current = checkTrust()
        if current != previous { onTrustChanged?(current) }
    }

    /// Idempotent. Subscribes to `com.apple.accessibility.api`.
    func start() {
        guard trustObserver == nil else { return }
        trustObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleDebouncedRefresh()
            }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// Idempotent.
    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        if let observer = trustObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            trustObserver = nil
        }
        if let observer = activationObserver {
            NotificationCenter.default.removeObserver(observer)
            activationObserver = nil
        }
    }

    private func scheduleDebouncedRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.refresh()
            self.debounceTask = nil
        }
    }

    /// Prompts for AX access and registers the app in the Accessibility pane list
    /// as a side effect — the only supported pre-population path.
    @discardableResult
    func promptForTrust() -> Bool {
        // Literal value of kAXTrustedCheckOptionPrompt; the framework symbol is a
        // non-concurrency-safe global var in Swift 6 and the constant has been
        // "AXTrustedCheckOptionPrompt" since macOS 10.9.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Registers in the AX list and opens System Settings as a cross-version fallback.
    func requestAccess() {
        let trusted = promptForTrust()
        if trusted {
            refresh()
        } else {
            openSystemSettings()
        }
    }
}
