import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

// Decode in wire order. Only discard frames after decoding, since P frames
// may depend on every previous picture back to the last IDR.
final class AVCDecoder {
    enum Invalid: Error { case packet, format, session, picture }
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var sets = [Data]()
    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    private func configure(_ params: [Data]) throws {
        guard params.count == 2 else { throw Invalid.format }
        if params == sets && session != nil { return }
        var desc: CMVideoFormatDescription?
        let status = params[0].withUnsafeBytes { a in
            params[1].withUnsafeBytes { b in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2,
                    parameterSetPointers: [
                        a.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        b.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    ],
                    parameterSetSizes: [a.count, b.count], nalUnitHeaderLength: 4, formatDescriptionOut: &desc
                )
            }
        }
        guard status == noErr, let desc else { throw Invalid.format }
        let size = CMVideoFormatDescriptionGetDimensions(desc)
        guard size.width > 0, size.height > 0, Int64(size.width) * Int64(size.height) <= 20_000_000
        else { throw Invalid.format }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        let spec =
            [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
        let attrs =
            [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey: true,
            ] as CFDictionary
        guard
            VTDecompressionSessionCreate(
                allocator: nil, formatDescription: desc, decoderSpecification: spec,
                imageBufferAttributes: attrs, outputCallback: nil, decompressionSessionOut: &session)
                == noErr
        else { throw Invalid.session }
        format = desc
        sets = params
    }

    func decodePixel(_ bytes: Data) throws -> CVPixelBuffer {
        var sps: Data?
        var pps: Data?
        var sample = Data()
        var i = bytes.startIndex
        while i < bytes.endIndex {
            guard bytes.endIndex - i >= 5 else { throw Invalid.packet }
            let n = bytes[i..<i + 4].reduce(0) { ($0 << 8) | Int($1) }
            guard n > 0, n <= bytes.endIndex - i - 4 else { throw Invalid.packet }
            let end = i + 4 + n
            switch bytes[i + 4] & 31 {
            case 7: sps = Data(bytes[i + 4..<end])
            case 8: pps = Data(bytes[i + 4..<end])
            default: sample.append(bytes[i..<end])
            }
            i = end
        }
        if let sps, let pps { try configure([sps, pps]) }
        guard let format, let session, !sample.isEmpty else { throw Invalid.format }
        var block: CMBlockBuffer?
        let n = sample.count
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: n,
                blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: n, flags: 0,
                blockBufferOut: &block) == noErr, let block
        else { throw Invalid.packet }
        let copied = sample.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n)
        }
        var buffer: CMSampleBuffer?
        guard copied == noErr,
            CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: block, formatDescription: format,
                sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                sampleSizeArray: [n], sampleBufferOut: &buffer) == noErr, let buffer
        else { throw Invalid.packet }
        var result: CVPixelBuffer?
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: buffer, flags: [], infoFlagsOut: nil
        ) {
            code, _, pixel, _, _ in
            if code == noErr, let pixel {
                result = pixel
            }
        }
        guard status == noErr, let result else { throw Invalid.picture }
        return result
    }
}
