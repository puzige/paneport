import AppKit
import ApplicationServices
import CoreVideo
import ImageIO

@main struct Check {
  static func main() {
    signal(SIGPIPE, SIG_IGN)
    guard CGPreflightScreenCaptureAccess() else {
      print("no screen permission")
      exit(2)
    }
    DispatchQueue.global().async {
      do {
        let fixture = CommandLine.arguments[1]
        guard let fixturePID = Int32(CommandLine.arguments[2]) else { exit(3) }
        var observed = [WindowInventory.Record]()
        for _ in 0..<20 {
          Thread.sleep(forTimeInterval: 0.1)
          observed = try WindowInventory.snapshot().filter {
            $0.bundle == fixture && $0.pid == fixturePID
          }
          if observed.count == 2 { break }
        }
        guard observed.count == 2, observed[0].frame == observed[1].frame else {
          print("Expected two on-screen fixture windows at identical bounds")
          exit(4)
        }
        let host = NativeWindows(allowControl: false, discovery: { observed })
        var scope = HostScope()
        guard case .controller(let action) = try scope.request(Data(#"{"op":"list"}"#.utf8)) else {
          exit(3)
        }
        let data = try host.process(action) { _ in preconditionFailure() }
        let reply = try JSONDecoder().decode(ChromeReply.self, from: data)
        try scope.receive(action, reply: reply)
        let items = reply.items ?? []
        precondition(
          items.count == 2 && Set(items.map(\.identity)).count == 2
            && items.allSatisfy { $0.viewOnly == true })
        var colors = [UInt32: Int]()
        for item in items {
          guard item.bundleID == fixture, let pid = item.pid, let number = item.number,
            scope.permits(HostWindow(number: number, pid: pid), video: false),
            NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == fixture
          else { exit(5) }
          var fds = [Int32]([0, 0])
          guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { exit(6) }
          let writer = fds[0]
          DispatchQueue.global().async {
            fixture.withCString { ptr in paneportCapture(writer, number, pid, 3, ptr) }
            close(writer)
          }
          let input = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
          guard let data = try input.readToEnd(), let image = NSBitmapImageRep(data: data),
            let color = image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?
              .usingColorSpace(.sRGB)
          else { exit(7) }
          let difference = color.redComponent - color.blueComponent
          colors[number] = difference > 0.25 ? 1 : difference < -0.25 ? 2 : 0
          precondition(image.pixelsWide == item.width * 2 && image.pixelsHigh == item.height * 2)
        }
        print("Both fully overlapping images isolated", Set(colors.values) == [1, 2])
        guard Set(colors.values) == [1, 2] else { exit(8) }
        let selection: [String: Any] = [
          "op": "select", "ids": items.map(\.id), "width": 1600, "height": 900,
        ]
        let bytes = try JSONSerialization.data(withJSONObject: selection)
        guard case .controller(let select) = try scope.request(bytes) else { exit(15) }
        let selected = try host.process(select) { _ in preconditionFailure() }
        let response = try JSONDecoder().decode(ChromeReply.self, from: selected)
        try scope.receive(select, reply: response)
        precondition(
          response.states?.count == 2 && response.states?.allSatisfy { $0.viewOnly == true } == true
        )
        let done = DispatchGroup()
        for item in items {
          guard item.bundleID == fixture, let pid = item.pid, let number = item.number,
            scope.permits(HostWindow(number: number, pid: pid), video: true),
            NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == fixture
          else { exit(9) }
          var pair = [Int32]([0, 0])
          guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { exit(10) }
          let writer = pair[0]
          let reader = pair[1]
          let expected = colors[number]
          DispatchQueue.global().async {
            fixture.withCString { ptr in paneportCapture(writer, number, pid, 4, ptr) }
            close(writer)
          }
          done.enter()
          DispatchQueue.global().async {
            let handle = FileHandle(fileDescriptor: reader, closeOnDealloc: true)
            let decoder = AVCDecoder()
            defer {
              try? handle.close()
              done.leave()
            }
            do {
              for _ in 0..<12 {
                let header = try readExactly(4, handle)
                let n = header.reduce(0) { ($0 << 8) | Int($1) }
                guard n > 0 && n <= 16_000_000 else { exit(11) }
                let image = try decoder.decodePixel(readExactly(n, handle))
                guard CVPixelBufferGetWidth(image) == item.width * 2,
                  CVPixelBufferGetHeight(image) == item.height * 2
                else { exit(12) }
                precondition(centerColor(image) == expected, "Video switched to a different window")
              }
              print("12 H.264 frames decoded at 2× with the expected window color")
            } catch {
              print("stream failed", type(of: error))
              exit(13)
            }
          }
        }
        guard done.wait(timeout: .now() + 8) == .success else { exit(14) }
        host.release()
        exit(0)
      } catch {
        print("catalog error", type(of: error))
        exit(1)
      }
    }
    RunLoop.current.run()
  }
}

private func readExactly(_ count: Int, _ handle: FileHandle) throws -> Data {
  var data = Data()
  data.reserveCapacity(count)
  while data.count < count {
    guard let next = try handle.read(upToCount: count - data.count), !next.isEmpty else {
      throw CocoaError(.fileReadCorruptFile)
    }
    data.append(next)
  }
  return data
}

private func centerColor(_ pixel: CVPixelBuffer) -> Int {
  guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA,
    CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess
  else { return 0 }
  defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
  guard let start = CVPixelBufferGetBaseAddress(pixel) else { return 0 }
  let offset =
    CVPixelBufferGetHeight(pixel) / 2 * CVPixelBufferGetBytesPerRow(pixel)
    + CVPixelBufferGetWidth(pixel) / 2 * 4
  let p = start.assumingMemoryBound(to: UInt8.self).advanced(by: offset)
  let difference = Int(p[2]) - Int(p[0])
  return difference > 64 ? 1 : difference < -64 ? 2 : 0
}
