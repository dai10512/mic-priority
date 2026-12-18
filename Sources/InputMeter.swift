import AppKit
import AVFoundation
import CoreAudio

@MainActor
final class InputMeter {
    private var engine: AVAudioEngine?
    private var generation = 0
    private var displayedLevel: Float = 0
    private(set) var deviceID: AudioDeviceID?
    private(set) var isRunning = false
    var onLevel: ((Float) -> Void)?
    /// サンプルレート変更などでエンジンが止まったときに呼ばれる（メーターは停止済み）
    var onInterrupted: (() -> Void)?
    private var configObserver: NSObjectProtocol?

    func start(deviceID: AudioDeviceID) -> Bool {
        if self.deviceID == deviceID, engine?.isRunning == true { return true }
        stop()

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32 else { return false }

        let generation = self.generation
        input.installTap(onBus: 0, bufferSize: 1024, format: nil, block: Self.measure { [weak self] level in
            MainActor.assumeIsolated {
                self?.receive(level, generation: generation)
            }
        })
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            return false
        }
        self.engine = engine
        self.deviceID = deviceID
        isRunning = true
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self, weak engine] _ in
            // 通知の処理中にエンジンを破棄するとデッドロックし得るため、次のループで止める
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let engine, self.engine === engine else { return }
                    self.stop()
                    self.onInterrupted?()
                }
            }
        }
        return true
    }

    func stop() {
        generation += 1
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        engine = nil
        deviceID = nil
        isRunning = false
        displayedLevel = 0
        onLevel?(0)
    }

    private func receive(_ level: Float, generation: Int) {
        guard generation == self.generation, isRunning else { return }
        displayedLevel = max(level, displayedLevel * 0.82)
        onLevel?(displayedLevel)
    }

    private nonisolated static func measure(_ publish: @escaping @Sendable (Float) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in
            guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            let stride = buffer.stride
            var loudest: Float = 0
            for channel in 0..<Int(buffer.format.channelCount) {
                let samples = channels[channel]
                var sum: Float = 0
                for frame in 0..<Int(buffer.frameLength) {
                    let sample = samples[frame * stride]
                    sum += sample * sample
                }
                loudest = max(loudest, sqrt(sum / Float(buffer.frameLength)))
            }
            let decibels = 20 * log10(max(loudest, 0.000_001))
            let level = min(1, max(0, (decibels + 55) / 55))
            RunLoop.main.perform(inModes: [.common, .eventTracking]) { publish(level) }
        }
    }
}

@MainActor
enum MeterIcon {
    /// 使用中：塗りつぶしのマイクと、入力レベルのバー（0〜4本）
    static let images: [NSImage] = (0...4).map { draw(mic: "mic.fill", activeBars: $0, dimAlpha: 0.24) }
    /// 使っていないとき：同じ幅で、マイクの輪郭とごく薄いバー（幅を変えずにメニューバーを揺らさない）
    static let idle = draw(mic: "mic", activeBars: 0, dimAlpha: 0.1)

    private static func draw(mic symbol: String, activeBars: Int, dimAlpha: CGFloat) -> NSImage {
        let size = NSSize(width: 31, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let mic = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            mic?.draw(in: NSRect(x: 0, y: 1, width: 13, height: 16))
            for index in 0..<4 {
                NSColor.black.withAlphaComponent(index < activeBars ? 1 : dimAlpha).setFill()
                NSBezierPath(
                    roundedRect: NSRect(x: 15 + index * 4, y: 3, width: 3, height: 4 + index * 3),
                    xRadius: 1, yRadius: 1
                ).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
