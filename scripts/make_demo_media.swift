// Generates demo "class recordings" (slides + speech-like audio with pauses) for screenshots
// and for trying the editor. Usage: swift scripts/make_demo_media.swift <folder>
import AppKit
import AVFoundation

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

struct Demo { let name: String; let title: String; let bullets: [String]; let seconds: Double; let video: Bool; let hue: CGFloat; let created: Date }
let now = Date()
let demos = [
    Demo(name: "Biology — Week 4 Photosynthesis", title: "Photosynthesis", bullets: ["Light reactions in the thylakoid", "Calvin cycle fixes CO₂", "ATP and NADPH carry energy", "Why leaves are green"], seconds: 75, video: true, hue: 0.33, created: now.addingTimeInterval(-3600 * 2)),
    Demo(name: "Calculus II — Integration by Parts", title: "∫ u dv = uv − ∫ v du", bullets: ["Choose u with LIATE", "Example: ∫ x eˣ dx", "Tabular method", "When to stop"], seconds: 60, video: true, hue: 0.6, created: now.addingTimeInterval(-86400)),
    Demo(name: "History Seminar — The Silk Road", title: "The Silk Road", bullets: ["Trade routes 130 BCE – 1453", "Ideas travelled with goods", "Samarkand and Baghdad", "Discussion questions"], seconds: 50, video: true, hue: 0.08, created: now.addingTimeInterval(-86400 * 3)),
    Demo(name: "Arabic Grammar — Lesson 12", title: "", bullets: [], seconds: 45, video: false, hue: 0, created: now.addingTimeInterval(-86400 * 5)),
]

func slide(_ d: Demo, page: Int, width: Int, height: Int) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ns
    NSColor(calibratedWhite: 0.97, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: width, height: height).fill()
    NSColor(calibratedHue: d.hue, saturation: 0.55, brightness: 0.75, alpha: 1).setFill()
    NSRect(x: 0, y: height - 14, width: width, height: 14).fill()
    let titleAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 76, weight: .bold), .foregroundColor: NSColor(calibratedWhite: 0.12, alpha: 1)]
    (d.title as NSString).draw(at: NSPoint(x: 120, y: height - 220), withAttributes: titleAttrs)
    let bodyAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 44, weight: .regular), .foregroundColor: NSColor(calibratedWhite: 0.25, alpha: 1)]
    for (i, b) in d.bullets.prefix(page + 1).enumerated() {
        NSColor(calibratedHue: d.hue, saturation: 0.6, brightness: 0.7, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 130, y: height - 340 - i * 100 + 14, width: 18, height: 18)).fill()
        (b as NSString).draw(at: NSPoint(x: 180, y: height - 340 - i * 100), withAttributes: bodyAttrs)
    }
    let footer: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor.secondaryLabelColor]
    ("\(d.name.components(separatedBy: " — ").first ?? "")  ·  \(page + 1)/\(d.bullets.count)" as NSString).draw(at: NSPoint(x: 120, y: 60), withAttributes: footer)
    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()!
}

/// Speech-like audio: voiced bursts (several harmonics, syllable-rate wobble) separated by pauses.
func speechSamples(seconds: Double, sampleRate: Double, seed: UInt64) -> [Float] {
    var rng = seed
    func rand() -> Double { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return Double(rng >> 11) / Double(1 << 53) }
    let n = Int(seconds * sampleRate)
    var out = [Float](repeating: 0, count: n)
    var t = 0.4
    while t < seconds {
        let talk = 1.5 + rand() * 4.5
        let pitch = 110 + rand() * 60
        let start = Int(t * sampleRate), end = min(n, Int((t + talk) * sampleRate))
        for i in start..<end {
            let s = Double(i) / sampleRate
            let env = 0.5 + 0.5 * sin(2 * .pi * (3.5 + rand() * 0.01) * s)
            let fade = min(1, Double(i - start) / 800, Double(end - i) / 800)
            let v = sin(2 * .pi * pitch * s) * 0.5 + sin(2 * .pi * pitch * 2 * s) * 0.25 + sin(2 * .pi * pitch * 3.1 * s) * 0.12
            out[i] = Float(v * env * fade * 0.45) + Float((rand() - 0.5) * 0.002)
        }
        t += talk
        let pause = rand() < 0.35 ? 1.2 + rand() * 2.5 : 0.25 + rand() * 0.4
        let ps = Int(t * sampleRate), pe = min(n, Int((t + pause) * sampleRate))
        if ps < pe { for i in ps..<pe { out[i] = Float((rand() - 0.5) * 0.002) } }
        t += pause
    }
    return out
}

func audioBuffer(_ samples: ArraySlice<Float>, sampleRate: Double, pts: CMTime) -> CMSampleBuffer {
    var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                           mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
    var fmt: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt)
    let bytes = samples.count * 4
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    Array(samples).withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes) }
    var sb: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: fmt!, sampleCount: samples.count, presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &sb)
    return sb!
}

for (index, d) in demos.enumerated() {
    let url = folder.appendingPathComponent(d.name).appendingPathExtension(d.video ? "mov" : "m4a")
    try? FileManager.default.removeItem(at: url)
    let writer = try! AVAssetWriter(outputURL: url, fileType: d.video ? .mov : .m4a)
    let w = 1920, h = 1080, fps = 10
    var vInput: AVAssetWriterInput?
    var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    if d.video {
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: h,
                                                                       AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 1_200_000]])
        writer.add(i); vInput = i
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
    }
    let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000])
    writer.add(aInput)
    writer.startWriting(); writer.startSession(atSourceTime: .zero)

    // Interleave video and audio by timestamp: AVAssetWriter waits for every track to keep up,
    // so feeding one track to the end first would stall forever.
    let samples = speechSamples(seconds: d.seconds, sampleRate: 48_000, seed: UInt64(index + 7))
    let pages = max(1, d.bullets.count)
    let images = d.video ? (0..<pages).map { slide(d, page: $0, width: w, height: h) } : []
    let frames = d.video ? Int(d.seconds) * fps : 0
    var f = 0, offset = 0
    while f < frames || offset < samples.count {
        let videoTime = Double(f) / Double(fps)
        let audioTime = Double(offset) / 48_000
        if f < frames && (videoTime <= audioTime || offset >= samples.count), let vInput, let adaptor {
            while !vInput.isReadyForMoreMediaData { usleep(500) }
            let page = min(pages - 1, f * pages / frames)
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            CVPixelBufferLockBaseAddress(pb!, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb!), width: w, height: h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb!),
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            ctx.draw(images[page], in: CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(NSColor.systemRed.withAlphaComponent(0.8).cgColor)
            ctx.fillEllipse(in: CGRect(x: 900 + 500 * sin(videoTime * 0.4), y: 500 + 200 * cos(videoTime * 0.3), width: 22, height: 22))
            CVPixelBufferUnlockBaseAddress(pb!, [])
            adaptor.append(pb!, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: CMTimeScale(fps)))
            f += 1
            if f == frames { vInput.markAsFinished() }
        } else {
            while !aInput.isReadyForMoreMediaData { usleep(500) }
            let end = min(samples.count, offset + 4800)
            aInput.append(audioBuffer(samples[offset..<end], sampleRate: 48_000, pts: CMTime(value: CMTimeValue(offset), timescale: 48_000)))
            offset = end
            if offset >= samples.count { aInput.markAsFinished() }
        }
    }
    let sema = DispatchSemaphore(value: 0)
    writer.finishWriting { sema.signal() }
    sema.wait()
    try? FileManager.default.setAttributes([.creationDate: d.created, .modificationDate: d.created], ofItemAtPath: url.path)
    print("\(writer.status == .completed ? "✓" : "✗") \(url.lastPathComponent)")
}
