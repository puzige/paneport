import AppKit

@main struct Basic {
    static func main() throws {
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
