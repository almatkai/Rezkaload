import AVFoundation
import CoreMedia

/// Rewraps an MPEG-TS file (H.264 + AAC ADTS) into MP4 without re-encoding.
/// Unsupported codecs throw, leaving the original partials with the caller.
enum MP4Remuxer {
    static func remux(_ source: URL, audio: URL? = nil, to destination: URL,
                      progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        try? FileManager.default.removeItem(at: destination)
        let session = RemuxSession()
        do {
            try await session.run(source: source, audio: audio, destination: destination, progress: progress)
            if audio != nil {
                let tracks = try await AVURLAsset(url: destination).loadTracks(withMediaType: .audio)
                guard !tracks.isEmpty else { throw MediaFailure("В записанном MP4 нет озвучки.") }
            }
        } catch {
            session.writer?.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}

/// One reader per TS file: independent PAT/PMT, PIDs, and timestamp unwrap.
private final class TransportReader {
    enum Selection { case muxed, video, audio }
    private struct PES { var pts: Int64?; var dts: Int64?; var data = Data() }

    private let file: FileHandle
    private let selection: Selection
    let size: Int64
    private(set) var offset: Int64 = 0
    private(set) var ended = false
    private var carry = Data()
    private var pmtPIDs = Set<Int>()
    private var pes: [Int: PES] = [:]
    private var videoPID: Int?
    private var audioPID: Int?
    private(set) var videoFormat: CMVideoFormatDescription?
    private(set) var audioFormat: CMAudioFormatDescription?
    var expectsAudio: Bool { audioPID != nil }
    private var sps: Data?
    private var pps: Data?
    private var pendingVideo: (data: Data, pts: Int64, dts: Int64, key: Bool)?
    private var lastVideoDuration: Int64 = 3750
    var videoQueue: ArraySlice<CMSampleBuffer> = []
    var audioQueue: ArraySlice<CMSampleBuffer> = []
    private(set) var firstVideoPTS: Int64?
    private(set) var firstAudioPTS: Int64?
    private(set) var lastVideoEnd: Int64?
    private var audioCarry = Data()
    private var audioBase: Int64 = 0
    private var audioFrames: Int64 = 0
    private(set) var sampleRate: Int64 = 0
    private var lastTimestamp: [Int: Int64] = [:]

    init(_ source: URL, selection: Selection) throws {
        self.selection = selection
        size = (try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value ?? 0
        file = try FileHandle(forReadingFrom: source)
    }

    deinit { try? file.close() }

    func readChunk() throws {
        try Task.checkCancellation()
        guard !ended else { return }
        // Release consumed chunks instead of retaining old sample buffers via a slice.
        if videoQueue.startIndex > 0 { videoQueue = ArraySlice(Array(videoQueue)) }
        if audioQueue.startIndex > 0 { audioQueue = ArraySlice(Array(audioQueue)) }
        // Split streams need only a little lookahead per input. The muxed path
        // keeps its existing larger reads to find interleaved audio efficiently.
        guard let chunk = try file.read(upToCount: 188 * (selection == .muxed ? 8192 : 256)), !chunk.isEmpty else {
            guard carry.isEmpty else { throw MediaFailure("В MPEG-TS остался неполный пакет.") }
            for pid in pes.keys.sorted() { try flush(pid) }
            try flushPendingVideo()
            ended = true
            return
        }
        let data = carry + chunk
        var index = data.startIndex
        while data.endIndex - index >= 188 {
            guard data[index] == 0x47 else { throw MediaFailure("Повреждённый MPEG-TS: потеряна синхронизация пакетов.") }
            try packet(data[index..<index + 188])
            index += 188
        }
        carry = Data(data[index...])
        offset += Int64(chunk.count)
    }

    // MARK: Transport stream

    private func packet(_ packet: Data.SubSequence) throws {
        let bytes = packet.startIndex
        let start = packet[bytes + 1] & 0x40 != 0
        let pid = Int(packet[bytes + 1] & 0x1F) << 8 | Int(packet[bytes + 2])
        let control = (packet[bytes + 3] >> 4) & 0x3
        var payload = bytes + 4
        if control & 0x2 != 0 { payload += 1 + Int(packet[bytes + 4]) }
        guard control & 0x1 != 0, payload < packet.endIndex else { return }
        let body = packet[payload...]
        if pid == 0 { if start { parsePAT(body) } }
        else if pmtPIDs.contains(pid) { if start { try parsePMT(body) } }
        else if pid == videoPID || pid == audioPID {
            if start {
                try flush(pid)
                pes[pid] = parsePESHeader(body, pid: pid)
            } else if pes[pid] != nil {
                pes[pid]?.data.append(contentsOf: body)
            }
        }
    }

    private func section(_ body: Data.SubSequence) -> Data.SubSequence? {
        guard let pointer = body.first else { return nil }
        let start = body.startIndex + 1 + Int(pointer)
        guard start + 3 <= body.endIndex else { return nil }
        let length = Int(body[start + 1] & 0x0F) << 8 | Int(body[start + 2])
        let end = min(body.endIndex, start + 3 + length - 4)
        return start + 8 <= end ? body[start..<end] : nil
    }

    private func parsePAT(_ body: Data.SubSequence) {
        guard let table = section(body) else { return }
        var index = table.startIndex + 8
        while index + 4 <= table.endIndex {
            let program = Int(table[index]) << 8 | Int(table[index + 1])
            if program != 0 { pmtPIDs.insert(Int(table[index + 2] & 0x1F) << 8 | Int(table[index + 3])) }
            index += 4
        }
    }

    private func parsePMT(_ body: Data.SubSequence) throws {
        guard let table = section(body), table.startIndex + 12 <= table.endIndex else { return }
        let infoLength = Int(table[table.startIndex + 10] & 0x0F) << 8 | Int(table[table.startIndex + 11])
        var index = table.startIndex + 12 + infoLength
        while index + 5 <= table.endIndex {
            let type = table[index]
            let pid = Int(table[index + 1] & 0x1F) << 8 | Int(table[index + 2])
            let esLength = Int(table[index + 3] & 0x0F) << 8 | Int(table[index + 4])
            switch type {
            case 0x1B where selection != .audio && videoPID == nil: videoPID = pid
            case 0x0F where selection != .video && audioPID == nil: audioPID = pid
            case 0x24, 0x10, 0x02, 0x01:
                if selection != .audio, videoPID == nil { throw MediaFailure("MP4 поддерживает только видео H.264 из этого источника.") }
            case 0x03, 0x04, 0x81, 0x87:
                if selection != .video, audioPID == nil { throw MediaFailure("MP4 поддерживает только звук AAC из этого источника.") }
            default: break
            }
            index += 5 + esLength
        }
    }

    private func parsePESHeader(_ body: Data.SubSequence, pid: Int) -> PES? {
        let i = body.startIndex
        guard body.count >= 9, body[i] == 0, body[i + 1] == 0, body[i + 2] == 1 else { return nil }
        let flags = body[i + 7] >> 6
        let headerEnd = i + 9 + Int(body[i + 8])
        guard headerEnd <= body.endIndex else { return nil }
        var result = PES()
        if flags & 0x2 != 0, i + 14 <= body.endIndex { result.pts = unwrap(timestamp(body, at: i + 9), pid: pid) }
        if flags == 0x3, i + 19 <= body.endIndex { result.dts = unwrap(timestamp(body, at: i + 14), pid: pid) }
        result.data.append(contentsOf: body[headerEnd...])
        return result
    }

    private func timestamp(_ data: Data.SubSequence, at i: Int) -> Int64 {
        Int64(data[i] >> 1 & 0x07) << 30 | Int64(data[i + 1]) << 22 | Int64(data[i + 2] >> 1) << 15
            | Int64(data[i + 3]) << 7 | Int64(data[i + 4] >> 1)
    }

    /// 33-bit timestamps wrap after ~26.5 hours; keep them monotonic.
    private func unwrap(_ value: Int64, pid: Int) -> Int64 {
        guard let last = lastTimestamp[pid] else { lastTimestamp[pid] = value; return value }
        let period: Int64 = 1 << 33
        var result = value + (last / period) * period
        if result < last - period / 2 { result += period } else if result > last + period / 2 { result -= period }
        lastTimestamp[pid] = result
        return result
    }

    private func flush(_ pid: Int) throws {
        guard let packet = pes.removeValue(forKey: pid), !packet.data.isEmpty else { return }
        if pid == videoPID { try video(packet) } else if pid == audioPID { try audio(packet) }
    }

    // MARK: H.264

    private func video(_ packet: PES) throws {
        guard let pts = packet.pts else { return }
        let dts = packet.dts ?? pts
        var sample = Data()
        var key = false
        for nal in Self.nalUnits(packet.data) {
            switch nal[nal.startIndex] & 0x1F {
            case 7: if sps == nil { sps = Data(nal) }
            case 8: if pps == nil { pps = Data(nal) }
            case 9, 12: break
            default:
                if nal[nal.startIndex] & 0x1F == 5 { key = true }
                var length = UInt32(nal.count).bigEndian
                sample.append(Data(bytes: &length, count: 4))
                sample.append(contentsOf: nal)
            }
        }
        if videoFormat == nil, let sps, let pps {
            var format: CMVideoFormatDescription?
            let status = sps.withUnsafeBytes { s in
                pps.withUnsafeBytes { p in
                    let pointers = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                        parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4, formatDescriptionOut: &format)
                }
            }
            guard status == noErr else { throw MediaFailure("Не удалось прочитать параметры H.264 (\(status)).") }
            videoFormat = format
        }
        // A decoder cannot start before the first keyframe; skip any leading partial GOP.
        guard !sample.isEmpty, videoFormat != nil, key || firstVideoPTS != nil else { return }
        if firstVideoPTS == nil { firstVideoPTS = pts }
        try flushPendingVideo(nextDTS: dts)
        pendingVideo = (sample, pts, dts, key)
    }

    private func flushPendingVideo(nextDTS: Int64? = nil) throws {
        guard let pending = pendingVideo, let videoFormat else { return }
        if let nextDTS, nextDTS > pending.dts { lastVideoDuration = nextDTS - pending.dts }
        pendingVideo = nil
        lastVideoEnd = max(lastVideoEnd ?? .min, pending.pts + lastVideoDuration)
        let buffer = try Self.sampleBuffer(pending.data, format: videoFormat, timing: CMSampleTimingInfo(
            duration: CMTime(value: lastVideoDuration, timescale: 90_000),
            presentationTimeStamp: CMTime(value: pending.pts, timescale: 90_000),
            decodeTimeStamp: CMTime(value: pending.dts, timescale: 90_000)))
        if !pending.key, let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        videoQueue.append(buffer)
    }

    /// Annex B → NAL units without start codes or trailing zero bytes.
    static func nalUnits(_ data: Data) -> [Data.SubSequence] {
        var units: [Data.SubSequence] = []
        var start: Int?
        var index = data.startIndex
        let end = data.endIndex
        while index + 2 < end {
            if data[index] == 0, data[index + 1] == 0, data[index + 2] == 1 {
                if let start { units.append(trim(data[start..<index])) }
                index += 3
                start = index
            } else { index += 1 }
        }
        if let start, start < end { units.append(trim(data[start..<end])) }
        return units.filter { !$0.isEmpty }
    }

    private static func trim(_ unit: Data.SubSequence) -> Data.SubSequence {
        var end = unit.endIndex
        while end > unit.startIndex, unit[end - 1] == 0 { end -= 1 }
        return unit[unit.startIndex..<end]
    }

    // MARK: AAC

    private func audio(_ packet: PES) throws {
        if let pts = packet.pts, audioCarry.isEmpty { audioBase = pts; audioFrames = 0 }
        var data = audioCarry + packet.data
        audioCarry = Data()
        var frames: [Data] = []
        var index = data.startIndex
        while data.endIndex - index >= 7 {
            guard data[index] == 0xFF, data[index + 1] & 0xF0 == 0xF0 else { index += 1; continue }
            let headerLength = data[index + 1] & 0x01 == 1 ? 7 : 9
            let length = Int(data[index + 3] & 0x03) << 11 | Int(data[index + 4]) << 3 | Int(data[index + 5] >> 5)
            guard length > headerLength else { index += 1; continue }
            guard index + length <= data.endIndex else { break }
            if audioFormat == nil { try makeAudioFormat(data[index..<index + 7]) }
            frames.append(Data(data[(index + headerLength)..<(index + length)]))
            index += length
        }
        audioCarry = Data(data[index...])
        data = Data()
        guard !frames.isEmpty, let audioFormat, sampleRate > 0 else { return }
        let start = CMTimeAdd(CMTime(value: audioBase, timescale: 90_000),
                              CMTime(value: audioFrames * 1024, timescale: CMTimeScale(sampleRate)))
        if firstAudioPTS == nil { firstAudioPTS = audioBase + audioFrames * 1024 * 90_000 / sampleRate }
        var descriptions: [AudioStreamPacketDescription] = []
        var payload = Data()
        for frame in frames {
            descriptions.append(AudioStreamPacketDescription(mStartOffset: Int64(payload.count), mVariableFramesInPacket: 0,
                                                             mDataByteSize: UInt32(frame.count)))
            payload.append(frame)
        }
        audioFrames += Int64(frames.count)
        let block = try Self.blockBuffer(payload)
        var buffer: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: audioFormat,
            sampleCount: frames.count, presentationTimeStamp: start, packetDescriptions: descriptions,
            sampleBufferOut: &buffer)
        guard status == noErr, let buffer else { throw MediaFailure("Не удалось подготовить звук AAC (\(status)).") }
        audioQueue.append(buffer)
    }

    private func makeAudioFormat(_ header: Data.SubSequence) throws {
        let i = header.startIndex
        let objectType = UInt32(header[i + 2] >> 6) + 1
        let frequencyIndex = Int(header[i + 2] >> 2 & 0x0F)
        let channels = UInt32(header[i + 2] & 0x01) << 2 | UInt32(header[i + 3] >> 6)
        let rates: [Int64] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        guard rates.indices.contains(frequencyIndex), channels > 0 else {
            throw MediaFailure("Неподдерживаемые параметры звука AAC.")
        }
        sampleRate = rates[frequencyIndex]
        var description = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: objectType,
            mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: channels,
            mBitsPerChannel: 0, mReserved: 0)
        // The cookie is written verbatim into `esds`, so it must be a full ES_Descriptor
        // around the AudioSpecificConfig; a bare config hides the track from AVFoundation.
        let config = UInt16(objectType) << 11 | UInt16(frequencyIndex) << 7 | UInt16(channels) << 3
        let specific: [UInt8] = [0x05, 2, UInt8(config >> 8), UInt8(config & 0xFF)]
        let decoder: [UInt8] = [0x04, UInt8(13 + specific.count), 0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] + specific
        let cookie: [UInt8] = [0x03, UInt8(3 + decoder.count + 3), 0, 0, 0] + decoder + [0x06, 1, 0x02]
        var format: CMAudioFormatDescription?
        let status = cookie.withUnsafeBytes { bytes in
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0, layout: nil,
                                           magicCookieSize: cookie.count, magicCookie: bytes.baseAddress,
                                           extensions: nil, formatDescriptionOut: &format)
        }
        guard status == noErr else { throw MediaFailure("Не удалось прочитать параметры AAC (\(status)).") }
        audioFormat = format
    }

    private static func blockBuffer(_ data: Data) throws -> CMBlockBuffer {
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block)
        guard status == noErr, let block else { throw MediaFailure("Недостаточно памяти для MP4.") }
        status = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                      offsetIntoDestination: 0, dataLength: data.count) }
        guard status == noErr else { throw MediaFailure("Не удалось скопировать данные для MP4.") }
        return block
    }

    private static func sampleBuffer(_ data: Data, format: CMFormatDescription, timing: CMSampleTimingInfo) throws -> CMSampleBuffer {
        let block = try blockBuffer(data)
        var timing = timing
        var size = data.count
        var buffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                               sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                               sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer)
        guard status == noErr, let buffer else { throw MediaFailure("Не удалось подготовить кадр H.264 (\(status)).") }
        return buffer
    }
}

private final class RemuxSession {
    var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var lastPercent = -1

    func run(source: URL, audio: URL?, destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        if let audio {
            try await runSeparate(video: TransportReader(source, selection: .video), audio: TransportReader(audio, selection: .audio),
                                  destination: destination, progress: progress)
        } else {
            try await runMuxed(TransportReader(source, selection: .muxed), destination: destination, progress: progress)
        }
        try Task.checkCancellation()
        guard let writer else { throw MediaFailure("Не удалось начать запись MP4.") }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? MediaFailure("Не удалось записать MP4.") }
        progress(1)
    }

    private func runMuxed(_ source: TransportReader, destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        while !source.ended {
            try source.readChunk()
            if writer == nil, let format = source.videoFormat, let firstVideo = source.firstVideoPTS {
                let waiting = source.expectsAudio && source.audioFormat == nil
                if !waiting || source.ended || source.videoQueue.count > 240 {
                    try start(destination, video: format, audio: source.audioFormat,
                              first: min(firstVideo, source.firstAudioPTS ?? firstVideo))
                }
            }
            if writer != nil {
                if audioInput == nil { source.audioQueue = [] }
                try await drainMuxed(source)
            }
            report(source, progress: progress)
        }
        guard writer != nil else { throw MediaFailure("В файле нет видео H.264 для MP4.") }
    }

    private func runSeparate(video: TransportReader, audio: TransportReader, destination: URL,
                             progress: @escaping @Sendable (Double) -> Void) async throws {
        while video.videoQueue.isEmpty, !video.ended { try video.readChunk() }
        while audio.audioQueue.isEmpty, !audio.ended { try audio.readChunk() }
        guard let vFormat = video.videoFormat, let firstVideo = video.firstVideoPTS else {
            throw MediaFailure("В файле нет видео H.264 для MP4.")
        }
        guard let aFormat = audio.audioFormat, let firstAudio = audio.firstAudioPTS, !audio.audioQueue.isEmpty else {
            throw MediaFailure("В отдельной дорожке нет звука AAC для MP4.")
        }
        // Both renditions share a clock. Pick the same 33-bit epoch if the
        // chosen audio segment starts just before a PTS wrap.
        let wrap: Int64 = 1 << 33
        let difference = firstVideo - firstAudio
        let shift = ((difference + (difference >= 0 ? wrap / 2 : -wrap / 2)) / wrap) * wrap
        let offset = CMTime(value: shift, timescale: 90_000)
        let startTime = CMTime(value: firstVideo, timescale: 90_000)
        try start(destination, video: vFormat, audio: aFormat, first: firstVideo)
        var sentAudio = false
        while videoInput != nil || audioInput != nil {
            try checkWriter()
            while video.videoQueue.isEmpty, !video.ended { try video.readChunk() }
            if audioInput != nil {
                while audio.audioQueue.isEmpty, !audio.ended { try audio.readChunk() }
            }
            report(video, audio: audio, progress: progress)
            if video.videoQueue.isEmpty, let input = videoInput { input.markAsFinished(); videoInput = nil }
            if audio.audioQueue.isEmpty, let input = audioInput { input.markAsFinished(); audioInput = nil }
            let nextVideo = video.videoQueue.first
            let nextAudio = audioInput == nil ? nil : audio.audioQueue.first
            let audioPTS = nextAudio.map { CMTimeAdd($0.presentationTimeStamp, offset) }
            let endTime = video.ended ? video.lastVideoEnd.map { CMTime(value: $0, timescale: 90_000) } : nil
            if let endTime, let audioPTS, audioPTS >= endTime {
                audioInput?.markAsFinished(); audioInput = nil
                continue
            }
            // Preserve decode order within H.264; prefer the earlier timestamp
            // across tracks, but respect each input's independent backpressure.
            let audioReady = nextAudio != nil && audioInput?.isReadyForMoreMediaData == true
            if let nextVideo, videoInput?.isReadyForMoreMediaData == true,
               !audioReady || audioPTS.map({ nextVideo.decodeTimeStamp <= $0 }) == true {
                try append(video.videoQueue.removeFirst(), to: videoInput)
            } else if audioReady {
                if let sample = try Self.clipAudio(audio.audioQueue.removeFirst(), offset: offset, start: startTime,
                                                   end: endTime, rate: audio.sampleRate) {
                    try append(sample, to: audioInput)
                    sentAudio = true
                }
            } else if videoInput != nil || audioInput != nil {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        guard sentAudio else { throw MediaFailure("В отдельной озвучке нет звука на временной шкале видео.") }
    }

    /// Cut at AAC frame boundaries without shifting the chosen dub relative to video.
    private static func clipAudio(_ buffer: CMSampleBuffer, offset: CMTime, start: CMTime,
                                  end: CMTime?, rate: Int64) throws -> CMSampleBuffer? {
        let count = buffer.numSamples
        let pts = CMTimeAdd(buffer.presentationTimeStamp, offset)
        let frame = CMTime(value: 1024, timescale: CMTimeScale(rate))
        func firstFrame(at time: CMTime) -> Int {
            let samples = CMTimeConvertScale(CMTimeSubtract(time, pts), timescale: frame.timescale, method: .roundTowardPositiveInfinity).value
            if samples <= 0 { return 0 }
            return min(count, Int((samples + 1023) / 1024))
        }
        let lower = firstFrame(at: start)
        let upper = end.map(firstFrame(at:)) ?? count
        guard lower < upper else { return nil }
        var sample = buffer
        if lower != 0 || upper != count {
            var clipped: CMSampleBuffer?
            let code = CMSampleBufferCopySampleBufferForRange(allocator: kCFAllocatorDefault, sampleBuffer: buffer,
                                                              sampleRange: CFRange(location: lower, length: upper - lower),
                                                              sampleBufferOut: &clipped)
            guard code == noErr, let clipped else { throw MediaFailure("Не удалось обрезать озвучку AAC (\(code)).") }
            sample = clipped
        }
        if offset.value == 0 { return sample }
        var timing = CMSampleTimingInfo(duration: frame, presentationTimeStamp: CMTimeAdd(pts, CMTimeMultiply(frame, multiplier: Int32(lower))),
                                        decodeTimeStamp: .invalid)
        var shifted: CMSampleBuffer?
        let code = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sample,
                                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &shifted)
        guard code == noErr, let shifted else { throw MediaFailure("Не удалось синхронизировать озвучку AAC (\(code)).") }
        return shifted
    }

    private func start(_ destination: URL, video: CMVideoFormatDescription, audio: CMAudioFormatDescription?, first: Int64) throws {
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        self.writer = writer
        writer.shouldOptimizeForNetworkUse = true
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: video)
        guard writer.canAdd(videoInput) else { throw MediaFailure("MP4 не принимает это видео.") }
        writer.add(videoInput)
        self.videoInput = videoInput
        if let audio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audio)
            guard writer.canAdd(input) else { throw MediaFailure("MP4 не принимает этот звук.") }
            writer.add(input)
            audioInput = input
        }
        guard writer.startWriting() else { throw writer.error ?? MediaFailure("Не удалось начать запись MP4.") }
        writer.startSession(atSourceTime: CMTime(value: first, timescale: 90_000))
    }

    private func drainMuxed(_ source: TransportReader) async throws {
        while true {
            try checkWriter()
            var appended = false
            if videoInput?.isReadyForMoreMediaData == true, !source.videoQueue.isEmpty {
                try append(source.videoQueue.removeFirst(), to: videoInput)
                appended = true
            }
            if audioInput?.isReadyForMoreMediaData == true, !source.audioQueue.isEmpty {
                try append(source.audioQueue.removeFirst(), to: audioInput)
                appended = true
            }
            if source.ended {
                if source.videoQueue.isEmpty, let input = videoInput { input.markAsFinished(); videoInput = nil }
                if source.audioQueue.isEmpty, let input = audioInput { input.markAsFinished(); audioInput = nil }
                if videoInput == nil && audioInput == nil { return }
            } else if source.videoQueue.isEmpty || (audioInput != nil && source.audioQueue.isEmpty) { return }
            if !appended { try await Task.sleep(nanoseconds: 1_000_000) }
        }
    }

    private func append(_ sample: CMSampleBuffer, to input: AVAssetWriterInput?) throws {
        guard input?.append(sample) == true else { throw writer?.error ?? MediaFailure("Не удалось записать дорожку в MP4.") }
    }

    private func checkWriter() throws {
        try Task.checkCancellation()
        if writer?.status == .failed { throw writer?.error ?? MediaFailure("Не удалось записать MP4.") }
    }

    private func report(_ video: TransportReader, audio: TransportReader? = nil, progress: @escaping @Sendable (Double) -> Void) {
        let total = video.size + (audio?.size ?? 0)
        let offset = video.offset + (audio?.offset ?? 0)
        let percent = total > 0 ? min(99, Int(Double(offset) / Double(total) * 100)) : 0
        if percent != lastPercent { lastPercent = percent; progress(Double(percent) / 100) }
    }
}
