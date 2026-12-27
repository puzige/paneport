import Foundation

// Positive identification only. The desktop app and IDE can run at once.
// Keep all test targets out of Paneport's product discovery rules.
enum TrialTarget: String, CaseIterable {
    case feishu = "com.electron.lark"
    case antigravity = "com.google.antigravity"
    case ide = "com.google.antigravity-ide"

    var label: String {
        switch self {
        case .feishu: return "Feishu"
        case .antigravity: return "Antigravity"
        case .ide: return "Antigravity IDE"
        }
    }

    static func scratchName(_ title: String) -> String? {
        let cleaned = title.trimmingCharacters(in: CharacterSet(charactersIn: "●• "))
        guard let first = cleaned.components(separatedBy: " — ").first else { return nil }
        let name = first.lowercased()
        guard name.range(of: #"^(untitled|无标题|未命名)-[1-9][0-9]*\z"#, options: .regularExpression) != nil
        else { return nil }
        return name
    }

    // A title by itself cannot distinguish a new buffer from an existing
    // file called Untitled-1, or bind an editor in a split view to that tab.
    func matches(role: String, subrole: String?, hints: [String], windowTitle: String = "",
                 windowDocument: String? = nil, fieldDocument: String? = nil) -> Bool {
        if subrole == "AXSecureTextField" { return false }
        if self == .feishu {
            guard ["AXTextField","AXSearchField","AXComboBox"].contains(role),
                  role == "AXSearchField" || subrole == "AXSearchField" else { return false }
            let labels = ["搜索","全局搜索","搜索飞书","search","global search","search feishu","search lark"]
            return hints.contains { labels.contains($0.lowercased()) }
        }
        guard role == "AXTextArea",
              hints.contains(where: { $0.lowercased().hasPrefix("editor content") || $0.hasPrefix("编辑器内容") }),
              let name = Self.scratchName(windowTitle), let fieldDocument,
              fieldDocument.lowercased() == "untitled:" + name else { return false }
        return windowDocument == nil || windowDocument == "" || windowDocument?.lowercased() == fieldDocument.lowercased()
    }
}
