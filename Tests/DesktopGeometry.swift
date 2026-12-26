import CoreGraphics

@main struct GeometryTests {
    static func main() {
        let size = CGSize(width: 3840, height: 2160)
        func fit(_ w: CGFloat, _ h: CGFloat) -> DesktopGeometry {
            DesktopGeometry(pixels: size, bounds: CGRect(x: 0, y: 0, width: w, height: h))!
        }

        let retina = fit(1920, 1080)
        precondition(retina.viewport.size == CGSize(width: 1920, height: 1080))
        precondition(retina.position(CGPoint(x: 500, y: 420))! == (1000, 840))
        precondition(retina.position(CGPoint(x: 1919.5, y: 1079.5))! == (3839, 2159))
        precondition(retina.position(CGPoint(x: 1920, y: 1079.5)) == nil)

        let wide = fit(2000, 900)
        precondition(wide.viewport == CGRect(x: 200, y: 0, width: 1600, height: 900))
        precondition(wide.position(CGPoint(x: 199, y: 44)) == nil)
        precondition(wide.position(CGPoint(x: 200, y: 0))! == (0, 0))
        precondition(wide.position(CGPoint(x: 1800, y: 100)) == nil)
        precondition(wide.position(CGPoint(x: 2000, y: -4), dragging: true)! == (3839, 0))

        let tall = fit(1280, 960)
        precondition(tall.viewport == CGRect(x: 0, y: 120, width: 1280, height: 720))
        precondition(tall.position(CGPoint(x: 0, y: 119)) == nil)
        precondition(tall.position(CGPoint(x: 10, y: 840)) == nil)
        precondition(tall.position(CGPoint(x: 640, y: 480))! == (1920, 1080))
        precondition(tall.position(CGPoint(x: -4, y: 990), dragging: true)! == (0, 2159))
        precondition(fit(1920, 1082).viewport.origin.y == 1)
        precondition(DesktopGeometry(pixels: size, bounds: .zero) == nil)
        precondition(DesktopGeometry(pixels: .zero, bounds: tall.viewport) == nil)
        precondition(tall.position(CGPoint(x: CGFloat.nan, y: 0), dragging: true) == nil)
        print("Desktop aspect fit, Retina coordinates, bars and drag edges passed")
    }
}
