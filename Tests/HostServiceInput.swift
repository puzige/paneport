import Foundation

extension HostScope {
    func command(_ line: String, enabled: Bool = false, native: Bool = false) throws -> Command {
        guard case let .controller(command) = try request(Data(line.utf8), directInputEnabled: enabled,
                                                          nativeInputEnabled: native) else {
            preconditionFailure("Expected a controller command")
        }
        return command
    }
}

@MainActor private final class TestInput: HostInputSink {
    var sends = 0, hovers = 0, resets = 0
    var failure: String?
    var hoverCursor: String?
    func send(_ request: HostInputRequest, to state: RemoteWindow) -> String? {
        precondition(state.id == "1" && state.number == 101 && state.pid == 17 && state.active == false)
        if request.action == .hover(x: 0, y: 599) {
            hovers += 1
        } else {
            precondition(request.action == .click(x: 799, y: 0, button: 1, count: 3, mods: 15))
            sends += 1
        }
        return failure
    }
    func reset() { resets += 1 }
}

private let list = #"{"op":"list"}"#
private let select = #"{"op":"select","ids":["1"],"width":1200,"height":800,"directInput":true}"#
private let target = #""id":"1","number":101,"box":{"x":40,"y":40,"width":800,"height":600}"#
private func input(_ fields: String) -> String { #"{"op":"input",\#(target),\#(fields)}"# }
private let click = input(#""kind":"click","x":799,"y":0,"button":1,"count":3,"mods":15"#)
private let hover = input(#""kind":"hover","x":0,"y":599"#)

extension HostTests {
    static func inputScope() throws {
        let item = Item(id:"1", title:"", width:800, height:600, number:101, pid:17)
        let catalog = ChromeReply(states:nil, items:[item], error:nil)
        func report(x: Int = 40, pid: Int32 = 17) -> ChromeReply {
            let state = RemoteWindow(id:"1", box:RemoteBox(x:x,y:40,width:800,height:600),
                                     clear:false, focus:false, active:false, keyboard:false, popups:[],
                                     blocked:[], number:101, pid:pid)
            return ChromeReply(states:[state], items:nil, error:nil)
        }
        var scope = HostScope()
        func read(_ line: String, now: Double = 100.1, enabled: Bool = true) -> HostScope.Request? {
            try? scope.request(Data(line.utf8), directInputEnabled:enabled, now:now)
        }
        try scope.receive(scope.command(list), reply:catalog)
        precondition(read(select) == nil && read(click) == nil)
        try scope.receive(scope.command(list, enabled:true), reply:catalog)
        precondition(read(select, enabled:false) == nil && read(click) == nil)
        for flag in ["0", "1", "true,false", "false", "null", #""true""#] {
            precondition(read(select.replacingOccurrences(of:"true", with:flag)) == nil)
        }
        try scope.receive(scope.command(select, enabled:true), reply:report(), now:100)
        precondition(read(click, enabled:false) == nil && read(click, now:100.6) == nil)
        precondition(read(hover, enabled:false) == nil && read(hover, now:100.6) == nil)
        precondition(read(#"{"op":"focus","id":"1"}"#) == nil)
        let escaped = String(repeating:#"\""#, count:512)
        let valid: [(String, HostInputRequest.Action)] = [
            (hover, .hover(x:0,y:599)),
            (input(#""kind":"hover","x":799,"y":0"#), .hover(x:799,y:0)),
            (click, .click(x:799,y:0,button:1,count:3,mods:15)),
            (input(#""kind":"key","code":36,"mods":4"#), .key(code:36,mods:4)),
            (input(#""kind":"scroll","x":0,"y":599,"dx":-2048,"dy":2048"#), .scroll(x:0,y:599,dx:-2048,dy:2048)),
            (input(#""kind":"text","text":"中文🙂""#), .text("中文🙂")),
            (input(#""kind":"text","text":"\#(escaped)""#), .text(String(repeating:"\"",count:512)))
        ]
        for (line, action) in valid {
            guard case let .input(event, window) = read(line) else { preconditionFailure("Input rejected") }
            precondition(event.action == action && window.pid == 17 && window.number == 101 && event.deadline == nil)
        }
        for (before, after) in [
            (#""id":"1""#, #""id":"2""#), (#""id":"1""#, #""id":1"#),
            ("101","121"), ("101","101.0"), ("101","4294967296"), ("101","true"),
            (#""x":40"#, #""x":41"#), ("800", "801"), ("600","600.0"), ("600","600,\"z\":0"),
            ("799","800"), ("799","-1"), ("799","1e0"), ("799","null"), ("799","true"),
            (#""y":0"#, #""y":600"#), (#""button":1"#, #""button":2"#), ("3,","0,"), ("3,","4,"),
            ("15","16"), ("15","-1"), ("15","15,\"pid\":17"), ("15","15,\"script\":\"bad\"")
        ] {
            precondition(read(click.replacingOccurrences(of:before, with:after)) == nil, "Accepted \(after)")
        }
        for bad in [
            #""kind":"hover","x":0"#, #""kind":"hover","x":-1,"y":0"#,
            #""kind":"hover","x":800,"y":0"#, #""kind":"hover","x":0,"y":600"#,
            #""kind":"hover","x":true,"y":0"#, #""kind":"hover","x":1,"y":1.0"#,
            #""kind":"hover","x":0,"y":0,"mods":0"#, #""kind":"hover","x":1,"y":0,"button":0"#,
            #""kind":"key","code":10,"mods":0"#, #""kind":"key","code":12,"mods":8"#,
            #""kind":"key","code":36"#, #""kind":"key","code":36,"mods":false"#,
            #""kind":"scroll","x":0,"y":599,"dx":2049,"dy":0"#,
            #""kind":"scroll","x":0,"y":599,"dx":0,"dy":0"#,
            #""kind":"text","text":"""#, #""kind":"text","text":"x\u0000y""#,
            #""kind":"text","text":"x\ny""#, #""kind":"text","text":"\#(escaped)z""#,
            #""kind":"text","text":"\#(String(repeating:"中", count:171))""#,
            #""kind":"text","text":"a","mods":0"#, #""kind":"eval""#
        ] { precondition(read(input(bad)) == nil) }
        let poll = try scope.command(#"{"op":"poll"}"#)
        try scope.receive(poll, reply:report(x:41), now:101)
        let moved = click.replacingOccurrences(of:#""x":40"#, with:#""x":41"#)
        precondition(read(click, now:101.1) == nil && read(moved, now:101.1) != nil)
        precondition(read(hover, now:101.1) == nil)
        var disconnected = scope
        disconnected.disconnected()
        precondition(disconnected.directInput == false)
        precondition((try? disconnected.request(Data(moved.utf8), directInputEnabled:true, now:101.1)) == nil)
        precondition((try? scope.receive(poll, reply:report(x:41,pid:18), now:101)) == nil)
        precondition(read(moved, now:101.1) == nil)
    }

    @MainActor static func inputService() async throws {
        var sinks = [TestInput]()
        let server = HostService(makeController: { NativeWindows(discovery: { WindowInventory.mockChrome }) }, makeInput: {
            let sink = TestInput()
            sinks.append(sink)
            return sink
        })
        defer { server.stop() }
        func open(_ peer: String) throws -> LocalChannel {
            try server.open(peer:peer, kind:"control", number:0, pid:0)
        }
        func enable(_ value: Bool) {
            UserDefaults.standard.register(defaults:["directInputEnabled":value])
        }
        enable(false)
        let a = try open("A")
        let disabled = try await send(list, to:a)
        precondition(disabled.directInput == nil && disabled.hover == nil)
        enable(true)
        defer { enable(false) }
        let offered = try await send(list, to:a)
        precondition(offered.directInput == true && offered.hover == nil)
        let legacy = try await send(#"{"op":"select","ids":["1"],"width":1200,"height":800}"#, to:a)
        precondition(legacy.directInput == nil && legacy.hover == nil && legacy.states?.first?.active == true)
        let denied = try await send(click, to:a)
        precondition(denied.error == "unavailable" && sinks[0].sends == 0)
        let deniedHover = try await send(hover, to:a)
        precondition(deniedHover.error == "unavailable" && deniedHover.cursor == nil && sinks[0].hovers == 0)
        try await send(list, to:a)
        let selected = try await send(select, to:a)
        precondition(selected.directInput == true && selected.hover == true && selected.states?.first?.active == false)
        // Toggling native control must not invalidate an independent Chrome pipe.
        server.nativeInputWillChange()
        UserDefaults.standard.register(defaults:["nativeInputEnabled":true])
        try await send(#"{"op":"poll"}"#, to:a)
        sinks[0].hoverCursor = "hand"
        let accepted = try await send(click, to:a)
        precondition(accepted.done == true && accepted.error == nil && accepted.cursor == nil && sinks[0].sends == 1)
        server.nativeInputWillChange()
        UserDefaults.standard.register(defaults:["nativeInputEnabled":false])
        let afterClick = sinks[0].resets
        for cursor in ["arrow", "hand", "text", "crosshair", "other", nil] {
            sinks[0].hoverCursor = cursor
            let answer = try await send(hover, to:a)
            precondition(answer.done == true && answer.error == nil)
            precondition(answer.cursor == (cursor == "other" ? nil : cursor))
        }
        sinks[0].hoverCursor = "hand"
        sinks[0].failure = "focus"
        let failedHover = try await send(hover, to:a)
        precondition(failedHover.error == "focus" && failedHover.done == nil && failedHover.cursor == nil)
        let stale = try await send(hover.replacingOccurrences(of:"101", with:"102"), to:a)
        precondition(stale.error == "stale" && stale.cursor == nil)
        let invalid = try await send(hover.replacingOccurrences(of:"599", with:"600"), to:a)
        precondition(invalid.error == "unsupported" && invalid.cursor == nil)
        precondition(sinks[0].hovers == 7 && sinks[0].resets == afterClick)
        let failed = try await send(click, to:a)
        precondition(failed.error == "focus" && failed.done == nil && sinks[0].sends == 2)
        enable(false)
        let revoked = try await send(click, to:a)
        precondition(revoked.error == "unavailable" && sinks[0].sends == 2)
        enable(true)
        let stillRevoked = try await send(click, to:a)
        precondition(stillRevoked.error == "unavailable" && sinks[0].sends == 2)
        let b = try open("B")
        let isolated = try await send(click, to:b)
        precondition(isolated.error == "unavailable" && sinks[1].sends == 0)
        try await send(list, to:b)
        let both = select.replacingOccurrences(of:#"["1"]"#, with:#"["1","2"]"#)
        try await send(both, to:b)
        let crossed = click.replacingOccurrences(of:#""id":"1""#, with:#""id":"2""#)
        let mismatched = try await send(crossed, to:b)
        precondition(mismatched.error == "stale" && sinks[1].sends == 0)
        let missed = try await send(click.replacingOccurrences(of:"800", with:"801"), to:b)
        precondition(missed.error == "stale" && sinks[1].sends == 0)
        let bReply = try await send(click, to:b)
        precondition(bReply.done == true && sinks[1].sends == 1)
        try await send(#"{"op":"drop","id":"1"}"#, to:b)
        let afterDrop = try await send(click, to:b)
        precondition(afterDrop.error == "stale" && sinks[1].sends == 1)
        try await send(#"{"op":"release"}"#, to:b)
        let afterRelease = try await send(click, to:b)
        precondition(afterRelease.error == "unavailable" && sinks[1].sends == 1)
        let resets = sinks[0].resets
        let replacement = try open("A")
        let end = try await next(a)
        precondition(end.isEmpty && sinks[0].resets > resets)
        let fresh = try await send(click, to:replacement)
        precondition(fresh.error == "unavailable" && sinks[2].sends == 0)
        try await send(list, to:replacement)
        try await send(select, to:replacement)
        let original = sinks[2].resets
        enable(false)
        server.revokeInput()
        enable(true)
        let revokedHover = try await send(hover, to:replacement)
        precondition(revokedHover.error == "unavailable" && revokedHover.cursor == nil && sinks[2].hovers == 0)
        let reenabled = try await send(click, to:replacement)
        precondition(reenabled.error == "unavailable" && sinks[2].sends == 0 && sinks[2].resets > original)
        try await send(list, to:replacement)
        try await send(select, to:replacement)
        let freshSelection = try await send(click, to:replacement)
        precondition(freshSelection.done == true && sinks[2].sends == 1)
        let before = sinks[2].resets
        server.revoke(peer:"A")
        let eof = try await next(replacement)
        precondition(eof.isEmpty && sinks[2].resets > before)
        print("Direct input validation, negotiation, per-peer isolation and revocation passed")
    }
}

// Both native windows have the same owner. A read-only sibling must not
// inherit control even when the peer has correctly selected both windows.
private final class BackgroundController: WindowController {
    static let catalog = #"""
    {"items":[
      {"id":"w81-301","bundleID":"com.apple.TextEdit","title":"","width":800,"height":600,"pid":81,"number":301,"instance":"A"},
      {"id":"w81-302","bundleID":"com.apple.TextEdit","title":"","width":800,"height":600,"pid":81,"number":302,"instance":"A","viewOnly":true},
      {"id":"1","title":"","width":800,"height":600,"pid":17,"number":101}
    ],"directInput":true,"nativeInput":true,"hover":true}
    """#
    static let controlled = #"""
    {"id":"w81-301","bundleID":"com.apple.TextEdit","instance":"A","nativeInput":true,
     "box":{"x":-800,"y":20,"width":800,"height":600},"number":301,"pid":81,
     "clear":false,"focus":false,"active":false,"keyboard":false,"popups":[],"blocked":[]}
    """#
    static let readOnly = #"""
    {"id":"w81-302","bundleID":"com.apple.TextEdit","instance":"A","viewOnly":true,
     "box":{"x":0,"y":0,"width":800,"height":600},"number":302,"pid":81,
     "clear":false,"focus":false,"active":false,"keyboard":false,"popups":[],"blocked":[]}
    """#
    static let both = #"{"op":"select","ids":["w81-301","w81-302"],"width":900,"height":600,"nativeInput":true}"#
    static let scroll = #"{"op":"input","id":"w81-301","number":301,"box":{"x":-800,"y":20,"width":800,"height":600},"kind":"scroll","x":15,"y":18,"dx":0,"dy":20}"#
    static let viewScroll = scroll.replacingOccurrences(of:"301",with:"302")
        .replacingOccurrences(of:"-800",with:"0").replacingOccurrences(of:#""y":20"#,with:#""y":0"#)

    func release() {}
    func process(_ command: HostScope.Command, chrome: (Data) throws -> Data) throws -> Data {
        let data: String
        if command.op == "list" {
            data = Self.catalog
        } else {
            precondition(!command.directInput && command.nativeInput)
            let states = command.ids.map { $0 == "w81-301" ? Self.controlled : Self.readOnly }
            data = #"{"states":[\#(states.joined(separator:","))],"directInput":true,"nativeInput":true,"hover":true}"#
        }
        return Data(data.replacingOccurrences(of:"\n",with:"").utf8)
    }
}

@MainActor private final class BackgroundSink: HostInputSink {
    var sends = 0
    func reset() {}
    func send(_ request: HostInputRequest, to state: RemoteWindow) -> String? {
        precondition(request.action == .scroll(x:15, y:18, dx:0, dy:20))
        precondition(state.nativeInput == true && state.id == "w81-301" && state.instance == "A")
        sends += 1
        return nil
    }
}

extension HostTests {
    static func nativeInputScope() throws {
        typealias C = BackgroundController
        let catalog = try JSONDecoder().decode(ChromeReply.self, from: Data(C.catalog.utf8))
        func reply(_ controlled: String) throws -> ChromeReply {
            let data = Data(#"{"states":[\#(controlled),\#(C.readOnly)]}"#.utf8)
            return try JSONDecoder().decode(ChromeReply.self, from:data)
        }
        var scope = HostScope()
        func read(_ command: String, enabled: Bool = true, now: Double = 20.1) -> HostScope.Request? {
            try? scope.request(Data(command.utf8), directInputEnabled:true, nativeInputEnabled:enabled, now:now)
        }
        let legacy = C.both.replacingOccurrences(of:#","nativeInput":true"#,with:"")
        try scope.receive(scope.command(list,enabled:true),reply:catalog)
        precondition(read(C.both) == nil && read(legacy) == nil && read(legacy,enabled:false) != nil)
        let foreground = try scope.command(legacy)
        let desktopState = C.controlled.replacingOccurrences(of:"-800",with:"0")
            .replacingOccurrences(of:#""nativeInput":true"#,with:#""nativeInput":false"#)
        var oldSession = scope
        let unsolicited = try reply(C.controlled)
        precondition((try? oldSession.receive(foreground,reply:unsolicited)) == nil)
        try oldSession.receive(foreground,reply:reply(desktopState))
        let focus = Data(#"{"op":"focus","id":"w81-301"}"#.utf8)
        precondition((try? oldSession.request(focus,nativeInputEnabled:true)) == nil)
        let offered = try scope.command(list,enabled:true,native:true)
        try scope.receive(offered,reply:catalog)
        precondition(read(legacy) == nil && read(legacy,enabled:false) == nil && read(C.both,enabled:false) == nil)
        let view = C.both.replacingOccurrences(of:#""w81-301","#,with:"")
        precondition(read(view) == nil && read(view.replacingOccurrences(of:#","nativeInput":true"#,with:"")) != nil)
        for bad in ["false","1","null",#""true""#,#"true,"directInput":true"#] {
            precondition(read(C.both.replacingOccurrences(of:"true",with:bad)) == nil)
        }
        for bad in [legacy,C.both] {
            precondition(read(bad.replacingOccurrences(of:"w81-302",with:"1")) == nil)
            precondition(read(bad.replacingOccurrences(of:"w81-301",with:"1")) == nil)
        }
        precondition(read(C.both.replacingOccurrences(of:"nativeInput",with:"directInput")) == nil)
        precondition(read(select) != nil) // Pure Chrome still negotiates its own capability.
        let chosen = try scope.command(C.both,native:true)
        precondition(chosen.nativeInput && !chosen.directInput)
        let downgraded = try reply(desktopState)
        var copy = scope
        precondition((try? copy.receive(chosen,reply:downgraded)) == nil)
        for (before,after) in [
            (#""nativeInput":true"#,#""nativeInput":false"#),
            (#""instance":"A""#,#""instance":"B""#),
            (#""active":false"#,#""active":true"#),
            (#""focus":false"#,#""focus":true"#),
            (#""keyboard":false"#,#""keyboard":true"#),
            (#""popups":[]"#,#""popups":[{"number":311,"layer":101,"box":{"x":40,"y":50,"width":100,"height":40}}]"#)
        ] {
            var copy = scope
            let forged = try reply(C.controlled.replacingOccurrences(of:before,with:after))
            precondition((try? copy.receive(chosen,reply:forged)) == nil)
            precondition(!copy.permits(HostWindow(number:301,pid:81),video:true) && copy.popups.isEmpty)
        }
        try scope.receive(chosen,reply:reply(C.controlled),now:20)
        precondition(scope.nativeInput && !scope.directInput && scope.popups.isEmpty)
        precondition(read(C.scroll) != nil && read(C.viewScroll) == nil && read(C.scroll,enabled:false) == nil)
        for (fields, expected) in [
            (#""kind":"click","x":10,"y":20,"count":1,"button":0,"mods":0"#,
             HostInputRequest.Action.click(x:10,y:20,button:0,count:1,mods:0)),
            (#""kind":"text","text":"中文""#, .text("中文")),
            (#""kind":"key","code":0,"mods":8"#, .key(code:0,mods:8))
        ] {
            let payload = C.scroll.replacingOccurrences(of:#""kind":"scroll","x":15,"y":18,"dx":0,"dy":20"#, with:fields)
            guard case let .input(event, state) = read(payload) else { preconditionFailure("Rejected native action") }
            precondition(event.action == expected && state.nativeInput == true && event.deadline == 20.6)
        }
        precondition(read(C.scroll,now:20.6) == nil && read(C.scroll.replacingOccurrences(of:"-800",with:"0")) == nil)
        for op in [#"{"op":"focus","id":"w81-301"}"#,#"{"op":"size","id":"w81-301","width":800,"height":500}"#,
                   #"{"op":"pan","id":"w81-301","x":0}"#] { precondition(read(op) == nil) }
        let poll = try scope.command(#"{"op":"poll"}"#,native:true)
        precondition(poll.nativeInput)
        try scope.receive(poll,reply:reply(C.controlled),now:21)
        guard case let .input(refreshed, _) = read(C.scroll,now:21.1) else { preconditionFailure() }
        precondition(refreshed.deadline == 21.6)
        scope.disconnected()
        precondition(!scope.nativeInput && read(C.scroll,now:21.1) == nil)
    }

    @MainActor static func nativeInputService() async throws {
        typealias C = BackgroundController
        var sinks = [BackgroundSink]()
        let server = HostService(makeController:{ C() },makeInput:{
            let sink = BackgroundSink()
            sinks.append(sink)
            return sink
        })
        func enable(_ value: Bool) {
            UserDefaults.standard.register(defaults:["nativeInputEnabled":value,"directInputEnabled":false])
        }
        enable(false)
        defer { server.stop(); enable(false) }
        let a = try server.open(peer:"A",kind:"control",number:0,pid:0)
        let disabled = try await send(list,to:a)
        precondition(disabled.nativeInput == nil && disabled.directInput == nil && disabled.hover == nil)
        enable(true)
        let offered = try await send(list,to:a)
        precondition(offered.nativeInput == true && offered.directInput == nil && offered.hover == nil)
        let selected = try await send(C.both,to:a)
        precondition(selected.nativeInput == true && selected.directInput == nil)
        let b = try server.open(peer:"B",kind:"control",number:0,pid:0)
        let other = try await send(C.scroll,to:b)
        precondition(other.error == "unavailable" && sinks[1].sends == 0)
        let poll = try await send(#"{"op":"poll"}"#,to:a)
        precondition(poll.nativeInput == nil && poll.directInput == nil && poll.hover == nil)
        server.revokeInput() // Disabling Chrome does not revoke the native selection.
        let accepted = try await send(C.scroll,to:a)
        precondition(accepted.done == true && sinks[0].sends == 1)
        let denied = try await send(C.viewScroll,to:a)
        precondition(denied.error == "stale" && sinks[0].sends == 1)
        enable(false)
        let disabledInput = try await send(C.scroll,to:a)
        precondition(disabledInput.error == "unavailable")
        enable(true)
        try await send(#"{"op":"poll"}"#,to:a)
        let revoked = try await send(C.scroll,to:a)
        precondition(revoked.error == "unavailable" && sinks[0].sends == 1)
        try await send(list,to:a)
        try await send(C.both,to:a)
        let restored = try await send(C.scroll,to:a)
        precondition(restored.done == true && sinks[0].sends == 2)
        try await send(list,to:b)
        try await send(C.both,to:b)
        try await send(#"{"op":"drop","id":"w81-301"}"#,to:a)
        let stale = try await send(C.scroll,to:a)
        precondition(stale.error == "stale" && sinks[0].sends == 2)
        server.nativeInputWillChange()
        enable(false)
        let end = try await next(b)
        precondition(end.isEmpty)
        let retained = try await send(#"{"op":"poll"}"#,to:a)
        precondition(retained.states?.first?.viewOnly == true)
        print("Native background negotiation, isolated grants, expiry, opt-out, drop and revocation passed")
    }
}
