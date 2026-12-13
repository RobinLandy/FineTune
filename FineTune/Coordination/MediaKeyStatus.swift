// FineTune/Audio/Keys/MediaKeyStatus.swift
import Foundation

/// Transient status for the media-key feature.
/// - `isOffline`: installation failed or automatic recovery was exhausted.
/// - `suppressionDegraded`: native HUD fired within 500ms of our swallow.
@Observable
@MainActor
final class MediaKeyStatus {
    var isOffline: Bool = false
    var suppressionDegraded: Bool = false
    /// Counts decoded volume commands, including repeats, for this listener only.
    /// No event data or history is kept or written to disk.
    var receivedCommands = 0
}
