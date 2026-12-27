import Foundation

// JSONSerialization bridges true, 1 and 1.0 to NSNumber. Only accept integers.
func hostInteger(_ value: Any?) -> Int? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
          !CFNumberIsFloatType(n) else { return nil }
    return Int(n.stringValue)
}

struct HostInputRequest {
    enum Rejection: String, Error { case unavailable, stale }

    enum Action: Equatable {
        case hover(x: Int, y: Int)
        case click(x: Int, y: Int, button: Int, count: Int, mods: Int)
        case key(code: Int, mods: Int)
        case text(String)
        case scroll(x: Int, y: Int, dx: Int, dy: Int)
    }

    let id: String
    let number: UInt32
    let box: RemoteBox
    let action: Action
    let deadline: TimeInterval?

#if HYBRID_TRIAL
    init(id: String, number: UInt32, box: RemoteBox, action: Action) {
        self.id = id
        self.number = number
        self.box = box
        self.action = action
        self.deadline = nil
    }
#endif
}

extension HostInputRequest {
    init(_ fields: [String: Any], for state: RemoteWindow, deadline: TimeInterval? = nil) throws {
        self.deadline = deadline
        let denied = CocoaError(.fileReadNoPermission)
        guard fields["op"] as? String == "input", let kind = fields["kind"] as? String else { throw denied }
        guard state.viewOnly != true, state.validForDisplay, fields["id"] as? String == state.id,
              hostInteger(fields["number"]) == Int(state.number),
              let bounds = fields["box"] as? [String: Any], bounds.count == 4,
              hostInteger(bounds["x"]) == state.box.x, hostInteger(bounds["y"]) == state.box.y,
              hostInteger(bounds["width"]) == state.box.width, hostInteger(bounds["height"]) == state.box.height
        else { throw Rejection.stale }
        id = state.id
        number = state.number
        box = state.box

        var keys: Set<String> = ["op", "id", "number", "box", "kind"]
        func integer(_ name: String, _ range: ClosedRange<Int>) throws -> Int {
            guard let value = hostInteger(fields[name]), range.contains(value) else { throw denied }
            keys.insert(name)
            return value
        }
        switch kind {
        case "hover":
            action = try .hover(x: integer("x", 0...(box.width - 1)), y: integer("y", 0...(box.height - 1)))
        case "click":
            action = try .click(x: integer("x", 0...(box.width - 1)), y: integer("y", 0...(box.height - 1)),
                                button: integer("button", 0...1), count: integer("count", 1...3),
                                mods: integer("mods", 0...15))
        case "key":
            let code = try integer("code", 0...126), mods = try integer("mods", 0...15)
            guard RemoteKeys.symbols[UInt16(code)] != nil,
                  !(code == 12 && mods & 8 != 0) else { throw denied }
            action = .key(code: code, mods: mods)
        case "text":
            keys.insert("text")
            guard let text = fields["text"] as? String, (1...512).contains(text.utf8.count),
                  text.rangeOfCharacter(from: .controlCharacters) == nil else { throw denied }
            action = .text(text)
        case "scroll":
            let dx = try integer("dx", -2048...2048), dy = try integer("dy", -2048...2048)
            guard dx != 0 || dy != 0 else { throw denied }
            action = try .scroll(x: integer("x", 0...(box.width - 1)), y: integer("y", 0...(box.height - 1)),
                                 dx: dx, dy: dy)
        default: throw denied
        }
        guard Set(fields.keys) == keys else { throw denied }
    }
}
