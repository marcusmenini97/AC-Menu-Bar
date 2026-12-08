import AVFoundation
import CoreMedia
import Foundation

/// Transforma access units em `CMSampleBuffer` comprimidos (AVCC/HVCC, prefixo de 4 bytes),
/// que o `AVSampleBufferDisplayLayer` decodifica direto no hardware.
struct VideoSampleFactory {
    private(set) var format: CMVideoFormatDescription?
    private var formatParams: [Data] = []

    var dimensions: CMVideoDimensions? {
        format.map { CMVideoFormatDescriptionGetDimensions($0) }
    }

    /// Retorna nil enquanto não houver SPS/PPS válidos.
    mutating func sampleBuffer(for au: VideoAccessUnit, displayImmediately: Bool = true) -> CMSampleBuffer? {
        if au.parameterSets != formatParams || format == nil {
            guard let f = Self.makeFormat(codec: au.codec, parameterSets: au.parameterSets) else { return nil }
            format = f
            formatParams = au.parameterSets
        }
        guard let format else { return nil }

        var data = Data()
        for nal in au.nalUnits {
            data.appendUInt32BE(UInt32(nal.count))
            data.append(nal)
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                 blockLength: data.count, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: data.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
            let block
        else { return nil }
        let copied = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: data.count)
        }
        guard copied == noErr else { return nil }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: au.timestamp, timescale: 90000),
                                        decodeTimeStamp: .invalid)
        var size = data.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                        sampleBufferOut: &sample) == noErr,
            let sample
        else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            if displayImmediately {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            if !au.isKeyframe {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }

    static func makeFormat(codec: VideoCodec, parameterSets: [Data]) -> CMVideoFormatDescription? {
        let needed = codec == .h264 ? 2 : 3
        guard parameterSets.count >= needed else { return nil }
        // Copia para buffers estáveis porque a API pede um array de ponteiros.
        let buffers = parameterSets.map { ps -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: ps.count)
            ps.copyBytes(to: p, count: ps.count)
            return p
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        let sizes = parameterSets.map(\.count)
        var format: CMVideoFormatDescription?
        let status: OSStatus = switch codec {
        case .h264:
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        case .h265:
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        }
        return status == noErr ? format : nil
    }
}

/// Destino de vídeo: recebe access units de qualquer thread e enfileira num `AVSampleBufferDisplayLayer`.
public final class VideoRenderSink: @unchecked Sendable {
    public let layer: AVSampleBufferDisplayLayer
    /// Pego na criação (main actor); o renderer em si pode ser usado de outra fila.
    private let renderer: AVSampleBufferVideoRenderer
    private let queue = DispatchQueue(label: "casa.video.render")
    private var factory = VideoSampleFactory()
    private var waitingForKeyframe = true
    private var reportedFirstFrame = false

    /// Chamado (na main thread) quando o primeiro quadro é exibido, com as dimensões do vídeo.
    public var onFirstFrame: (@MainActor @Sendable (CMVideoDimensions) -> Void)?

    @MainActor
    public init() {
        layer = AVSampleBufferDisplayLayer()
        renderer = layer.sampleBufferRenderer
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    public func enqueue(_ au: VideoAccessUnit) {
        queue.async { [self] in
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
                waitingForKeyframe = true
            }
            if waitingForKeyframe {
                guard au.isKeyframe else { return }
                waitingForKeyframe = false
            }
            guard let sample = factory.sampleBuffer(for: au) else { return }
            renderer.enqueue(sample)
            if !reportedFirstFrame, let dims = factory.dimensions {
                reportedFirstFrame = true
                let cb = onFirstFrame
                Task { @MainActor in cb?(dims) }
            }
        }
    }

    /// Depois de reconectar: mantém a última imagem na tela, mas avisa de novo no primeiro quadro.
    public func rearm() {
        queue.async { [self] in
            waitingForKeyframe = true
            reportedFirstFrame = false
        }
    }

    public func reset() {
        queue.async { [self] in
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
            waitingForKeyframe = true
            reportedFirstFrame = false
        }
    }
}

/// Para diagnóstico (casactl): resolução a partir dos parâmetros do codec.
public enum VideoFormatProbe {
    public static func dimensions(codec: VideoCodec, parameterSets: [Data]) -> String? {
        guard let f = VideoSampleFactory.makeFormat(codec: codec, parameterSets: parameterSets) else { return nil }
        let d = CMVideoFormatDescriptionGetDimensions(f)
        return "\(d.width)×\(d.height)"
    }
}
