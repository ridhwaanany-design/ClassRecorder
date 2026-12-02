@preconcurrency import AVFoundation
import CoreMedia
import XCTest
@testable import ClassRecorder

/// Synthetic media for exercising the pipeline without any capture permission.
enum TestMedia {
    static func tempDir(_ name: String = UUID().uuidString) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ClassRecorderTests-\(name)", isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func pixelBuffer(width: Int, height: Int, luma: UInt8) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb)
        let buffer = pb!
        CVPixelBufferLockBaseAddress(buffer, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for row in 0..<height {
            // Horizontal bands that shift with the frame's luma, so frames differ and aren't uniform.
            memset(y.advanced(by: row * yStride), Int32(UInt8(truncatingIfNeeded: Int(luma) + row / 8)), width)
        }
        let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!
        memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * CVPixelBufferGetHeightOfPlane(buffer, 1))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    /// Interleaved float32 PCM sine.
    static func audioBuffer(frames: Int, channels: Int, sampleRate: Double, frequency: Double,
                            amplitude: Float, startFrame: Int, pts: CMTime) -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let byteCount = frames * channels * 4
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                                           blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                           dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        var samples = [Float](repeating: 0, count: frames * channels)
        for i in 0..<frames {
            let v = amplitude * Float(sin(2 * .pi * frequency * Double(startFrame + i) / sampleRate))
            for c in 0..<channels { samples[i * channels + c] = v }
        }
        samples.withUnsafeBytes { raw in
            _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: byteCount)
        }
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block!,
                                                             formatDescription: format!, sampleCount: frames,
                                                             presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &sb)
        return sb!
    }

    /// Feeds `seconds` of 30 fps video plus mic (mono 440 Hz) and system (stereo 1 kHz) audio
    /// into `writer`, interleaved in timestamp order, calling `events` at each step.
    static func feed(writer: RecordingWriter, start: Double, seconds: Double, width: Int = 640, height: Int = 360,
                     mic: Bool = true, system: Bool = true, video: Bool = true,
                     micAmplitude: ((Double) -> Float)? = nil,
                     events: ((Double) -> Void)? = nil) {
        let fps = 30.0
        let audioFrames = 1024
        let sr = 48_000.0
        var nextVideo = 0
        var nextAudio = 0
        let end = start + seconds
        while true {
            let tv = start + Double(nextVideo) / fps
            let ta = start + Double(nextAudio * audioFrames) / sr
            let t = min(video ? tv : .infinity, (mic || system) ? ta : .infinity)
            if t >= end { break }
            writer.queue.sync {
                events?(t)
                if video && tv <= ta || !(mic || system) {
                    let pb = pixelBuffer(width: width, height: height, luma: UInt8(nextVideo % 200))
                    writer.appendVideo(pixelBuffer: pb, at: CMTime(seconds: tv, preferredTimescale: 600_000))
                    nextVideo += 1
                } else {
                    let pts = CMTime(seconds: ta, preferredTimescale: 600_000)
                    if mic {
                        writer.appendAudio(audioBuffer(frames: audioFrames, channels: 1, sampleRate: sr, frequency: 440,
                                                       amplitude: micAmplitude?(ta - start) ?? 0.5, startFrame: nextAudio * audioFrames, pts: pts), kind: .microphone)
                    }
                    if system {
                        writer.appendAudio(audioBuffer(frames: audioFrames, channels: 2, sampleRate: sr, frequency: 1000,
                                                       amplitude: 0.25, startFrame: nextAudio * audioFrames, pts: pts), kind: .system)
                    }
                    nextAudio += 1
                }
            }
            usleep(1500) // ~3× real time; inputs are real-time so the encoder must keep up
        }
    }

    static func finish(_ writer: RecordingWriter, at t: Double) throws -> URL {
        let exp = XCTestExpectation(description: "finish")
        var result: Result<URL, Error>?
        writer.queue.sync {
            writer.finish(at: CMTime(seconds: t, preferredTimescale: 600_000)) { r in result = r; exp.fulfill() }
        }
        _ = XCTWaiter.wait(for: [exp], timeout: 20)
        return try result!.get()
    }

    /// Per-channel peak (dBFS) of an audio track, optionally within a time range.
    static func channelPeaks(_ url: URL, track index: Int = 0, from: Double? = nil, to: Double? = nil) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        if let from, let to {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600), end: CMTime(seconds: to, preferredTimescale: 600))
        }
        let desc = try await tracks[index].load(.formatDescriptions).first!
        let channels = Int(CMAudioFormatDescriptionGetStreamBasicDescription(desc)!.pointee.mChannelsPerFrame)
        let out = AVAssetReaderTrackOutput(track: tracks[index], outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(out)
        reader.startReading()
        var peaks = [Float](repeating: 0, count: channels)
        while let sb = out.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr)
            let count = length / 4
            ptr!.withMemoryRebound(to: Float.self, capacity: count) { f in
                for i in 0..<count { peaks[i % channels] = max(peaks[i % channels], abs(f[i])) }
            }
        }
        return peaks.map(AudioUtils.decibels)
    }
}
