import AppKit
import GlideCore
import ServiceManagement

@main
@MainActor
final class GlideAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private let store = StateStore()
    private var engine: EscalationEngine!
    private var overlay: OverlayController!
    private var daemon: DaemonServer?
    private var remoteServer: RemoteServer?
    private var remoteToggleItem: NSMenuItem?
    private var keepAwakeItem: NSMenuItem?
    private let inputMonitor = GlobalInputMonitor()

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = GlideAppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        engine = EscalationEngine(store: store)
        overlay = OverlayController(engine: engine)
        overlay.onAgentWorkingChanged = { [weak self] working in
            guard let self else { return }
            Task {
                let cfg = await self.store.loadConfig()
                self.inputMonitor.setAgentWorking(working, mouseKillEnabled: cfg.mouseMoveKillSwitch)
            }
        }
        overlay.setupPanels()
        overlay.showPill(expanded: false)
        AXLiveCache.shared.startObserving()

        let dispatcher = DaemonDispatcher(engine: engine, uiHandler: overlay)
        let remote = RemoteServer(dispatcher: dispatcher)
        self.remoteServer = remote
        Task {
            await dispatcher.setRemoteServer(remote)
            await engine.setOverlaySink(overlay)
            let cfg = await store.loadConfig()
            overlay.model.activeMode = cfg.delegationMode
            MacPowerMonitor.shared.setManualKeepAwake(cfg.remoteKeepAwake)
            self.keepAwakeItem?.state = cfg.remoteKeepAwake ? .on : .off
            let server = DaemonServer(socketPath: cfg.socketPath, dispatcher: dispatcher)
            do {
                try server.start()
                self.daemon = server
            } catch {
                overlay.model.replyText = "Daemon error: \(error.localizedDescription)"
            }
            if cfg.remoteEnabled {
                do {
                    try remote.start(bindHost: cfg.remoteBindHost, port: cfg.remotePort)
                    self.remoteToggleItem?.state = .on
                } catch {
                    overlay.model.replyText = "Remote error: \(error.localizedDescription)"
                }
            }
        }

        inputMonitor.onEmergencyStop = { [weak self] in
            Task { @MainActor in self?.overlay.stopAll() }
        }
        inputMonitor.onToggleOverlay = { [weak self] in
            Task { @MainActor in await self?.overlay.toggleOverlay(listen: false) }
        }
        inputMonitor.onPTTStart = { [weak self] in
            Task { @MainActor in self?.overlay.startPTT() }
        }
        inputMonitor.onPTTStop = { [weak self] in
            Task { @MainActor in self?.overlay.stopPTT() }
        }
        inputMonitor.start()
        if !inputMonitor.isActive {
            overlay.model.replyText = "Hotkeys off: allow Glide under Input Monitoring in System Settings, then relaunch Glide."
        }
        if !PermissionManager.check(promptAccessibility: true).accessibility {
            overlay.model.replyText += (overlay.model.replyText.isEmpty ? "" : " ")
                + "Actions need Accessibility: allow Glide there too."
        }

        buildMenuBar()
    }

    func applicationWillTerminate(_ notification: Notification) {
        inputMonitor.stop()
        remoteServer?.stop()
        daemon?.stop()
    }

    private func buildMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "paperplane.fill", accessibilityDescription: "Glide")
        let menu = NSMenu()
        menu.addItem(withTitle: "Glide — Ready", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Toggle Pill (⌃⌥Space)", action: #selector(togglePill), keyEquivalent: "")
        menu.addItem(withTitle: "Listen / Voice", action: #selector(toggleVoice), keyEquivalent: "v")
        menu.addItem(withTitle: "Show Numbers", action: #selector(showNumbers), keyEquivalent: "n")
        menu.addItem(withTitle: "Clear Overlay", action: #selector(clearOverlay), keyEquivalent: "")
        menu.addItem(withTitle: "Stop Agent (Esc Esc)", action: #selector(stopAgent), keyEquivalent: ".")
        menu.addItem(.separator())

        let modeMenu = NSMenu()
        for mode in DelegationMode.allCases {
            let mi = NSMenuItem(title: "\(mode.displayName) — \(mode.shortDescription)", action: #selector(selectMode(_:)), keyEquivalent: "")
            mi.representedObject = mode.rawValue
            modeMenu.addItem(mi)
        }
        let modeItem = NSMenuItem(title: "Delegation Mode", action: nil, keyEquivalent: "")
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        let voiceMenu = NSMenu()
        for vm in VoiceMode.allCases {
            let mi = NSMenuItem(title: "Mode: \(vm.displayName)", action: #selector(selectVoiceMode(_:)), keyEquivalent: "")
            mi.representedObject = vm.rawValue
            voiceMenu.addItem(mi)
        }
        voiceMenu.addItem(.separator())
        for ds in DictationStyle.allCases {
            let mi = NSMenuItem(title: "Dictation: \(ds.displayName)", action: #selector(selectDictationStyle(_:)), keyEquivalent: "")
            mi.representedObject = ds.rawValue
            voiceMenu.addItem(mi)
        }
        let voiceItem = NSMenuItem(title: "Voice & Dictation", action: nil, keyEquivalent: "")
        voiceItem.submenu = voiceMenu
        menu.addItem(voiceItem)

        let remoteMenu = NSMenu()
        let toggleRemote = NSMenuItem(title: "Enable Remote Server (127.0.0.1)", action: #selector(toggleRemoteServer), keyEquivalent: "")
        self.remoteToggleItem = toggleRemote
        remoteMenu.addItem(toggleRemote)
        remoteMenu.addItem(withTitle: "Copy Pairing Token", action: #selector(copyPairingToken), keyEquivalent: "")
        remoteMenu.addItem(withTitle: "Rotate Pairing Token", action: #selector(rotatePairingToken), keyEquivalent: "")
        remoteMenu.addItem(withTitle: "Copy Remote URL", action: #selector(copyRemoteURL), keyEquivalent: "")
        remoteMenu.addItem(.separator())
        let awakeItem = NSMenuItem(title: "Keep Mac Awake", action: #selector(toggleKeepAwake), keyEquivalent: "")
        self.keepAwakeItem = awakeItem
        remoteMenu.addItem(awakeItem)
        let remoteItem = NSMenuItem(title: "Remote (iPhone / Tailscale)", action: nil, keyEquivalent: "")
        remoteItem.submenu = remoteMenu
        menu.addItem(remoteItem)

        menu.addItem(withTitle: "Start at Login", action: #selector(toggleLoginItem), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Glide", action: #selector(quit), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    @objc private func togglePill() {
        Task { await overlay.toggleOverlay(listen: false) }
    }

    @objc private func toggleVoice() {
        overlay.toggleVoice()
    }

    @objc private func showNumbers() {
        Task { _ = await engine.run(request: "show numbers", autoApprove: true) }
    }

    @objc private func clearOverlay() {
        Task { await overlay.clearAnnotations() }
    }

    @objc private func stopAgent() {
        overlay.stopAll()
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = DelegationMode(rawValue: raw) else { return }
        overlay.model.activeMode = mode
        Task {
            var cfg = await store.loadConfig()
            cfg.delegationMode = mode
            try? await store.saveConfig(cfg)
        }
    }

    @objc private func selectVoiceMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let vm = VoiceMode(rawValue: raw) else { return }
        Task {
            var cfg = await store.loadConfig()
            cfg.voiceMode = vm
            try? await store.saveConfig(cfg)
            await MainActor.run { self.overlay.model.replyText = "Voice mode: \(vm.displayName)" }
        }
    }

    @objc private func selectDictationStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let ds = DictationStyle(rawValue: raw) else { return }
        Task {
            var cfg = await store.loadConfig()
            cfg.dictationStyle = ds
            try? await store.saveConfig(cfg)
            await MainActor.run { self.overlay.model.replyText = "Dictation style: \(ds.displayName)" }
        }
    }

    @objc private func toggleLoginItem() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        } else {
            try? SMAppService.mainApp.register()
        }
    }

    @objc private func toggleRemoteServer() {
        guard let remote = remoteServer else { return }
        let currentlyOn = remote.status().running
        Task {
            var cfg = await store.loadConfig()
            if currentlyOn {
                remote.stop()
                cfg.remoteEnabled = false
                try? await store.saveConfig(cfg)
                self.remoteToggleItem?.state = .off
            } else {
                do {
                    try remote.start(bindHost: cfg.remoteBindHost, port: cfg.remotePort)
                    cfg.remoteEnabled = true
                    try? await store.saveConfig(cfg)
                    self.remoteToggleItem?.state = .on
                } catch {
                    overlay.model.replyText = "Remote error: \(error.localizedDescription)"
                }
            }
        }
    }

    @objc private func copyPairingToken() {
        let token = RemoteAuth.getOrCreateToken()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
    }

    @objc private func rotatePairingToken() {
        let token = remoteServer?.rotateTokenAndDisconnect() ?? RemoteAuth.rotateToken()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
    }

    @objc private func copyRemoteURL() {
        Task {
            let cfg = await store.loadConfig()
            let ts = TailscaleHelper.status()
            let url = ts.httpsURL ?? "http://\(cfg.remoteBindHost):\(cfg.remotePort)"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url, forType: .string)
        }
    }

    @objc private func toggleKeepAwake() {
        let next = !MacPowerMonitor.shared.isKeepAwakeActive
        MacPowerMonitor.shared.setManualKeepAwake(next)
        keepAwakeItem?.state = next ? .on : .off
        Task {
            var cfg = await store.loadConfig()
            cfg.remoteKeepAwake = next
            try? await store.saveConfig(cfg)
        }
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}
