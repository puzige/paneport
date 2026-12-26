import Foundation

// Stand in for the C capture core. A synthetic stream ends only on revoke/close.
func paneportCapture(_ fd: Int32, _ number: UInt32, _ pid: Int32, _ video: Int32) {
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    try? file.write(contentsOf: Data([UInt8(number), UInt8(pid), UInt8(video)]))
    if video != 0 {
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

    static func send(_ command: String, to channel: LocalChannel) async throws {
        try channel.write!.write(contentsOf: Data((command + "\n").utf8))
        let data = try await next(channel)
        _ = try JSONDecoder().decode(ChromeReply.self, from: data)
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
        try scope.receive(scope.request(Data(list.utf8)),
                          reply: ChromeReply(states:nil, items:[item], error:nil), now:100)
        precondition(scope.permits(target, video:false, now:189))
        precondition(!scope.permits(target, video:false, now:190))
        precondition(!scope.permits(target, video:true, now:110))
        for bad in [select, #"{"op":"select","ids":["1","1"],"width":800,"height":600}"#,
                    #"{"op":"select","ids":["1"],"width":true,"height":600}"#] {
            precondition((try? scope.request(Data(bad.utf8))) == nil)
        }
        let service = HostService()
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
        print("Paired host scope, preview expiry, controller isolation, drop and revoke passed")
    }
}
