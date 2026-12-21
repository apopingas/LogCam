import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Metal
import MetalKit
import SwiftUI

// MARK: - Uniform Structs (Mirror LogShaders.metal)

struct LogProcessingParams {
    var isTenBit: UInt32
    var isBT2020: UInt32
    var enableAppleLog: UInt32
    var inputIsAlreadyLog: UInt32
}

struct PreviewFragmentParams {
    var scale: SIMD2<Float>
    var enableZebras: UInt32
    var zebraThreshold: Float
    var zebraPhase: Float
}

// MARK: - Processed Frame Callback (for VideoRecorder in Phase 4)

protocol LogFrameOutputConsumer: AnyObject {
    func metalRenderer(
        _ renderer: MetalCameraRenderer,
        didProduceLogPixelBuffer pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime
    )
}

protocol AudioFrameOutputConsumer: AnyObject {
    func metalRenderer(
        _ renderer: MetalCameraRenderer,
        didReceiveAudioBuffer sampleBuffer: CMSampleBuffer
    )
}

// MARK: - Metal Camera Renderer (Zero-copy GPU pipeline, single CIContext & CVPixelBufferPool)

final class MetalCameraRenderer: NSObject, ObservableObject {

    // GPU Resources (created once, reused across all frames)
    let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let textureCache: CVMetalTextureCache?
    private let ciContext: CIContext?
    private let colorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private var logComputePipeline: MTLComputePipelineState?
    private var zebraComputePipeline: MTLComputePipelineState?
    private var previewRenderPipeline: MTLRenderPipelineState?

    // Cached single CIColorCubeWithColorSpace filter (never recreated per frame!)
    private var lutFilter: CIFilter?
    private var cachedLUTID: String?

    // Reusable CVPixelBufferPool for pure Apple Log frames
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0

    // Latest processed frame reference (guarded by lock, zero blocking on main thread)
    private let stateLock = NSLock()
    private var latestLogTexture: MTLTexture?
    private var latestFrameSize: CGSize = .zero
    private var activeLUTItem: LUTItem?
    private var cachedLogEnabled: Bool = true
    private var cachedLUTEnabled: Bool = true
    private var cachedInputIsAlreadyLog: Bool = false
    private var cachedZebrasEnabled: Bool = false
    private var zebraPhase: Float = 0

    // Consumers for VideoRecorder (Phase 4)
    weak var logFrameConsumer: LogFrameOutputConsumer?
    weak var audioFrameConsumer: AudioFrameOutputConsumer?

    // Optional weak MTKView reference for on-demand redraw
    weak var mtkView: MTKView?

    // Published monitoring toggles
    @Published var isLogEnabled: Bool = true {
        didSet {
            stateLock.lock()
            cachedLogEnabled = isLogEnabled
            stateLock.unlock()
        }
    }

    @Published var isLUTEnabled: Bool = true {
        didSet {
            stateLock.lock()
            cachedLUTEnabled = isLUTEnabled
            stateLock.unlock()
        }
    }

    @Published var isZebrasEnabled: Bool = false {
        didSet {
            stateLock.lock()
            cachedZebrasEnabled = isZebrasEnabled
            stateLock.unlock()
        }
    }

    @Published var isHistogramEnabled: Bool = false

    // Throttled 16-bin normalized luma histogram (updated only when isHistogramEnabled == true)
    @Published private(set) var histogramBins: [Float] = Array(repeating: 0, count: 32)
    private var frameCounter: Int = 0

    override init() {
        let mtlDevice = MTLCreateSystemDefaultDevice()
        self.device = mtlDevice
        self.commandQueue = mtlDevice?.makeCommandQueue()

        if let mtlDevice {
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, mtlDevice, nil, &cache)
            self.textureCache = cache

            // Single shared CIContext backed by Metal GPU (never recreated in frame loop)
            self.ciContext = CIContext(mtlDevice: mtlDevice, options: [
                .workingColorSpace: NSNull(),
                .cacheIntermediates: false
            ])
        } else {
            self.textureCache = nil
            self.ciContext = nil
        }

        super.init()
        buildPipelines()
    }

    // MARK: - Public Configuration

    func setLUT(_ item: LUTItem?) {
        stateLock.lock()
        activeLUTItem = item
        if let item, item.id != cachedLUTID {
            let filter = CIFilter(name: "CIColorCubeWithColorSpace")
            filter?.setValue(item.dimension, forKey: "inputCubeDimension")
            filter?.setValue(item.cubeData, forKey: "inputCubeData")
            filter?.setValue(colorSpace, forKey: "inputColorSpace")
            lutFilter = filter
            cachedLUTID = item.id
        } else if item == nil {
            lutFilter = nil
            cachedLUTID = nil
        }
        stateLock.unlock()
    }

    func setInputIsNativeAppleLog(_ isNativeLog: Bool) {
        stateLock.lock()
        cachedInputIsAlreadyLog = isNativeLog
        stateLock.unlock()
    }

    // MARK: - Pipeline Compilation

    private func buildPipelines() {
        guard let device, let library = device.makeDefaultLibrary() else { return }

        if let logFunc = library.makeFunction(name: "ycbcrToLogKernel") {
            logComputePipeline = try? device.makeComputePipelineState(function: logFunc)
        }

        if let zebraFunc = library.makeFunction(name: "zebraOverlayKernel") {
            zebraComputePipeline = try? device.makeComputePipelineState(function: zebraFunc)
        }

        if let vertFunc = library.makeFunction(name: "previewVertex"),
           let fragFunc = library.makeFunction(name: "previewFragment") {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertFunc
            descriptor.fragmentFunction = fragFunc
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            previewRenderPipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
        }
    }

    // MARK: - Reusable CVPixelBufferPool (IOSurface-backed for Zero-Copy Metal <-> AVAssetWriter)

    private func acquireOutputPixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pixelBufferPool == nil || poolWidth != width || poolHeight != height {
            var newPool: CVPixelBufferPool?
            let poolAttrs: [CFString: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey: 6
            ]
            let bufferAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
            ]
            CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                poolAttrs as CFDictionary,
                bufferAttrs as CFDictionary,
                &newPool
            )
            pixelBufferPool = newPool
            poolWidth = width
            poolHeight = height
        }

        guard let pool = pixelBufferPool else { return nil }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard status == kCVReturnSuccess else { return nil }
        return buffer
    }

    // MARK: - Process Incoming Camera Frame (runs on videoQueue)

    func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let textureCache,
              let commandQueue,
              let logComputePipeline else {
            return
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return }

        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isTenBit: Bool = (pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                              pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)

        let lumaFormat: MTLPixelFormat = isTenBit ? .r16Unorm : .r8Unorm
        let chromaFormat: MTLPixelFormat = isTenBit ? .rg16Unorm : .rg8Unorm

        var lumaCVTexture: CVMetalTexture?
        var chromaCVTexture: CVMetalTexture?

        let lumaStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            lumaFormat,
            width,
            height,
            0,
            &lumaCVTexture
        )
        let chromaStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            chromaFormat,
            width / 2,
            height / 2,
            1,
            &chromaCVTexture
        )

        guard lumaStatus == kCVReturnSuccess,
              chromaStatus == kCVReturnSuccess,
              let lumaCVTex = lumaCVTexture,
              let chromaCVTex = chromaCVTexture,
              let lumaTexture = CVMetalTextureGetTexture(lumaCVTex),
              let chromaTexture = CVMetalTextureGetTexture(chromaCVTex) else {
            return
        }

        // Acquire pooled IOSurface-backed BGRA output buffer for pure Log frame
        guard let outPixelBuffer = acquireOutputPixelBuffer(width: width, height: height) else {
            return
        }

        var outCVTexture: CVMetalTexture?
        let outStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            outPixelBuffer,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &outCVTexture
        )

        guard outStatus == kCVReturnSuccess,
              let outCVTex = outCVTexture,
              let outTexture = CVMetalTextureGetTexture(outCVTex),
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return
        }

        // Determine color matrix from buffer attachment
        let isBT2020 = Self.bufferUsesBT2020Matrix(pixelBuffer)

        stateLock.lock()
        let logOn = cachedLogEnabled
        let alreadyLog = cachedInputIsAlreadyLog
        stateLock.unlock()

        var params = LogProcessingParams(
            isTenBit: isTenBit ? 1 : 0,
            isBT2020: isBT2020 ? 1 : 0,
            enableAppleLog: logOn ? 1 : 0,
            inputIsAlreadyLog: alreadyLog ? 1 : 0
        )

        encoder.setComputePipelineState(logComputePipeline)
        encoder.setTexture(lumaTexture, index: 0)
        encoder.setTexture(chromaTexture, index: 1)
        encoder.setTexture(outTexture, index: 2)
        encoder.setBytes(&params, length: MemoryLayout<LogProcessingParams>.stride, index: 0)

        let threadWidth = logComputePipeline.threadExecutionWidth
        let threadHeight = max(1, logComputePipeline.maxTotalThreadsPerThreadgroup / threadWidth)
        let threadsPerThreadgroup = MTLSize(width: threadWidth, height: threadHeight, depth: 1)
        let threadgroups = MTLSize(
            width: (width + threadWidth - 1) / threadWidth,
            height: (height + threadHeight - 1) / threadHeight,
            depth: 1
        )
        encoder.dispatchThreadgroups(threadgroups, threadsPerThreadgroup: threadsPerThreadgroup)
        encoder.endEncoding()

        // Optional lightweight histogram (zero overhead when disabled)
        let computeHistogram = isHistogramEnabled && (frameCounter % 4 == 0)
        frameCounter = (frameCounter + 1) & 0xFFFF

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        commandBuffer.addCompletedHandler { [weak self] _ in
            guard let self else { return }
            // Keep CVMetalTexture references alive until GPU completes
            _ = lumaCVTex
            _ = chromaCVTex
            _ = outCVTex

            // Deliver pure Apple Log buffer (WITHOUT LUT burned in!) to VideoRecorder
            self.logFrameConsumer?.metalRenderer(
                self,
                didProduceLogPixelBuffer: outPixelBuffer,
                presentationTimeStamp: pts
            )

            // Update latest texture for preview
            self.stateLock.lock()
            self.latestLogTexture = outTexture
            self.latestFrameSize = CGSize(width: width, height: height)
            self.stateLock.unlock()

            if computeHistogram {
                self.updateHistogram(from: outPixelBuffer)
            }

            DispatchQueue.main.async { [weak self] in
                self?.mtkView?.setNeedsDisplay()
            }
        }

        commandBuffer.commit()
    }

    // MARK: - Helpers

    private static func bufferUsesBT2020Matrix(_ pixelBuffer: CVPixelBuffer) -> Bool {
        if let attachment = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) {
            return CFEqual(attachment, kCVImageBufferYCbCrMatrix_ITU_R_2020)
        }
        return false
    }

    // Lightweight subsampled luma histogram (reads ~1 in 64x64 grid pixels, negligible CPU impact)
    private func updateHistogram(from pixelBuffer: CVPixelBuffer) {
        let binCount = 32
        var bins = [Float](repeating: 0, count: binCount)

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)

        let stepX = max(1, width / 48)
        let stepY = max(1, height / 64)
        var maxCount: Float = 1.0

        var y = 0
        while y < height {
            let row = ptr + y * bytesPerRow
            var x = 0
            while x < width {
                let offset = x * 4
                let b = Float(row[offset])
                let g = Float(row[offset + 1])
                let r = Float(row[offset + 2])
                let luma = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0
                let idx = min(max(Int(luma * Float(binCount - 1)), 0), binCount - 1)
                bins[idx] += 1.0
                if bins[idx] > maxCount {
                    maxCount = bins[idx]
                }
                x += stepX
            }
            y += stepY
        }

        let normalized = bins.map { $0 / maxCount }
        DispatchQueue.main.async { [weak self] in
            self?.histogramBins = normalized
        }
    }

    static func aspectFillScale(contentSize: CGSize, drawableSize: CGSize) -> SIMD2<Float> {
        guard contentSize.width > 0, contentSize.height > 0,
              drawableSize.width > 0, drawableSize.height > 0 else {
            return SIMD2<Float>(1, 1)
        }
        let contentAspect = Float(contentSize.width / contentSize.height)
        let drawableAspect = Float(drawableSize.width / drawableSize.height)

        if drawableAspect > contentAspect {
            return SIMD2<Float>(1.0, contentAspect / drawableAspect)
        } else {
            return SIMD2<Float>(drawableAspect / contentAspect, 1.0)
        }
    }

    /// Maps a SwiftUI tap location inside the aspect-fill preview view to normalized AVCaptureDevice coordinates.
    func devicePoint(forViewPoint point: CGPoint, in viewSize: CGSize) -> CGPoint {
        stateLock.lock()
        let contentSize = latestFrameSize
        stateLock.unlock()

        guard viewSize.width > 0, viewSize.height > 0 else {
            return CGPoint(x: 0.5, y: 0.5)
        }

        let normX = Float(point.x / viewSize.width)
        let normY = Float(point.y / viewSize.height)
        let scale = Self.aspectFillScale(contentSize: contentSize, drawableSize: viewSize)

        let texX = min(max((normX - 0.5) * scale.x + 0.5, 0.0), 1.0)
        let texY = min(max((normY - 0.5) * scale.y + 0.5, 0.0), 1.0)

        // Rear camera sensor coordinate space is landscape-right rotated 90° relative to portrait preview.
        return CGPoint(x: CGFloat(texY), y: CGFloat(1.0 - texX))
    }

    /// Releases cached GPU texture references and flushes texture cache when stopping or backgrounding.
    func releaseCachedFrame() {
        stateLock.lock()
        latestLogTexture = nil
        stateLock.unlock()
        if let textureCache {
            CVMetalTextureCacheFlush(textureCache, 0)
        }
    }
}

// MARK: - MTKViewDelegate (Displays Preview with Optional LUT ONLY on Screen)

extension MetalCameraRenderer: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Drawable size handled dynamically in draw(in:)
    }

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let commandQueue,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }

        stateLock.lock()
        let texture = latestLogTexture
        let frameSize = latestFrameSize
        let useLUT = cachedLUTEnabled && lutFilter != nil
        let filter = lutFilter
        let zebrasOn = cachedZebrasEnabled
        if zebrasOn {
            zebraPhase = fmod(zebraPhase + 0.08, 2.0)
        }
        let phase = zebraPhase
        stateLock.unlock()

        guard let sourceTexture = texture else {
            // Clear to pure #000000 black while waiting for first camera frame
            if let rpd = view.currentRenderPassDescriptor {
                rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
                rpd.colorAttachments[0].loadAction = .clear
                if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
                    encoder.endEncoding()
                }
                commandBuffer.present(drawable)
                commandBuffer.commit()
            }
            return
        }

        let drawableSize = view.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }

        if useLUT, let filter, let ciContext {
            // Preview-only LUT path: single shared CIContext(mtlDevice:) + cached CIColorCubeWithColorSpace
            let inputImage = CIImage(
                mtlTexture: sourceTexture,
                options: [.colorSpace: colorSpace]
            )?.oriented(.downMirrored) // Match Metal top-left origin with CoreImage bottom-left origin

            if let inputImage {
                filter.setValue(inputImage, forKey: kCIInputImageKey)
                let graded = filter.outputImage ?? inputImage

                // Aspect-fill transform into drawable bounds
                let scaleX = drawableSize.width / graded.extent.width
                let scaleY = drawableSize.height / graded.extent.height
                let fillScale = max(scaleX, scaleY)
                let scaled = graded.transformed(by: CGAffineTransform(scaleX: fillScale, y: fillScale))
                let offsetX = (drawableSize.width - scaled.extent.width) * 0.5 - scaled.extent.origin.x
                let offsetY = (drawableSize.height - scaled.extent.height) * 0.5 - scaled.extent.origin.y
                let positioned = scaled.transformed(by: CGAffineTransform(translationX: offsetX, y: offsetY))

                let destinationBounds = CGRect(origin: .zero, size: drawableSize)
                ciContext.render(
                    positioned,
                    to: drawable.texture,
                    commandBuffer: commandBuffer,
                    bounds: destinationBounds,
                    colorSpace: colorSpace
                )

                // Apply optional zebra overlay after LUT grading
                if zebrasOn, let zebraPipeline = zebraComputePipeline,
                   let encoder = commandBuffer.makeComputeCommandEncoder() {
                    var threshold: Float = 0.90
                    var zPhase: Float = phase
                    encoder.setComputePipelineState(zebraPipeline)
                    encoder.setTexture(drawable.texture, index: 0)
                    encoder.setBytes(&threshold, length: MemoryLayout<Float>.stride, index: 0)
                    encoder.setBytes(&zPhase, length: MemoryLayout<Float>.stride, index: 1)
                    let tw = zebraPipeline.threadExecutionWidth
                    let th = max(1, zebraPipeline.maxTotalThreadsPerThreadgroup / tw)
                    encoder.dispatchThreadgroups(
                        MTLSize(
                            width: (Int(drawableSize.width) + tw - 1) / tw,
                            height: (Int(drawableSize.height) + th - 1) / th,
                            depth: 1
                        ),
                        threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1)
                    )
                    encoder.endEncoding()
                }
            }
        } else if let previewPipeline = previewRenderPipeline,
                  let rpd = view.currentRenderPassDescriptor {
            // Fast direct Metal path (LUT OFF — zero CoreImage overhead)
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            rpd.colorAttachments[0].loadAction = .clear

            if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) {
                var fragParams = PreviewFragmentParams(
                    scale: Self.aspectFillScale(contentSize: frameSize, drawableSize: drawableSize),
                    enableZebras: zebrasOn ? 1 : 0,
                    zebraThreshold: 0.90,
                    zebraPhase: phase
                )
                encoder.setRenderPipelineState(previewPipeline)
                encoder.setVertexBytes(&fragParams, length: MemoryLayout<PreviewFragmentParams>.stride, index: 0)
                encoder.setFragmentBytes(&fragParams, length: MemoryLayout<PreviewFragmentParams>.stride, index: 0)
                encoder.setFragmentTexture(sourceTexture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                encoder.endEncoding()
            }
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

// MARK: - SwiftUI MTKView Wrapper

struct MetalPreviewView: UIViewRepresentable {
    @ObservedObject var renderer: MetalCameraRenderer

    func makeUIView(context: Context) -> MTKView {
        let mtkView = MTKView()
        mtkView.device = renderer.device
        mtkView.delegate = renderer
        mtkView.framebufferOnly = false // Required for direct CIContext.render & zebra overlay
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.backgroundColor = .black
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = true
        mtkView.contentMode = .scaleAspectFill
        mtkView.clipsToBounds = true
        renderer.mtkView = mtkView
        return mtkView
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        if renderer.mtkView !== uiView {
            renderer.mtkView = uiView
        }
    }
}

// MARK: - CameraFrameConsumer Conformance

extension MetalCameraRenderer: CameraFrameConsumer {
    func cameraEngine(_ engine: CameraEngine, didOutputVideoBuffer sampleBuffer: CMSampleBuffer) {
        processSampleBuffer(sampleBuffer)
    }

    func cameraEngine(_ engine: CameraEngine, didOutputAudioBuffer sampleBuffer: CMSampleBuffer) {
        audioFrameConsumer?.metalRenderer(self, didReceiveAudioBuffer: sampleBuffer)
    }
}
