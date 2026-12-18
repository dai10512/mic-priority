import CoreAudio
import Foundation

struct AudioInput: Codable, Equatable {
    let uid: String
    let name: String
}

struct ConnectedInput {
    let device: AudioInput
    let id: AudioDeviceID
}

enum AudioInputs {
    static func systemProperty(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let monitoredSelectors = [
        kAudioHardwarePropertyDevices,
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioHardwarePropertyServiceRestarted
    ]

    static func available() -> [ConnectedInput] {
        var address = systemProperty(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }

        let stride = MemoryLayout<AudioDeviceID>.stride
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / stride)
        let status = ids.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, buffer.baseAddress!)
        }
        guard status == noErr else { return [] }
        return ids.prefix(Int(size) / stride).compactMap { id in
            guard readUInt32(kAudioDevicePropertyDeviceIsAlive, from: id) == 1,
                  let transport = readUInt32(kAudioDevicePropertyTransportType, from: id),
                  transport != kAudioDeviceTransportTypeVirtual,
                  transport != kAudioDeviceTransportTypeAggregate,
                  readUInt32(kAudioObjectPropertyClass, from: id) != kAudioAggregateDeviceClassID
            else { return nil }

            var streams = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamSize) == noErr,
                  streamSize > 0,
                  let uid = readString(kAudioDevicePropertyDeviceUID, from: id),
                  let name = readString(kAudioObjectPropertyName, from: id) else { return nil }
            return ConnectedInput(device: AudioInput(uid: uid, name: name), id: id)
        }.sorted { $0.device.name.localizedStandardCompare($1.device.name) == .orderedAscending }
    }

    private static func readUInt32(_ selector: AudioObjectPropertySelector, from id: AudioDeviceID) -> UInt32? {
        var address = systemProperty(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func readString(_ selector: AudioObjectPropertySelector, from id: AudioDeviceID) -> String? {
        var address = systemProperty(selector)
        var value: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return nil }
        return value as String
    }

    static func current() -> AudioDeviceID? {
        var address = systemProperty(kAudioHardwarePropertyDefaultInputDevice)
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(system, &address, 0, nil, &size, &id)
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    /// どこかのアプリがこのマイクから入力を取っているか（マイクを開かずに分かる）
    static func isInUse(_ id: AudioDeviceID) -> Bool {
        readUInt32(kAudioDevicePropertyDeviceIsRunningSomewhere, from: id).map { $0 != 0 } ?? false
    }

    /// このアプリ以外に、マイクから入力を取っているプロセスがあるか。
    /// 自分の入力メーターを除いて判定するため、プロセスごとの状態を見る（macOS 14.2 以降）。
    /// 判定できない環境では nil。
    /// 「Hey Siri」の待ち受けなど、常にマイクを開いている macOS の音声認識は数えない
    /// （数えると入力メーターがずっと動き続ける）。
    static let alwaysListening: Set<String> = ["corespeechd"]

    static func othersUsingInput() -> Bool? {
        guard #available(macOS 14.2, *) else { return nil }
        var address = systemProperty(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return nil }
        let me = getpid()
        for process in processes {
            var pidAddress = systemProperty(kAudioProcessPropertyPID)
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(process, &pidAddress, 0, nil, &pidSize, &pid) == noErr,
                  pid != me, !alwaysListening.contains(processName(pid)) else { continue }
            if readUInt32(kAudioProcessPropertyIsRunningInput, from: process) ?? 0 != 0 {
                return true
            }
        }
        return false
    }

    private static func processName(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        return String(cString: buffer)
    }

    static func select(_ input: ConnectedInput) -> OSStatus {
        var address = systemProperty(kAudioHardwarePropertyDefaultInputDevice)
        var id = input.id
        return AudioObjectSetPropertyData(system, &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id)
    }

    // MARK: 入力音量（感度）

    static func volumeAddress(_ element: UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeInput,
            mElement: element
        )
    }

    /// 入力音量を持つ要素。メイン要素があればそれだけ、なければ左右チャンネル。
    static func volumeElements(of id: AudioDeviceID) -> [UInt32] {
        let candidates: [UInt32] = [kAudioObjectPropertyElementMain, 1, 2]
        let found = candidates.filter { element in
            var address = volumeAddress(element)
            return AudioObjectHasProperty(id, &address)
        }
        return found.contains(kAudioObjectPropertyElementMain) ? [kAudioObjectPropertyElementMain] : found
    }

    static func readVolume(_ element: UInt32, of id: AudioDeviceID) -> Float? {
        var address = volumeAddress(element)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    static func volume(of id: AudioDeviceID) -> Float? {
        volumeElements(of: id).first.flatMap { readVolume($0, of: id) }
    }

    /// 全要素（左右など）の現在値
    static func volumes(of id: AudioDeviceID) -> [Float] {
        volumeElements(of: id).compactMap { readVolume($0, of: id) }
    }

    /// 感度を持ち、そのすべての要素をmacOSから書き換えられるか
    static func isVolumeSettable(_ id: AudioDeviceID) -> Bool {
        let elements = volumeElements(of: id)
        return !elements.isEmpty && elements.allSatisfy { element in
            var address = volumeAddress(element)
            var settable: DarwinBoolean = false
            return AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
        }
    }

    /// すべての要素に書き込めたときだけ true
    @discardableResult
    static func setVolume(_ volume: Float, of id: AudioDeviceID) -> Bool {
        let elements = volumeElements(of: id)
        guard !elements.isEmpty else { return false }
        let originals = elements.map { readVolume($0, of: id) }
        for (index, element) in elements.enumerated() {
            if !write(volume, element: element, of: id) {
                // 途中で失敗したら、書き込み済みの要素を元に戻す
                for (done, original) in zip(elements[..<index], originals) {
                    if let original { _ = write(original, element: done, of: id) }
                }
                return false
            }
        }
        return true
    }

    private static func write(_ volume: Float, element: UInt32, of id: AudioDeviceID) -> Bool {
        var address = volumeAddress(element)
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(id, &address, &settable) == noErr, settable.boolValue else { return false }
        var value = Float32(volume)
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }

    /// 既定の入力に設定できるか。読み取れない場合は設定できるものとして扱う。
    static func canBeDefaultInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceCanBeDefaultDevice, mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return true }
        return value != 0
    }
}
