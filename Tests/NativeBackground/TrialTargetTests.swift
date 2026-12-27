import Foundation

@main struct TrialTargetTests {
    static func main() {
        precondition(TrialTarget(rawValue: "com.google.antigravity-ide") == .ide)
        precondition(TrialTarget(rawValue: "com.google.antigravity") == .antigravity)
        let search = TrialTarget.feishu
        precondition(search.markerMatches("ppf7264", count:7))
        precondition(!search.markerMatches("ppf7264 ", count:7))
        precondition(!search.markerMatches("ppf7264", count:6))
        precondition(!TrialTarget.ide.markerMatches("ppf7264", count:7))
        precondition(TrialTarget.ide.markerMatches("ppi6391", count:7))
        precondition(!TrialTarget.antigravity.markerMatches("ppi6391", count:7))
        precondition(search.matches(role:"AXTextField", subrole:"AXSearchField", hints:["搜索"]))
        for role in ["AXTextArea","AXTextField","AXComboBox"] {
            precondition(!search.matches(role:role, subrole:nil, hints:["搜索"]))
        }
        precondition(!search.matches(role:"AXTextField", subrole:"AXSecureTextField", hints:["搜索"]))
        precondition(!search.matches(role:"AXSearchField", subrole:nil, hints:["Search messages"]))
        for app in [TrialTarget.antigravity, .ide] {
            func test(_ title: String, _ field: String?, _ window: String? = nil) -> Bool {
                app.matches(role:"AXTextArea",subrole:nil,hints:["Editor content"],windowTitle:title,
                            windowDocument:window,fieldDocument:field)
            }
            precondition(test("● Untitled-1 — Editor","untitled:Untitled-1"))
            precondition(test("Untitled-1 - Antigravity IDE","untitled:Untitled-1"))
            precondition(test("未命名-2","untitled:未命名-2"))
            precondition(!test("Untitled-1",nil))
            precondition(!test("Untitled-1","file:///Untitled-1"))
            precondition(!test("Untitled-1","untitled:Untitled-1","file:///Untitled-1"))
            precondition(!test("Untitled-1.txt","untitled:Untitled-1"))
            precondition(!test("Untitled-1","untitled:Untitled-2"))
        }
        print("Separate app identities, search roles, scratch document binding and false matches passed.")
    }
}
