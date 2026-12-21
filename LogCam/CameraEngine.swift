import AVFoundation
import Combine
import CoreMedia
import Foundation
import UIKit

// MARK: - Camera Configuration Types

enum VideoResolution: String, CaseIterable, Identifiable {
    case uhd4K = "4K"
    case fullHD1080p = "1080p"

    var id: String { rawValue }

    var dimensions: CMVideoDimensions {
        switch self {
        case .uhd4K:
            return CMVideoDimensions(width: 3840, height: 2160)
        case .fullHD1080p:
            return CMVideoDimensions(width: 1920, height: 1080)
        }
    }

    var shortLabel: String { rawValue }
}

enum VideoFrameRate: Int, CaseIterable, Identifiable {
    case fps24 = 24
    case fps30 = 30

    var id: Int { rawValue }

    var frameDuration: CMTime {
        CMTime(value: 1, timescale: CMTimeScale(rawValue))
    }

    var shortLabel: String { "\(rawValue)" }
}

enum ShutterPreset: Double, CaseIterable, Identifiable {
    case s1_24 = 24
    case s1_48 = 48
    case s1_50 = 50
    case s1_60 = 60
    case s1_100 = 100
    case s1_120 = 120
    case s1_250 = 250
    case s1_500 = 500
    case s1_1000 = 1000

    var id: Double { rawValue }

    var durationSeconds: Double { 1.0 / rawValue }

    var label: String { "1/\(Int(rawValue))" }
}

enum FocusModeState: String, Equatable {
    case auto = "AF"
    case manual = "MF"
    case locked = "AF-L"
}

enum ActivePixelFormatInfo: String, Equatable {
    case tenBit = "10-bit"
    case eightBit = "8-bit"
    case unknown = "--"
}

// MARK: - Capture Frame Delegate Protocol

protocol CameraFrameConsumer: AnyObject {
    func cameraEngine(_ engine: CameraEngine, didOutputVideoBuffer sampleBuffer: CMSampleBuffer)
    func cameraEngine(_ engine: CameraEngine, didOutputAudioBuffer sampleBuffer: CMSampleBuffer)
}

extension CameraFrameConsumer {
    func cameraEngine(_ engine: CameraEngine, didOutputAudioBuffer sampleBuffer: CMSampleBuffer) {}
}

// MARK: - Camera Engine

final class CameraEngine: NSObject, ObservableObject {

    // MARK: - Published UI State

    @Published private(set) var isSessionRunning = false
    @Published private(set) var isAuthorized = false
    @Published private(set) var permissionDenied = false
    @Published private(set) var isInterrupted = false
    @Published private(set) var errorMessage: String?

    @Published private(set) var resolution: VideoResolution = .uhd4K
    @Published private(set) var frameRate: VideoFrameRate = .fps24
    @Published private(set) var activePixelFormat: ActivePixelFormatInfo = .unknown
    @Published private(set) var isNativeAppleLogActive = false
    @Published private(set) var activeColorSpaceLabel: String = "sRGB"

    // Manual exposure controls
    @Published private(set) var isExposureLocked = false
    @Published private(set) var currentISO: Float = 100
    @Published private(set) var minISO: Float = 32
    @Published private(set) var maxISO: Float = 3200
    @Published private(set) var currentShutterSeconds: Double = 1.0 / 48.0
    @Published private(set) var minShutterSeconds: Double = 1.0 / 8000.0
    @Published private(set) var maxShutterSeconds: Double = 1.0 / 24.0

    // White balance controls (Kelvin)
    @Published private(set) var isWhiteBalanceLocked = false
    @Published private(set) var currentKelvin: Float = 5600
    @Published private(set) var currentTint: Float = 0

    // Focus controls
    @Published private(set) var focusModeState: FocusModeState = .auto
    @Published private(set) var currentLensPosition: Float = 0.5
    @Published private(set) var supportsManualFocus = false
    @Published private(set) var lastFocusPoint: CGPoint?

    // Frame consumer (Metal preview / VideoRecorder in Phases 3 & 4)
    weak var frameConsumer: CameraFrameConsumer?

    // MARK: - Session & Queues

    let captureSession = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "com.logcam.sessionQueue", qos: .userInitiated)
    let videoQueue = DispatchQueue(label: "com.logcam.videoQueue", qos: .userInteractive)
    let audioQueue = DispatchQueue(label: "com.logcam.audioQueue", qos: .userInitiated)

    private var videoDeviceInput: AVCaptureDeviceInput?
    private var audioDeviceInput: AVCaptureDeviceInput?
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()

    private var isConfigured = false
    private var observationTokens: [NSKeyValueObservation] = []
    private var notificationObservers: [NSObjectProtocol] = []
    private var shouldResumeSessionOnForeground = false

    // MARK: - Init / Deinit

    override init() {
        super.init()
        registerNotifications()
    }

    deinit {
        notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        notificationObservers.removeAll()
        observationTokens.forEach { $0.invalidate() }
        observationTokens.removeAll()
    }

    // MARK: - Public Lifecycle API

    func requestPermissionsAndStart() {
        let videoStatus = AVCaptureDevice.authorizationStatus(for: .video)
        switch videoStatus {
        case .authorized:
            isAuthorized = true
            permissionDenied = false
            requestMicrophonePermissionIfNeeded()
            startSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                DispatchQueue.main.async {
                    self.isAuthorized = granted
                    self.permissionDenied = !granted
                    if granted {
                        self.requestMicrophonePermissionIfNeeded()
                        self.startSession()
                    }
                }
            }
        case .denied, .restricted:
            isAuthorized = false
            permissionDenied = true
        @unknown default:
            isAuthorized = false
            permissionDenied = true
        }
    }

    func startSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.isConfigured {
                self.configureSession()
            }
            guard self.isConfigured, !self.captureSession.isRunning else { return }
            self.captureSession.startRunning()
            let running = self.captureSession.isRunning
            DispatchQueue.main.async {
                self.isSessionRunning = running
            }
        }
    }

    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self, self.captureSession.isRunning else { return }
            self.captureSession.stopRunning()
            DispatchQueue.main.async {
                self.isSessionRunning = false
            }
        }
    }

    // MARK: - Format Switching (Resolution & FPS)

    func setResolution(_ newResolution: VideoResolution) {
        guard newResolution != resolution else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.applyFormat(resolution: newResolution, frameRate: self.frameRate)
        }
    }

    func setFrameRate(_ newFrameRate: VideoFrameRate) {
        guard newFrameRate != frameRate else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.applyFormat(resolution: self.resolution, frameRate: newFrameRate)
        }
    }

    func setFormat(resolution newResolution: VideoResolution, frameRate newFrameRate: VideoFrameRate) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.applyFormat(resolution: newResolution, frameRate: newFrameRate)
        }
    }

    // MARK: - Manual Exposure Controls (ISO & Shutter)

    func setISO(_ iso: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }
            guard device.isExposureModeSupported(.custom) else { return }

            let clampedISO = Self.clamp(iso, min: device.activeFormat.minISO, max: device.activeFormat.maxISO)
            let clampedDuration = self.clampedExposureDuration(
                seconds: self.currentShutterSeconds,
                for: device
            )

            self.lockAndConfigure(device) {
                device.setExposureModeCustom(duration: clampedDuration, iso: clampedISO) { [weak self] _ in
                    self?.syncExposureReadouts(from: device)
                }
            }
            DispatchQueue.main.async {
                self.isExposureLocked = true
                self.currentISO = clampedISO
            }
        }
    }

    func setShutterSpeed(seconds: Double) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }
            guard device.isExposureModeSupported(.custom) else { return }

            let clampedDuration = self.clampedExposureDuration(seconds: seconds, for: device)
            let clampedISO = Self.clamp(
                device.iso,
                min: device.activeFormat.minISO,
                max: device.activeFormat.maxISO
            )

            self.lockAndConfigure(device) {
                device.setExposureModeCustom(duration: clampedDuration, iso: clampedISO) { [weak self] _ in
                    self?.syncExposureReadouts(from: device)
                }
            }
            DispatchQueue.main.async {
                self.isExposureLocked = true
                self.currentShutterSeconds = CMTimeGetSeconds(clampedDuration)
            }
        }
    }

    func setShutterPreset(_ preset: ShutterPreset) {
        setShutterSpeed(seconds: preset.durationSeconds)
    }

    func toggleExposureLock() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }
            if self.isExposureLocked {
                guard device.isExposureModeSupported(.continuousAutoExposure) else { return }
                self.lockAndConfigure(device) {
                    device.exposureMode = .continuousAutoExposure
                }
                DispatchQueue.main.async {
                    self.isExposureLocked = false
                }
            } else {
                if device.isExposureModeSupported(.custom) {
                    let clampedISO = Self.clamp(
                        device.iso,
                        min: device.activeFormat.minISO,
                        max: device.activeFormat.maxISO
                    )
                    let clampedDuration = self.clampedExposureDuration(
                        seconds: CMTimeGetSeconds(device.exposureDuration),
                        for: device
                    )
                    self.lockAndConfigure(device) {
                        device.setExposureModeCustom(duration: clampedDuration, iso: clampedISO, completionHandler: nil)
                    }
                    DispatchQueue.main.async {
                        self.isExposureLocked = true
                        self.currentISO = clampedISO
                        self.currentShutterSeconds = CMTimeGetSeconds(clampedDuration)
                    }
                } else if device.isExposureModeSupported(.locked) {
                    self.lockAndConfigure(device) {
                        device.exposureMode = .locked
                    }
                    DispatchQueue.main.async {
                        self.isExposureLocked = true
                    }
                }
            }
        }
    }

    // MARK: - White Balance Controls (Kelvin)

    func setWhiteBalanceKelvin(_ kelvin: Float, tint: Float? = nil) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }
            guard device.isWhiteBalanceModeSupported(.locked) else { return }

            let clampedKelvin = Self.clamp(kelvin, min: 2500, max: 8000)
            let clampedTint = Self.clamp(tint ?? self.currentTint, min: -150, max: 150)
            let tempAndTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                temperature: clampedKelvin,
                tint: clampedTint
            )
            let rawGains = device.deviceWhiteBalanceGains(for: tempAndTint)
            let safeGains = self.normalizedWhiteBalanceGains(rawGains, for: device)

            self.lockAndConfigure(device) {
                device.setWhiteBalanceModeLocked(with: safeGains, completionHandler: nil)
            }

            DispatchQueue.main.async {
                self.isWhiteBalanceLocked = true
                self.currentKelvin = clampedKelvin
                self.currentTint = clampedTint
            }
        }
    }

    func toggleWhiteBalanceLock() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }
            if self.isWhiteBalanceLocked {
                guard device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) else { return }
                self.lockAndConfigure(device) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                DispatchQueue.main.async {
                    self.isWhiteBalanceLocked = false
                }
            } else {
                guard device.isWhiteBalanceModeSupported(.locked) else { return }
                let safeGains = self.normalizedWhiteBalanceGains(device.deviceWhiteBalanceGains, for: device)
                let currentValues = device.temperatureAndTintValues(for: safeGains)
                self.lockAndConfigure(device) {
                    device.setWhiteBalanceModeLocked(with: safeGains, completionHandler: nil)
                }
                DispatchQueue.main.async {
                    self.isWhiteBalanceLocked = true
                    self.currentKelvin = Self.clamp(currentValues.temperature, min: 2500, max: 8000)
                    self.currentTint = Self.clamp(currentValues.tint, min: -150, max: 150)
                }
            }
        }
    }

    // MARK: - Focus Controls (Manual / Touch-to-Focus / Lock)

    func setManualFocus(lensPosition: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }
            guard device.isLockingFocusWithCustomLensPositionSupported else { return }

            let clamped = Self.clamp(lensPosition, min: 0.0, max: 1.0)
            self.lockAndConfigure(device) {
                device.setFocusModeLocked(lensPosition: clamped, completionHandler: nil)
            }
            DispatchQueue.main.async {
                self.focusModeState = .manual
                self.currentLensPosition = clamped
            }
        }
    }

    func focus(atDevicePoint devicePoint: CGPoint, lockAfterFocus: Bool = false) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }

            let clampedPoint = CGPoint(
                x: Self.clamp(Float(devicePoint.x), min: 0, max: 1).cgFloatValue,
                y: Self.clamp(Float(devicePoint.y), min: 0, max: 1).cgFloatValue
            )

            self.lockAndConfigure(device) {
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = clampedPoint
                }
                if lockAfterFocus && device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }

                // Also update exposure metering point only when unlocked
                if device.exposureMode != .custom && device.exposureMode != .locked && device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = clampedPoint
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                device.isSubjectAreaChangeMonitoringEnabled = !lockAfterFocus
            }

            DispatchQueue.main.async {
                self.lastFocusPoint = clampedPoint
                self.focusModeState = lockAfterFocus ? .locked : .auto
            }
        }
    }

    func toggleFocusLock() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }
            if self.focusModeState == .auto {
                guard device.isFocusModeSupported(.locked) else { return }
                let position = device.lensPosition
                self.lockAndConfigure(device) {
                    device.focusMode = .locked
                    device.isSubjectAreaChangeMonitoringEnabled = false
                }
                DispatchQueue.main.async {
                    self.focusModeState = .locked
                    self.currentLensPosition = position
                }
            } else {
                guard device.isFocusModeSupported(.continuousAutoFocus) else { return }
                self.lockAndConfigure(device) {
                    device.focusMode = .continuousAutoFocus
                    device.isSubjectAreaChangeMonitoringEnabled = true
                }
                DispatchQueue.main.async {
                    self.focusModeState = .auto
                }
            }
        }
    }

    // MARK: - Orientation Sync

    func updateVideoRotation(for orientation: AVCaptureVideoOrientation) {
        sessionQueue.async { [weak self] in
            guard let self, let connection = self.videoOutput.connection(with: .video) else { return }
            Self.applyOrientation(orientation, to: connection)
        }
    }

    // MARK: - Formatted Readouts

    var shutterLabel: String {
        guard currentShutterSeconds > 0 else { return "1/48" }
        let denominator = max(1, Int((1.0 / currentShutterSeconds).rounded()))
        return "1/\(denominator)"
    }

    var isoLabel: String {
        "ISO \(Int(currentISO.rounded()))"
    }

    var kelvinLabel: String {
        "\(Int((currentKelvin / 50).rounded() * 50))K"
    }

    var formatBadgeLabel: String {
        "\(resolution.shortLabel) · \(frameRate.shortLabel)"
    }

    // MARK: - Private Session Configuration

    private func requestMicrophonePermissionIfNeeded() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                self?.sessionQueue.async {
                    self?.attachAudioInputIfAuthorized()
                }
            }
        }
    }

    private func configureSession() {
        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }

        captureSession.sessionPreset = .inputPriority

        // 1. Select best rear wide-angle camera
        guard let camera = selectRearWideCamera() else {
            publishError("No se encontró una cámara trasera compatible.")
            return
        }

        do {
            let input = try AVCaptureDeviceInput(device: camera)
            guard captureSession.canAddInput(input) else {
                publishError("No se pudo añadir la entrada de video.")
                return
            }
            captureSession.addInput(input)
            videoDeviceInput = input
        } catch {
            publishError("Error iniciando cámara: \(error.localizedDescription)")
            return
        }

        // 2. Configure video output (prefer 10-bit 4:2:0 video range, fallback to 8-bit)
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)

        guard captureSession.canAddOutput(videoOutput) else {
            publishError("No se pudo añadir la salida de video.")
            return
        }
        captureSession.addOutput(videoOutput)

        // 3. Attach audio input & output if permitted
        attachAudioInputIfAuthorized()
        audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
        if captureSession.canAddOutput(audioOutput) {
            captureSession.addOutput(audioOutput)
        }

        // 4. Configure initial format (4K @ 24fps, preferring 10-bit / Apple Log / HLG)
        configureFormatLocked(device: camera, resolution: resolution, frameRate: frameRate)

        // 5. Configure pixel format after activeFormat is chosen
        configureVideoPixelFormat()

        // 6. Set initial portrait orientation
        if let connection = videoOutput.connection(with: .video) {
            Self.applyOrientation(.portrait, to: connection)
            if connection.isVideoStabilizationSupported {
                // Keep stabilization off for cinema consistency and lower thermal load
                connection.preferredVideoStabilizationMode = .off
            }
        }

        // 7. Observe live camera readouts efficiently (KVO)
        observeDeviceMetrics(camera)

        isConfigured = true
        publishDeviceCapabilities(camera)
    }

    private func attachAudioInputIfAuthorized() {
        guard audioDeviceInput == nil else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        guard let mic = AVCaptureDevice.default(for: .audio) else { return }

        do {
            let input = try AVCaptureDeviceInput(device: mic)
            captureSession.beginConfiguration()
            if captureSession.canAddInput(input) {
                captureSession.addInput(input)
                audioDeviceInput = input
            }
            captureSession.commitConfiguration()
        } catch {
            // Audio failure should not block video capture
        }
    }

    private func selectRearWideCamera() -> AVCaptureDevice? {
        if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) {
            return wide
        }
        return AVCaptureDevice.default(for: .video)
    }

    private func applyFormat(resolution targetResolution: VideoResolution, frameRate targetFPS: VideoFrameRate) {
        guard let device = videoDeviceInput?.device else { return }

        captureSession.beginConfiguration()
        configureFormatLocked(device: device, resolution: targetResolution, frameRate: targetFPS)
        configureVideoPixelFormat()
        captureSession.commitConfiguration()

        publishDeviceCapabilities(device)
    }

    private func configureFormatLocked(
        device: AVCaptureDevice,
        resolution targetResolution: VideoResolution,
        frameRate targetFPS: VideoFrameRate
    ) {
        let bestFormat = selectBestFormat(
            from: device.formats,
            targetDimensions: targetResolution.dimensions,
            targetFPS: targetFPS
        )

        lockAndConfigure(device) {
            if let format = bestFormat {
                device.activeFormat = format
            }

            // Disable Apple's aggressive Smart HDR tone mapping to keep footage flat/clean
            if device.activeFormat.isVideoHDRSupported {
                device.automaticallyAdjustsVideoHDREnabled = false
                device.isVideoHDREnabled = false
            }

            // Configure color space: prefer native Apple Log on iOS 17+ Pro devices
            let colorSpaceInfo = selectBestColorSpace(for: device.activeFormat)
            if device.activeFormat.supportedColorSpaces.contains(colorSpaceInfo.colorSpace) {
                device.activeColorSpace = colorSpaceInfo.colorSpace
            }

            // Lock target frame duration if supported by active format
            let fpsDouble = Double(targetFPS.rawValue)
            let supportsFPS = device.activeFormat.videoSupportedFrameRateRanges.contains { range in
                range.minFrameRate <= fpsDouble + 0.01 && fpsDouble <= range.maxFrameRate + 0.01
            }
            if supportsFPS {
                device.activeVideoMinFrameDuration = targetFPS.frameDuration
                device.activeVideoMaxFrameDuration = targetFPS.frameDuration
            }

            // Keep geometric distortion correction disabled if unavailable; enable low light boost off for predictable ISO
            if device.isLowLightBoostSupported {
                device.automaticallyEnablesLowLightBoostWhenAvailable = false
            }

            if device.isSmoothAutoFocusSupported {
                device.isSmoothAutoFocusEnabled = true
            }

            DispatchQueue.main.async {
                self.resolution = targetResolution
                self.frameRate = targetFPS
                self.isNativeAppleLogActive = colorSpaceInfo.isAppleLog
                self.activeColorSpaceLabel = colorSpaceInfo.label
            }
        }
    }

    private func configureVideoPixelFormat() {
        let supported = videoOutput.availableVideoPixelFormatTypes
        let tenBitVideoRange = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let eightBitFullRange = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

        if supported.contains(tenBitVideoRange) {
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: tenBitVideoRange
            ]
            DispatchQueue.main.async {
                self.activePixelFormat = .tenBit
            }
        } else if supported.contains(eightBitFullRange) {
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: eightBitFullRange
            ]
            DispatchQueue.main.async {
                self.activePixelFormat = .eightBit
            }
        } else if let first = supported.first {
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: first
            ]
            DispatchQueue.main.async {
                self.activePixelFormat = .eightBit
            }
        }
    }

    private func selectBestFormat(
        from formats: [AVCaptureDevice.Format],
        targetDimensions: CMVideoDimensions,
        targetFPS: VideoFrameRate
    ) -> AVCaptureDevice.Format? {
        let targetFPSDouble = Double(targetFPS.rawValue)

        let candidates = formats.filter { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let matchesSize = dims.width == targetDimensions.width && dims.height == targetDimensions.height
            let matchesFPS = format.videoSupportedFrameRateRanges.contains { range in
                range.minFrameRate <= targetFPSDouble + 0.01 && targetFPSDouble <= range.maxFrameRate + 0.01
            }
            return matchesSize && matchesFPS
        }

        guard !candidates.isEmpty else {
            // Fallback: match resolution regardless of FPS range, or return nil
            return formats.first { format in
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return dims.width == targetDimensions.width && dims.height == targetDimensions.height
            }
        }

        return candidates.max { lhs, rhs in
            score(format: lhs) < score(format: rhs)
        }
    }

    private func score(format: AVCaptureDevice.Format) -> Int {
        var points = 0
        let mediaSubType = CMFormatDescriptionGetMediaSubType(format.formatDescription)

        // Prefer 10-bit bi-planar formats (x420 / xf20)
        if mediaSubType == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
            mediaSubType == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange {
            points += 100
        }

        // Prefer native Apple Log (iOS 17+ Pro) and wide-gamut color spaces
        if #available(iOS 17.0, *) {
            if format.supportedColorSpaces.contains(.appleLog) {
                points += 200
            }
        }
        if format.supportedColorSpaces.contains(.HLG_BT2020) {
            points += 40
        } else if format.supportedColorSpaces.contains(.P3_D65) {
            points += 20
        }

        // Prefer unbinned formats for cleaner detail
        if !format.isVideoBinned {
            points += 10
        }

        // Avoid photo/HDR-forced high-overhead formats if standard video formats tie
        if !format.isVideoHDRSupported {
            points += 2
        }

        return points
    }

    private func selectBestColorSpace(for format: AVCaptureDevice.Format) -> (colorSpace: AVCaptureColorSpace, isAppleLog: Bool, label: String) {
        if #available(iOS 17.0, *) {
            if format.supportedColorSpaces.contains(.appleLog) {
                return (.appleLog, true, "Apple Log")
            }
        }
        if format.supportedColorSpaces.contains(.HLG_BT2020) {
            return (.HLG_BT2020, false, "BT.2020")
        }
        if format.supportedColorSpaces.contains(.P3_D65) {
            return (.P3_D65, false, "P3-D65")
        }
        return (.sRGB, false, "sRGB")
    }

    private func observeDeviceMetrics(_ device: AVCaptureDevice) {
        observationTokens.forEach { $0.invalidate() }
        observationTokens.removeAll()

        let isoToken = device.observe(\.iso, options: [.new]) { [weak self] dev, _ in
            guard let self, dev.exposureMode == .continuousAutoExposure || dev.exposureMode == .autoExpose else { return }
            let iso = dev.iso
            DispatchQueue.main.async {
                self.currentISO = iso
            }
        }

        let exposureToken = device.observe(\.exposureDuration, options: [.new]) { [weak self] dev, _ in
            guard let self, dev.exposureMode == .continuousAutoExposure || dev.exposureMode == .autoExpose else { return }
            let seconds = CMTimeGetSeconds(dev.exposureDuration)
            guard seconds.isFinite && seconds > 0 else { return }
            DispatchQueue.main.async {
                self.currentShutterSeconds = seconds
            }
        }

        let wbToken = device.observe(\.deviceWhiteBalanceGains, options: [.new]) { [weak self] dev, _ in
            guard let self, dev.whiteBalanceMode == .continuousAutoWhiteBalance || dev.whiteBalanceMode == .autoWhiteBalance else { return }
            let safeGains = self.normalizedWhiteBalanceGains(dev.deviceWhiteBalanceGains, for: dev)
            let values = dev.temperatureAndTintValues(for: safeGains)
            let kelvin = Self.clamp(values.temperature, min: 2500, max: 8000)
            let tint = Self.clamp(values.tint, min: -150, max: 150)
            DispatchQueue.main.async {
                self.currentKelvin = kelvin
                self.currentTint = tint
            }
        }

        let lensToken = device.observe(\.lensPosition, options: [.new]) { [weak self] dev, _ in
            guard let self, dev.focusMode != .locked else { return }
            let position = dev.lensPosition
            DispatchQueue.main.async {
                self.currentLensPosition = position
            }
        }

        observationTokens = [isoToken, exposureToken, wbToken, lensToken]
    }

    private func publishDeviceCapabilities(_ device: AVCaptureDevice) {
        let format = device.activeFormat
        let minDur = max(CMTimeGetSeconds(format.minExposureDuration), 1.0 / 16000.0)
        let maxDur = min(CMTimeGetSeconds(format.maxExposureDuration), 1.0)
        let minISOVal = format.minISO
        let maxISOVal = format.maxISO
        let manualFocus = device.isLockingFocusWithCustomLensPositionSupported
        let curISO = Self.clamp(device.iso, min: minISOVal, max: maxISOVal)
        let curShutter = max(CMTimeGetSeconds(device.exposureDuration), minDur)

        DispatchQueue.main.async {
            self.minISO = minISOVal
            self.maxISO = maxISOVal
            self.minShutterSeconds = minDur
            self.maxShutterSeconds = max(maxDur, minDur)
            self.supportsManualFocus = manualFocus
            self.currentISO = curISO
            self.currentShutterSeconds = curShutter
        }
    }

    private func syncExposureReadouts(from device: AVCaptureDevice) {
        let iso = device.iso
        let seconds = CMTimeGetSeconds(device.exposureDuration)
        DispatchQueue.main.async {
            self.currentISO = iso
            if seconds.isFinite && seconds > 0 {
                self.currentShutterSeconds = seconds
            }
        }
    }

    // MARK: - Helpers & Safety

    private func lockAndConfigure(_ device: AVCaptureDevice, _ block: () -> Void) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            block()
        } catch {
            publishError("Error configurando sensor: \(error.localizedDescription)")
        }
    }

    private func clampedExposureDuration(seconds: Double, for device: AVCaptureDevice) -> CMTime {
        let minSeconds = CMTimeGetSeconds(device.activeFormat.minExposureDuration)
        let maxFormatSeconds = CMTimeGetSeconds(device.activeFormat.maxExposureDuration)
        let maxFrameSeconds = 1.0 / Double(frameRate.rawValue)
        let upperBound = min(maxFormatSeconds, maxFrameSeconds)
        let clamped = min(max(seconds, minSeconds), max(upperBound, minSeconds))
        return CMTime(seconds: clamped, preferredTimescale: 1_000_000_000)
    }

    private func normalizedWhiteBalanceGains(
        _ gains: AVCaptureDevice.WhiteBalanceGains,
        for device: AVCaptureDevice
    ) -> AVCaptureDevice.WhiteBalanceGains {
        let maxGain = max(device.maxWhiteBalanceGain, 1.0)
        return AVCaptureDevice.WhiteBalanceGains(
            redGain: Self.clamp(gains.redGain, min: 1.0, max: maxGain),
            greenGain: Self.clamp(gains.greenGain, min: 1.0, max: maxGain),
            blueGain: Self.clamp(gains.blueGain, min: 1.0, max: maxGain)
        )
    }

    private static func clamp(_ value: Float, min minValue: Float, max maxValue: Float) -> Float {
        guard value.isFinite else { return minValue }
        return Swift.min(Swift.max(value, minValue), maxValue)
    }

    private static func applyOrientation(_ orientation: AVCaptureVideoOrientation, to connection: AVCaptureConnection) {
        if #available(iOS 17.0, *) {
            let angle: CGFloat
            switch orientation {
            case .portrait: angle = 90
            case .portraitUpsideDown: angle = 270
            case .landscapeRight: angle = 0
            case .landscapeLeft: angle = 180
            @unknown default: angle = 90
            }
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        } else {
            if connection.isVideoOrientationSupported {
                connection.videoOrientation = orientation
            }
        }
    }

    private func publishError(_ message: String) {
        DispatchQueue.main.async {
            self.errorMessage = message
        }
    }

    // MARK: - Notifications (Interruptions & Lifecycle)

    private func registerNotifications() {
        let center = NotificationCenter.default

        notificationObservers.append(
            center.addObserver(
                forName: .AVCaptureSessionWasInterrupted,
                object: captureSession,
                queue: .main
            ) { [weak self] _ in
                self?.isInterrupted = true
            }
        )

        notificationObservers.append(
            center.addObserver(
                forName: .AVCaptureSessionInterruptionEnded,
                object: captureSession,
                queue: .main
            ) { [weak self] _ in
                self?.isInterrupted = false
            }
        )

        notificationObservers.append(
            center.addObserver(
                forName: .AVCaptureSessionRuntimeError,
                object: captureSession,
                queue: .main
            ) { [weak self] notification in
                guard let self else { return }
                let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError
                if error?.code == .mediaServicesWereReset {
                    self.startSession()
                } else if let localized = error?.localizedDescription {
                    self.errorMessage = localized
                }
            }
        )

        notificationObservers.append(
            center.addObserver(
                forName: .AVCaptureDeviceSubjectAreaDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.focusModeState == .auto else { return }
                self.focus(atDevicePoint: CGPoint(x: 0.5, y: 0.5), lockAfterFocus: false)
            }
        )

        notificationObservers.append(
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.shouldResumeSessionOnForeground = self.isSessionRunning
                self.stopSession()
            }
        )

        notificationObservers.append(
            center.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.shouldResumeSessionOnForeground else { return }
                self.shouldResumeSessionOnForeground = false
                self.startSession()
            }
        )
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate & Audio

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let consumer = frameConsumer else { return }
        if output === videoOutput {
            consumer.cameraEngine(self, didOutputVideoBuffer: sampleBuffer)
        } else if output === audioOutput {
            consumer.cameraEngine(self, didOutputAudioBuffer: sampleBuffer)
        }
    }
}

// MARK: - Private Numeric Extension

private extension Float {
    var cgFloatValue: CGFloat { CGFloat(self) }
}
