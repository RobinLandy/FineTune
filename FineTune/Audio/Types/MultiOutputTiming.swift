import AudioToolbox
import Foundation

/// Timing configuration for a Core Audio Multi-Output Device.
struct MultiOutputTiming {
    struct Member: Identifiable {
        let id: String
        let name: String
        let delayFrames: Double
    }

    let members: [Member]
    let mainUID: String?
    let clockUID: String?
    private let composition: [String: Any]
    private let subDevices: [[String: Any]]

    init?(composition: [String: Any]) {
        guard (composition[kAudioAggregateDeviceIsStackedKey] as? NSNumber)?.boolValue == true,
              (composition[kAudioAggregateDeviceIsPrivateKey] as? NSNumber)?.boolValue != true,
              composition[kAudioAggregateDeviceTapListKey] == nil,
              let subDevices = composition[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]],
              subDevices.count > 1,
              subDevices.allSatisfy({ (($0["channels-in"] as? NSNumber)?.intValue ?? 0) == 0 })
        else { return nil }

        let members = subDevices.compactMap { device -> Member? in
            guard let uid = device[kAudioSubDeviceUIDKey] as? String else { return nil }
            let name = device[kAudioSubDeviceNameKey] as? String ?? uid
            let frames = (device[kAudioSubDeviceExtraOutputLatencyKey] as? NSNumber)?.doubleValue ?? 0
            guard frames.isFinite else { return nil }
            return Member(id: uid, name: name, delayFrames: frames)
        }
        guard members.count == subDevices.count, Set(members.map(\.id)).count == members.count else { return nil }
        self.members = members
        self.mainUID = composition[kAudioAggregateDeviceMainSubDeviceKey] as? String
        self.clockUID = composition[kAudioAggregateDeviceClockDeviceKey] as? String
        self.composition = composition
        self.subDevices = subDevices
    }

    func replacingDelays(_ framesByUID: [String: Double]) -> [String: Any]? {
        guard Set(framesByUID.keys).isSubset(of: Set(members.map(\.id))),
              framesByUID.values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        var updated = composition
        updated[kAudioAggregateDeviceSubDeviceListKey] = zip(members, subDevices).map { member, subDevice in
            guard let frames = framesByUID[member.id], frames != member.delayFrames else { return subDevice }
            var result = subDevice
            result[kAudioSubDeviceExtraOutputLatencyKey] = frames
            return result
        }
        return updated
    }

    func outputProperties(for uid: String) -> [String: Any] {
        guard let index = members.firstIndex(where: { $0.id == uid }) else { return [:] }
        let descriptor = subDevices[index]
        let keys = [
            kAudioSubDeviceExtraOutputLatencyKey,
            kAudioSubDeviceDriftCompensationKey,
            kAudioSubDeviceDriftCompensationQualityKey
        ]
        return descriptor.filter { keys.contains($0.key) }
    }
}
