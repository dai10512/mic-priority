import AppKit
import AVFoundation
import CoreAudio

@MainActor
final class MicMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var priority: [AudioInput] = []
    private var automatic = false
    private var update: DispatchWorkItem?
    private var selectionError: String?
    private let meter = InputMeter()
    private let meterBar = NSProgressIndicator(frame: NSRect(x: 15, y: 5, width: 165, height: 12))
    private var meterEnabled = false
    private var requestingMeterPermission = false
    private var meterMessage: String?
    private var shownBars: Int?
    private var listeners: [AudioObjectPropertySelector] = []
    private var savedVolumes: [String: Float] = [:]
    private var volumeListeners: [AudioDeviceID: [UInt32]] = [:]
    private var volumeSettleUntil = Date.distantPast
    private var sliderDevice: ConnectedInput?

    private lazy var audioChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.scheduleRefresh()
    }

    private lazy var volumeChanged: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.recordVolumes()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let saved = defaults.dictionary(forKey: "inputVolumes") as? [String: Float] {
            savedVolumes = saved
        }
        automatic = defaults.bool(forKey: "automatic")
        if let saved = defaults.data(forKey: "priority"),
           let decoded = try? JSONDecoder().decode([AudioInput].self, from: saved) {
            priority = decoded
        }
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.setAccessibilityLabel("マイク切り替え")
        meterBar.style = .bar
        meterBar.isIndeterminate = false
        meterBar.minValue = 0
        meterBar.maxValue = 1
        meterBar.setAccessibilityLabel("マイクの入力レベル")
        meter.onLevel = { [weak self] level in self?.showLevel(level) }
        meterEnabled = defaults.bool(forKey: "meterEnabled")
        showLevel(0)
        for selector in AudioInputs.monitoredSelectors {
            var address = AudioInputs.systemProperty(selector)
            if AudioObjectAddPropertyListenerBlock(AudioInputs.system, &address, .main, audioChanged) == noErr {
                listeners.append(selector)
            }
        }
        refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        update?.cancel()
        meter.stop()
        for selector in listeners {
            var address = AudioInputs.systemProperty(selector)
            AudioObjectRemovePropertyListenerBlock(AudioInputs.system, &address, .main, audioChanged)
        }
        for (id, elements) in volumeListeners {
            for element in elements {
                var address = AudioInputs.volumeAddress(element)
                AudioObjectRemovePropertyListenerBlock(id, &address, .main, volumeChanged)
            }
        }
    }

    // MARK: 入力感度の記憶と復元

    /// 接続・切り替え直後はmacOSやイヤホン側が感度を初期化することがあるため、
    /// その間の変化はユーザー操作とみなさず保存しない。
    private static let volumeSettleInterval: TimeInterval = 3

    private func restoreVolumes(_ inputs: [ConnectedInput]) {
        for input in inputs {
            let uid = input.device.uid
            guard let saved = savedVolumes[uid] else { continue }
            if let now = AudioInputs.volume(of: input.id), abs(now - saved) > 0.01 {
                AudioInputs.setVolume(saved, of: input.id)
            }
        }
    }

    private func watchVolumes(_ inputs: [ConnectedInput]) {
        let ids = Set(inputs.map(\.id))
        for (id, elements) in volumeListeners where !ids.contains(id) {
            for element in elements {
                var address = AudioInputs.volumeAddress(element)
                AudioObjectRemovePropertyListenerBlock(id, &address, .main, volumeChanged)
            }
            volumeListeners[id] = nil
        }
        for input in inputs where volumeListeners[input.id] == nil {
            volumeListeners[input.id] = AudioInputs.volumeElements(of: input.id).filter { element in
                var address = AudioInputs.volumeAddress(element)
                return AudioObjectAddPropertyListenerBlock(input.id, &address, .main, volumeChanged) == noErr
            }
            // 初めて見るマイクは、現在の感度を基準として記憶する
            if savedVolumes[input.device.uid] == nil, let now = AudioInputs.volume(of: input.id) {
                savedVolumes[input.device.uid] = now
            }
        }
        defaults.set(savedVolumes, forKey: "inputVolumes")
    }

    private func recordVolumes() {
        guard Date() >= volumeSettleUntil else { return }
        var changed = false
        for input in AudioInputs.available() {
            if let now = AudioInputs.volume(of: input.id), savedVolumes[input.device.uid] != now {
                savedVolumes[input.device.uid] = now
                changed = true
            }
        }
        if changed { defaults.set(savedVolumes, forKey: "inputVolumes") }
    }

    private func scheduleRefresh() {
        volumeSettleUntil = Date().addingTimeInterval(Self.volumeSettleInterval)
        update?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        update = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(350), execute: work)
    }

    private func refresh() {
        let inputs = AudioInputs.available()
        let current = AudioInputs.current()
        if automatic, let preferred = preferredInput(in: inputs), preferred.id != current {
            select(preferred)
        } else if automatic {
            selectionError = nil
        }
        watchVolumes(inputs)
        restoreVolumes(inputs)
        // 遅れて初期化される場合に備えて、落ち着いた頃にもう一度復元する
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.volumeSettleInterval - 0.5) { [weak self] in
            guard let self else { return }
            self.restoreVolumes(AudioInputs.available())
        }
        updateTooltip()
        refreshMeter()
    }

    private func refreshMeter() {
        guard meterEnabled else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            meterEnabled = false
            defaults.set(false, forKey: "meterEnabled")
            meterMessage = "マイクへのアクセス許可が必要です"
            meter.stop()
            return
        }
        guard let current = AudioInputs.current() else {
            meter.stop()
            meterMessage = "入力メーターに使えるマイクがありません"
            return
        }
        meterMessage = meter.start(deviceID: current) ? nil : "入力メーターを開始できませんでした"
        updateMeterIcon()
    }

    private func showLevel(_ level: Float) {
        meterBar.doubleValue = Double(level)
        updateMeterIcon()
    }

    private func updateMeterIcon() {
        let bars = meterEnabled && meter.isRunning ? Int(ceil(meterBar.doubleValue * 4)) : nil
        if bars == shownBars, statusItem.button?.image != nil { return }
        shownBars = bars
        if let bars {
            statusItem.length = 39
            statusItem.button?.image = MeterIcon.images[bars]
        } else {
            statusItem.length = NSStatusItem.squareLength
            statusItem.button?.image = NSImage(systemSymbolName: "mic", accessibilityDescription: nil)
        }
    }

    @objc private func toggleMeter() {
        if meterEnabled {
            meterEnabled = false
            meterMessage = nil
            defaults.set(false, forKey: "meterEnabled")
            meter.stop()
            return
        }
        guard !requestingMeterPermission else { return }
        requestingMeterPermission = true
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] allowed in
            DispatchQueue.main.async {
                guard let self else { return }
                self.requestingMeterPermission = false
                self.meterEnabled = allowed
                self.defaults.set(allowed, forKey: "meterEnabled")
                self.meterMessage = allowed ? nil : "システム設定の「マイク」でアクセスを許可してください"
                self.refreshMeter()
            }
        }
    }

    private func preferredInput(in inputs: [ConnectedInput]) -> ConnectedInput? {
        for entry in priority {
            if let input = inputs.first(where: { $0.device.uid == entry.uid }) {
                return input
            }
        }
        return nil
    }

    private func select(_ input: ConnectedInput) {
        let result = AudioInputs.select(input)
        selectionError = result == noErr ? nil : "切り替えに失敗しました（\(result)）"
    }

    private func updateTooltip() {
        let current = AudioInputs.current()
        let name = AudioInputs.available().first { $0.id == current }?.device.name ?? (current == nil ? "入力なし" : "一覧の対象外")
        let mode = automatic ? "自動" : "手動"
        statusItem.button?.toolTip = "\(name)（\(mode)）"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let inputs = AudioInputs.available()
        let current = AudioInputs.current()
        let name = inputs.first { $0.id == current }?.device.name ?? (current == nil ? "入力なし" : "一覧の対象外")
        menu.addItem(NSMenuItem(title: "現在の入力  \(name)", action: nil, keyEquivalent: ""))
        if meter.isRunning {
            let meterItem = NSMenuItem(title: "入力レベル", action: nil, keyEquivalent: "")
            let view = NSView(frame: NSRect(x: 0, y: 0, width: 195, height: 22))
            meterBar.removeFromSuperview()
            view.addSubview(meterBar)
            meterItem.view = view
            menu.addItem(meterItem)
        }
        if let meterMessage {
            menu.addItem(NSMenuItem(title: meterMessage, action: nil, keyEquivalent: ""))
        }
        if let device = inputs.first(where: { $0.id == current }),
           let volume = AudioInputs.volume(of: device.id) {
            sliderDevice = device
            let slider = NSSlider(value: Double(volume), minValue: 0, maxValue: 1,
                                  target: self, action: #selector(volumeSliderChanged(_:)))
            slider.isContinuous = true
            slider.frame = NSRect(x: 15, y: 2, width: 165, height: 18)
            slider.setAccessibilityLabel("入力感度")
            let view = NSView(frame: NSRect(x: 0, y: 0, width: 195, height: 22))
            view.addSubview(slider)
            let sliderItem = NSMenuItem(title: "入力感度", action: nil, keyEquivalent: "")
            sliderItem.view = view
            menu.addItem(NSMenuItem(title: "入力感度（変更は自動で保存）", action: nil, keyEquivalent: ""))
            menu.addItem(sliderItem)
        }
        let meterToggle = item("入力レベルを表示", #selector(toggleMeter))
        meterToggle.state = meterEnabled ? .on : .off
        menu.addItem(meterToggle)
        if let selectionError {
            menu.addItem(NSMenuItem(title: selectionError, action: nil, keyEquivalent: ""))
        }
        if listeners.count < AudioInputs.monitoredSelectors.count {
            menu.addItem(NSMenuItem(title: "一部のオーディオ変更を監視できません", action: nil, keyEquivalent: ""))
        }
        let automation = priority.isEmpty
            ? NSMenuItem(title: "優先順位で自動切り替え", action: nil, keyEquivalent: "")
            : item("優先順位で自動切り替え", #selector(toggleAutomatic))
        automation.state = automatic ? .on : .off
        menu.addItem(automation)
        menu.addItem(.separator())
        if inputs.isEmpty {
            menu.addItem(NSMenuItem(title: "利用できるマイクがありません", action: nil, keyEquivalent: ""))
        }
        for input in inputs {
            let choice = item(input.device.name, #selector(chooseInput(_:)), uid: input.device.uid)
            choice.state = input.id == current ? .on : .off
            menu.addItem(choice)
        }

        menu.addItem(.separator())
        let priorityItem = NSMenuItem(title: "マイクの優先順位", action: nil, keyEquivalent: "")
        priorityItem.submenu = priorityMenu(inputs)
        menu.addItem(priorityItem)
        menu.addItem(item("終了", #selector(quit)))
    }

    private func priorityMenu(_ inputs: [ConnectedInput]) -> NSMenu {
        let submenu = NSMenu()
        for (index, saved) in priority.enumerated() {
            let connected = inputs.first { $0.device.uid == saved.uid }
            let name = connected?.device.name ?? "\(saved.name)（未接続）"
            let entry = NSMenuItem(title: "\(index + 1). \(name)", action: nil, keyEquivalent: "")
            let actions = NSMenu()
            if index > 0 {
                actions.addItem(item("優先順位を1つ上げる", #selector(promote(_:)), uid: saved.uid))
            }
            actions.addItem(item("優先順位から外す", #selector(removePriority(_:)), uid: saved.uid))
            entry.submenu = actions
            submenu.addItem(entry)
        }
        let unranked = inputs.filter { input in !priority.contains { $0.uid == input.device.uid } }
        if !unranked.isEmpty && !priority.isEmpty {
            submenu.addItem(.separator())
        }
        for input in unranked {
            submenu.addItem(item("\(input.device.name) を追加", #selector(addPriority(_:)), uid: input.device.uid))
        }
        if submenu.items.isEmpty {
            submenu.addItem(NSMenuItem(title: "登録できるマイクがありません", action: nil, keyEquivalent: ""))
        }
        return submenu
    }

    private func item(_ title: String, _ action: Selector, uid: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = uid
        return item
    }

    @objc private func volumeSliderChanged(_ sender: NSSlider) {
        guard let device = sliderDevice else { return }
        let value = Float(sender.doubleValue)
        AudioInputs.setVolume(value, of: device.id)
        savedVolumes[device.device.uid] = value
        defaults.set(savedVolumes, forKey: "inputVolumes")
    }

    @objc private func toggleAutomatic() {
        automatic.toggle()
        savePreferences()
    }

    @objc private func chooseInput(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String,
              let input = AudioInputs.available().first(where: { $0.device.uid == uid }) else {
            selectionError = "このマイクは現在利用できません"
            return
        }
        automatic = false
        savePreferences()
        select(input)
        updateTooltip()
    }

    @objc private func addPriority(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String,
              !priority.contains(where: { $0.uid == uid }),
              let input = AudioInputs.available().first(where: { $0.device.uid == uid }) else { return }
        priority.append(input.device)
        savePreferences()
    }

    @objc private func promote(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String,
              let index = priority.firstIndex(where: { $0.uid == uid }), index > 0 else { return }
        priority.swapAt(index, index - 1)
        savePreferences()
    }

    @objc private func removePriority(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        priority.removeAll { $0.uid == uid }
        if priority.isEmpty { automatic = false }
        savePreferences()
    }

    private func savePreferences() {
        selectionError = nil
        defaults.set(automatic, forKey: "automatic")
        defaults.set(try? JSONEncoder().encode(priority), forKey: "priority")
        refresh()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}

if CommandLine.arguments.dropFirst() == ["--list-inputs"] {
    let current = AudioInputs.current()
    for input in AudioInputs.available() {
        print("\(input.id == current ? "*" : " ") \(input.device.name)")
    }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = MicMenu()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
