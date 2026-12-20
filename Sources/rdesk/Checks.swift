import CoreMedia
import Foundation
import QuartzCore
import VideoToolbox

/// What this Mac's video hardware can do, measured once, the first time it is asked.
/// The server decides how to encode from these and from what the viewer says it can decode.
enum VideoChecks {
    struct Encoder {
        /// Strips that settle are sent again from an encoder that works to a quality. Intel
        /// Macs do that in software, at hundreds of milliseconds a strip: too slow.
        var sharp = false
        /// 4:4:4 colour: full colour detail, so coloured text stays clean. Hardware only.
        var full444 = false
        var summary = ""
    }

    static let encoder = checkEncoder()

    /// Whether this Mac decodes 4:4:4 HEVC in hardware (Apple silicon does; Intel only in
    /// software, far too slowly for a whole screen).
    static let decodes444 = checkDecoder()

    /// Encodes a few frames of a test strip each way and times them.
    private static func checkEncoder() -> Encoder {
        let w = 3840, h = 368
        func time(_ format: OSType, quality: Double?) -> Double? {
            guard let s = StripEncoder.makeSession(width: w, height: h, format: format, bitrate: 50_000_000, quality: quality) else { return nil }
            defer { VTCompressionSessionInvalidate(s) }
            var times: [Double] = []
            var first: CMSampleBuffer?
            for i in 0..<6 {
                guard let pixels = testStrip(w, h, format, frame: i) else { return nil }
                let done = DispatchSemaphore(value: 0)
                var ok = false
                let t0 = CACurrentMediaTime()
                let status = VTCompressionSessionEncodeFrame(
                    s, imageBuffer: pixels, presentationTimeStamp: CMTime(value: Int64(i), timescale: 60), duration: .invalid,
                    frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary, infoFlagsOut: nil
                ) { status, _, out in
                    ok = status == noErr && out?.dataBuffer != nil
                    if i == 0 { first = out }
                    done.signal()
                }
                guard status == noErr else { return nil }
                VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
                guard done.wait(timeout: .now() + 3) == .success, ok else { return nil }
                times.append(CACurrentMediaTime() - t0)
            }
            // Some encoders take 4:4:4 in and send 4:2:0 out: see what comes out.
            guard let first, decodedFormat(first, hardware: false) == format else { return nil }
            return times.dropFirst().sorted()[2]   // the first warms up
        }
        let fast = time(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, quality: nil)
        let sharp = time(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, quality: 0.85)
        let fast444 = time(kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, quality: nil)
        let sharp444 = time(kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, quality: 0.85)
        var e = Encoder()
        if let fast {
            e.sharp = sharp.map { $0 < max(0.04, fast * 3) } ?? false
            // 4:4:4 must keep up in the modes this Mac will use.
            e.full444 = fast444.map { $0 < fast * 1.5 + 0.003 } ?? false
            if e.sharp, let sharp { e.full444 = e.full444 && (sharp444.map { $0 < sharp * 1.5 + 0.003 } ?? false) }
        }
        func ms(_ t: Double?) -> String { t.map { String(format: "%.1f ms", $0 * 1000) } ?? "no" }
        e.summary = "encoder check, a \(w)x\(h) keyframe: fast \(ms(fast)), sharp \(ms(sharp)), 4:4:4 fast \(ms(fast444)), 4:4:4 sharp \(ms(sharp444))"
            + " -> sharp mode \(e.sharp ? "on" : "off"), 4:4:4 \(e.full444 ? "on" : "off")"
        return e
    }

    /// Something like a screen of text: fine detail in brightness and colour, a little
    /// different each frame.
    private static func testStrip(_ w: Int, _ h: Int, _ format: OSType, frame: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, format, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        var seed = UInt32(frame * 7919 + 1)
        for plane in 0..<CVPixelBufferGetPlaneCount(pb) {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let row = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(pb, plane) {
                for x in 0..<row {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let glyph = (x / 9 + y / 18) % 3 == 0 && seed >> 29 != 0
                    base[y * row + x] = plane == 0 ? (glyph ? 220 : 40) : (glyph ? UInt8(truncatingIfNeeded: 96 + (x / 120) % 64) : 128)
                }
            }
        }
        return pb
    }

    /// A 64x64 grey 4:4:4 keyframe, made on an M3: parameter sets, then the frame.
    private static let sample444: [[UInt8]] = [
        [0x40,0x01,0x0c,0x01,0xff,0xff,0x04,0x08,0x00,0x00,0x03,0x00,0xbe,0x08,0x00,0x00,0x03,0x00,0x00,0x1e,0x15,0xc0,0x90],
        [0x42,0x01,0x01,0x04,0x08,0x00,0x00,0x03,0x00,0xbe,0x08,0x00,0x00,0x03,0x00,0x00,0x1e,0x90,0x02,0x84,0x08,0x38,0x18,0x7c,0x40,0xaf,0x72,0x2c,0xa8,0x80],
        [0x44,0x01,0xc0,0x2c,0xbc,0x14,0xc9],
        [0x00,0x00,0x00,0x3b,0x4e,0x01,0x05,0x32,0x47,0x56,0x4a,0xdc,0x5c,0x4c,0x43,0x3f,0x94,0xef,0xc5,0x11,0x3c,0xd1,0x43,0xa8,0x01,0x00,0x00,0x03,0x00,0x01,0x03,0x00,0x00,0x03,0x00,0x01,0x02,0x00,0x01,0x86,0xa0,0x0b,0x00,0x00,0x03,0x00,0x00,0x03,0x00,0x07,0xf8,0xb4,0x0c,0x03,0x91,0x2b,0x01,0x0d,0xff,0xff,0xff,0xff,0x80,0x00,0x00,0x00,0x1e,0x28,0x01,0xaf,0xa2,0x7c,0xe4,0xc5,0x85,0xff,0xfa,0x39,0xfb,0xbf,0x7a,0xfe,0xf0,0x86,0x2a,0xb6,0xd5,0xfa,0x85,0x26,0xdb,0x75,0x02,0xe5,0x34,0x9c,0x58],
    ]

    /// The pixel format a frame decodes to, which follows its colour format; 0 if it doesn't decode.
    private static func decodedFormat(_ sb: CMSampleBuffer, hardware: Bool) -> OSType {
        guard let fd = sb.formatDescription else { return 0 }
        var session: VTDecompressionSession?
        VTDecompressionSessionCreate(
            allocator: nil, formatDescription: fd,
            decoderSpecification: hardware ? [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary : nil,
            imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
        guard let session else { return 0 }
        defer { VTDecompressionSessionInvalidate(session) }
        var format: OSType = 0
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { _, _, image, _, _ in
            format = image.map(CVPixelBufferGetPixelFormatType) ?? 0
        }
        return format
    }

    private static func checkDecoder() -> Bool {
        // In the form of a .format message's parameter sets.
        var sets = Data([UInt8(sample444.count - 1)])
        for p in sample444.dropLast() { sets.append(contentsOf: [UInt8(p.count >> 8), UInt8(p.count & 0xff)] + p) }
        guard let fd = hevcFormat(from: sets), let sb = hevcSample(Data(sample444.last!), format: fd) else { return false }
        return decodedFormat(sb, hardware: true) == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
    }
}
