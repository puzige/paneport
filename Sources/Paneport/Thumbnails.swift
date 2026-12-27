import Foundation
import CoreGraphics
import ImageIO

/// Previews are memory-only. Never guess a window using its title, or accept
/// an ID that the host no longer attributes to the original process.
enum Thumbnails {
    static func read(_ endpoint: Endpoint, number: UInt32, pid: Int32, direct:LocalChannel?=nil) -> CGImage? {
        guard endpoint.valid, number > 0, pid > 0 else { return nil }
        if endpoint.peerID != nil {
            guard let direct else { return nil }
            let timer=DispatchWorkItem { direct.close() }
            DispatchQueue.global().asyncAfter(deadline:.now()+12,execute:timer)
            defer { timer.cancel();direct.close() }
            return try? decode(direct.read)
        }
        let command = """
        cd "$HOME/Library/Application Support/LoomRetina" || exit 1
        ./capture list | /usr/bin/python3 -c 'import sys,json;sys.exit(0 if any(int(r["id"])==\(number) and int(r["pid"])==\(pid) for r in json.load(sys.stdin)) else 1)' || exit 1
        exec ./capture frame \(number)
        """
        let proc = Process(), pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = endpoint.sshArguments + [command]
        proc.standardOutput = pipe
        proc.standardInput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            defer { if proc.isRunning { proc.terminate() } }
            let timer = DispatchWorkItem { if proc.isRunning { proc.terminate() } }
            DispatchQueue.global().asyncAfter(deadline:.now()+12, execute:timer)
            defer { timer.cancel() }
            let output = pipe.fileHandleForReading
            defer { try? output.close() }
            let result=try decode(output)
            guard result != nil else { return nil }
            proc.waitUntilExit()
            return proc.terminationStatus == 0 ? result : nil
        } catch { return nil }
    }

    // Requires the same short-lived paired preview grant as the thumbnail.
    // No SSH fallback, no input channel, no login and no image written to disk.
    static func original(_ channel: LocalChannel) -> CGImage? {
        let timer = DispatchWorkItem { channel.close() }
        DispatchQueue.global().asyncAfter(deadline: .now()+12, execute: timer)
        defer { timer.cancel(); channel.close() }
        return try? decode(channel.read, original: true)
    }

    private static func decode(_ output:FileHandle, original: Bool = false) throws -> CGImage? {
        var data = Data()
        while let chunk = try output.read(upToCount:65536), !chunk.isEmpty {
            guard data.count + chunk.count <= 32*1024*1024 else { return nil }
            data.append(chunk)
        }
        guard data.starts(with:[137,80,78,71,13,10,26,10]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString:Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 20_000_000 / height else { return nil }
        if original {
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately:true] as CFDictionary)
        }
        let options: [CFString:Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceThumbnailMaxPixelSize:800,
            kCGImageSourceShouldCacheImmediately:true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
