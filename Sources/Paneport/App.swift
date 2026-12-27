import AppKit
import SwiftUI

@main @MainActor final class Paneport: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate, NSMenuItemValidation {
    static let shared = Paneport()
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = shared
        app.run()
    }

    let model = Workspace()
    private var statusItem: NSStatusItem!
    private var panel: NSWindow!
    private var pickerFrame: NSRect?

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE,SIG_IGN)
        let status = NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        statusItem = status
        let image = NSImage(systemSymbolName:"macwindow.on.rectangle", accessibilityDescription:"Paneport")
            ?? NSImage(systemSymbolName:"rectangle.on.rectangle",accessibilityDescription:"Paneport")
        image?.isTemplate = true
        status.button?.image = image
        status.button?.toolTip = "Paneport Preview"
        let menu = NSMenu()
        menu.delegate = self
        status.menu = menu

        let bar = NSMenu()
        let appMenu = NSMenu()
        let preferences=appMenu.addItem(withTitle:"设置…", action:#selector(openSettings),keyEquivalent:",")
        preferences.target=self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle:"退出 Paneport",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        bar.addItem(withTitle:"Paneport",action:nil,keyEquivalent:"").submenu = appMenu
        let edit = NSMenu(title:"编辑")
        for (title,selector,key) in [("剪切","cut:","x"),("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            edit.addItem(withTitle:title,action:Selector(selector),keyEquivalent:key)
        }
        bar.addItem(withTitle:"编辑",action:nil,keyEquivalent:"").submenu=edit
        let windowMenu=NSMenu(title:"窗口")
        let choose=windowMenu.addItem(withTitle:"选择窗口…",action:#selector(chooseWindows),keyEquivalent:"o")
        choose.keyEquivalentModifierMask=[.command,.shift]
        choose.target=self
        windowMenu.addItem(withTitle:"关闭窗口",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        bar.addItem(withTitle:"窗口",action:nil,keyEquivalent:"").submenu=windowMenu
        NSApp.mainMenu=bar

        panel = NSWindow(contentRect:NSRect(x:0,y:0,width:820,height:535),
            styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
        panel.title="Paneport Preview · 0.4.0"
        panel.acceptsMouseMovedEvents=true
        panel.collectionBehavior.insert(.fullScreenPrimary)
        panel.titlebarAppearsTransparent=true
        panel.isReleasedWhenClosed=false
        panel.delegate=self
        let hosting=NSHostingView(rootView:PickerPanel(model:model))
        hosting.sizingOptions = [.minSize]
        panel.contentView=hosting
        panel.contentMinSize=NSSize(width:690,height:470)
        panel.setContentSize(NSSize(width:820,height:535))
        panel.center()
        panel.setFrameAutosaveName("PickerPanel")
        model.showPanel = { [weak self] in self?.show() }
        model.hidePanel = { [weak self] in
            self?.panel.orderOut(nil)
            NSApp.setActivationPolicy(.accessory)
        }
        model.changed = { [weak self] in
            guard let self else { return }
            self.updatePanelSize()
            self.statusItem.button?.toolTip = self.model.connected ? "Paneport Preview · 已连接" : "Paneport Preview"
        }
        let center=DeviceCenter.shared
        center.presentRequest = { [weak self] in
            guard let self,self.model.stage == .setup else { return false }
            self.show()
            return true
        }
        center.onRemoval = { [weak self] id in
            self?.model.forgetLogin(id)
            guard let self,self.model.device?.peerID == id else { return }
            self.model.disconnect()
            self.model.device=nil
        }
        show()
        // Launch Services can activate before the panel is created. Start once
        // the window is ready even if no further activation event arrives.
        DispatchQueue.main.async {
            center.discover()
            center.restoreSharingIfNeeded()
        }
    }

    private func updatePanelSize() {
        guard !panel.styleMask.contains(.fullScreen) else { return }
        if model.desktop != nil, pickerFrame == nil, let screen = panel.screen ?? NSScreen.main {
            pickerFrame = panel.frame
            let area = screen.visibleFrame.insetBy(dx: 12, dy: 12)
            let titleHeight = panel.frame.height - panel.contentLayoutRect.height
            let scale = min(1, area.width / 1920, (area.height - titleHeight - 44) / 1080)
            let size = NSSize(width: floor(1920 * scale), height: floor(1080 * scale) + 44 + titleHeight)
            panel.setFrame(NSRect(x: round(area.midX - size.width / 2), y: round(area.midY - size.height / 2),
                                  width: size.width, height: size.height), display: true)
        } else if model.desktop == nil, let old = pickerFrame {
            pickerFrame = nil
            panel.setFrame(panel.constrainFrameRect(old, to: panel.screen), display: true)
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) { updatePanelSize() }
    func windowDidResignKey(_ notification: Notification) { model.desktop?.releaseInput() }

    private var settingsAvailable: Bool {
        [.setup, .picker, .desktop].contains(model.stage) && !model.editing && !model.settings &&
            DeviceCenter.shared.pairing == nil && !DeviceCenter.shared.busy
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(openSettings) { return settingsAvailable }
        if item.action == #selector(chooseWindows) { return !model.settings && !model.editing }
        return true
    }

    @objc private func openSettings() {
        guard settingsAvailable else { return }
        model.desktop?.releaseInput()
        show()
        model.settings = true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === panel {
            DeviceCenter.shared.reject()
            model.disconnect()
            panel.orderOut(nil)
            NSApp.setActivationPolicy(.accessory)
            return false
        }
        return true
    }

    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool) -> Bool {
        if let item=model.active.first {model.reveal(item.id)}
        else {show()}
        return true
    }

    @objc func show() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps:true)
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        panel.makeKeyAndOrderFront(nil)
    }

    @objc func chooseWindows() {
        if model.canSwitchToWindows { model.showWindows() }
        else if !model.active.isEmpty { model.refresh() }
        else { show() }
    }

    func menuNeedsUpdate(_ menu:NSMenu) {
        menu.removeAllItems()
        func add(_ title:String,_ action:Selector,_ key:String = "") -> NSMenuItem {
            let row=menu.addItem(withTitle:title,action:action,keyEquivalent:key)
            row.target=self
            return row
        }
        if DeviceCenter.shared.sharing {
            _=add("停止共享这台 Mac",#selector(stopSharing))
            menu.addItem(.separator())
        }
        if let device=model.device,model.stage != .setup {
            let name=model.connected ? "\(device.displayName) · 已连接" : device.displayName
            menu.addItem(withTitle:name,action:nil,keyEquivalent:"")
            menu.addItem(.separator())
        }
        for item in model.active {
            let label=item.title.isEmpty ? item.applicationName : String(item.title.prefix(42))
            let row=add(item.viewOnly == true ? "只读 · " + label : label,#selector(reveal(_:)))
            row.representedObject=item.id
            row.image=NSImage(systemSymbolName:"macwindow",accessibilityDescription:nil)
            let close=add("停止透传此窗口",#selector(closeMirror(_:)))
            close.representedObject=item.id
            close.indentationLevel=1
        }
        let canSwitchInput = !model.directInput && model.active.contains { $0.viewOnly != true }
            && (NSApp.keyWindow?.contentView as? Board)?.viewOnly != true
        if canSwitchInput || model.stage == .desktop {
            menu.addItem(.separator())
            _=add("切换远端输入法",#selector(switchInput))
        }
        if model.stage == .streaming || (model.stage == .picker && model.connected) {
            _=add("切换到内嵌桌面",#selector(showDesktop))
        } else if model.canSwitchToWindows {
            _=add("显示远端桌面",#selector(show))
        }
        let choose=add(model.canSwitchToWindows ? "应用与窗口…" : (model.active.isEmpty ? "显示 Paneport" : "停止当前透传并重新选择…"),#selector(chooseWindows),"o")
        choose.keyEquivalentModifierMask=[.shift,.command]
        if settingsAvailable {
            _=add("设置…",#selector(openSettings),",")
        }
        if model.connected { _=add("断开连接",#selector(disconnect)) }
        menu.addItem(.separator())
        _=add("退出 Paneport",#selector(quit),"q")
    }
    @objc private func reveal(_ sender:NSMenuItem) {
        if let id=sender.representedObject as? String { model.reveal(id) }
    }
    @objc private func closeMirror(_ sender:NSMenuItem) {
        if let id=sender.representedObject as? String { model.close(id) }
    }
    @objc private func showDesktop() { model.showDesktop() }
    @objc private func switchInput() { model.switchInput() }
    @objc private func disconnect() { model.disconnect();show() }
    @objc private func stopSharing() { DeviceCenter.shared.setSharing(false) }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification:Notification) { model.disconnect();DeviceCenter.shared.stop() }
}
