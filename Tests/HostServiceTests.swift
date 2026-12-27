import Foundation

// Keep both streams and popup snapshots in flight to exercise revocation.
func paneportCapture(_ fd: Int32, _ number: UInt32, _ pid: Int32, _ mode: Int32, _ bundle: UnsafePointer<CChar>) {
    precondition(String(cString: bundle) == (mode < 3 ? "com.google.Chrome" : "com.apple.TextEdit"))
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    try? file.write(contentsOf: Data([UInt8(number), UInt8(pid), UInt8(mode)]))
    if mode != 0 {
        var request = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        _ = poll(&request, 1, 5000)
    }
}

@main struct HostTests {
    static func next(_ channel: LocalChannel, _ line:Int = #line) async throws -> Data {
        await Task.detached {
            var check = pollfd(fd: channel.read.fileDescriptor, events: Int16(POLLIN), revents: 0)
            precondition(poll(&check, 1, 4000) == 1, "Timed out reading synthetic reply on line \(line)")
            return channel.read.availableData
        }.value
    }

    @discardableResult static func send(_ command: String, to channel: LocalChannel) async throws -> ChromeReply {
        try channel.write!.write(contentsOf: Data((command + "\n").utf8))
        let data = try await next(channel)
        return try JSONDecoder().decode(ChromeReply.self, from: data)
    }

    @MainActor static func main() async throws {
        signal(SIGPIPE, SIG_IGN)
        let script = Bundle.main.url(forResource: "Chrome", withExtension: "js")!
        let source = try String(contentsOf: script, encoding: .utf8)
        precondition(source.hasPrefix("// HostService mock"))
        let list = #"{"op":"list"}"#
        let select = #"{"op":"select","ids":["1","2"],"width":1500,"height":900}"#
        var scope = HostScope()
        for invalid in [select, #"{"op":"list","script":"bad"}"#, #"{"op":"eval"}"#,
                        #"{"op":"poll"}"#, #"{"op":"list"} {"op":"release"}"#] {
            precondition((try? scope.request(Data(invalid.utf8))) == nil)
        }
        let target = HostWindow(number: 101, pid: 17)
        let item = Item(id:"1", title:"", width:800, height:600, number:101, pid:17)
        try scope.receive(scope.command(list),
                          reply: ChromeReply(states:nil, items:[item], error:nil), now:100)
        precondition(scope.permits(target, video:false, now:189))
        precondition(!scope.permits(target, video:false, now:190))
        precondition(!scope.permits(target, video:true, now:110))
        for bad in [select, #"{"op":"select","ids":["1","1"],"width":800,"height":600}"#,
                    #"{"op":"select","ids":["1"],"width":true,"height":600}"#] {
            precondition((try? scope.request(Data(bad.utf8))) == nil)
        }
        let popup = HostWindow(number:121, pid:17)
        let panel = RemotePopup(number:121, box:RemoteBox(x:397, y:73, width:270, height:100), layer:0)
        func report(_ panels: [RemotePopup]?, active: Bool? = true, select: Bool = false) throws {
            let cmd = select ? #"{"op":"select","ids":["1"],"width":1920,"height":944}"# : #"{"op":"poll"}"#
            let state = RemoteWindow(id:"1", box:RemoteBox(x:0,y:38,width:1920,height:944),
                                     clear:false, focus:false, active:active, keyboard:active, popups:panels,
                                     blocked:[], number:101, pid:17)
            try scope.receive(scope.command(cmd),
                              reply: ChromeReply(states:[state],items:nil,error:nil), now:200)
        }
        try report([panel], select:true)
        precondition(scope.permits(popup, video:false, now:200.2))
        precondition(!scope.permits(popup, video:false, now:200.6))
        precondition(!scope.permits(popup, video:true, now:200.1))
        precondition(!scope.permits(HostWindow(number:121,pid:18), video:false, now:200.1))
        for active in [nil, false] as [Bool?] {
            try report([panel], active:active)
            precondition(!scope.permits(popup, video:false, now:200.1))
        }
        for invalid in [[panel, panel], [RemotePopup(number:121, box:panel.box, layer:201)],
                        [RemotePopup(number:121, box:RemoteBox(x:1920,y:20,width:20,height:20),layer:0)],
                        [RemotePopup(number:121, box:RemoteBox(x:0,y:0,width:20,height:20),layer:0)],
                        [panel, RemotePopup(number:101, box:panel.box, layer:0)]] {
            try report(invalid)
            precondition(!scope.permits(popup, video:false, now:200.1))
            precondition(scope.permits(target, video:true, now:200.1))
        }
        let flyout = RemotePopup(number:122, box:RemoteBox(x:1860,y:970,width:60,height:60), layer:101)
        let submenu = RemotePopup(number:123, box:RemoteBox(x:1820,y:1000,width:60,height:40), layer:102)
        try report([submenu, flyout, panel])
        precondition(scope.permits(HostWindow(number:123,pid:17), video:false, now:200.1))
        scope.disconnected()
        precondition(!scope.permits(popup, video:false, now:200.1))
        try nativeScope()
        try unifiedScope()
        try await nativePeer()
        try await stalledAutomation()
        try inputScope()
        try await inputService()
        try nativeInputScope()
        try await nativeInputService()
        try await nativeSwitchRace()
        let service = HostService(makeController: { NativeWindows(discovery: { WindowInventory.mockChrome }) })
        func open(_ kind: String, _ number: UInt32, _ pid: Int32 = 17, _ peer: String = "A") throws -> LocalChannel {
            try service.open(peer:peer, kind:kind, number:number, pid:pid)
        }
        let preview = try open("control",0,0)
        try await send(list, to:preview)
        preview.close()
        precondition((try? open("stream",101)) == nil)
        precondition((try? open("frame",101,18)) == nil)
        precondition((try? open("frame",101,17,"B")) == nil)
        precondition((try? open("frame",103)) == nil)
        let frame = try open("frame",101)
        let png = try await next(frame)
        precondition(png == Data([101,17,0]))
        let channel = try open("control",0,0)
        try await send(list, to:channel)
        try await send(select, to:channel)
        precondition((try? open("stream",121)) == nil)
        precondition((try? open("frame",121,18)) == nil)
        precondition((try? open("frame",121,17,"B")) == nil)
        let overlay = try open("frame",121)
        let overlayBytes = try await next(overlay)
        precondition(overlayBytes == Data([121,17,2]))
        try await send(#"{"op":"poll"}"#, to:channel)
        let ended = try await next(overlay)
        precondition(ended.isEmpty && (try? open("frame",121)) == nil)
        let video = try open("stream",102)
        let bytes = try await next(video)
        precondition(bytes == Data([102,17,1]))
        try await send(#"{"op":"drop","id":"2"}"#, to:channel)
        let eof = try await next(video)
        precondition(eof.isEmpty && (try? open("stream",102)) == nil)
        let active = try open("stream",101)
        _ = try await next(active)
        service.revoke(peer:"A")
        let closed = try await next(active)
        precondition(closed.isEmpty && (try? open("frame",101)) == nil)
        let invalid = try open("control",0,0)
        try await send(list, to:invalid)
        try invalid.write!.write(contentsOf: Data("{\"op\":\"list\",\"script\":\"bad\"}\n".utf8))
        let rejected = try await next(invalid)
        precondition(rejected.isEmpty && (try? open("frame",101)) == nil)
        let last = try open("control",0,0)
        try await send(list, to:last)
        service.stop()
        let stopped = try await next(last)
        precondition(stopped.isEmpty && (try? open("frame",101)) == nil)
        print("Paired host scope, popup isolation and expiry, controller isolation, drop and revoke passed")
    }
}

extension HostTests {
    static func nativeScope() throws {
        // Only this command-line test process sees these registration defaults.
        // Never enumerate applications, ask for TCC or invoke a real controller.
        let defaults = UserDefaults.standard
        // Stale settings from an earlier Preview cannot suppress discovery.
        defaults.register(defaults: ["shareOtherApps":false, "sharedBundleIDs":[] as [String], "shareChrome":false])
        for id in ["com.apple.systempreferences", "com.apple.Passwords", "com.apple.keychainaccess",
                   "io.paneport.preview", "io.paneport.app", "com.google.Chrome", "com.agilebits.onepassword",
                   "com.apple.SecurityAgent", "invalid\\0suffix", "invalid\0suffix", "invalid/id", "", "with spaces"] {
            precondition(!NativeWindows.supports(id))
        }
        for id in ["com.apple.finder", "com.apple.Terminal", "com.apple.TextEdit", "com.apple.Safari",
                   "com.apple.calculator", "com.microsoft.VSCode", "org.unknown.newapp"] {
            precondition(NativeWindows.supports(id))
        }
        func surfaceRow(_ pid: Int32, _ layer: Int = 0) -> NativeWindows.Surface {
            .init(pid:pid, number:55, layer:layer, frame:CGRect(x:0,y:0,width:600,height:400))
        }
        let rowsBefore = [surfaceRow(44),surfaceRow(45,101),surfaceRow(44),surfaceRow(0),surfaceRow(getpid())]
        precondition(NativeWindows.candidateProcesses(rowsBefore) == [44])
        precondition(NativeWindows.candidateProcesses([surfaceRow(51)] + rowsBefore) == [51,44])
        let list = #"{"op":"list"}"#
        let target = HostWindow(number: 201, pid: 77)
        let item = Item(id:"w77-201", title:"", width:800, height:600, number:201, pid:77,
                        bundleID:"com.apple.TextEdit", appName:"Test")
        let browser = Item(id:"1", title:"", width:800, height:600, number:101, pid:17)
        let catalog = ChromeReply(states:nil,items:[browser,item],error:nil)
        var scope = HostScope()
        let listing = try scope.command(list, enabled:true)
        var discoveries = 0
        let controller = NativeWindows(discovery: { discoveries += 1; return WindowInventory.mockChrome })
        let response = try controller.process(listing) { _ in
            Data(#"{"items":[{"id":"1","title":"","width":800,"height":600,"number":101,"pid":17}]}"#.utf8)
        }
        let result = try JSONDecoder().decode(ChromeReply.self, from: response)
        precondition(discoveries == 1 && result.items == [browser])
        let deniedApp = Item(id:"w77-201",title:"",width:800,height:600,number:201,pid:77,
                             bundleID:"com.apple.Passwords",appName:"Excluded")
        precondition((try? scope.receive(listing,reply:ChromeReply(states:nil,items:[deniedApp],error:nil))) == nil)
        let safari = Item(id:"w77-201",title:"",width:800,height:600,number:201,pid:77,
                          bundleID:"com.apple.Safari",appName:"Safari")
        try scope.receive(listing,reply:ChromeReply(states:nil,items:[safari],error:nil),now:0)
        precondition(scope.permits(target,video:false,now:1) && scope.nativeBundle(target) == "com.apple.Safari")
        try scope.receive(listing, reply:catalog, now:0)
        precondition(scope.permits(target,video:false,now:1) && !scope.permits(target,video:true,now:1))
        precondition(!scope.permits(target,video:false,now:90))
        let direct = #"{"op":"select","ids":["w77-201","1"],"width":900,"height":600,"directInput":true}"#
        precondition((try? scope.request(Data(direct.utf8), directInputEnabled:true)) == nil)
        let select = try scope.command(#"{"op":"select","ids":["w77-201","1"],"width":900,"height":600}"#)
        let box = RemoteBox(x:10,y:50,width:800,height:600)
        func state(_ id: String, _ number: UInt32, _ pid: Int32) -> RemoteWindow {
            RemoteWindow(id:id,box:box,clear:true,focus:false,active:false,keyboard:false,
                         popups:[],blocked:[],number:number,pid:pid)
        }
        let chrome = state("1",101,17)
        let native = state("w77-201",201,77)
        // The relay clears the old grants before receiving the controller response.
        scope = HostScope()
        let spoof = ChromeReply(states:[state("w77-201",202,77), chrome],items:nil,error:nil)
        precondition((try? scope.receive(select,reply:spoof)) == nil)
        try scope.receive(select,reply:ChromeReply(states:[native,chrome],items:nil,error:nil))
        precondition(scope.permits(target,video:true) && scope.nativeBundle(target) == "com.apple.TextEdit")
        let poll = try scope.command(#"{"op":"poll"}"#)
        let menu = RemotePopup(number:250,box:RemoteBox(x:30,y:50,width:90,height:50),layer:101)
        let menuState = RemoteWindow(id:native.id,box:box,clear:false,focus:false,active:true,
                                     keyboard:true,popups:[menu],blocked:[],number:201,pid:77)
        let panel = HostWindow(number:250,pid:77)
        try scope.receive(poll,reply:ChromeReply(states:[menuState,chrome],items:nil,error:nil),now:100)
        precondition(scope.permits(panel,video:false,now:100.2) && !scope.permits(panel,video:true,now:100.2))
        precondition(scope.popups[panel]?.parent == target && !scope.permits(panel,video:false,now:100.7))
        var changed = scope
        precondition((try? changed.receive(poll,reply:ChromeReply(states:[state("w77-201",201,78),chrome],items:nil,error:nil))) == nil)
        precondition(!changed.permits(target,video:true))
        scope.disconnected()
        precondition(!scope.permits(target,video:true))

        let surface = NativeWindows.Surface(pid:77,number:201,layer:0,frame:box.rect)
        let duplicate = NativeWindows.Surface(pid:77,number:202,layer:0,frame:box.rect)
        precondition(NativeWindows.unique([surface, duplicate],pid:77,frame:box.rect) == nil)
        let obstacle = NativeWindows.Surface(pid:98,number:501,layer:3,
                                             frame:CGRect(x:5.5,y:48,width:54,height:99))
        let marker = CGRect(x:18,y:54,width:52,height:20)
        func child(_ r: CGRect, layer: Int = 0, number: UInt32 = 260) -> NativeWindows.Surface {
            NativeWindows.Surface(pid:77,number:number,layer:layer,frame:r)
        }
        func permitsTyping(_ other: [NativeWindows.Surface], owns: Bool = true) -> Bool {
            NativeWindows.keyboardClear(other+[surface],target:surface,menus:[]) { owns }
        }
        precondition(permitsTyping([child(marker)]))
        precondition(!permitsTyping([child(marker)],owns:false))
        precondition(!permitsTyping([child(marker,layer:101)]))
        precondition(!permitsTyping([child(marker.offsetBy(dx:1,dy:0))]))
        precondition(!permitsTyping([child(marker.insetBy(dx:0,dy:1))]))
        precondition(!permitsTyping([child(marker),child(marker,number:261)]))
        precondition(!permitsTyping([child(marker),child(box.rect,layer:1,number:261)]))
        let field = CGRect(x:34,y:312,width:560,height:32)
        let strip = CGRect(x:26,y:345,width:397,height:28)
        let ime = child(strip,layer:200)
        func candidate(_ extra: [NativeWindows.Surface], field fieldBox: CGRect) -> UInt32? {
            NativeWindows.candidateStrip(extra+[surface],target:surface,field:fieldBox)?.number
        }
        precondition(candidate([ime],field:field) == 260)
        precondition(!permitsTyping([child(marker),ime]))
        precondition(candidate([ime,ime],field:field) == nil)
        precondition(candidate([ime],field:field.offsetBy(dx:0,dy:80)) == nil)
        precondition(candidate([child(strip,layer:101)],field:field) == nil)
        precondition(candidate([child(strip.offsetBy(dx:0,dy:20),layer:200)],field:field) == nil)
        precondition(candidate([child(strip.insetBy(dx:0,dy:-3),layer:200)],field:field) == nil)
        precondition(candidate([.init(pid:88,number:260,layer:200,frame:strip)],field:field) == nil)
        let titleBlock = try NativeWindows.obstruction([child(marker),surface],target:surface)
        precondition(titleBlock == [marker])
        let covered = try NativeWindows.obstruction([obstacle,surface],target:surface)
        precondition(covered == [CGRect(x:10,y:50,width:50,height:97)])
        let behind = try NativeWindows.obstruction([surface,obstacle],target:surface)
        precondition(behind.isEmpty)
        let left = CGRect(x:10,y:50,width:400,height:600)
        let right = CGRect(x:410,y:50,width:400,height:600)
        precondition(NativeWindows.visible(box.rect,blocked:[left]))
        precondition(!NativeWindows.visible(box.rect,blocked:[left,right]))
        let eligible = NativeWindows.Surface(pid:77,number:250,layer:101,frame:menu.box.rect)
        let foreign = NativeWindows.Surface(pid:78,number:251,layer:101,frame:menu.box.rect)
        let ambiguous = NativeWindows.Surface(pid:77,number:252,layer:102,frame:menu.box.rect)
        let rows = [foreign,eligible,surface]
        precondition(NativeWindows.menus(rows,target:surface,verified:[]).isEmpty)
        let matched = NativeWindows.menus(rows,target:surface,verified:[menu.box.rect])
        precondition(matched.map(\.number) == [250])
        precondition(NativeWindows.menus([ambiguous]+rows,target:surface,verified:[menu.box.rect]).isEmpty)
        let occluded = try NativeWindows.obstruction(rows,target:surface,menus:matched)
        precondition(occluded == [menu.box.rect])
        let missing = try? NativeWindows.obstruction([duplicate],target:surface)
        precondition(missing == nil)
        print("Automatic application discovery, legacy preferences, mixed selection grants, stale bindings and point occlusion passed")
    }
}

extension HostTests {
    static func unifiedScope() throws {
        let view = Item(id:"w77-201", title:"", width:800, height:600, number:201, pid:77,
                        bundleID:"com.apple.TextEdit", viewOnly:true, instance:"process-A")
        let browser = Item(id:"1", title:"", width:800, height:600, number:101, pid:17)
        let legacy = Item(id:"2", title:"", width:800, height:600)
        let box = RemoteBox(x:0, y:0, width:800, height:600)
        let panel = RemotePopup(number:121, box:RemoteBox(x:40,y:40,width:100,height:65), layer:101)
        let readOnly = RemoteWindow(id:view.id, box:box, clear:false, focus:false, active:false, keyboard:false,
                                    popups:[], blocked:[], number:201, pid:77, viewOnly:true,
                                    bundleID:view.bundleID, instance:view.instance)
        func chrome(_ id: String = "1", _ number: UInt32 = 101, _ pid: Int32 = 17) -> RemoteWindow {
            RemoteWindow(id:id, box:box, clear:false, focus:false, active:true, keyboard:true,
                         popups:[panel], blocked:[], number:number, pid:pid)
        }
        func reply(_ states: [RemoteWindow]) -> ChromeReply { ChromeReply(states:states,items:nil,error:nil) }
        let target = HostWindow(number:201,pid:77)
        let list = try HostScope().command(#"{"op":"list"}"#, enabled:true)
        var scope = HostScope()
        var unbound = view
        unbound.instance = nil
        precondition((try? scope.receive(list,reply:ChromeReply(states:nil,items:[unbound],error:nil))) == nil)
        for forged in [
            Item(id:"1", title:"", width:800, height:600, number:101, pid:17, bundleID:"com.apple.Safari"),
            Item(id:"1", title:"", width:800, height:600, number:101),
            Item(id:"1", title:"", width:800, height:600, number:101, pid:77),
            Item(id:"1", title:"", width:800, height:600, number:201, pid:17),
            Item(id:"w17-101", title:"", width:800, height:600, number:101, pid:17, bundleID:"com.google.Chrome")
        ] {
            let bad = ChromeReply(states:nil,items:[view, forged],error:nil)
            precondition((try? scope.receive(list,reply:bad)) == nil && !scope.permits(target,video:false))
        }
        try scope.receive(list, reply:ChromeReply(states:nil,items:[view,browser,legacy],error:nil))
        precondition(scope.permits(target,video:false) && scope.instance(target) == "process-A")
        let select = try scope.command(#"{"op":"select","ids":["w77-201","1"],"width":900,"height":600}"#)
        let old = try scope.command(#"{"op":"select","ids":["2"],"width":900,"height":600}"#)
        scope = HostScope() // Peer.route clears grants before applying a select response.
        for bad in [chrome("1",102), chrome("1",101,18)] {
            precondition((try? scope.receive(select,reply:reply([readOnly,bad]))) == nil)
            precondition(!scope.permits(target,video:true))
        }
        for bad in [chrome("2",101), chrome("2",201,77), chrome("2",102,77), chrome("2",102,18)] {
            precondition((try? scope.receive(old,reply:reply([bad]))) == nil)
        }
        try scope.receive(old, reply:reply([chrome("2",102)]))
        let oldPoll = try scope.command(#"{"op":"poll"}"#)
        precondition((try? scope.receive(oldPoll,reply:reply([chrome("2",103)]))) == nil)

        try scope.receive(select,reply:reply([readOnly,chrome()]))
        precondition(scope.permits(target,video:true) && scope.instance(target) == "process-A")
        precondition(scope.permits(HostWindow(number:121,pid:17),video:false))
        precondition(!scope.permits(HostWindow(number:121,pid:77),video:false))
        for forbidden in [#"{"op":"focus","id":"w77-201"}"#, #"{"op":"pan","id":"w77-201","x":0}"#,
                          #"{"op":"size","id":"w77-201","width":900,"height":600}"#,
                          #"{"op":"input","id":"w77-201","kind":"hover","x":0,"y":0,"number":201,"box":{"x":0,"y":0,"width":800,"height":600}}"#] {
            precondition((try? scope.request(Data(forbidden.utf8),directInputEnabled:true)) == nil)
        }
        let focus = try scope.command(#"{"op":"focus","id":"1"}"#)
        try scope.receive(focus,reply:reply([readOnly,chrome()]))
        let poll = try scope.command(#"{"op":"poll"}"#)
        var upgraded = readOnly, relaunched = readOnly, changed = readOnly, omitted = readOnly
        upgraded.viewOnly = nil
        relaunched.instance = "process-B"
        changed.bundleID = "com.apple.Safari"
        omitted.bundleID = nil
        let popup = RemoteWindow(id:view.id, box:box, clear:false, focus:false, active:true, keyboard:true,
                                 popups:[panel], blocked:[], number:201, pid:77, viewOnly:true,
                                 bundleID:view.bundleID, instance:view.instance)
        for bad in [upgraded, relaunched, changed, omitted, popup] {
            var copy = scope
            precondition((try? copy.receive(poll,reply:reply([chrome(),bad]))) == nil)
            precondition(!copy.permits(target,video:true) && !copy.permits(HostWindow(number:101,pid:17),video:true))
            precondition((try? copy.receive(select,reply:reply([bad,chrome()]))) == nil)
        }
        var retained = scope
        try retained.receive(retained.command(#"{"op":"drop","id":"1"}"#),reply:reply([readOnly]))
        precondition(retained.permits(target,video:true) && retained.popups.isEmpty)
        try scope.receive(scope.command(#"{"op":"drop","id":"w77-201"}"#),reply:reply([chrome()]))
        precondition(!scope.permits(target,video:true) && scope.permits(HostWindow(number:101,pid:17),video:true))
        print("Catalog identity, process lifetime, legacy Chrome binding and view-only grants passed")
    }
}


// No AX/CG access. Only the controller is synthetic; use the full Peer.route,
// select reset, media grants, disconnect, re-list and revocation path.
private final class SyntheticNativeController: WindowController {
    func release() {}
    func process(_ command: HostScope.Command, chrome: (Data) throws -> Data) throws -> Data {
        if command.op == "list" {
            // Use our own process with a stale instance to check the media-open
            // guard without consulting any other running application.
            return Data(#"{"items":[{"id":"w77-201","bundleID":"com.apple.TextEdit","appName":"Test","title":"","width":800,"height":600,"pid":77,"number":201},{"id":"w\#(getpid())-202","bundleID":"com.apple.TextEdit","instance":"expired","viewOnly":true,"title":"","width":800,"height":600,"pid":\#(getpid()),"number":202}]}"#.utf8)
        }
        if command.ids == ["w\(getpid())-202"] {
            return Data(#"{"states":[{"id":"w\#(getpid())-202","bundleID":"com.apple.TextEdit","instance":"expired","viewOnly":true,"box":{"x":0,"y":0,"width":800,"height":600},"number":202,"pid":\#(getpid()),"clear":false,"focus":false,"active":false,"keyboard":false,"popups":[],"blocked":[]}]}"#.utf8)
        }
        return Data(#"{"states":[{"id":"w77-201","box":{"x":10,"y":50,"width":800,"height":600},"number":201,"pid":77,"clear":true,"focus":true,"active":true,"popups":[],"blocked":[]}]}"#.utf8)
    }
}

// Stop the relay after routing but before an AX write. Simulate both the
// pending change and the layout restore attempted on control-pipe EOF.
private final class PausedForeground: WindowController, @unchecked Sendable {
    let started = DispatchSemaphore(value:0)
    let resume = DispatchSemaphore(value:0)
    let released = DispatchSemaphore(value:0)
    let mutated = DispatchSemaphore(value:0)
    let operation: String
    private let controller = SyntheticNativeController()
    private var grant: NativeWindows.ForegroundGrant? // Serial relay only.

    init(_ operation: String) { self.operation = operation }

    func process(_ command: HostScope.Command, chrome: (Data) throws -> Data) throws -> Data {
        if command.op == "select" {
            grant = command.foreground
            precondition(grant != nil)
        }
        if command.op == operation {
            started.signal()
            precondition(resume.wait(timeout:.now() + 4) == .success)
            try grant!.perform { mutated.signal(); return .success }
        }
        return try controller.process(command,chrome:chrome)
    }

    func release() {
        try? grant?.perform { mutated.signal(); return .success }
        released.signal()
    }
}

extension HostTests {
    private static func signalled(_ semaphore: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout:.now() + 2) == .success)
            }
        }
    }

    @MainActor static func nativeSwitchRace() async throws {
        func enable(_ value: Bool) {
            UserDefaults.standard.register(defaults:["nativeInputEnabled":value])
        }
        let initial = NativeWindows.ForegroundGrant()
        try initial.perform { .success }
        enable(true)
        precondition((try? initial.perform { preconditionFailure("Ignored the live preference") }) == nil)
        enable(false)
        let select = #"{"op":"select","ids":["w77-201"],"width":900,"height":600}"#
        for (op, message) in [
            ("select",select),
            ("focus",#"{"op":"focus","id":"w77-201"}"#),
            ("size",#"{"op":"size","id":"w77-201","width":900,"height":600}"#)
        ] {
            let controller = PausedForeground(op)
            let service = HostService(makeController: { controller })
            defer { service.stop() }
            let channel = try service.open(peer:"N",kind:"control",number:0,pid:0)
            try await send(#"{"op":"list"}"#,to:channel)
            if op != "select" { try await send(select,to:channel) }
            try channel.write!.write(contentsOf:Data((message + "\n").utf8))
            let started = await signalled(controller.started)
            precondition(started)
            service.nativeInputWillChange()
            enable(true)
            service.nativeInputWillChange()
            enable(false)
            controller.resume.signal()
            let released = await signalled(controller.released)
            precondition(released)
            let end = try await next(channel)
            precondition(end.isEmpty && controller.mutated.wait(timeout:.now()) == .timedOut)
        }
        print("Native mode switch cancels pending select, focus, resize and stale restore passed")
    }
}

// Leave the mock awaiting a newline. A timed-out process must be abandoned,
// with neither a retry nor a stray reply leaking into the next operation.
private final class StalledAutomationController: WindowController {
    private var firstList = true
    private let native = SyntheticNativeController()
    private let cancelling: (started: DispatchSemaphore, released: DispatchSemaphore)?
    init(cancelling: (DispatchSemaphore, DispatchSemaphore)? = nil) { self.cancelling = cancelling }
    func release() { cancelling?.released.signal() }
    func process(_ command: HostScope.Command, chrome: (Data) throws -> Data) throws -> Data {
        if command.op == "release" { return try chrome(command.bytes) }
        if command.op == "list" {
            if !firstList { return try chrome(command.bytes) }
            firstList = false
            cancelling?.started.signal()
            precondition((try? chrome(Data(command.bytes.dropLast()))) == nil)
            precondition((try? chrome(command.bytes)) == nil)
        }
        return try native.process(command,chrome:chrome)
    }
}

extension HostTests {
    @MainActor static func stalledAutomation() async throws {
        let service = HostService(makeController: { StalledAutomationController() })
        defer { service.stop() }
        let channel = try service.open(peer:"N",kind:"control",number:0,pid:0)
        let first = try await send(#"{"op":"release"}"#,to:channel)
        precondition(first.done == true)
        let list = try await send(#"{"op":"list"}"#,to:channel)
        precondition(list.items?.first?.id == "w77-201")
        try await send(#"{"op":"select","ids":["w77-201"],"width":900,"height":600}"#,to:channel)
        let stream = try service.open(peer:"N",kind:"stream",number:201,pid:77)
        let data = try await next(stream)
        precondition(data == Data([201,77,4]))
        let release = try await send(#"{"op":"release"}"#,to:channel)
        precondition(release.done == true)
        let ended = try await next(stream)
        precondition(ended.isEmpty)

        let retry = try await send(#"{"op":"list"}"#,to:channel)
        precondition(retry.items?.map(\.id) == ["1", "2"])
        let started = DispatchSemaphore(value:0), released = DispatchSemaphore(value:0)
        let cancelled = HostService(makeController: { StalledAutomationController(cancelling:(started,released)) })
        let blocked = try cancelled.open(peer:"N",kind:"control",number:0,pid:0)
        try blocked.write!.write(contentsOf:Data("{\"op\":\"list\"}\n".utf8))
        let waiting = await signalled(started)
        precondition(waiting)
        cancelled.revoke(peer:"N")
        let restored = await signalled(released)
        precondition(restored, "Revocation should release native windows before the list deadline")
        print("A stalled Chrome list leaves native control, media, release and cancellation available")
    }

    @MainActor static func nativePeer() async throws {
        let service = HostService(makeController: { SyntheticNativeController() })
        defer { service.stop() }
        let list = #"{"op":"list"}"#
        let select = #"{"op":"select","ids":["w77-201"],"width":900,"height":600}"#
        func open(_ kind: String, peer: String = "N") throws -> LocalChannel {
            try service.open(peer:peer,kind:kind,number:kind == "control" ? 0 : 201,pid:kind == "control" ? 0 : 77)
        }
        let initial = try open("control")
        try await send(list, to:initial)
        initial.close()
        precondition((try? open("stream")) == nil)
        let preview = try open("frame")
        let png = try await next(preview)
        precondition(png == Data([201,77,3]))
        preview.close()
        precondition((try? open("frame", peer:"Z")) == nil)
        let control = try open("control")
        try await send(list, to:control)
        precondition((try? service.open(peer:"N",kind:"frame",number:202,pid:getpid())) == nil)
        let stale = try await send(#"{"op":"select","ids":["w\#(getpid())-202"],"width":900,"height":600}"#,to:control)
        precondition(stale.states?.first?.viewOnly == true)
        precondition((try? service.open(peer:"N",kind:"stream",number:202,pid:getpid())) == nil)
        try await send(list, to:control)
        try await send(select, to:control)
        let stream = try open("stream")
        let bytes = try await next(stream)
        precondition(bytes == Data([201,77,4]))
        try await send(list, to:control)
        let closed = try await next(stream)
        precondition(closed.isEmpty && (try? open("stream")) == nil)
        service.revoke(peer:"N")
        precondition((try? open("frame")) == nil)
        let denied = try await next(control)
        precondition(denied.isEmpty && (try? open("stream")) == nil)
        print("Native control-pipe grants survive selection, expire on relist and reject revoked peers")
    }
}
