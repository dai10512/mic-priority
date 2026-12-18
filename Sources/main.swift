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
    /// 画面が消えている間はマイクを解放する（取得中はMacがアイドルスリープしないため）
    private var screensAsleep = false
    /// 保存されたオン・オフの設定。未設定ならオン
    private var meterPreferred: Bool {
        defaults.object(forKey: "meterEnabled") == nil || defaults.bool(forKey: "meterEnabled")
    }
    /// 入力レベルを取るのは、メニューを開いている間と、ほかのアプリがマイクを使っている間だけ
    /// （常にマイクを開くと coreaudiod が重くなるため）
    private var menuOpen = false
    /// 既定入力の「使用中」の監視をしているマイクと、解除に使うブロック
    private var usageWatch: (id: AudioDeviceID, block: AudioObjectPropertyListenerBlock)?
    /// このアプリ以外がマイクを使っているか
    private var othersUsing = false
    /// 既定入力のマイクがどこかで使われているか（アイコンの塗りつぶしに使う）
    private var deviceInUse = false
    /// ほかのアプリが使っている間だけ、使い終わりを確かめる
    private var usageTimer: Timer?
    private var shownIcon: String?
    private var listeners: [AudioObjectPropertySelector] = []
    private var savedVolumes: [String: Float] = [:]
    private var volumeWatches: [AudioDeviceID: VolumeWatch] = [:]
    private var finalRestore: DispatchWorkItem?
    private var needsRebuild = false
    private var volumeSettleUntil = Date.distantPast
    private var sliderUID: String?

    /// 入力デバイス1台ぶんの感度リスナー（登録済みの要素と、解除に使うブロック）
    private struct VolumeWatch {
        var elements: Set<UInt32>
        let block: AudioObjectPropertyListenerBlock
    }

    private lazy var audioChanged: AudioObjectPropertyListenerBlock = { [weak self] count, addresses in
        let restarted = UnsafeBufferPointer(start: addresses, count: Int(count))
            .contains { $0.mSelector == kAudioHardwarePropertyServiceRestarted }
        self?.scheduleRefresh(rebuild: restarted)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let saved = defaults.dictionary(forKey: "inputVolumes") {
            savedVolumes = saved.compactMapValues { ($0 as? NSNumber)?.floatValue }
                .filter { (0...1).contains($0.value) }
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
        meter.onInterrupted = { [weak self] in self?.refreshMeter() }
        showLevel(0)
        registerSystemListeners()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(screensDidSleep),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensDidWake),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        refresh()
        // メニュー内の入力レベルは初期状態でオン。ユーザーがオフにした場合は、次回の起動後もオフのまま
        if meterPreferred {
            enableMeter()
        }
    }

    private func unregisterSystemListeners() {
        for selector in listeners {
            var address = AudioInputs.systemProperty(selector)
            AudioObjectRemovePropertyListenerBlock(AudioInputs.system, &address, .main, audioChanged)
        }
        listeners = []
    }

    /// 未登録の監視だけを追加する。失敗した分は、次の更新で再試行する。
    private func registerSystemListeners() {
        for selector in AudioInputs.monitoredSelectors where !listeners.contains(selector) {
            var address = AudioInputs.systemProperty(selector)
            if AudioObjectAddPropertyListenerBlock(AudioInputs.system, &address, .main, audioChanged) == noErr {
                listeners.append(selector)
            }
        }
    }

    /// Core Audioのサービスが再起動したら、すべての監視を張り直す
    private func rebuildListeners() {
        for id in Array(volumeWatches.keys) { unwatchVolume(id) }
        unwatchUsage()
        unregisterSystemListeners()
        registerSystemListeners()
    }

    func applicationWillTerminate(_ notification: Notification) {
        update?.cancel()
        meter.stop()
        unregisterSystemListeners()
        for id in Array(volumeWatches.keys) { unwatchVolume(id) }
        unwatchUsage()
        usageTimer?.invalidate()
    }

    // MARK: マイクの使用中表示

    private static let usageAddress = AudioInputs.systemProperty(kAudioDevicePropertyDeviceIsRunningSomewhere)

    private func unwatchUsage() {
        guard let watch = usageWatch else { return }
        var address = Self.usageAddress
        AudioObjectRemovePropertyListenerBlock(watch.id, &address, .main, watch.block)
        usageWatch = nil
    }

    /// 既定入力のマイクが使われているかを監視する。既定入力が変わったら付け替える。
    private func watchUsage(_ current: AudioDeviceID?) {
        if usageWatch?.id != current {
            unwatchUsage()
            if let current {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.updateUsage() }
                var address = Self.usageAddress
                if AudioObjectAddPropertyListenerBlock(current, &address, .main, block) == noErr {
                    usageWatch = (current, block)
                }
            }
        }
        updateUsage()
    }

    /// 使われ始めは既定入力のリスナーで分かる。自分のメーターが動いている間は
    /// リスナーの値が変わらないため、使い終わりは2秒おきに確かめる（使っている間だけ）。
    private func updateUsage() {
        let deviceRunning = usageWatch.map { AudioInputs.isInUse($0.id) } ?? false
        let others = AudioInputs.othersUsingInput()
        othersUsing = (others ?? false) && deviceRunning
        deviceInUse = others.map { $0 && deviceRunning } ?? deviceRunning
        if othersUsing, usageTimer == nil {
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateUsage() }
            }
            RunLoop.main.add(timer, forMode: .common)
            usageTimer = timer
        } else if !othersUsing {
            usageTimer?.invalidate()
            usageTimer = nil
        }
        refreshMeter()
        updateIcon()
    }

    // MARK: 入力感度の記憶と復元

    /// 接続・切り替え直後はmacOSやイヤホン側が感度を初期化することがあるため、
    /// その間の変化はユーザー操作とみなさず保存しない。
    private static let volumeSettleInterval: TimeInterval = 3

    private func restoreVolumes(_ inputs: [ConnectedInput]) {
        for input in inputs {
            guard let saved = savedVolumes[input.device.uid] else { continue }
            let now = AudioInputs.volumes(of: input.id)
            if now.contains(where: { abs($0 - saved) > 0.01 }) {
                AudioInputs.setVolume(saved, of: input.id)
            }
        }
    }

    private func unwatchVolume(_ id: AudioDeviceID) {
        guard let watch = volumeWatches.removeValue(forKey: id) else { return }
        for element in watch.elements {
            var address = AudioInputs.volumeAddress(element)
            AudioObjectRemovePropertyListenerBlock(id, &address, .main, watch.block)
        }
    }

    /// 接続中のマイクの感度を監視する。登録できなかった要素は、次回の更新で再試行する。
    private func watchVolumes(_ inputs: [ConnectedInput]) {
        let ids = Set(inputs.map(\.id))
        for id in Array(volumeWatches.keys) where !ids.contains(id) { unwatchVolume(id) }
        for input in inputs {
            let id = input.id
            var watch = volumeWatches[id] ?? VolumeWatch(elements: []) { [weak self] count, addresses in
                let element = count > 0 ? addresses.pointee.mElement : kAudioObjectPropertyElementMain
                self?.volumeDidChange(id, element: element)
            }
            for element in AudioInputs.volumeElements(of: id) where !watch.elements.contains(element) {
                var address = AudioInputs.volumeAddress(element)
                if AudioObjectAddPropertyListenerBlock(id, &address, .main, watch.block) == noErr {
                    watch.elements.insert(element)
                }
            }
            volumeWatches[id] = watch
        }
    }

    /// 感度が変わったとき、それが現在の入力のものなら記憶する。
    /// 記憶するのは、ユーザーが実際に調整した現在の入力だけ（接続しただけの機器は記録しない）。
    private func volumeDidChange(_ id: AudioDeviceID, element: UInt32) {
        guard Date() >= volumeSettleUntil, id == AudioInputs.current(),
              let input = AudioInputs.available().first(where: { $0.id == id }),
              let now = AudioInputs.readVolume(element, of: id),
              savedVolumes[input.device.uid] != now else { return }
        savedVolumes[input.device.uid] = now
        defaults.set(savedVolumes, forKey: "inputVolumes")
    }

    private func scheduleRefresh(rebuild: Bool = false) {
        if rebuild { needsRebuild = true }
        volumeSettleUntil = Date().addingTimeInterval(Self.volumeSettleInterval)
        finalRestore?.cancel()
        update?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        update = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(350), execute: work)
    }

    private func refresh() {
        if needsRebuild {
            needsRebuild = false
            rebuildListeners()
        } else if listeners.count < AudioInputs.monitoredSelectors.count {
            registerSystemListeners()
        }
        let inputs = AudioInputs.available()
        let current = AudioInputs.current()
        if automatic {
            applyPriority(preferredInputs(in: inputs), current: current)
        }
        watchVolumes(inputs)
        restoreVolumes(inputs)
        // 感度が遅れて初期化される場合に備えて、安定待ちが終わる頃にもう一度確認する
        finalRestore?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.restoreVolumes(AudioInputs.available())
        }
        finalRestore = work
        let wait = max(0.5, volumeSettleUntil.timeIntervalSinceNow + 0.2)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
        watchUsage(current)
        updateTooltip()
        refreshMeter()
    }

    /// 優先順位の高いものから順に切り替えを試す。設定できなければ次の候補へ進む。
    private func applyPriority(_ candidates: [ConnectedInput], current: AudioDeviceID?) {
        guard let top = candidates.first, top.id != current else {
            selectionError = nil
            return
        }
        var lastFailure: OSStatus?
        for candidate in candidates {
            if candidate.id == current { break }
            let result = AudioInputs.select(candidate)
            if result == noErr {
                selectionError = nil
                return
            }
            lastFailure = result
        }
        selectionError = lastFailure.map { "切り替えに失敗しました（\($0)）" }
    }

    private func refreshMeter() {
        guard meterEnabled, menuOpen || othersUsing, !screensAsleep else {
            meter.stop()
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            meterEnabled = false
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
        updateIcon()
    }

    private func showLevel(_ level: Float) {
        meterBar.doubleValue = Double(level)
        updateIcon()
    }

    /// ほかのアプリがマイクを使っている間は、音を拾えているかをバーで出す。
    /// メーターがオフなら塗りつぶしのマイク、使われていなければふつうのマイク。
    private func updateIcon() {
        let bars = othersUsing && meter.isRunning ? Int(ceil(meterBar.doubleValue * 4)) : nil
        let key = bars.map { "bars\($0)" } ?? (deviceInUse ? "mic.fill" : "mic")
        if key == shownIcon, statusItem.button?.image != nil { return }
        shownIcon = key
        // 幅はいつも同じにする（音声入力の開始・終了でメニューバーのほかのアイコンを動かさない）
        statusItem.length = 39
        if let bars {
            statusItem.button?.image = MeterIcon.images[bars]
            statusItem.button?.image?.accessibilityDescription = "マイク使用中・入力レベル\(bars)"
        } else if deviceInUse {
            statusItem.button?.image = MeterIcon.images[0]
            statusItem.button?.image?.accessibilityDescription = "マイク使用中"
        } else {
            statusItem.button?.image = MeterIcon.idle
            statusItem.button?.image?.accessibilityDescription = "マイク"
        }
    }

    @objc private func screensDidSleep() {
        screensAsleep = true
        meter.stop()
    }

    @objc private func screensDidWake() {
        screensAsleep = false
        refreshMeter()
    }

    @objc private func toggleMeter() {
        if meterPreferred {
            meterEnabled = false
            meterMessage = nil
            meter.stop()
            defaults.set(false, forKey: "meterEnabled")
            return
        }
        defaults.set(true, forKey: "meterEnabled")
        enableMeter()
    }

    private func enableMeter() {
        guard !requestingMeterPermission else { return }
        requestingMeterPermission = true
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] allowed in
            DispatchQueue.main.async {
                guard let self else { return }
                self.requestingMeterPermission = false
                // 許可を待つ間にオフへ切り替えられた場合は、取得を始めない
                self.meterEnabled = allowed && self.meterPreferred
                self.meterMessage = allowed ? nil : "システム設定の「マイク」でアクセスを許可してください"
                self.refreshMeter()
            }
        }
    }

    /// 優先リストの順に並べた、接続中で既定入力にできるマイク
    private func preferredInputs(in inputs: [ConnectedInput]) -> [ConnectedInput] {
        priority.compactMap { entry in
            inputs.first { $0.device.uid == entry.uid && AudioInputs.canBeDefaultInput($0.id) }
        }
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
        menuOpen = true
        refreshMeter()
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
           AudioInputs.isVolumeSettable(device.id),
           let volume = AudioInputs.volume(of: device.id) {
            sliderUID = device.device.uid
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
        let meterToggle = item("メニューに入力レベルを表示", #selector(toggleMeter))
        meterToggle.state = meterPreferred ? .on : .off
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

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        refreshMeter()
        updateIcon()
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
        guard let uid = sliderUID,
              let device = AudioInputs.available().first(where: { $0.device.uid == uid }) else {
            selectionError = "このマイクは現在利用できません"
            return
        }
        let value = Float(sender.doubleValue)
        guard AudioInputs.setVolume(value, of: device.id) else {
            selectionError = "入力感度を変更できませんでした"
            return
        }
        savedVolumes[uid] = value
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
