import Foundation

extension WindowInventory {
    static var mockChrome: [Record] {
        [101, 102].map { Record(pid: 17, number: $0, bundle: "com.google.Chrome",
                                frame: CGRect(x:40, y:40, width:800, height:600), title:"Test") }
    }

    static func testInventory() throws {
        let rect = CGRect(x:35, y:60, width:900, height:700)
        let bundle = "org.example.editor"
        let first = Record(pid:77, number:7, bundle:bundle, frame:rect, title:"A")
        let second = Record(pid:77, number:8, bundle:bundle, frame:rect, title:"")
        let rows = [first, second].map {
            NativeWindows.Surface(pid:$0.pid, number:$0.number, layer:0, frame:rect)
        }
        let both = [Anchor(number:8, frame:rect), Anchor(number:7, frame:rect)]
        let peers = [second, first]
        precondition(ordered(peers, stack:rows).map(\.number) == [7,8])
        precondition(ordered([first,first], stack:rows).isEmpty)
        precondition(ordered([Record(pid:78, number:7, bundle:bundle, frame:rect, title:"B")], stack:rows).isEmpty)
        precondition(binding(first, anchors:both, stack:rows) == 1)
        precondition(binding(second, anchors:both, stack:rows) == 0)
        precondition(!auxiliary(second, peers:peers, anchors:both))
        precondition(auxiliary(second, peers:peers, anchors:[both[1]]))
        precondition(auxiliary(second, peers:peers, anchors:[]))
        precondition(!auxiliary(first, peers:peers, anchors:[]))
        let movingDialog = Anchor(number:7, frame:nil)
        precondition(auxiliary(first, peers:peers, anchors:[movingDialog], excluded: { $0 == 0 }))
        precondition(!auxiliary(first, peers:peers, anchors:[both[0]]))
        let unknown = Anchor(number:nil, frame:rect)
        precondition(!auxiliary(second, peers:peers, anchors:[both[1], unknown]))
        precondition(binding(first, anchors:[unknown], stack:rows) == nil)
        precondition(binding(first, anchors:[unknown], stack:[rows[0]]) == 0)
        precondition(binding(first, anchors:[unknown,unknown], stack:[rows[0]]) == nil)
        precondition(binding(first, anchors:[both[0]], stack:[rows[0]]) == nil)
        precondition(binding(first, anchors:[both[1],both[1]], stack:rows) == nil)
        precondition(binding(first, anchors:[Anchor(number:7, frame:.zero)], stack:rows) == nil)
        precondition(instance(pid:getpid()) != nil && instance(pid:getpid()) == instance(pid:getpid()))
        precondition(instance(pid:0) == nil)
        let list = try HostScope().request(Data(#"{"op":"list"}"#.utf8))
        guard case .controller(let command) = list else { preconditionFailure() }
        let empty = NativeWindows(discovery: { [] })
        let noBrowser = try empty.process(command) { _ in preconditionFailure("No browser in the inventory") }
        let noBrowserResult = try JSONDecoder().decode(ChromeReply.self, from:noBrowser)
        precondition(noBrowserResult.items?.isEmpty == true)
        let controller = NativeWindows(discovery: { mockChrome })
        let unavailable = try controller.process(command) { _ in throw CocoaError(.fileReadNoPermission) }
        let reply = try JSONDecoder().decode(ChromeReply.self, from:unavailable)
        precondition(reply.items?.isEmpty == true)
        let stale = Data(#"{"items":[{"id":"1","width":800,"height":600,"number":101,"pid":16}]}"#.utf8)
        precondition(NativeWindows.browserItems(stale, records:mockChrome).isEmpty)
        print("Inventory order, process lifetime, duplicate frames, exact ID binding and independent discovery passed")
    }
}
