import AVFoundation
import UniformTypeIdentifiers

/// Rolling buffer on disk. A hardware encoder emits ~2 s fragmented-MP4 segments; only the newest are kept.
/// The HLS segmenter allows one audio track per writer, so the mic gets its own audio-only writer
/// and is mixed in when a clip is saved.
final class BufferWriter {
    struct Config {
        var width: Int, height: Int, fps: Int, bitrate: Int, hevc: Bool, systemAudio: Bool, mic: Bool
    }
    enum ClipError: LocalizedError {
        case empty, failed(String)
        var errorDescription: String? {
            switch self { case .empty: "Nothing buffered yet"; case .failed(let m): m }
        }
    }

    /// Capture callbacks and start/finish all run on this queue.
    let queue = DispatchQueue(label: "clipula.capture", qos: .userInteractive)
    let dir: URL
    var waitForEncoder = false  // self-test only: block instead of dropping frames
    /// Called once per session, off the main thread, if the encoder or the disk fails while recording.
    var onFailure: (Error) -> Void = { _ in }

    private let main: SegmentRing
    private let micRing: SegmentRing
    private let lock = NSLock()
    private var baseHost: Double = 0  // host-clock seconds of the first video frame
    private var running = false

    // Only touched on `queue`.
    private var writer: AVAssetWriter?, micWriter: AVAssetWriter?
    private var videoIn: AVAssetWriterInput?, sysIn: AVAssetWriterInput?, micIn: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var base: CMTime?
    private var lastFrame: (pb: CVPixelBuffer, pts: CMTime)?

    init(dir: URL) {
        self.dir = dir
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        main = SegmentRing(dir: dir, prefix: "v")
        micRing = SegmentRing(dir: dir, prefix: "m")
        for r in [main, micRing] { r.onWriteError = { [weak self] in self?.fail($0) } }
    }

    var maxSeconds: Double {
        get { main.maxSeconds }
        set { main.maxSeconds = newValue; micRing.maxSeconds = newValue }
    }
    var bufferedSeconds: Double { main.coveredSeconds }

    static let aac: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000,
    ]

    private func segmentedWriter(_ ring: SegmentRing, inputs: [AVAssetWriterInput]) throws -> AVAssetWriter {
        let w = AVAssetWriter(contentType: UTType(AVFileType.mp4.rawValue)!)
        w.outputFileTypeProfile = .mpeg4AppleHLS
        w.preferredOutputSegmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        w.initialSegmentStartTime = .zero
        w.delegate = ring
        for i in inputs {
            i.expectsMediaDataInRealTime = true
            guard w.canAdd(i) else { throw ClipError.failed("Encoder rejected a track") }
            w.add(i)
        }
        return w
    }

    /// Starts a fresh session. Old segments are discarded (they belong to the old init segment).
    func start(_ c: Config) throws {
        try queue.sync {
            main.reset(); micRing.reset()
            lock.withLock { running = true }

            var props: [String: Any] = [
                AVVideoAverageBitRateKey: c.bitrate,
                AVVideoExpectedSourceFrameRateKey: c.fps,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ]
            if !c.hevc { props[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: c.hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
                AVVideoWidthKey: c.width, AVVideoHeightKey: c.height,
                AVVideoCompressionPropertiesKey: props,
            ])
            let a = c.systemAudio ? AVAssetWriterInput(mediaType: .audio, outputSettings: Self.aac) : nil
            let w = try segmentedWriter(main, inputs: [v] + (a.map { [$0] } ?? []))
            let pba = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: v, sourcePixelBufferAttributes: nil)

            var mw: AVAssetWriter?, m: AVAssetWriterInput?
            if c.mic {
                var s = Self.aac; s[AVNumberOfChannelsKey] = 1; s[AVEncoderBitRateKey] = 96_000
                m = AVAssetWriterInput(mediaType: .audio, outputSettings: s)
                mw = try segmentedWriter(micRing, inputs: [m!])
            }
            for x in [w, mw].compactMap({ $0 }) {
                guard x.startWriting() else { throw ClipError.failed(x.error?.localizedDescription ?? "Couldn't start the encoder") }
                x.startSession(atSourceTime: .zero)
            }
            writer = w; micWriter = mw; videoIn = v; sysIn = a; micIn = m; adaptor = pba; base = nil
        }
    }

    /// Flushes the last segments. Buffered segments stay available for saving.
    func finish() async {
        let ws: [AVAssetWriter] = queue.sync {
            defer { writer = nil; micWriter = nil; videoIn = nil; sysIn = nil; micIn = nil; adaptor = nil; base = nil; lastFrame = nil }
            lock.withLock { running = false }
            [videoIn, sysIn, micIn].forEach { $0?.markAsFinished() }
            return [writer, micWriter].compactMap { $0 }.filter { $0.status == .writing }
        }
        for w in ws { await w.finishWriting() }
    }

    private func fail(_ e: Error) {
        guard lock.withLock({ defer { running = false }; return running }) else { return }
        onFailure(e)
    }

    // MARK: Appending (call on `queue`)

    func appendVideo(_ pb: CVPixelBuffer, at pts: CMTime) {
        if let w = [writer, micWriter].first(where: { $0?.status == .failed }) {
            return fail(w?.error ?? ClipError.failed("The encoder stopped"))
        }
        guard let adaptor, let videoIn, writer?.status == .writing else { return }
        if let lastFrame, pts <= lastFrame.pts { return }  // out-of-order frames would kill the encoder
        if base == nil { base = pts; lock.withLock { baseHost = pts.seconds } }
        while waitForEncoder && !videoIn.isReadyForMoreMediaData { usleep(1000) }
        guard videoIn.isReadyForMoreMediaData else { return }  // drop a frame rather than stall capture
        adaptor.append(pb, withPresentationTime: pts - base!)
        lastFrame = (pb, pts)
    }

    /// macOS sends no frames while nothing on screen changes. Call every second: repeats the last frame so the
    /// buffer (and the audio in it) keeps up. Dated 0.1 s back so a real frame already on its way still fits after it.
    func repeatFrameIfStill(now: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        let pts = now - CMTime(value: 1, timescale: 10)
        guard let lastFrame, (pts - lastFrame.pts).seconds > 0.5 else { return }
        appendVideo(lastFrame.pb, at: pts)
    }

    func appendAudio(_ sb: CMSampleBuffer, mic: Bool) {
        guard let base, let input = mic ? micIn : sysIn,
              (mic ? micWriter : writer)?.status == .writing,
              let asbd = sb.formatDescription?.audioStreamBasicDescription else { return }
        let t = sb.presentationTimeStamp - base
        guard t >= .zero else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)),
                                        presentationTimeStamp: t, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: 1,
                                              sampleTimingArray: &timing, sampleBufferOut: &out)
        while waitForEncoder && !input.isReadyForMoreMediaData { usleep(1000) }
        if let out, input.isReadyForMoreMediaData { input.append(out) }
    }

    // MARK: Saving

    /// Saves the last `seconds` of gameplay (up to the moment this is called) as a normal MP4.
    func saveClip(seconds: Double, to dest: URL) async throws {
        let pressed = CMClockGetTime(CMClockGetHostTimeClock()).seconds - lock.withLock { baseHost }
        // Wait for the in-progress segment so the clip really ends "now".
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, lock.withLock({ running }), main.lastEnd < pressed - 0.1 {
            try await Task.sleep(for: .milliseconds(100))
        }

        let work = dir.appendingPathComponent("save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        guard let video = try main.join(into: work.appendingPathComponent("video.mp4"), last: seconds, before: pressed),
              let videoStart = video.starts[.video] else { throw ClipError.empty }
        let mic = try micRing.join(into: work.appendingPathComponent("mic.mp4"), overlapping: video.range)

        // AVFoundation reads every fMP4 track as starting at 0:00 (it ignores the fragments' base times),
        // so line the audio back up using the real start times recorded per segment.
        var audio: [(URL, Double)] = []
        if let a = video.starts[.audio] { audio.append((video.url, a - videoStart)) }
        if let mic, let m = mic.starts[.audio] { audio.append((mic.url, m - videoStart)) }
        try await Self.remux(video: video.url, audio: audio, to: dest)
    }

    /// fMP4 → regular MP4 starting at 0:00. Video is copied untouched; audio sources are offset and mixed into one track.
    static func remux(video src: URL, audio: [(url: URL, offset: Double)], to dest: URL) async throws {
        let asset = AVURLAsset(url: src)
        guard let vt = try await asset.loadTracks(withMediaType: .video).first else { throw ClipError.failed("Clip has no video") }
        let range = try await vt.load(.timeRange)
        let fmt = try await vt.load(.formatDescriptions).first

        // Separate readers per source, so video and audio needn't be drained in lockstep.
        let vReader = try AVAssetReader(asset: asset)
        let vOut = AVAssetReaderTrackOutput(track: vt, outputSettings: nil)
        vReader.add(vOut)
        var readers = [vReader]
        var sources: [PCMSource] = []
        for (url, offset) in audio {
            let a = AVURLAsset(url: url)
            guard let t = try await a.loadTracks(withMediaType: .audio).first else { continue }
            let r = try AVAssetReader(asset: a)
            let o = AVAssetReaderTrackOutput(track: t, outputSettings: PCMSource.settings)
            r.add(o); readers.append(r)
            // Decoding a joined file mid-stream drops the AAC encoder delay (2112 frames) from its start,
            // so its first decoded sample is that much later than the segment's start time.
            sources.append(PCMSource(out: o, leadFrames: Int((offset * 48_000).rounded()) + 2112))
        }

        try? FileManager.default.removeItem(at: dest)
        let writer = try AVAssetWriter(outputURL: dest, fileType: .mp4)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: fmt)
        writer.add(vIn)
        let aIn = sources.isEmpty ? nil : AVAssetWriterInput(mediaType: .audio, outputSettings: aac)
        if let aIn { writer.add(aIn) }

        guard readers.allSatisfy({ $0.startReading() }), writer.startWriting() else {
            throw ClipError.failed((readers.compactMap(\.error).first ?? writer.error)?.localizedDescription ?? "Couldn't save clip")
        }
        writer.startSession(atSourceTime: range.start)

        let group = DispatchGroup()
        func pump(_ input: AVAssetWriterInput, _ next: @escaping () -> CMSampleBuffer?) {
            group.enter()
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "clipula.remux")) {
                while input.isReadyForMoreMediaData {
                    guard let sb = next(), input.append(sb) else { input.markAsFinished(); group.leave(); return }
                }
            }
        }
        pump(vIn) { vOut.copyNextSampleBuffer() }
        if let aIn {
            let total = Int((range.duration.seconds * 48_000).rounded())
            var pos = 0
            pump(aIn) {
                guard pos < total else { return nil }
                let n = min(4800, total - pos)
                var mix = [Float](repeating: 0, count: n * 2)
                for s in sources { s.add(into: &mix) }
                for i in mix.indices { mix[i] = max(-1, min(1, mix[i])) }
                defer { pos += n }
                return makePCM(mix, channels: 2, rate: 48_000,
                               at: range.start + CMTime(value: CMTimeValue(pos), timescale: 48_000))
            }
        }
        await withCheckedContinuation { c in group.notify(queue: .global()) { c.resume() } }

        guard readers.allSatisfy({ $0.status != .failed }), writer.status != .failed else {
            writer.cancelWriting()
            throw ClipError.failed((writer.error ?? readers.compactMap(\.error).first)?.localizedDescription ?? "Couldn't save clip")
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ClipError.failed(writer.error?.localizedDescription ?? "Couldn't save clip")
        }
    }
}

/// Streams 48 kHz stereo float PCM from a track, delayed (positive lead) or advanced (negative lead).
final class PCMSource {
    static let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
    ]
    private let out: AVAssetReaderTrackOutput
    private var lead: Int  // frames
    private var pending: [Float] = []
    private var idx = 0

    init(out: AVAssetReaderTrackOutput, leadFrames: Int) { self.out = out; self.lead = leadFrames }

    /// Adds the next `mix.count / 2` frames into `mix`; silence once the track runs out.
    func add(into mix: inout [Float]) {
        var i = 0
        while i < mix.count {
            if lead > 0 { let k = min(lead * 2, mix.count - i); i += k; lead -= k / 2; continue }
            if idx >= pending.count {
                guard let sb = out.copyNextSampleBuffer(), let bb = sb.dataBuffer, let d = try? bb.dataBytes() else { return }
                pending = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                idx = 0
                if lead < 0 { idx = min(-lead * 2, pending.count); lead += idx / 2 }
                continue
            }
            let k = min(pending.count - idx, mix.count - i)
            for j in 0..<k { mix[i + j] += pending[idx + j] }
            i += k; idx += k
        }
    }
}

/// Wraps interleaved float samples in a CMSampleBuffer.
func makePCM(_ samples: [Float], channels: Int, rate: Double, at pts: CMTime) -> CMSampleBuffer? {
    var asbd = AudioStreamBasicDescription(
        mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
        mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
    var fmt: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                   magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt)
    let bytes = samples.count * 4
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                       customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                                       flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    guard let fmt, let block else { return nil }
    samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) }
    var sb: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: fmt,
                                                         sampleCount: samples.count / channels, presentationTimeStamp: pts,
                                                         packetDescriptions: nil, sampleBufferOut: &sb)
    return sb
}

/// The on-disk segments of one segmented AVAssetWriter.
final class SegmentRing: NSObject, AVAssetWriterDelegate {
    struct Segment { let url: URL; let start: Double; let end: Double; let starts: [AVMediaType: Double] }
    struct Joined { let url: URL; let range: ClosedRange<Double>; let starts: [AVMediaType: Double] }

    var onWriteError: (Error) -> Void = { _ in }
    private let dir: URL, prefix: String
    private let lock = NSLock()
    private var segments: [Segment] = []
    private var initURL: URL?
    private var seq = 0
    private var _max: Double = 900

    init(dir: URL, prefix: String) { self.dir = dir; self.prefix = prefix }

    var maxSeconds: Double {
        get { lock.withLock { _max } }
        set { lock.withLock { _max = newValue } }
    }
    var coveredSeconds: Double {
        lock.withLock { segments.first.map { min(segments.last!.end - $0.start, _max) } ?? 0 }
    }
    var lastEnd: Double { lock.withLock { segments.last?.end ?? 0 } }

    func reset() {
        lock.withLock {
            for s in segments { try? FileManager.default.removeItem(at: s.url) }
            if let initURL { try? FileManager.default.removeItem(at: initURL) }
            segments = []; initURL = nil
        }
    }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data,
                     segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
        lock.lock(); defer { lock.unlock() }
        seq += 1
        let url = dir.appendingPathComponent("\(prefix)\(seq).\(segmentType == .initialization ? "mp4" : "m4s")")
        do { try data.write(to: url) } catch { onWriteError(error); return }
        if segmentType == .initialization { initURL = url; return }
        // Span across tracks that have media (the final flush can hold audio but zero video).
        let rs = (segmentReport?.trackReports ?? []).filter { $0.duration.seconds > 0 }
        guard let start = rs.map({ $0.earliestPresentationTimeStamp.seconds }).min(),
              let end = rs.map({ $0.earliestPresentationTimeStamp.seconds + $0.duration.seconds }).max() else { return }
        let starts = Dictionary(rs.map { ($0.mediaType, $0.earliestPresentationTimeStamp.seconds) }) { a, _ in a }
        segments.append(Segment(url: url, start: start, end: end, starts: starts))
        // Drop the oldest segment while the rest still cover the buffer length (+ a little slack).
        while segments.count > 1, segments.last!.end - segments[1].start >= _max + 4 {
            try? FileManager.default.removeItem(at: segments.removeFirst().url)
        }
    }

    /// Joins init + the newest segments covering `last` seconds, ending at the newest moment before `before`.
    func join(into out: URL, last seconds: Double, before: Double) throws -> Joined? {
        try write(out) { segs in
            var picked: [Segment] = []
            for s in segs.reversed() where s.start < before {
                picked.insert(s, at: 0)
                if picked.last!.end - s.start >= seconds { break }
            }
            return picked
        }
    }

    /// Joins init + every segment overlapping `range` (used for the mic track).
    func join(into out: URL, overlapping range: ClosedRange<Double>) throws -> Joined? {
        try write(out) { $0.filter { $0.end > range.lowerBound && $0.start < range.upperBound } }
    }

    private func write(_ out: URL, pick: ([Segment]) -> [Segment]) throws -> Joined? {
        // Hard-link under the lock so the ring can't delete parts mid-save; copy outside it.
        let tmp = out.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let picked: [Segment] = try lock.withLock {
            guard let initURL else { return [] }
            let p = pick(segments)
            guard !p.isEmpty else { return [] }
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            for (i, u) in ([initURL] + p.map(\.url)).enumerated() {
                try FileManager.default.linkItem(at: u, to: tmp.appendingPathComponent("\(i)"))
            }
            return p
        }
        guard let first = picked.first, let last = picked.last else { return nil }
        defer { try? FileManager.default.removeItem(at: tmp) }
        FileManager.default.createFile(atPath: out.path, contents: nil)
        let h = try FileHandle(forWritingTo: out)
        for i in 0...picked.count { try h.write(contentsOf: Data(contentsOf: tmp.appendingPathComponent("\(i)"))) }
        try h.close()
        // Each track's true start = its start in the first picked segment that contains it.
        var starts: [AVMediaType: Double] = [:]
        for s in picked { for (k, v) in s.starts where starts[k] == nil { starts[k] = v } }
        return Joined(url: out, range: first.start...last.end, starts: starts)
    }
}
