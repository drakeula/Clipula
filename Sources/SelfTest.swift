import AVFoundation

/// `Clipula --selftest`: feeds 30 s of synthetic video + game audio + mic through the buffer and saves a clip.
/// Needs no permissions. Exits non-zero on failure.
enum SelfTest {
    static func run() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clipula-selftest-\(getpid())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let buf = BufferWriter(dir: dir.appendingPathComponent("buffer"))
        buf.maxSeconds = 20
        buf.waitForEncoder = true
        try! buf.start(.init(width: 640, height: 360, fps: 30, bitrate: 2_000_000, hevc: true, systemAudio: true, mic: true))

        // Timeline (host clock starts at 1000 s): 30 fps video, 48 kHz stereo game audio, 44.1 kHz mono mic.
        // At t = 25 s the video flashes white and the game audio clicks: they must line up in the clip.
        // The mic starts 2 s before the video (as it can in real life) and plays a quiet 440 Hz tone.
        let base = 1000.0, flashAt = 25.0, micClickAt = 27.0
        var frame = 0, sys = 0, mic = 0
        func t(_ n: Int, _ rate: Double) -> Double { Double(n) / rate }
        while t(frame, 30) < 30 {
            let vt = t(frame, 30), st = t(sys, 48_000), mt = t(mic, 44_100) - 2
            buf.queue.sync {
                if vt <= st && vt <= mt {
                    let flash = abs(vt - flashAt) < 0.001
                    buf.appendVideo(makeFrame(flash ? 255 : 30), at: time(base + vt)); frame += 1
                } else if st <= mt {
                    let s0 = sys
                    let samples = (0..<1024).flatMap { i -> [Float] in
                        let v: Float = abs(t(s0 + i, 48_000) - flashAt - 0.005) < 0.005 ? 0.9 : 0
                        return [v, v]
                    }
                    buf.appendAudio(makePCM(samples, channels: 2, rate: 48_000, at: time(base + st))!, mic: false); sys += 1024
                } else {
                    let m0 = mic
                    let samples = (0..<441).map { i -> Float in   // tone, plus a click at t = 27 s
                        abs(t(m0 + i, 44_100) - 2 - micClickAt - 0.005) < 0.005 ? 0.7 : Float(0.2 * sin(Double(m0 + i) * 2 * .pi * 440 / 44_100))
                    }
                    buf.appendAudio(makePCM(samples, channels: 1, rate: 44_100, at: time(base + mt))!, mic: true); mic += 441
                }
            }
        }
        blocking { await buf.finish() }

        let secs = buf.bufferedSeconds
        check(secs >= 18 && secs <= 26, "ring buffer pruned to ~20 s (got \(f(secs)) s)")

        let out = dir.appendingPathComponent("clip.mp4")
        blocking { do { try await buf.saveClip(seconds: 10, to: out) } catch { check(false, "save: \(error)") } }
        let asset = AVURLAsset(url: out)
        let dur = blocking { try! await asset.load(.duration).seconds }
        check(dur >= 9.5 && dur <= 13, "clip is ~10 s (got \(f(dur)) s)")
        let vts = blocking { try! await asset.loadTracks(withMediaType: .video) }
        let ats = blocking { try! await asset.loadTracks(withMediaType: .audio) }
        check(vts.count == 1 && ats.count == 1, "one video + one mixed audio track (got \(vts.count)+\(ats.count))")
        let codec = blocking { try! await vts[0].load(.formatDescriptions).first!.mediaSubType }
        check(codec == .hevc, "video is HEVC")

        // Find the white frame.
        let vr = try! AVAssetReader(asset: asset)
        let vo = AVAssetReaderTrackOutput(track: vts[0], outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        vr.add(vo); vr.startReading()
        var flashT = -1.0
        while let sb = vo.copyNextSampleBuffer(), let pb = sb.imageBuffer {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let px = CVPixelBufferGetBaseAddress(pb)!.load(fromByteOffset: CVPixelBufferGetBytesPerRow(pb) * 180 + 320 * 4, as: UInt8.self)
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            if px > 200 { flashT = sb.presentationTimeStamp.seconds; break }
        }

        // Find the click, and measure the mic tone in each channel.
        let ar = try! AVAssetReader(asset: asset)
        let ao = AVAssetReaderTrackOutput(track: ats[0], outputSettings: PCMSource.settings)
        ar.add(ao); ar.startReading()
        var clickT = -1.0, micClickT = -1.0, l = 0.0, r = 0.0
        while let sb = ao.copyNextSampleBuffer(), let d = try? sb.dataBuffer?.dataBytes() {
            let t0 = sb.presentationTimeStamp.seconds
            d.withUnsafeBytes { raw in
                let x = raw.bindMemory(to: Float.self)
                for i in stride(from: 0, to: x.count - 1, by: 2) {
                    let ti = t0 + Double(i / 2) / 48_000
                    if abs(x[i]) > 0.6 {
                        if clickT < 0 { clickT = ti } else if micClickT < 0 && ti > clickT + 1 { micClickT = ti }
                    }
                    l += Double(x[i] * x[i]); r += Double(x[i + 1] * x[i + 1])
                }
            }
        }
        check(flashT >= 0 && clickT >= 0, "found flash (\(f(flashT)) s) and click (\(f(clickT)) s)")
        check(abs(flashT - clickT) < 0.03, "game audio in sync with video (off by \(Int((clickT - flashT) * 1000)) ms)")
        let micOff = micClickT - (flashT + micClickAt - flashAt)
        check(micClickT >= 0 && abs(micOff) < 0.03, "mic in sync with video (off by \(Int(micOff * 1000)) ms)")
        check(l > 100 && r > 100, "mic mixed into both channels (energy L=\(Int(l)) R=\(Int(r)))")

        // The screen freezes after 2 s while audio continues: the clip must still cover all 10 s.
        let still = BufferWriter(dir: dir.appendingPathComponent("still"))
        feedStill(still)
        blocking { await still.finish() }
        blocking { do { try await still.saveClip(seconds: 60, to: out) } catch { check(false, "save: \(error)") } }
        let video = blocking { try! await AVURLAsset(url: out).loadTracks(withMediaType: .video)[0].load(.timeRange).duration.seconds }
        check(video > 9, "frozen screen keeps recording (got \(f(video)) of 10 s)")

        // The disk stops accepting segments: reported exactly once.
        var failures = 0
        still.onFailure = { _ in failures += 1 }
        try! FileManager.default.removeItem(at: still.dir)
        feedStill(still)
        sleep(1)  // segments are written in the background
        check(failures == 1, "disk failure is reported once (got \(failures))")
        print("SELFTEST PASS")
    }

    /// 10 s of audio, with video that stops changing after 2 s.
    static func feedStill(_ buf: BufferWriter) {
        buf.waitForEncoder = true
        try! buf.start(.init(width: 640, height: 360, fps: 30, bitrate: 2_000_000, hevc: true, systemAudio: true, mic: false))
        let silence = [Float](repeating: 0, count: 3200)  // 1/30 s, stereo
        for n in 0..<300 {
            let at = time(1000 + Double(n) / 30)
            buf.queue.sync {
                if n < 60 { buf.appendVideo(makeFrame(30), at: at) } else if n % 30 == 0 { buf.repeatFrameIfStill(now: at) }
                buf.appendAudio(makePCM(silence, channels: 2, rate: 48_000, at: at)!, mic: false)
            }
        }
    }

    static func f(_ x: Double) -> String { String(format: "%.2f", x) }
    static func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 48_000 * 30 * 147) }

    static func check(_ ok: Bool, _ msg: String) {
        print((ok ? "ok    " : "FAIL  ") + msg)
        if !ok { exit(1) }
    }

    static func blocking<T>(_ body: @escaping () async -> T) -> T {
        let sem = DispatchSemaphore(value: 0)
        var result: T?
        Task.detached { result = await body(); sem.signal() }
        sem.wait()
        return result!
    }

    static func makeFrame(_ luma: Int32) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        CVPixelBufferLockBaseAddress(pb!, [])
        memset(CVPixelBufferGetBaseAddress(pb!), luma, CVPixelBufferGetDataSize(pb!))
        CVPixelBufferUnlockBaseAddress(pb!, [])
        return pb!
    }
}
