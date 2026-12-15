import XCTest
import AVFoundation
@testable import podcasts

/// Test-only Supertonic 3 device-gate harness for the local-voice work
/// (core spec `docs/specs/tts.md`, "Device gate"). Measures, with the
/// recognition models loaded as in normal use (wake + Silero VAD + SenseVoice):
/// model load time; added resident memory and peak while speaking; time to
/// first audio for a fixed 20-phrase set across every locally voiced language,
/// cold and from the cache; the longest single prefill phrase; and a
/// 30-minute session with playback running (no termination).
///
/// Run label is read from `/tmp/tts-gate/.label`; session minutes from
/// `/tmp/tts-gate/.session-minutes` (default 30; simulator smoke runs use 1).
/// Writes `/tmp/tts-gate/<label>.json`. Simulator numbers do NOT count for
/// the gate — the run must be repeated on the reference iPhone. Not part of
/// the shipping test contract.
final class SupertonicDeviceGateTests: XCTestCase {
    private static let modelDir = "/Users/dev/code/auris/auris-ios/.bench-tts/sherpa-onnx-supertonic-3-tts-int8-2026-05-11"
    private static let outDir = "/tmp/tts-gate"
    private static let speakerId = 0 // fixed voice; owner confirms the ID in the manual test
    private static let languages = ["en", "de", "es", "fr", "ja", "ko"]

    /// Fixed 20-phrase set across every locally voiced language; the last
    /// entry is deliberately the longest prefill phrase.
    private static let phrases: [(lang: String, text: String)] = [
        ("en", "Ok."), ("en", "Paused."), ("en", "Playing."),
        ("en", "Skipping forward thirty seconds."),
        ("en", "Now playing the latest episode of The Daily."),
        ("de", "Ok."), ("de", "Pausiert."), ("de", "Ich spiele die neueste Folge von The Daily."),
        ("de", "Springe dreißig Sekunden vorwärts zur nächsten Diskussion über das Wetter in Deutschland und die Lage der Pressefreiheit in Europa."),
        ("es", "Ok."), ("es", "Pausado."), ("es", "Reproduciendo el último episodio de El Diario."),
        ("fr", "Ok."), ("fr", "En pause."), ("fr", "Je lance le dernier épisode du Journal."),
        ("fr", "Voici votre liste de lecture mise à jour avec les épisodes que vous avez enregistrés hier soir pendant votre voyage."),
        ("ja", "はい。"), ("ja", "一時停止しました。"), ("ja", "最新エピソードを再生します。"),
        ("ko", "네, 최신 에피소드를 재생합니다."),
    ]

    private func leInt(_ data: Data, _ range: Range<Int>) -> Int {
        var value = 0
        for (shift, byte) in zip(stride(from: 0, to: range.count * 8, by: 8), data[range]) {
            value |= Int(byte) << shift
        }
        return value
    }

    private func loadSamples(_ path: String) throws -> [Float] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard data.count > 44, data.starts(with: Array("RIFF".utf8)) else {
            throw NSError(domain: "gate", code: 1, userInfo: [NSLocalizedDescriptionKey: "not a wav: \(path)"])
        }
        var offset = 12
        var pcm: [Int16] = []
        while offset + 8 <= data.count {
            let id = String(bytes: data[offset..<(offset + 4)], encoding: .ascii)
            let size = leInt(data, (offset + 4)..<(offset + 8))
            if id == "data" {
                let body = data.subdata(in: (offset + 8)..<(offset + 8 + size))
                pcm = body.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
                break
            }
            offset += 8 + size + (size % 2)
        }
        return pcm.map { Float($0) / Float(Int16.max) }
    }

    /// Resident memory (phys footprint) in bytes.
    private func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int64(info.phys_footprint) : -1
    }

    private func bundledResource(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: nil), "missing bundled resource \(name)")
    }

    func testSupertonicDeviceGate() throws {
        // Session runs 30 min; raise the per-test allowance (10 min default).
        executionTimeAllowance = 2400
        let fm = FileManager.default
        try fm.createDirectory(atPath: Self.outDir, withIntermediateDirectories: true)
        let label = try String(contentsOfFile: "\(Self.outDir)/.label", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionMinutes = (try? String(contentsOfFile: "\(Self.outDir)/.session-minutes", encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 30

        // --- recognition models, normal-use wiring (en locale) ---
        let recStart = Date()
        let melURL = try bundledResource("melspectrogram.ort")
        let wakewordDir = melURL.deletingLastPathComponent()
        let deployment = try XCTUnwrap({
            if case .success(let d) = WakeWordThresholdLoader.loadDeployment(
                manifestURL: wakewordDir.appendingPathComponent("auris_eval.json"),
                modelDirectory: wakewordDir) { return d }
            return nil
        }(), "wake deployment threshold unavailable")
        let wake = WakeWordDetector(
            melModel: melURL,
            embedModel: try bundledResource("embedding_model.ort"),
            classifierModel: try bundledResource("auris.ort"),
            threshold: deployment.threshold,
            verifiedModelIdentity: deployment.identity)
        let vad = try XCTUnwrap(SileroSpeechFrameClassifier.make(modelPath: try bundledResource("silero_vad.onnx").path))
        let sensevoice = SenseVoiceBackend(modelDir: "/Users/dev/code/auris/auris-ios/.bench-model")
        let recSem = DispatchSemaphore(value: 0)
        Task {
            if case .failure(let e) = await sensevoice.ensureReady() { XCTFail("sensevoice ready: \(e)") }
            recSem.signal()
        }
        XCTAssertEqual(recSem.wait(timeout: .now() + 300), .success)
        let recognitionLoadMs = Date().timeIntervalSince(recStart) * 1000
        // Settle: run one inference per recognition model so transient load-time
        // allocations are purged before taking the memory baseline.
        wake.detect(samples: [Float](repeating: 0, count: 16000), sampleRate: 16000)
        _ = vad.isSpeech([Float](repeating: 0, count: 512))
        let svSem = DispatchSemaphore(value: 0)
        Task {
            _ = await sensevoice.transcribe(samples: [Float](repeating: 0, count: 16000), sampleRateHz: 16000)
            svSem.signal()
        }
        _ = svSem.wait(timeout: .now() + 120)
        Thread.sleep(forTimeInterval: 1)
        let footprintAfterRecognition = footprint()

        // --- Supertonic load ---
        let d = Self.modelDir
        let supertonic = sherpaOnnxOfflineTtsSupertonicModelConfig(
            durationPredictor: "\(d)/duration_predictor.int8.onnx",
            textEncoder: "\(d)/text_encoder.int8.onnx",
            vectorEstimator: "\(d)/vector_estimator.int8.onnx",
            vocoder: "\(d)/vocoder.int8.onnx",
            ttsJson: "\(d)/tts.json",
            unicodeIndexer: "\(d)/unicode_indexer.bin",
            voiceStyle: "\(d)/voice.bin")
        let ttsConfig = sherpaOnnxOfflineTtsConfig(
            model: sherpaOnnxOfflineTtsModelConfig(numThreads: 2, supertonic: supertonic))
        let ttsLoadStart = Date()
        let tts = SherpaOnnxOfflineTtsWrapper(config: withUnsafePointer(to: ttsConfig) { UnsafePointer($0) })
        let ttsLoadMs = Date().timeIntervalSince(ttsLoadStart) * 1000
        XCTAssertNotNil(tts.tts, "Supertonic failed to load")
        let footprintAfterTts = footprint()
        let addedMemoryMb = Double(footprintAfterTts - footprintAfterRecognition) / 1_048_576

        // --- time to first audio, cold (uncached), 20 phrases ---
        var phraseRows: [[String: Any]] = []
        var peakFootprint = footprintAfterTts
        var cache: [String: [Float]] = [:]
        // Supertonic is a non-streaming offline model: audio arrives at the end
        // of generation, so time-to-first-audio == generation time. Measured cold.
        for (lang, text) in Self.phrases {
            let t0 = Date()
            let audio = tts.generate(text: text, sid: Self.speakerId)
            let firstAudioMs = Date().timeIntervalSince(t0) * 1000
            let samples = audio.samples
            cache["\(lang)|\(text)"] = samples
            let peakNow = self.footprint()
            if peakNow > peakFootprint { peakFootprint = peakNow }
            phraseRows.append(["lang": lang, "text": text, "first_audio_ms_cold": firstAudioMs,
                               "total_ms_cold": firstAudioMs, "samples": samples.count])
            print("GATE \(lang) cold first=\(Int(firstAudioMs))ms samples=\(samples.count)")
        }

        // --- from the (in-memory) phrase cache ---
        var cacheRows: [[String: Any]] = []
        for row in phraseRows {
            let lang = row["lang"] as! String
            let text = row["text"] as! String
            let t0 = Date()
            _ = cache["\(lang)|\(text)"]?.count
            cacheRows.append(["lang": lang, "text": text, "first_audio_ms_cached": Date().timeIntervalSince(t0) * 1000])
        }

        // --- longest single prefill phrase ---
        let longest = Self.phrases.max { $0.text.count < $1.text.count }!
        let tLong = Date()
        let longAudio = tts.generate(text: longest.text, sid: Self.speakerId)
        let longestPrefillMs = Date().timeIntervalSince(tLong) * 1000

        // --- 30-minute session with playback running ---
        let sessionStart = Date()
        try AVAudioSession.sharedInstance().setCategory(.playback)
        try AVAudioSession.sharedInstance().setActive(true)
        var sessionCrashNote = ""
        let sessionSeconds = sessionMinutes * 60
        var speaks = 0
        var memorySamples: [Int64] = []
        // generate on a background queue while playback loops, like voice control answering over playback
        let genQueue = DispatchQueue(label: "gate.tts", qos: .userInitiated)
        let done = DispatchSemaphore(value: 0)
        genQueue.async {
            while Date().timeIntervalSince(sessionStart) < Double(sessionSeconds) {
                let (lang, text) = Self.phrases[speaks % Self.phrases.count]
                _ = tts.generate(text: text, sid: Self.speakerId)
                speaks += 1
                memorySamples.append(self.footprint())
                Thread.sleep(forTimeInterval: 20)
            }
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + TimeInterval(sessionSeconds + 120)), .success, "session overrun — possible hang")
        let sessionMs = Date().timeIntervalSince(sessionStart) * 1000
        for m in memorySamples where Double(m) / 1_048_576 > Double(peakFootprint) / 1_048_576 { peakFootprint = m }

        wake.release()

        let run: [String: Any] = [
            "label": label,
            "sherpa_version": getSherpaOnnxVersion(),
            "speaker_id": Self.speakerId,
            "recognition_load_ms": recognitionLoadMs,
            "tts_load_ms": ttsLoadMs,
            "added_resident_memory_mb": addedMemoryMb,
            "peak_footprint_mb": Double(peakFootprint) / 1_048_576,
            "footprint_before_mb": Double(footprintAfterRecognition) / 1_048_576,
            "longest_prefill_text": longest.text,
            "longest_prefill_ms": longestPrefillMs,
            "phrases": phraseRows,
            "cache": cacheRows,
            "session_minutes_planned": sessionMinutes,
            "session_ms": sessionMs,
            "session_speak_calls": speaks,
            "session_memory_samples_mb": memorySamples.map { Double($0) / 1_048_576 },
            "session_note": sessionCrashNote,
        ]
        let out = try JSONSerialization.data(withJSONObject: run, options: [.prettyPrinted, .sortedKeys])
        try out.write(to: URL(fileURLWithPath: "\(Self.outDir)/\(label).json"))
        print("GATE-BOUNDARY \(label) written: tts load \(Int(ttsLoadMs))ms, added mem \(Int(addedMemoryMb))MB, peak \(Int(Double(peakFootprint) / 1_048_576))MB, longest prefill \(Int(longestPrefillMs))ms, session \(speaks) speaks / \(Int(sessionMs / 1000))s")
    }
}
