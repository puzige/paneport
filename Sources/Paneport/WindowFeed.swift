import Foundation
import CoreVideo
import CoreGraphics
import ImageIO
import os

// Decode every dependent frame, but keep only the newest output while the UI
// thread is painting. One mailbox per stream, never shared across restarts.
private final class LatestPixel: @unchecked Sendable {
    private let lock = NSLock()
    private var pixel: CVPixelBuffer?
    func offer(_ value: CVPixelBuffer) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let empty = pixel == nil
        pixel = value
        return empty
    }
    func take() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        defer { pixel = nil }
        return pixel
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

private func readStill(_ handle: FileHandle, width: Int, height: Int) throws -> CVPixelBuffer? {
    var data = Data()
    while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty {
        guard data.count + chunk.count <= width * height * 5 + 1_048_576 else { return nil }
        data.append(chunk)
    }
    guard data.starts(with: [137,80,78,71,13,10,26,10]), data.count > 24,
          data[16..<20].reduce(0, { ($0 << 8) | Int($1) }) == width,
          data[20..<24].reduce(0, { ($0 << 8) | Int($1) }) == height,
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          image.width == width, image.height == height else { return nil }

    var result: CVPixelBuffer?
    let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &result) == 0,
          let result, CVPixelBufferLockBaseAddress(result, []) == 0 else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(result, []) }
    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    guard let context = CGContext(data: CVPixelBufferGetBaseAddress(result), width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(result),
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info) else { return nil }
    context.setBlendMode(.copy)
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return result
}

@MainActor final class WindowFeed {
    private let endpoint: Endpoint

    init(endpoint: Endpoint) { self.endpoint = endpoint }

    private var video: LocalChannel?
    private var still: LocalChannel?
    private var idle: Task<Void, Never>?
    private var serial = 0
    private var lastVideo: TimeInterval = 0

    private func launch(_ command:String, kind:String, id:UInt32, pid:Int32) throws -> LocalChannel {
        if endpoint.peerID != nil {
            return try DeviceCenter.shared.open(endpoint,kind:kind,number:id,pid:pid)
        }
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = endpoint.sshArguments + [command]
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardOutput = pipe
        try p.run()
        return LocalChannel(read:pipe.fileHandleForReading) { if p.isRunning { p.terminate() } }
    }

    func stop() {
        idle?.cancel(); idle = nil
        for p in [video, still] {
            p?.close()
        }
        video = nil
        still = nil
    }

    func start(id: UInt32, pid: Int32, width: Int, height: Int,
               onFrame: @escaping @MainActor (CVPixelBuffer) -> Void,
               onFailure: @escaping @MainActor () -> Void) {
        stop()
        guard id > 0, pid > 0, width > 0, height > 0, width <= 20_000_000 / height else {
            onFailure(); return
        }
        let root = "\"$HOME/Library/Application Support/LoomRetina\""
        guard let p = try? launch("exec \(root)/stream \(id) \(pid)",kind:"stream",id:id,pid:pid) else {
            onFailure(); return
        }
        let input=p.read
        video = p
        let mailbox = LatestPixel()
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let decoder = AVCDecoder()
            var decoded = 0
            defer {
                p.close()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.video === p else { return }
                    self.stop()
                    onFailure()
                }
            }
            do {
                while true {
                    let head = try readExactly(4, input)
                    let count = head.reduce(0) { ($0 << 8) | Int($1) }
                    guard count > 0, count <= 16_000_000 else { return }
                    let pixel = try autoreleasepool { try decoder.decodePixel(readExactly(count, input)) }
                    guard CVPixelBufferGetWidth(pixel) == width, CVPixelBufferGetHeight(pixel) == height else { return }
                    // Distinguish a decoded stream from a stale still during diagnostics.
                    // Never include titles, peer identifiers or image data.
                    if decoded < 5 {
                        decoded += 1
                        if decoded == 1 || decoded == 5 {
                            Logger(subsystem: "io.paneport", category: "WindowFeed")
                                .debug("Decoded frame \(decoded, privacy: .public) at \(width, privacy: .public)x\(height, privacy: .public)")
                        }
                    }
                    if mailbox.offer(pixel) {
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.video === p, let latest = mailbox.take() else { return }
                            self.serial &+= 1
                            self.lastVideo = ProcessInfo.processInfo.systemUptime
                            self.scheduleStill(id, pid, width, height, onFrame)
                            onFrame(latest)
                        }
                    }
                }
            } catch { return }
        }
    }

    private func scheduleStill(_ id: UInt32, _ pid: Int32, _ width: Int, _ height: Int,
                               _ onFrame: @escaping @MainActor (CVPixelBuffer) -> Void) {
        guard idle == nil, still == nil else { return }
        idle = Task { [weak self] in
            repeat {
                do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            } while ProcessInfo.processInfo.systemUptime - (self?.lastVideo ?? 0) < 0.35
            guard let self, !Task.isCancelled else { return }
            self.idle = nil
            // Only numeric values enter the command. Check PID and window ID
            // on the host; no full list of titles crosses the connection.
            let command = """
            cd "$HOME/Library/Application Support/LoomRetina" || exit 1
            ./capture list | /usr/bin/python3 -c 'import sys,json; sys.exit(0 if any(int(r["id"])==\(id) and int(r["pid"])==\(pid) for r in json.load(sys.stdin)) else 1)' || exit 1
            exec ./capture frame \(id)
            """
            guard let p = try? self.launch(command,kind:"frame",id:id,pid:pid) else { return }
            let input=p.read
            self.still = p
            let at = self.serial
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let pixel = try? readStill(input, width: width, height: height)
                p.close()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.still === p else { return }
                    self.still = nil
                    if at != self.serial {
                        self.scheduleStill(id, pid, width, height, onFrame)
                    } else if let pixel {
                        onFrame(pixel)
                    }
                }
            }
        }
    }
}
