import Foundation
import CoreGraphics

struct Item: Identifiable, Decodable, Hashable {
    let id: String
    let title: String
    let width: Int
    let height: Int
    let number: UInt32?
    let pid: Int32?

    init(id: String, title: String, width: Int, height: Int, number: UInt32? = nil, pid: Int32? = nil) {
        self.id = id
        self.title = title
        self.width = width
        self.height = height
        self.number = number
        self.pid = pid
    }
}

struct RemoteBox: Decodable {
    let x, y, width, height: Int
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    var valid: Bool {
        (540...2048).contains(width) && (340...960).contains(height) &&
            (min(0, 1920 - width)...max(0, 1920 - width)).contains(x) &&
            (0...(1080 - height)).contains(y)
    }
}

struct RemoteWindow: Decodable {
    let id: String
    let box: RemoteBox
    let clear, focus: Bool
    let number: UInt32
    let pid: Int32
}

struct ChromeReply: Decodable {
    var done: Bool? = nil
    let states: [RemoteWindow]?
    let items: [Item]?
    let error: String?
}
