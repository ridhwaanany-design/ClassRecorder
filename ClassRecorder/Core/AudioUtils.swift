@preconcurrency import AVFoundation
import CoreMedia

enum AudioUtils {
    struct Level: Equatable {
        var rmsDB: Float
        var peakDB: Float
        static let silent = Level(rmsDB: -160, peakDB: -160)
    }

    static func decibels(_ linear: Float) -> Float {
        linear > 0.000_000_1 ? max(-160, 20 * log10(linear)) : -160
    }

    /// RMS and peak (dBFS) of an LPCM sample buffer: float32, int16 or int32, interleaved or not.
    static func level(of sampleBuffer: CMSampleBuffer) -> Level? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { return nil }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }

        var sizeNeeded = 0
        var status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &sizeNeeded, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard status == noErr, sizeNeeded > 0 else { return nil }

        let raw = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: 16)
        defer { raw.deallocate() }
        let ablPtr = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: ablPtr, bufferListSize: sizeNeeded,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block)
        guard status == noErr else { return nil }

        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bits = asbd.mBitsPerChannel
        var sumSquares: Double = 0
        var peak: Float = 0
        var count = 0

        for buffer in UnsafeMutableAudioBufferListPointer(ablPtr) {
            guard let data = buffer.mData else { continue }
            let bytes = Int(buffer.mDataByteSize)
            if isFloat && bits == 32 {
                let n = bytes / 4
                let p = data.bindMemory(to: Float.self, capacity: n)
                for i in 0..<n { let v = abs(p[i]); sumSquares += Double(v * v); if v > peak { peak = v } }
                count += n
            } else if bits == 16 {
                let n = bytes / 2
                let p = data.bindMemory(to: Int16.self, capacity: n)
                for i in 0..<n { let v = abs(Float(p[i]) / 32768); sumSquares += Double(v * v); if v > peak { peak = v } }
                count += n
            } else if bits == 32 {
                let n = bytes / 4
                let p = data.bindMemory(to: Int32.self, capacity: n)
                for i in 0..<n { let v = abs(Float(p[i]) / 2_147_483_648); sumSquares += Double(v * v); if v > peak { peak = v } }
                count += n
            }
        }
        guard count > 0 else { return .silent }
        let rms = Float(sqrt(sumSquares / Double(count)))
        return Level(rmsDB: decibels(rms), peakDB: decibels(peak))
    }

    /// Same format and timing, all samples zero. Used for "mute mic" so the track stays continuous.
    static func silentCopy(of sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let source = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let length = CMBlockBufferGetDataLength(source)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        var out: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: CMSampleBufferGetNumSamples(sampleBuffer),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
            packetDescriptions: nil, sampleBufferOut: &out)
        return status == noErr ? out : nil
    }

    /// Copy with every timestamp shifted back by `offset`.
    static func retimed(_ sampleBuffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        if offset == .zero { return sampleBuffer }
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        guard count > 0 else { return nil }
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &timings, entriesNeededOut: &count)
        for i in timings.indices {
            timings[i].presentationTimeStamp = timings[i].presentationTimeStamp - offset
            if timings[i].decodeTimeStamp.isValid {
                timings[i].decodeTimeStamp = timings[i].decodeTimeStamp - offset
            }
        }
        var out: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault, sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: count, sampleTimingArray: &timings, sampleBufferOut: &out)
        return status == noErr ? out : nil
    }
}
