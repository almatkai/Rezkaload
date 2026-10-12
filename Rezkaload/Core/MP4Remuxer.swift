import AVFoundation
import CoreMedia

/// Rewraps an MPEG-TS file (H.264 + AAC ADTS) into MP4 without re-encoding.
/// Unsupported codecs throw, and the caller keeps the original `.ts`.
enum MP4Remuxer {
    static func remux(_ source: URL, to destination: URL,
                      progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        try? FileManager.default.removeItem(at: destination)
        let session = RemuxSession()
        do {
            try await session.run(source: source, destination: destination, progress: progress)
        } catch {
            session.writer?.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}

private final class RemuxSession {
    private struct PES { var pid: Int; var pts: Int64?; var dts: Int64?; var data = Data() }

    var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var streamTypes: [Int: UInt8] = [:]
    private var pmtPIDs = Set<Int>()
    private var pes: [Int: PES] = [:]
    private var videoPID: Int?
    private var audioPID: Int?
    private var videoFormat: CMVideoFormatDescription?
    private var audioFormat: CMAudioFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var pendingVideo: (data: Data, pts: Int64, dts: Int64, key: Bool)?
    private var lastVideoDuration: Int64 = 3750
    private var videoQueue: [CMSampleBuffer] = []
    private var audioQueue: [CMSampleBuffer] = []
    private var firstVideoPTS: Int64?
    private var firstAudioPTS: Int64?
    private var audioCarry = Data()
    private var audioBase: Int64 = 0
    private var audioFrames: Int64 = 0
    private var sampleRate: Int64 = 0
    private var lastTimestamp: [Int: Int64] = [:]
    private var started = false

    func run(source: URL, destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let size = (try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value ?? 0
        var offset: Int64 = 0
        var carry = Data()
        var lastReported = -1
        while let chunk = try reader.read(upToCount: 188 * 8192), !chunk.isEmpty {
            try Task.checkCancellation()
            var data = carry + chunk
            var index = data.startIndex
            while data.endIndex - index >= 188 {
                guard data[index] == 0x47 else { throw MediaFailure("Повреждённый MPEG-TS: потеряна синхронизация пакетов.") }
                try packet(data[index..<index + 188])
                index += 188
            }
            carry = data[index...]
            data = Data()
            offset += Int64(chunk.count)
            if try startIfReady(destination: destination, final: false) { try await drain(final: false) }
            let percent = size > 0 ? Int(offset * 100 / size) : 0
            if percent != lastReported { lastReported = percent; progress(Double(percent) / 100) }
        }
        for pid in pes.keys.sorted() { try flush(pid) }
        try flushPendingVideo(final: true)
        guard try startIfReady(destination: destination, final: true), let writer else {
            throw MediaFailure("В файле нет видео H.264 для MP4.")
        }
        try await drain(final: true)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? MediaFailure("Не удалось записать MP4.")
        }
        progress(1)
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
            streamTypes[pid] = type
            switch type {
            case 0x1B where videoPID == nil: videoPID = pid
            case 0x0F where audioPID == nil: audioPID = pid
            case 0x24, 0x10, 0x02, 0x01:
                if videoPID == nil { throw MediaFailure("MP4 поддерживает только видео H.264 из этого источника.") }
            case 0x03, 0x04, 0x81, 0x87:
                if audioPID == nil { throw MediaFailure("MP4 поддерживает только звук AAC из этого источника.") }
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
        var result = PES(pid: pid)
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
        guard !sample.isEmpty, videoFormat != nil, key || pendingVideo != nil || !videoQueue.isEmpty else { return }
        if firstVideoPTS == nil { firstVideoPTS = pts }
        try flushPendingVideo(nextDTS: dts)
        pendingVideo = (sample, pts, dts, key)
    }

    private func flushPendingVideo(nextDTS: Int64? = nil, final: Bool = false) throws {
        guard let pending = pendingVideo, let videoFormat else { return }
        if let nextDTS, nextDTS > pending.dts { lastVideoDuration = nextDTS - pending.dts }
        pendingVideo = nil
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

    // MARK: Writer

    /// Inputs must exist before writing starts, so wait until both formats are known
    /// (or the file ended without audio).
    private func startIfReady(destination: URL, final: Bool) throws -> Bool {
        if started { return true }
        guard let videoFormat, firstVideoPTS != nil else { return false }
        let waitingForAudio = audioPID != nil && audioFormat == nil
        guard !waitingForAudio || final || videoQueue.count > 240 else { return false }
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        video.expectsMediaDataInRealTime = false
        guard writer.canAdd(video) else { throw MediaFailure("MP4 не принимает это видео.") }
        writer.add(video)
        videoInput = video
        if let audioFormat {
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormat)
            audio.expectsMediaDataInRealTime = false
            guard writer.canAdd(audio) else { throw MediaFailure("MP4 не принимает этот звук.") }
            writer.add(audio)
            audioInput = audio
        } else {
            audioQueue.removeAll()
        }
        guard writer.startWriting() else { throw writer.error ?? MediaFailure("Не удалось начать запись MP4.") }
        let first = [firstVideoPTS, audioInput == nil ? nil : firstAudioPTS].compactMap { $0 }.min() ?? 0
        writer.startSession(atSourceTime: CMTime(value: first, timescale: 90_000))
        self.writer = writer
        started = true
        return true
    }

    /// Feeds whichever input is ready. Mid-file it returns once a queue runs dry so
    /// the next chunk can supply it; at the end a drained input is marked finished
    /// so the writer stops waiting to interleave with it.
    private func drain(final: Bool) async throws {
        while true {
            try Task.checkCancellation()
            if writer?.status == .failed { throw writer?.error ?? MediaFailure("Не удалось записать MP4.") }
            var appended = false
            if let videoInput, videoInput.isReadyForMoreMediaData, !videoQueue.isEmpty {
                guard videoInput.append(videoQueue.removeFirst()) else { throw writer?.error ?? MediaFailure("Ошибка записи видео в MP4.") }
                appended = true
            }
            if let audioInput, audioInput.isReadyForMoreMediaData, !audioQueue.isEmpty {
                guard audioInput.append(audioQueue.removeFirst()) else { throw writer?.error ?? MediaFailure("Ошибка записи звука в MP4.") }
                appended = true
            }
            if final {
                if videoQueue.isEmpty, let input = videoInput { input.markAsFinished(); videoInput = nil }
                if audioQueue.isEmpty, let input = audioInput { input.markAsFinished(); audioInput = nil }
                if videoInput == nil && audioInput == nil { return }
            } else if videoQueue.isEmpty || (audioInput != nil && audioQueue.isEmpty) {
                return
            }
            if !appended { try await Task.sleep(nanoseconds: 1_000_000) }
        }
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
