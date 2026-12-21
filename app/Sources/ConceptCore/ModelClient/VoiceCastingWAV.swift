import Foundation

/// Minimal RIFF/WAVE PCM encoder and header inspector used for voice casting audio.
public enum VoiceWAV {
    public static func encodePCM16Mono(_ pcm: Data, sampleRate: Int = 24000) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let rate = UInt32(sampleRate)
        let byteRate = rate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(clamping: pcm.count)
        let riffSize = UInt32(clamping: 36 + pcm.count)

        var out = Data(capacity: 44 + pcm.count)
        out.append(contentsOf: "RIFF".utf8)
        out.appendLittleEndian(riffSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        out.appendLittleEndian(UInt32(16))
        out.appendLittleEndian(UInt16(1))
        out.appendLittleEndian(channels)
        out.appendLittleEndian(rate)
        out.appendLittleEndian(byteRate)
        out.appendLittleEndian(blockAlign)
        out.appendLittleEndian(bitsPerSample)
        out.append(contentsOf: "data".utf8)
        out.appendLittleEndian(dataSize)
        out.append(pcm)
        return out
    }

    public static func inspect(_ data: Data) throws -> VoiceAudioMetadata {
        guard data.count >= 44,
              data.subdata(in: 0 ..< 4) == Data("RIFF".utf8),
              data.subdata(in: 8 ..< 12) == Data("WAVE".utf8) else {
            throw ConfigurationError("Expected a RIFF WAVE audio recording.")
        }
        var offset = 12
        var formatTag: UInt16?
        var channels: UInt16?
        var sampleRate: UInt32?
        var bitsPerSample: UInt16?
        var audioBytes = 0

        while offset + 8 <= data.count {
            let chunkID = String(data: data[offset ..< (offset + 4)], encoding: .utf8) ?? ""
            let chunkSize = Int(data.readLittleEndianUInt32(at: offset + 4))
            let bodyStart = offset + 8
            guard chunkSize >= 0, bodyStart + chunkSize <= data.count else { break }
            if chunkID == "fmt ", chunkSize >= 16 {
                formatTag = data.readLittleEndianUInt16(at: bodyStart)
                channels = data.readLittleEndianUInt16(at: bodyStart + 2)
                sampleRate = data.readLittleEndianUInt32(at: bodyStart + 4)
                bitsPerSample = data.readLittleEndianUInt16(at: bodyStart + 14)
            } else if chunkID == "data" {
                audioBytes = chunkSize
            }
            offset = bodyStart + chunkSize + (chunkSize % 2)
        }

        guard let formatTag, let channels, let sampleRate, let bitsPerSample,
              channels > 0, sampleRate > 0, bitsPerSample > 0, audioBytes > 0 else {
            throw ConfigurationError("The WAV audio header is incomplete or contains no audio samples.")
        }
        let bytesPerSample = Int(bitsPerSample / 8)
        let bytesPerFrame = max(1, Int(channels) * max(1, bytesPerSample))
        let frameCount = Double(audioBytes) / Double(bytesPerFrame)
        let duration = frameCount / Double(sampleRate)
        let codec = codecName(formatTag: formatTag, bitsPerSample: bitsPerSample)
        return VoiceAudioMetadata(
            codecName: codec,
            fileExtension: "wav",
            sampleRate: Int(sampleRate),
            channels: Int(channels),
            durationSeconds: duration
        )
    }

    private static func codecName(formatTag: UInt16, bitsPerSample: UInt16) -> String {
        switch (formatTag, bitsPerSample) {
        case (1, 16): "pcm_s16le"
        case (1, 24): "pcm_s24le"
        case (1, 32): "pcm_s32le"
        case (1, 8): "pcm_u8"
        case (3, 32): "pcm_f32le"
        case (3, 64): "pcm_f64le"
        default: "pcm"
        }
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: some FixedWidthInteger) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    func readLittleEndianUInt16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readLittleEndianUInt32(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}
