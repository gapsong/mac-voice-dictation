import Foundation

/// Encodes raw 16-bit PCM samples into a canonical little-endian WAV container.
///
/// The whisper backend expects 16-bit PCM, 16 kHz audio (`Content-Type:
/// audio/wav`), mono, or stereo with the echo reference in channel 1. This encoder
/// produces exactly that layout: a 44-byte canonical
/// header (`RIFF`/`WAVE`/`fmt `/`data`, PCM format 1) followed by the sample
/// data. It is deliberately free of any AVFoundation dependency so it can be
/// unit-tested headlessly.
public enum WavEncoder {

    public enum WavError: Error, Equatable {
        case tooManySamples
        /// Channels of different length, or none at all.
        case unevenChannels
    }

    public static let defaultSampleRate: UInt32 = 16_000

    public static func encode(samples: [Int16]) throws -> Data {
        try encode(channels: [samples])
    }

    /// Interleaves equally long channels frame by frame: `[ch0[0], ch1[0], ch0[1], ...]`.
    public static func encode(channels: [[Int16]]) throws -> Data {
        guard let frames = channels.first?.count, channels.allSatisfy({ $0.count == frames }) else {
            throw WavError.unevenChannels
        }
        let channelCount = UInt16(channels.count)
        let bitsPerSample: UInt16 = 16
        let bytesPerSample = MemoryLayout<Int16>.size
        let dataByteCount = frames * channels.count * bytesPerSample

        // WAV size fields are unsigned 32-bit; guard against overflow rather
        // than silently truncating (an hour of 16 kHz mono is ~115 MB, so this
        // only trips on pathological input).
        guard dataByteCount <= Int(UInt32.max) - 36 else {
            throw WavError.tooManySamples
        }

        let byteRate = defaultSampleRate * UInt32(channelCount) * UInt32(bytesPerSample)
        let blockAlign = channelCount * UInt16(bytesPerSample)

        var data = Data(capacity: 44 + dataByteCount)

        // RIFF chunk descriptor
        data.append(ascii: "RIFF")
        data.append(littleEndian: UInt32(36 + dataByteCount)) // ChunkSize
        data.append(ascii: "WAVE")

        // fmt sub-chunk
        data.append(ascii: "fmt ")
        data.append(littleEndian: UInt32(16))          // Subchunk1Size (PCM)
        data.append(littleEndian: UInt16(1))           // AudioFormat = PCM
        data.append(littleEndian: channelCount)
        data.append(littleEndian: defaultSampleRate)
        data.append(littleEndian: byteRate)
        data.append(littleEndian: blockAlign)
        data.append(littleEndian: bitsPerSample)

        // data sub-chunk
        data.append(ascii: "data")
        data.append(littleEndian: UInt32(dataByteCount))
        let interleaved = channels.count == 1 ? channels[0] : interleave(channels, frames: frames)
        // All supported Macs store Int16 in WAV byte order.
        #if _endian(little)
        interleaved.withUnsafeBytes { data.append(contentsOf: $0) }
        #else
        interleaved.map(\.littleEndian).withUnsafeBytes { data.append(contentsOf: $0) }
        #endif

        return data
    }

    private static func interleave(_ channels: [[Int16]], frames: Int) -> [Int16] {
        var interleaved = [Int16](repeating: 0, count: frames * channels.count)
        for (offset, channel) in channels.enumerated() {
            for frame in 0..<frames { interleaved[frame * channels.count + offset] = channel[frame] }
        }
        return interleaved
    }
}

private extension Data {
    mutating func append(ascii string: String) {
        append(contentsOf: Array(string.utf8))
    }

    mutating func append(littleEndian value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func append(littleEndian value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
