import AppKit

@main struct Basic {
    @MainActor static func main() throws {
        let screen = ScreenSharing.destination("  Studio.LOCAL ")
        precondition(screen?.absoluteString == "vnc://studio.local")
        precondition(screen?.user == nil && screen?.password == nil && screen?.query == nil)
        precondition(ScreenSharing.destination("203.0.113.22")?.absoluteString == "vnc://203.0.113.22")
        for bad in ["", "apple.local:22", "account@host", "vnc://host", "foo..bar", "host#query",
                    "host/other", "host?user=a", "user%40host", "host\nname", "444.0.0.1", "1.2.3", "127.1", "012.123.1.1"] {
            precondition(ScreenSharing.destination(bad) == nil)
        }
        // Query Launch Services without opening any application or network connection.
        if let handler = ScreenSharing.systemClient(), let screen {
            precondition(Bundle(url: handler)?.bundleIdentifier == "com.apple.ScreenSharing")
            let apps = NSWorkspace.shared.urlsForApplications(toOpen: screen)
            precondition(apps.contains { $0.resolvingSymlinksInPath().path == handler.path })
            print("macOS Screen Sharing registered for validated VNC destinations")
        } else {
            print("Apple Screen Sharing app unavailable on this test machine, handler check skipped")
        }
        let endpoint = Endpoint(host:"  Studio.Local  ", user:"designer")
        precondition(endpoint.valid && endpoint.host == "studio.local" && endpoint.displayName == "studio")
        precondition(endpoint.sshArguments.suffix(4) == ["-l", "designer", "--", "studio.local"])
        precondition(endpoint.sshArguments.contains("-oStrictHostKeyChecking=yes"))
        precondition(endpoint.sshArguments.contains("-oBatchMode=yes"))
        for bad in ["", "-option", "hello.local:22", "foo..bar", "user@studio.local", "host/other", "a\nb", String(repeating:"a",count:64)] {
            precondition(!Endpoint(host:bad,user:"user").valid)
        }
        for bad in ["", "-user", "name:test", "name@host", "a b", "abc/def", "a\nb"] {
            precondition(!Endpoint(host:"studio.local",user:bad).valid)
        }
        let fields = try JSONSerialization.jsonObject(with:JSONEncoder().encode(endpoint)) as! [String:Any]
        precondition(Set(fields.keys) == ["host","user"])
        var selection = Selection()
        precondition(!selection.fits(["one"]))
        precondition(selection.toggle("one") && selection.fits(["one","two"]))
        precondition(selection.toggle("two") && !selection.toggle("three"))
        precondition(!selection.fits(["one","three"]))
        precondition(!selection.selectAll(["one","two","three"]))
        precondition(!selection.selectAll(["one","one"]))
        precondition(selection.toggle("one") && selection.ids == ["two"])
        selection.clear()
        precondition(selection.selectAll(["two","one"]) && selection.ids == ["two","one"])
        let list = try JSONDecoder().decode(ChromeReply.self,from:Data(#"{"items":[{"id":"7","title":"Tab","width":840,"height":720}]}"#.utf8))
        precondition(list.items?.first?.number == nil && list.items?.first?.id == "7")
        guard let chrome = list.items?.first else { fatalError() }
        precondition(chrome.isChrome && chrome.applicationName == "Google Chrome")
        let edit = Item(id: "w28-300", title: "Notes", width: 720, height: 480, number: 300, pid: 28,
                        bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let second = Item(id: "w28-301", title: "Notes", width: 720, height: 480, number: 301, pid: 28,
                          bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let replacement = Item(id: edit.id, title: "Notes", width: 720, height: 480, number: 300, pid: 31,
                               bundleID: "com.apple.TextEdit", appName: "TextEdit")
        let catalog = [edit, chrome, second]
        let groups = ApplicationGroup.groups(catalog)
        precondition(groups.count == 2 && groups.first(where: { $0.id == edit.applicationID })?.ids == [edit.id, second.id])
        precondition(ApplicationGroup.unchanged([edit, second], in: catalog.reversed(), wholeApps: true))
        precondition(!ApplicationGroup.unchanged([edit], in: catalog, wholeApps: true))
        precondition(ApplicationGroup.unchanged([edit], in: catalog, wholeApps: false))
        precondition(!ApplicationGroup.unchanged([edit], in: [replacement], wholeApps: false))
        precondition(!ApplicationGroup.unchanged([edit], in: [edit, edit], wholeApps: false))
        precondition(ApplicationGroup.unchanged([chrome], in: catalog, wholeApps: true))
        var readOnly = edit
        readOnly.viewOnly = true
        readOnly.instance = "process-a"
        var interactive = readOnly
        interactive.viewOnly = false
        var relaunched = readOnly
        relaunched.instance = "process-b"
        for whole in [false, true] {
            precondition(!ApplicationGroup.unchanged([readOnly], in: [interactive], wholeApps: whole))
            precondition(!ApplicationGroup.unchanged([interactive], in: [readOnly], wholeApps: whole))
            precondition(!ApplicationGroup.unchanged([readOnly], in: [relaunched], wholeApps: whole))
        }
        func passive(_ width: Int = 720, _ height: Int = 480, x: Int = 0, y: Int = 0,
                     id: String = "w28-300", clear: Bool = false, focus: Bool = false,
                     active: Bool? = false, keyboard: Bool? = false, popups: [RemotePopup]? = [],
                     blocked: [RemoteBox]? = []) -> RemoteWindow {
            RemoteWindow(id: id, box: RemoteBox(x:x,y:y,width:width,height:height), clear:clear,
                         focus:focus,active:active,keyboard:keyboard,popups:popups,blocked:blocked,
                         number:300,pid:28,viewOnly:true,bundleID:edit.bundleID,instance:"process-a")
        }
        precondition(passive().matches(readOnly) && !passive().matches(interactive))
        precondition(!passive().matches(relaunched) && !passive(721).matches(readOnly))
        var anonymous = readOnly, missingToken = passive()
        anonymous.instance = nil
        missingToken.instance = nil
        precondition(!missingToken.matches(anonymous))
        precondition(passive(80,80).validForDisplay && passive(4096,80).validForDisplay)
        precondition(passive(80,4096).validForDisplay && passive(2500,2000).validForDisplay)
        let box = RemoteBox(x:0,y:0,width:80,height:80)
        for bad in [passive(79), passive(80,79), passive(4097), passive(80,4097), passive(2501,2000),
                    passive(Int.max,Int.max), passive(x:1), passive(y:1), passive(id:"4"), passive(id:"w28-301"),
                    passive(clear:true), passive(focus:true), passive(active:true), passive(active:nil),
                    passive(keyboard:true), passive(keyboard:nil), passive(popups:nil), passive(blocked:nil),
                    passive(popups:[RemotePopup(number:1,box:box,layer:1)]), passive(blocked:[box])] {
            precondition(!bad.validForDisplay && !PopupLayout(bad).active)
        }
        print("Application grouping, snapshot revalidation and replaced-window rejection passed")
        precondition(RemoteBox(x:0,y:30,width:1440,height:880).valid)
        precondition(!RemoteBox(x:-20,y:30,width:1440,height:880).valid)
        precondition(RemoteBox(x:-128,y:30,width:2048,height:840).valid)
        func chord(_ key:UInt16, _ flags:NSEvent.ModifierFlags = []) -> (UInt32,[UInt32])? {
            let e=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:0,context:nil,
                characters:"中",charactersIgnoringModifiers:"中",isARepeat:false,keyCode:key)!
            return RemoteKeys.chord(e)
        }
        let keys:[UInt16]=[6,4,31,45,5,13,14,45,49]
        precondition(keys.map { chord($0)!.0 } == "zhongwen ".unicodeScalars.map(\.value))
        precondition(chord(17,.command)! == (116,[0xffeb]))
        precondition(chord(12,.command) == nil)
        print("Destination, selection, window geometry and physical-key checks passed")
    }
}
