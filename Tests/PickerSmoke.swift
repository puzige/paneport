import AppKit
import SwiftUI

/// An offscreen layout and model check. Never starts discovery, a session,
/// Apple Events, ScreenCaptureKit, or an installed application.
@main @MainActor struct PickerSmoke {
    static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let model = Workspace()
        let view = NSHostingView(rootView:PickerPanel(model:model))
        func layout(_ width:CGFloat, _ height:CGFloat) {
            view.frame = NSRect(x:0,y:0,width:width,height:height)
            view.layoutSubtreeIfNeeded()
            let size = view.fittingSize
            precondition(size.width.isFinite && size.height.isFinite && size.width >= 690 && size.height >= 470)
        }
        layout(820,535)
        model.stage = .picker
        let chrome = Item(id:"1",title:"Example",width:960,height:680)
        let drafts = (1...3).map { number in
            Item(id:"w8-\(number)", title:"Draft \(number)", width:720,height:480,number:UInt32(number),pid:8,
                 bundleID:"com.apple.TextEdit", appName:"TextEdit")
        }
        model.items = [chrome] + drafts
        model.pickMode(.application)
        layout(690,470)
        model.chooseApplication(model.applications.first { $0.id == "com.apple.TextEdit" }!)
        precondition(model.mode == .windows && model.visibleItems == drafts && !model.canOpen)
        model.toggle(drafts[0])
        model.filteredAppID = nil
        model.toggle(chrome)
        model.toggle(drafts[1])
        precondition(model.canOpen && model.chosen == ["w8-1","1"])
        layout(820,535)
        model.pickMode(.application)
        model.items = [chrome] + drafts.prefix(2)
        model.chooseApplication(model.applications.first { $0.id == "com.apple.TextEdit" }!)
        precondition(model.chosen == ["w8-1","w8-2"] && model.canOpen)
        var readOnly = drafts[0]
        readOnly.viewOnly = true
        readOnly.instance = "process-a"
        model.items = [readOnly, drafts[1]]
        layout(690,470)
        model.pickMode(.windows)
        model.toggle(readOnly)
        precondition(model.canOpen && model.chosen == [readOnly.id])
        layout(690,470)
        model.disconnect()
        precondition(!model.connected && model.chosen.isEmpty && model.previews.isEmpty)
        print("Offscreen SwiftUI picker, overflow drill-down, mixed selection, whole app and disconnect passed")
        try await loginCatalog(drafts, chrome: chrome)
    }

    static func loginCatalog(_ drafts: [Item], chrome: Item) async throws {
        let endpoint = Endpoint(host:"fixture.invalid", user:"test", peerID:"offline")
        let selected = Array(drafts.prefix(2))
        var selection = Selection()
        precondition(selection.selectAll(selected.map(\.id)))
        func login(_ mode: PickMode = .application) -> LoginCatalog {
            LoginCatalog(device:endpoint, mode:mode, selection:selection, items:selected)
        }

        // Two native windows disappear while the virtual display attaches.
        // A fresh reply may reorder the list without changing either identity.
        let opening = login()
        var calls = 0
        func refresh() { calls += 1 }
        precondition(opening.receive([],selection:selection,refresh:refresh) == .retry)
        let cancelled = login()
        precondition(cancelled.receive([],selection:selection,refresh:refresh) == .retry)
        cancelled.cancel()
        try await Task.sleep(for:.milliseconds(400))
        precondition(calls == 1)
        precondition(opening.receive([drafts[0]],selection:selection,refresh:refresh) == .retry)
        precondition(opening.receive([chrome,drafts[1],drafts[0]],selection:selection,refresh:refresh) == .open)
        precondition(opening.ids == selected.map(\.id))
        var readOnly = selected[0]
        readOnly.viewOnly = true
        readOnly.instance = "process-a"
        var upgraded = readOnly
        upgraded.viewOnly = false
        var relaunched = readOnly
        relaunched.instance = "process-b"
        let passive = LoginCatalog(device:endpoint, mode:.windows, selection:selection, items:[readOnly,selected[1]])
        for changed in [upgraded, relaunched] {
            precondition(passive.receive([changed],selection:selection,refresh:refresh) == .reselect)
            precondition(passive.receive([changed,selected[1]],selection:selection,refresh:refresh) == .reselect)
        }
        precondition(passive.receive([readOnly,selected[1]],selection:selection,refresh:refresh) == .open)

        let bounded = login()
        for _ in 0..<4 {
            precondition(bounded.receive([],selection:selection,refresh:refresh) == .retry)
        }
        precondition(bounded.receive([],selection:selection,refresh:refresh) == .reselect)
        for (pid,number,bundle) in [(9, 1, "com.apple.TextEdit"), (8, 9, "com.apple.TextEdit"),
                                    (8, 1, "com.apple.Preview")] {
            let swapped = Item(id:drafts[0].id,title:drafts[0].title,width:720,height:480,
                               number:UInt32(number),pid:Int32(pid),bundleID:bundle)
            precondition(login().receive([swapped],selection:selection,refresh:refresh) == .reselect)
            precondition(login(.windows).receive([swapped,drafts[1]],selection:selection,refresh:refresh) == .reselect)
        }
        precondition(login().receive(drafts,selection:selection,refresh:refresh) == .reselect)
        precondition(login().receive([drafts[0],drafts[0]],selection:selection,refresh:refresh) == .reselect)
        precondition(login().receive(selected,selection:Selection(),refresh:refresh) == .reselect)
        precondition(login(.windows).receive(drafts,selection:selection,refresh:refresh) == .open)
        var single = Selection()
        precondition(single.toggle(chrome.id))
        let browser = LoginCatalog(device:endpoint,mode:.windows,selection:single,items:[chrome])
        precondition(browser.receive([],selection:single,refresh:refresh) == .reselect)
        try await Task.sleep(for:.milliseconds(600))
        precondition(calls == 1)
        print("Post-login native catalog recovery, cancellation, retry cap and exact identity checks passed")
    }
}
