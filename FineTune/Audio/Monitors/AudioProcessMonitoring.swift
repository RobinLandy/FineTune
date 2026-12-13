@MainActor
protocol AudioProcessMonitoring: AnyObject {
    var activeApps: [AudioApp] { get }
    var registeredAudioApps: [AudioApp] { get }
    var onAppsChanged: (([AudioApp]) -> Void)? { get set }

    func start()
    func stop()
}

extension AudioProcessMonitoring {
    var registeredAudioApps: [AudioApp] { activeApps }
}
