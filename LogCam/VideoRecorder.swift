import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Photos
import UIKit
import VideoToolbox

// MARK: - Recording State & Errors

enum RecordingState: Equatable {
    case idle
    case starting
    case recording
    case finalizing
}

enum VideoRecorderError: LocalizedError {
    case lowDiskSpace(availableMB: Int64)
    case writerSetupFailed(String)
    case writerFailed(String)
    case photoLibraryDeniedSavedToFiles(fileName: String)

    var errorDescription: String? {
        switch self {
        case .lowDiskSpace(let mb):
            return "Espacio insuficiente (\(mb) MB libres). Libera al menos 150 MB para grabar."
        case .writerSetupFailed(let reason):
            return "No se pudo iniciar la grabación: \(reason)"
        case .writerFailed(let reason):
            return "Error al grabar video: \(reason)"
        case .photoLibraryDeniedSavedToFiles(let name):
            return "Sin permiso de Fototeca. Video guardado en Archivos/LogCam/Recordings/\(name)."
        }
    }
}

// MARK: - Video Recorder (Pure Apple Log HEVC 10-bit + Synced AAC 48kHz)

final class VideoRecorder: NSObject, ObservableObject {

    // MARK: - Published UI State

    @Published private(set) var state: RecordingState = .idle
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var activeCodecLabel: String = "HEVC 10b"
    @Published private(set) var lastSavedMessage: String?
    @Published private(set) var errorMessage: String?

    var isRecording: Bool { state == .recording || state == .starting }

    var formattedDuration: String {
        let total = max(0, Int(elapsedSeconds))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
    }

    // MARK: - Dedicated Serial Writer Queue

    private let writerQueue = DispatchQueue(label: "com.logcam.writerQueue", qos: .userInitiated)

    // MARK: - AVAssetWriter Pipeline

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?

    private var currentOutputURL: URL?
    private var sessionStartTime: CMTime = .invalid
    private var hasStartedSession = false
    private var isWriting = false
    private var recordedVideoFrames: Int = 0

    private var durationTimer: DispatchSourceTimer?
    private var recordingStartWallTime: CFAbsoluteTime = 0
    private var backgroundObserver: NSObjectProtocol?

    // Minimum required free disk space before starting a recording (150 MB)
    private let minimumFreeBytes: Int64 = 150 * 1024 * 1024

    // MARK: - Init / Deinit

    override init() {
        super.init()
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isRecording else { return }
            self.stopRecording()
        }
    }

    deinit {
        if let observer = backgroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        stopTimer()
    }

    // MARK: - Public Recording API

    func startRecording(
        resolution: VideoResolution,
        preferTenBit: Bool,
        isLogProfile: Bool,
        isNativeAppleLog: Bool,
        videoTransform: CGAffineTransform = .identity
    ) {
        writerQueue.async { [weak self] in
            guard let self, !self.isWriting else { return }

            DispatchQueue.main.async {
                self.state = .starting
                self.errorMessage = nil
                self.lastSavedMessage = nil
                self.elapsedSeconds = 0
            }

            // 1. Verify sufficient storage before opening file
            if let freeBytes = self.availableDiskBytes(), freeBytes < self.minimumFreeBytes {
                let mb = freeBytes / (1024 * 1024)
                self.publishError(VideoRecorderError.lowDiskSpace(availableMB: mb).localizedDescription)
                DispatchQueue.main.async { self.state = .idle }
                return
            }

            // 2. Prepare temporary .mov destination URL
            let outputURL = self.makeTemporaryVideoURL()
            try? FileManager.default.removeItem(at: outputURL)

            // 3. Determine target encoding dimensions from active resolution
            // Note: camera buffers arrive in portrait or landscape according to connection rotation.
            // Dimensions will be configured lazily on the first actual CVPixelBuffer so they ALWAYS match 1:1.
            self.pendingConfig = PendingRecordingConfig(
                outputURL: outputURL,
                resolution: resolution,
                preferTenBit: preferTenBit,
                isLogProfile: isLogProfile,
                isNativeAppleLog: isNativeAppleLog,
                videoTransform: videoTransform
            )
            self.isWriting = true
            self.hasStartedSession = false
            self.sessionStartTime = .invalid
            self.recordedVideoFrames = 0

            DispatchQueue.main.async {
                self.state = .recording
            }
            self.startTimer()
        }
    }

    func stopRecording() {
        writerQueue.async { [weak self] in
            guard let self, self.isWriting else { return }
            self.isWriting = false
            self.pendingConfig = nil
            self.stopTimer()

            DispatchQueue.main.async {
                self.state = .finalizing
            }

            guard let writer = self.assetWriter, self.hasStartedSession, self.recordedVideoFrames > 0 else {
                self.cleanupPartialWriter()
                DispatchQueue.main.async {
                    self.state = .idle
                    self.elapsedSeconds = 0
                }
                return
            }

            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()

            let finishedURL = self.currentOutputURL
            writer.finishWriting { [weak self] in
                guard let self else { return }
                let status = writer.status
                let writerError = writer.error

                self.writerQueue.async {
                    self.releaseWriterReferences()
                }

                if status == .completed, let url = finishedURL {
                    self.saveVideoToPhotoLibraryOrFiles(url)
                } else {
                    if let url = finishedURL {
                        try? FileManager.default.removeItem(at: url)
                    }
                    let reason = writerError?.localizedDescription ?? "Estado inesperado (\(status.rawValue))"
                    self.publishError(VideoRecorderError.writerFailed(reason).localizedDescription)
                    DispatchQueue.main.async {
                        self.state = .idle
                    }
                }
            }
        }
    }

    // MARK: - Frame & Audio Ingestion (called from GPU completion & audioQueue)

    func appendLogVideoBuffer(_ pixelBuffer: CVPixelBuffer, presentationTimeStamp pts: CMTime) {
        writerQueue.async { [weak self] in
            guard let self, self.isWriting else { return }
            guard pts.isValid && pts.isNumeric else { return }

            // Lazily initialize AVAssetWriter on first frame so width/height match incoming CVPixelBuffer exactly
            if self.assetWriter == nil, let config = self.pendingConfig {
                let width = CVPixelBufferGetWidth(pixelBuffer)
                let height = CVPixelBufferGetHeight(pixelBuffer)
                guard width > 0, height > 0 else { return }

                let ok = self.configureWriter(
                    config: config,
                    width: width,
                    height: height
                )
                self.pendingConfig = nil
                if !ok {
                    self.isWriting = false
                    self.stopTimer()
                    DispatchQueue.main.async { self.state = .idle }
                    return
                }
            }

            guard let writer = self.assetWriter,
                  let vInput = self.videoInput,
                  let adaptor = self.pixelBufferAdaptor else {
                return
            }

            if writer.status == .unknown {
                guard writer.startWriting() else {
                    let msg = writer.error?.localizedDescription ?? "startWriting falló"
                    self.publishError(VideoRecorderError.writerSetupFailed(msg).localizedDescription)
                    self.abortWriter()
                    return
                }
            }

            guard writer.status == .writing else {
                let msg = writer.error?.localizedDescription ?? "writer status \(writer.status.rawValue)"
                self.publishError(VideoRecorderError.writerFailed(msg).localizedDescription)
                self.abortWriter()
                return
            }

            if !self.hasStartedSession {
                writer.startSession(atSourceTime: pts)
                self.sessionStartTime = pts
                self.hasStartedSession = true
            }

            guard vInput.isReadyForMoreMediaData else { return }
            if adaptor.append(pixelBuffer, withPresentationTime: pts) {
                self.recordedVideoFrames += 1
            }
        }
    }

    func appendAudioBuffer(_ sampleBuffer: CMSampleBuffer) {
        writerQueue.async { [weak self] in
            guard let self,
                  self.isWriting,
                  self.hasStartedSession,
                  let writer = self.assetWriter,
                  writer.status == .writing,
                  let aInput = self.audioInput,
                  aInput.isReadyForMoreMediaData else {
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid, pts.isNumeric, CMTimeCompare(pts, self.sessionStartTime) >= 0 else {
                return
            }

            aInput.append(sampleBuffer)
        }
    }

    // MARK: - Private Configuration & Fallback (HEVC 10-bit -> HEVC 8-bit)

    private struct PendingRecordingConfig {
        let outputURL: URL
        let resolution: VideoResolution
        let preferTenBit: Bool
        let isLogProfile: Bool
        let isNativeAppleLog: Bool
        let videoTransform: CGAffineTransform
    }

    private var pendingConfig: PendingRecordingConfig?

    private func configureWriter(config: PendingRecordingConfig, width: Int, height: Int) -> Bool {
        // Attempt HEVC Main10 first when requested, with automatic fallback to HEVC Main (8-bit)
        let profileAttempts: [(level: String, label: String)] = config.preferTenBit
            ? [
                (kVTProfileLevel_HEVC_Main10_AutoLevel as String, "HEVC 10b"),
                (kVTProfileLevel_HEVC_Main_AutoLevel as String, "HEVC 8b")
            ]
            : [
                (kVTProfileLevel_HEVC_Main_AutoLevel as String, "HEVC 8b")
            ]

        let targetBitrate: Int = (max(width, height) >= 3000) ? 50_000_000 : 25_000_000

        for attempt in profileAttempts {
            try? FileManager.default.removeItem(at: config.outputURL)

            guard let writer = try? AVAssetWriter(outputURL: config.outputURL, fileType: .mov) else {
                continue
            }

            let colorProperties: [String: Any]
            if config.isLogProfile || config.isNativeAppleLog {
                colorProperties = [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
                ]
            } else {
                colorProperties = [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ]
            }

            let compressionProperties: [String: Any] = [
                AVVideoAverageBitRateKey: targetBitrate,
                AVVideoProfileLevelKey: attempt.level,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 30
            ]

            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: colorProperties,
                AVVideoCompressionPropertiesKey: compressionProperties
            ]

            let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInput.expectsMediaDataInRealTime = true
            vInput.transform = config.videoTransform

            let adaptorAttributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]

            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: vInput,
                sourcePixelBufferAttributes: adaptorAttributes
            )

            guard writer.canAdd(vInput) else { continue }
            writer.add(vInput)

            // High-quality AAC audio (48 kHz, 128 kbps)
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000
            ]

            var addedAudioInput: AVAssetWriterInput?
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true
            if writer.canAdd(aInput) {
                writer.add(aInput)
                addedAudioInput = aInput
            }

            writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)

            self.assetWriter = writer
            self.videoInput = vInput
            self.audioInput = addedAudioInput
            self.pixelBufferAdaptor = adaptor
            self.currentOutputURL = config.outputURL

            DispatchQueue.main.async {
                self.activeCodecLabel = attempt.label
            }
            return true
        }

        publishError(VideoRecorderError.writerSetupFailed("HEVC no disponible en este dispositivo.").localizedDescription)
        return false
    }

    // MARK: - Save to Photo Library (with fallback to Documents/Recordings)

    private func saveVideoToPhotoLibraryOrFiles(_ fileURL: URL) {
        let saveAction: () -> Void = { [weak self] in
            guard let self else { return }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            }) { [weak self] success, error in
                guard let self else { return }
                if success {
                    try? FileManager.default.removeItem(at: fileURL)
                    DispatchQueue.main.async {
                        self.lastSavedMessage = "Guardado en Fototeca"
                        self.state = .idle
                    }
                } else {
                    self.moveToDocumentsRecordings(fileURL, errorNote: error?.localizedDescription)
                }
            }
        }

        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch status {
        case .authorized, .limited:
            saveAction()
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] newStatus in
                if newStatus == .authorized || newStatus == .limited {
                    saveAction()
                } else {
                    self?.moveToDocumentsRecordings(fileURL, errorNote: nil)
                }
            }
        case .denied, .restricted:
            moveToDocumentsRecordings(fileURL, errorNote: nil)
        @unknown default:
            moveToDocumentsRecordings(fileURL, errorNote: nil)
        }
    }

    private func moveToDocumentsRecordings(_ tempURL: URL, errorNote: String?) {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let recordingsDir = docs.appendingPathComponent("Recordings", isDirectory: true)
        if !fm.fileExists(atPath: recordingsDir.path) {
            try? fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        }

        let targetURL = recordingsDir.appendingPathComponent(tempURL.lastPathComponent)
        try? fm.removeItem(at: targetURL)
        do {
            try fm.moveItem(at: tempURL, to: targetURL)
            DispatchQueue.main.async {
                if let errorNote {
                    self.errorMessage = "Fototeca: \(errorNote). Guardado en Archivos."
                } else {
                    self.errorMessage = VideoRecorderError.photoLibraryDeniedSavedToFiles(fileName: targetURL.lastPathComponent).localizedDescription
                }
                self.state = .idle
            }
        } catch {
            DispatchQueue.main.async {
                self.errorMessage = "Error guardando video: \(error.localizedDescription)"
                self.state = .idle
            }
        }
    }

    // MARK: - Cleanup & Timer Helpers

    private func abortWriter() {
        isWriting = false
        pendingConfig = nil
        stopTimer()
        cleanupPartialWriter()
        DispatchQueue.main.async {
            self.state = .idle
            self.elapsedSeconds = 0
        }
    }

    private func cleanupPartialWriter() {
        assetWriter?.cancelWriting()
        if let url = currentOutputURL {
            try? FileManager.default.removeItem(at: url)
        }
        releaseWriterReferences()
    }

    private func releaseWriterReferences() {
        assetWriter = nil
        videoInput = nil
        audioInput = nil
        pixelBufferAdaptor = nil
        currentOutputURL = nil
        hasStartedSession = false
        sessionStartTime = .invalid
        recordedVideoFrames = 0
    }

    private func startTimer() {
        stopTimer()
        recordingStartWallTime = CFAbsoluteTimeGetCurrent()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.elapsedSeconds = max(0, CFAbsoluteTimeGetCurrent() - self.recordingStartWallTime)
        }
        timer.resume()
        durationTimer = timer
    }

    private func stopTimer() {
        durationTimer?.cancel()
        durationTimer = nil
    }

    private func makeTemporaryVideoURL() -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let timestamp = formatter.string(from: Date())
        let filename = "LogCam_\(timestamp).mov"
        return FileManager.default.temporaryDirectory.appendingPathComponent(filename)
    }

    private func availableDiskBytes() -> Int64? {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        if let values = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        return nil
    }

    private func publishError(_ message: String) {
        DispatchQueue.main.async {
            self.errorMessage = message
        }
    }
}

// MARK: - LogFrameOutputConsumer & AudioFrameOutputConsumer Conformance
// Receives Pure Log CVPixelBuffer (WITHOUT LUT burned in) and synced audio buffers.

extension VideoRecorder: LogFrameOutputConsumer, AudioFrameOutputConsumer {
    func metalRenderer(
        _ renderer: MetalCameraRenderer,
        didProduceLogPixelBuffer pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime
    ) {
        appendLogVideoBuffer(pixelBuffer, presentationTimeStamp: presentationTimeStamp)
    }

    func metalRenderer(
        _ renderer: MetalCameraRenderer,
        didReceiveAudioBuffer sampleBuffer: CMSampleBuffer
    ) {
        appendAudioBuffer(sampleBuffer)
    }
}
