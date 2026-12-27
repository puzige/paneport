import CoreGraphics
import Foundation

@main struct PopupGeometry {
    static func main() throws {
        let box = RemoteBox(x: 140, y: 38, width: 900, height: 680)
        let card = RemotePopup(number: 42, box: RemoteBox(x: 537, y: 73, width: 270, height: 100), layer: 0)
        let menu = RemotePopup(number: 43, box: RemoteBox(x: 817, y: 580, width: 280, height: 307), layer: 101)
        let sub = RemotePopup(number: 44, box: RemoteBox(x: 1098, y: 641, width: 114, height: 216), layer: 101)
        let obstacle = RemoteBox(x: 690, y: 130, width: 220, height: 80)
        func layout(_ items: [RemotePopup], active: Bool? = true, blocked: [RemoteBox] = []) -> PopupLayout {
            PopupLayout(RemoteWindow(id: "7", box: box, clear: false, focus: false, active: active,
                                     keyboard: active, popups: items, blocked: blocked, number: 7, pid: 1))
        }
        let page = CGPoint(x: 827, y: 280), tab = CGPoint(x: 565, y: 89)
        let status = RemotePopup(number: 45, box: RemoteBox(x: 139, y: 697, width: 220, height: 22), layer: 0)
        let tip = RemotePopup(number: 46, box: RemoteBox(x: 533, y: 610, width: 56, height: 20), layer: 103)
        for _ in 0..<10 {
            for overlays in [[], [status], [tip, status], [status], [card], []] {
                let state = layout(overlays, blocked: [obstacle])
                precondition(state.active && state.permits(page, source: nil, visible: false))
                precondition(!state.permits(CGPoint(x: 700, y: 150), source: nil, visible: true))
                for overlay in overlays {
                    let point = CGPoint(x: overlay.box.rect.midX, y: overlay.box.rect.midY)
                    precondition(!state.permits(point, source: nil, visible: false))
                    precondition(state.permits(point, source: overlay, visible: true))
                }
            }
        }
        let current = layout([card], blocked: [obstacle])
        precondition(current.active && current.keyboard)
        precondition(current.permits(page, source: nil, visible: false))
        precondition(!current.permits(tab, source: nil, visible: true))
        precondition(!current.permits(tab, source: card, visible: false))
        precondition(current.permits(tab, source: card, visible: true))
        precondition(!current.permits(CGPoint(x: 700, y: 150), source: card, visible: true))
        precondition(!current.permits(CGPoint(x: 900, y: 142), source: nil, visible: false))
        let local = CGRect(x: -700, y: 25, width: 900, height: 680)
        precondition(current.frame(card, on: local) == CGRect(x: -303, y: 570, width: 270, height: 100))
        let chain = layout([sub, menu])
        precondition(chain.permits(CGPoint(x: 1120, y: 801), source: sub, visible: true))
        precondition(!chain.permits(CGPoint(x: 1120, y: 801), source: menu, visible: true))
        precondition(!layout([sub]).active && !layout([card, card]).active)
        precondition(!layout([card], active: false).active && !layout([], active: nil).active)
        precondition(!layout([]).permits(tab, source: card, visible: true))
        precondition(layout([]).permits(tab, source: nil, visible: false))
        let older = try JSONDecoder().decode(RemoteWindow.self, from: Data(
            #"{"id":"7","box":{"x":140,"y":38,"width":900,"height":680},"clear":true,"focus":true,"pid":1,"number":7}"#.utf8))
        precondition(PopupLayout(older).active)
        let bitmap = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.clear(CGRect(x: 0, y: 0, width: 40, height: 30))
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 15, width: 40, height: 15))
        let image = PopupImage(bitmap.makeImage()!)!
        precondition(image.accepts(CGPoint(x: 8, y: 4)))
        precondition(!image.accepts(CGPoint(x: 8, y: 12)))
        precondition(!image.accepts(CGPoint(x: 20, y: 5)))
        print("Retina popup mapping, transparency, occlusion, stale frames, submenus and legacy hosts passed")
    }
}
