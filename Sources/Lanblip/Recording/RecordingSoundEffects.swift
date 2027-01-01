import AppKit
import Foundation

/// Pure-Swift synthesized audio cues for screen recording start and stop.
/// Generates tiny in-memory PCM/WAV chimes with zero bundled audio files and
/// zero dependency on private system sound paths, while staying excluded from
/// system audio recordings via `SCStreamConfiguration.excludesCurrentProcessAudio`.
@MainActor
final class RecordingSoundEffects {
    static let shared = RecordingSoundEffects()

    private struct ToneSpec {
        let frequencyHz: Double
        let startSeconds: Double
        let durationSeconds: Double
        let decayTauSeconds: Double
        let amplitude: Double
    }

    private lazy var startWavData: Data = Self.synthesizeWAV(
        totalDuration: 0.24,
        tones: [
            // Crisp ascending two-note chime (G5 -> C6)
            ToneSpec(frequencyHz: 783.99, startSeconds: 0.000, durationSeconds: 0.115, decayTauSeconds: 0.048, amplitude: 0.18),
            ToneSpec(frequencyHz: 1046.50, startSeconds: 0.068, durationSeconds: 0.172, decayTauSeconds: 0.068, amplitude: 0.23),
        ]
    )

    private lazy var stopWavData: Data = Self.synthesizeWAV(
        totalDuration: 0.29,
        tones: [
            // Soft descending tail chime (C6 -> G5)
            ToneSpec(frequencyHz: 1046.50, startSeconds: 0.000, durationSeconds: 0.115, decayTauSeconds: 0.050, amplitude: 0.16),
            ToneSpec(frequencyHz: 783.99, startSeconds: 0.072, durationSeconds: 0.218, decayTauSeconds: 0.092, amplitude: 0.18),
        ]
    )

    private var activeSound: NSSound?

    private init() {}

    func playStart() {
        play(data: startWavData)
    }

    func playStop() {
        play(data: stopWavData)
    }

    private func play(data: Data) {
        activeSound?.stop()
        guard let sound = NSSound(data: data) else { return }
        activeSound = sound
        sound.play()
    }

    private static func synthesizeWAV(totalDuration: Double, tones: [ToneSpec]) -> Data {
        let sampleRate = 44_100
        let sampleCount = max(Int((totalDuration * Double(sampleRate)).rounded()), 1)
        let attackDuration = 0.006
        let releaseDuration = 0.016

        var pcm = [Int16](repeating: 0, count: sampleCount)
        let twoPi = 2.0 * Double.pi

        for i in 0..<sampleCount {
            let t = Double(i) / Double(sampleRate)
            var mixed = 0.0

            for tone in tones {
                let localT = t - tone.startSeconds
                guard localT >= 0, localT < tone.durationSeconds else { continue }

                // Smooth raised-cosine attack to avoid clicks
                let attack: Double
                if localT < attackDuration {
                    attack = 0.5 * (1.0 - cos(Double.pi * localT / attackDuration))
                } else {
                    attack = 1.0
                }

                // Gentle tail taper at the very end of the note
                let remaining = tone.durationSeconds - localT
                let release: Double
                if remaining < releaseDuration {
                    release = 0.5 * (1.0 - cos(Double.pi * remaining / releaseDuration))
                } else {
                    release = 1.0
                }

                let env = attack * release * exp(-localT / tone.decayTauSeconds)
                let phase = twoPi * tone.frequencyHz * localT
                // Warm bell-like sine with fast-decaying upper harmonics
                let harmonic2 = 0.15 * exp(-localT / (tone.decayTauSeconds * 0.45)) * sin(2.0 * phase)
                let harmonic3 = 0.035 * exp(-localT / (tone.decayTauSeconds * 0.28)) * sin(3.0 * phase)
                mixed += tone.amplitude * env * (sin(phase) + harmonic2 + harmonic3)
            }

            let clamped = max(-0.98, min(0.98, mixed))
            pcm[i] = Int16((clamped * 32767.0).rounded())
        }

        return encodeMono16BitWAV(samples: pcm, sampleRate: UInt32(sampleRate))
    }

    private static func encodeMono16BitWAV(samples: [Int16], sampleRate: UInt32) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataByteCount = UInt32(samples.count * MemoryLayout<Int16>.size)
        let riffChunkSize = 36 + dataByteCount

        var data = Data(capacity: 44 + Int(dataByteCount))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(riffChunkSize)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16))                               // PCM fmt chunk size
        appendLE(UInt16(1))                                // PCM format
        appendLE(numChannels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(dataByteCount)
        samples.withUnsafeBufferPointer { buf in
            for sample in buf {
                appendLE(sample)
            }
        }
        return data
    }
}
