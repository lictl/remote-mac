import CoreMedia
import Foundation

/// Rebuilds `VideoFramePacket → CMSampleBuffer` (also reused on the client decode side).
///
/// Keyframes build and cache a format description from their VPS/SPS/PPS via
/// `CMVideoFormatDescriptionCreateFromHEVCParameterSets` (NALUnitHeaderLength=4); other frames
/// reuse the cached one. NAL data uses AVCC 4-byte length prefixes, so it can go straight to
/// AVSampleBufferDisplayLayer for hardware decoding.
final class HEVCSampleBufferBuilder {
    private var formatDescription: CMFormatDescription?

    func build(from packet: VideoFramePacket) -> CMSampleBuffer? {
        // 1) Keyframe: (re)build the format description from the parameter sets and cache it.
        if !packet.parameterSets.isEmpty {
            if let fmt = makeFormatDescription(from: packet.parameterSets) {
                formatDescription = fmt
            }
        }
        guard let fmt = formatDescription else { return nil }

        // 2) Copy the NAL data into a memory block owned by CoreMedia.
        //    Important: never alias `packet.nalData`'s buffer with kCFAllocatorNull. That memory
        //    dies with the Data and would cause a use-after-free. Allocate an empty block first
        //    (memoryBlock: nil + kCFAllocatorDefault), then copy the bytes in with
        //    ReplaceDataBytes, so the data lives as long as the CMBlockBuffer (and thus the
        //    returned CMSampleBuffer), not the local Data.
        let length = packet.nalData.count
        var block: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,                 // let CoreMedia allocate and own it
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: kCMBlockBufferAssureMemoryNowFlag, // allocate the backing memory now so we can copy in
            blockBufferOut: &block)
        guard createStatus == kCMBlockBufferNoErr, let block else { return nil }

        // Copy the bytes from Data's temporary pointer into the CMBlockBuffer's own memory;
        // releasing the Data afterwards has no effect.
        let copyStatus = packet.nalData.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else {
                // Edge case length == 0: nothing to copy, treat as success.
                return length == 0 ? kCMBlockBufferNoErr : kCMBlockBufferBlockAllocationFailedErr
            }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        // 3) Assemble the CMSampleBuffer with its PTS.
        var sample: CMSampleBuffer?
        let pts = CMTime(value: packet.pts, timescale: 1_000_000)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sizeArr = [length]
        let sampleStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &sizeArr, sampleBufferOut: &sample)
        // PreviewView decides when to display: DisplayImmediately by default (low latency),
        // or a PTS-driven jitter buffer with "Smoother video" on. Here we only carry the real PTS.
        guard sampleStatus == noErr, let sample else { return nil }
        return sample
    }

    private func makeFormatDescription(from parameterSets: [Data]) -> CMFormatDescription? {
        // Collect each parameter set's start pointer into a C array. withUnsafeBytes pointers
        // are only valid inside the closure, so the whole Create call must run inside the
        // nested closures to avoid dangling pointers.
        return withParameterSetPointers(parameterSets) { pointers, sizes in
            var fmt: CMFormatDescription?
            let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: parameterSets.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &fmt)
            return status == noErr ? fmt : nil
        }
    }

    /// Safely exposes `[Data]` as `(pointer array, size array)`; every pointer stays valid while `body` runs.
    private func withParameterSetPointers(
        _ sets: [Data],
        _ body: (_ pointers: [UnsafePointer<UInt8>], _ sizes: [Int]) -> CMFormatDescription?
    ) -> CMFormatDescription? {
        let sizes = sets.map { $0.count }

        func recurse(_ index: Int, _ acc: [UnsafePointer<UInt8>]) -> CMFormatDescription? {
            if index == sets.count {
                return body(acc, sizes)
            }
            return sets[index].withUnsafeBytes { raw -> CMFormatDescription? in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return recurse(index + 1, acc + [base])
            }
        }
        return recurse(0, [])
    }
}
