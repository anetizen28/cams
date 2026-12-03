import Foundation
import AVFoundation
import CoreImage
import CoreMotion
import Photos
import Accelerate
import UIKit

enum CameraMode: String, CaseIterable {
    case single = "1 Кам"
    case dual = "2 Кам"
}

enum VideoResolution: String, CaseIterable {
    case p1080 = "1080p"
    case p4K = "4K"

    var portraitSize: CGSize {
        switch self {
        case .p1080: return CGSize(width: 1080, height: 1920)
        case .p4K: return CGSize(width: 2160, height: 3840)
        }
    }

    var sensorLandscapeDimensions: (width: Int32, height: Int32) {
        switch self {
        case .p1080: return (1920, 1080)
        case .p4K: return (3840, 2160)
        }
    }
}

enum DualLayout: String, CaseIterable {
    case pip = "PiP"
    case split = "Сплит"
}

enum PiPCorner: Int, CaseIterable {
    case topLeft = 0
    case topRight = 1
    case bottomRight = 2
    case bottomLeft = 3

    var next: PiPCorner {
        PiPCorner(rawValue: (rawValue + 1) % Self.allCases.count) ?? .topRight
    }
}

final class CameraManager: NSObject, ObservableObject {
    // MARK: - Published UI State
    @Published var cameraMode: CameraMode = .single
    @Published var resolution: VideoResolution = .p1080
    @Published var isFrontCamera: Bool = false
    @Published var dualLayout: DualLayout = .pip
    @Published var pipCorner: PiPCorner = .topRight
    @Published var isDualSwapped: Bool = false
    @Published var isMultiCamSupported: Bool = AVCaptureMultiCamSession.isMultiCamSupported

    @Published var isRecording: Bool = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var currentFPS: Int = 0

    @Published var availableZoomPresets: [CGFloat] = [1.0]
    @Published var currentZoomDisplay: CGFloat = 1.0

    @Published var isHorizonLockActive: Bool = false
    @Published var horizonRollRadians: Double = 0

    @Published var isAEAFLocked: Bool = false
    @Published var exposureBias: Float = 0

    @Published var audioLevel: Float = 0
    @Published var isAudioClipping: Bool = false
    @Published var availableMicrophones: [MicrophoneOption] = [MicrophoneOption(id: "auto", name: "Авто")]

    @Published var statusMessage: String?
    @Published var permissionDenied: Bool = false

    let previewRelay = PreviewRelay()

    // MARK: - Queues & Synchronization
    private let sessionQueue = DispatchQueue(label: "com.switchcam60.session", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "com.switchcam60.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.switchcam60.audio", qos: .userInitiated)
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.switchcam60.motion"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let stateLock = NSLock()

    // MARK: - Capture Session State
    private var captureSession: AVCaptureSession?
    private var singleVideoInput: AVCaptureDeviceInput?
    private var singleVideoOutput: AVCaptureVideoDataOutput?

    private var backDualInput: AVCaptureDeviceInput?
    private var frontDualInput: AVCaptureDeviceInput?
    private var backDualOutput: AVCaptureVideoDataOutput?
    private var frontDualOutput: AVCaptureVideoDataOutput?

    private var audioInput: AVCaptureDeviceInput?
    private var audioOutput: AVCaptureAudioDataOutput?

    private var activeVideoDevice: AVCaptureDevice?
    private var dualBackDevice: AVCaptureDevice?
    private var dualFrontDevice: AVCaptureDevice?

    private var wideBaseZoomFactor: CGFloat = 1.0
    private var pinchStartDisplayZoom: CGFloat = 1.0
    private var isSwitchingCamera = false

    // MARK: - Compositing & GPU
    private let ciContext: CIContext = {
        if let mtlDevice = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: mtlDevice, options: [
                .cacheIntermediates: false,
                .workingColorSpace: NSNull()
            ])
        }
        return CIContext(options: [.cacheIntermediates: false])
    }()
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var pixelBufferPool: CVPixelBufferPool?
    private var outputSize: CGSize = CGSize(width: 1080, height: 1920)
    private var latestFrontPixelBuffer: CVPixelBuffer?

    // Cached PiP mask
    private var cachedPipRect: CGRect = .zero
    private var cachedPipMask: CIImage?
    private var cachedPipBorder: CIImage?

    // MARK: - Motion / HorizonLock
    private let motionManager = CMMotionManager()
    private var _horizonLockActive: Bool = false
    private var _horizonRollRadians: Double = 0
    private var lastMotionUIUpdate: CFTimeInterval = 0

    // MARK: - Thread-Safe Settings Mirror
    private var _cameraMode: CameraMode = .single
    private var _resolution: VideoResolution = .p1080
    private var _isFrontCamera: Bool = false
    private var _dualLayout: DualLayout = .pip
    private var _pipCorner: PiPCorner = .topRight
    private var _isDualSwapped: Bool = false
    private var _audioMeterEnabled: Bool = true
    private var _mirrorFrontCamera: Bool = true
    private var _selectedMicID: String = "auto"

    // MARK: - Recording State (AVAssetWriter)
    private var assetWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioWriterInput: AVAssetWriterInput?
    private var recordingURL: URL?
    private var _isRecording: Bool = false
    private var writerSessionStarted: Bool = false
    private var recordingStartPTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var lastAudioPTS: CMTime = .invalid
    private var durationTimer: Timer?
    private var recordingWallStart: Date?

    // MARK: - FPS & Audio Metering
    private var fpsFrameCount: Int = 0
    private var fpsLastTimestamp: CFTimeInterval = 0
    private var lastAudioUIUpdate: CFTimeInterval = 0

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        motionManager.stopDeviceMotionUpdates()
    }

    // MARK: - Lifecycle
    func start() {
        checkPermissionsAndStart()
    }

    func stop() {
        stopMotionUpdates()
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self._isRecording {
                self.finishRecordingInternal()
            }
            self.captureSession?.stopRunning()
        }
    }

    private func checkPermissionsAndStart() {
        let videoStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)

        let group = DispatchGroup()
        var videoGranted = (videoStatus == .authorized)
        var audioGranted = (audioStatus == .authorized)

        if videoStatus == .notDetermined {
            group.enter()
            AVCaptureDevice.requestAccess(for: .video) { granted in
                videoGranted = granted
                group.leave()
            }
        }

        if audioStatus == .notDetermined {
            group.enter()
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                audioGranted = granted
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            if !videoGranted || !audioGranted {
                self.permissionDenied = true
                return
            }
            self.permissionDenied = false
            self.sessionQueue.async {
                self.configureAudioSession()
                self.refreshMicrophonesInternal()
                self.rebuildSession()
            }
        }
    }

    // MARK: - Audio Session & Microphones
    private func configureAudioSession() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers]
            )
            try audioSession.setActive(true)
            applyMicrophoneSelectionInternal(_selectedMicID)
        } catch {
            postStatus("Ошибка аудиосессии")
        }
    }

    @objc private func handleAudioRouteChange() {
        sessionQueue.async { [weak self] in
            self?.refreshMicrophonesInternal()
        }
    }

    func refreshMicrophones() {
        sessionQueue.async { [weak self] in
            self?.refreshMicrophonesInternal()
        }
    }

    private func refreshMicrophonesInternal() {
        let audioSession = AVAudioSession.sharedInstance()
        var options: [MicrophoneOption] = [MicrophoneOption(id: "auto", name: "Авто")]

        if let inputs = audioSession.availableInputs {
            for port in inputs {
                if port.portType == .builtInMic {
                    if let sources = port.dataSources, !sources.isEmpty {
                        for source in sources {
                            let label: String
                            switch source.orientation {
                            case .bottom: label = "Нижний"
                            case .front: label = "Фронтальный"
                            case .back: label = "Тыловой"
                            case .top: label = "Верхний"
                            default: label = source.dataSourceName
                            }
                            options.append(MicrophoneOption(id: "ds:\(source.dataSourceID.intValue)", name: label))
                        }
                    } else {
                        options.append(MicrophoneOption(id: "port:\(port.uid)", name: "Встроенный"))
                    }
                } else {
                    options.append(MicrophoneOption(id: "port:\(port.uid)", name: "Внешний: \(port.portName)"))
                }
            }
        }

        DispatchQueue.main.async {
            self.availableMicrophones = options
        }
    }

    func applyMicrophoneSelection(_ id: String) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self._selectedMicID = id
            self.applyMicrophoneSelectionInternal(id)
        }
    }

    private func applyMicrophoneSelectionInternal(_ id: String) {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            if id == "auto" || id.isEmpty {
                try audioSession.setPreferredInput(nil)
                if let builtIn = audioSession.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                    try builtIn.setPreferredDataSource(nil)
                }
            } else if id.hasPrefix("ds:") {
                let rawID = Int(id.dropFirst(3))
                if let builtIn = audioSession.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                    try audioSession.setPreferredInput(builtIn)
                    if let source = builtIn.dataSources?.first(where: { $0.dataSourceID.intValue == rawID }) {
                        try builtIn.setPreferredDataSource(source)
                    }
                }
            } else if id.hasPrefix("port:") {
                let uid = String(id.dropFirst(5))
                if let port = audioSession.availableInputs?.first(where: { $0.uid == uid }) {
                    try audioSession.setPreferredInput(port)
                }
            }
        } catch {
            // Keep current system microphone if switch fails
        }
    }

    // MARK: - Mode & Resolution Switching
    func setCameraMode(_ mode: CameraMode) {
        if mode == .dual && !isMultiCamSupported {
            postStatus("Режим 2 камер не поддерживается")
            return
        }
        sessionQueue.async { [weak self] in
            guard let self = self, !self._isRecording else { return }
            guard self._cameraMode != mode else { return }
            self._cameraMode = mode
            DispatchQueue.main.async {
                self.cameraMode = mode
                self.isAEAFLocked = false
                self.exposureBias = 0
            }
            self.rebuildSession()
        }
    }

    func setResolution(_ res: VideoResolution) {
        sessionQueue.async { [weak self] in
            guard let self = self, !self._isRecording else { return }
            guard self._resolution != res else { return }
            self._resolution = res
            DispatchQueue.main.async {
                self.resolution = res
            }
            if self._cameraMode == .single {
                self.rebuildSession()
            }
        }
    }

    func setDualLayout(_ layout: DualLayout) {
        stateLock.lock()
        _dualLayout = layout
        stateLock.unlock()
        DispatchQueue.main.async {
            self.dualLayout = layout
        }
    }

    func cyclePiPCorner() {
        stateLock.lock()
        let next = _pipCorner.next
        _pipCorner = next
        stateLock.unlock()
        DispatchQueue.main.async {
            self.pipCorner = next
        }
    }

    func swapDualCameras() {
        stateLock.lock()
        _isDualSwapped.toggle()
        let swapped = _isDualSwapped
        stateLock.unlock()
        DispatchQueue.main.async {
            self.isDualSwapped = swapped
        }
    }

    func setAudioMeterEnabled(_ enabled: Bool) {
        stateLock.lock()
        _audioMeterEnabled = enabled
        stateLock.unlock()
        if !enabled {
            DispatchQueue.main.async {
                self.audioLevel = 0
                self.isAudioClipping = false
            }
        }
    }

    func setMirrorFrontCamera(_ mirror: Bool) {
        stateLock.lock()
        _mirrorFrontCamera = mirror
        stateLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self._cameraMode == .single, self._isFrontCamera,
               let conn = self.singleVideoOutput?.connection(with: .video),
               conn.isVideoMirroringSupported {
                conn.isVideoMirrored = mirror
            } else if self._cameraMode == .dual,
                      let conn = self.frontDualOutput?.connection(with: .video),
                      conn.isVideoMirroringSupported {
                conn.isVideoMirrored = mirror
            }
        }
    }

    // MARK: - Build Capture Sessions
    private func rebuildSession() {
        if let existing = captureSession {
            existing.stopRunning()
            captureSession = nil
        }

        singleVideoInput = nil
        singleVideoOutput = nil
        backDualInput = nil
        frontDualInput = nil
        backDualOutput = nil
        frontDualOutput = nil
        audioInput = nil
        audioOutput = nil
        activeVideoDevice = nil
        dualBackDevice = nil
        dualFrontDevice = nil
        latestFrontPixelBuffer = nil
        previewRelay.flush()

        let targetSize: CGSize = (_cameraMode == .single) ? _resolution.portraitSize : VideoResolution.p1080.portraitSize
        outputSize = targetSize
        recreatePixelBufferPool(size: targetSize)

        if _cameraMode == .single {
            buildSingleCameraSession()
        } else {
            buildDualCameraSession()
        }
    }

    private func recreatePixelBufferPool(size: CGSize) {
        pixelBufferPool = nil
        cachedPipRect = .zero
        cachedPipMask = nil
        cachedPipBorder = nil

        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 6
        ]
        let bufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufferAttrs as CFDictionary, &pool)
        pixelBufferPool = pool
    }

    private func bestSingleBackDevice() -> AVCaptureDevice? {
        if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) {
            return triple
        }
        if let dualWide = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) {
            return dualWide
        }
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    private func bestFrontDevice() -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
    }

    private func buildSingleCameraSession() {
        let session = AVCaptureSession()
        session.automaticallyConfiguresApplicationAudioSession = false
        session.beginConfiguration()
        session.sessionPreset = .inputPriority

        guard let device = _isFrontCamera ? bestFrontDevice() : bestSingleBackDevice() else {
            session.commitConfiguration()
            postStatus("Камера недоступна")
            return
        }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) {
                session.addInput(input)
                singleVideoInput = input
                activeVideoDevice = device
            }
        } catch {
            session.commitConfiguration()
            postStatus("Ошибка входа камеры")
            return
        }

        let dims = _resolution.sensorLandscapeDimensions
        configureDeviceFormat(device: device, targetWidth: dims.width, targetHeight: dims.height, targetFPS: 60, multiCam: false)
        setupZoomCapabilities(for: device, isDualMode: false, isFront: _isFrontCamera)

        let vOut = AVCaptureVideoDataOutput()
        vOut.alwaysDiscardsLateVideoFrames = true
        vOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        vOut.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(vOut) {
            session.addOutput(vOut)
            singleVideoOutput = vOut
            if let conn = vOut.connection(with: .video) {
                if conn.isVideoRotationAngleSupported(90) {
                    conn.videoRotationAngle = 90
                }
                if conn.isVideoMirroringSupported {
                    conn.isVideoMirrored = _isFrontCamera ? _mirrorFrontCamera : false
                }
                if conn.isVideoStabilizationSupported {
                    conn.preferredVideoStabilizationMode = .standard
                }
            }
        }

        attachAudio(to: session, useExplicitConnections: false)

        session.commitConfiguration()
        captureSession = session
        session.startRunning()
    }

    private func buildDualCameraSession() {
        guard AVCaptureMultiCamSession.isMultiCamSupported else {
            _cameraMode = .single
            DispatchQueue.main.async { self.cameraMode = .single }
            buildSingleCameraSession()
            return
        }

        let session = AVCaptureMultiCamSession()
        session.automaticallyConfiguresApplicationAudioSession = false
        session.beginConfiguration()

        guard let backDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let frontDevice = bestFrontDevice() else {
            session.commitConfiguration()
            postStatus("Не найдены обе камеры")
            return
        }

        do {
            let backIn = try AVCaptureDeviceInput(device: backDevice)
            let frontIn = try AVCaptureDeviceInput(device: frontDevice)

            if session.canAddInput(backIn) {
                session.addInputWithNoConnections(backIn)
                backDualInput = backIn
                dualBackDevice = backDevice
                activeVideoDevice = backDevice
            }
            if session.canAddInput(frontIn) {
                session.addInputWithNoConnections(frontIn)
                frontDualInput = frontIn
                dualFrontDevice = frontDevice
            }

            configureDeviceFormat(device: backDevice, targetWidth: 1920, targetHeight: 1080, targetFPS: 30, multiCam: true)
            configureDeviceFormat(device: frontDevice, targetWidth: 1920, targetHeight: 1080, targetFPS: 30, multiCam: true)
            setupZoomCapabilities(for: backDevice, isDualMode: true, isFront: false)

            let backOut = AVCaptureVideoDataOutput()
            backOut.alwaysDiscardsLateVideoFrames = true
            backOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            backOut.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(backOut) {
                session.addOutputWithNoConnections(backOut)
                backDualOutput = backOut
                if let port = backIn.ports(for: .video, sourceDeviceType: backDevice.deviceType, sourceDevicePosition: .back).first {
                    let conn = AVCaptureConnection(inputPorts: [port], output: backOut)
                    if session.canAddConnection(conn) {
                        session.addConnection(conn)
                        if conn.isVideoRotationAngleSupported(90) { conn.videoRotationAngle = 90 }
                        if conn.isVideoStabilizationSupported { conn.preferredVideoStabilizationMode = .standard }
                    }
                }
            }

            let frontOut = AVCaptureVideoDataOutput()
            frontOut.alwaysDiscardsLateVideoFrames = true
            frontOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            frontOut.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(frontOut) {
                session.addOutputWithNoConnections(frontOut)
                frontDualOutput = frontOut
                if let port = frontIn.ports(for: .video, sourceDeviceType: frontDevice.deviceType, sourceDevicePosition: .front).first {
                    let conn = AVCaptureConnection(inputPorts: [port], output: frontOut)
                    if session.canAddConnection(conn) {
                        session.addConnection(conn)
                        if conn.isVideoRotationAngleSupported(90) { conn.videoRotationAngle = 90 }
                        if conn.isVideoMirroringSupported { conn.isVideoMirrored = _mirrorFrontCamera }
                    }
                }
            }

            attachAudio(to: session, useExplicitConnections: true)
        } catch {
            session.commitConfiguration()
            postStatus("Ошибка запуска 2 камер")
            return
        }

        session.commitConfiguration()
        captureSession = session
        session.startRunning()
    }

    private func attachAudio(to session: AVCaptureSession, useExplicitConnections: Bool) {
        guard let mic = AVCaptureDevice.default(for: .audio) else { return }
        do {
            let aIn = try AVCaptureDeviceInput(device: mic)
            let aOut = AVCaptureAudioDataOutput()
            aOut.setSampleBufferDelegate(self, queue: audioQueue)

            if useExplicitConnections {
                if session.canAddInput(aIn) && session.canAddOutput(aOut) {
                    session.addInputWithNoConnections(aIn)
                    session.addOutputWithNoConnections(aOut)
                    if let port = aIn.ports(for: .audio, sourceDeviceType: mic.deviceType, sourceDevicePosition: .unspecified).first {
                        let conn = AVCaptureConnection(inputPorts: [port], output: aOut)
                        if session.canAddConnection(conn) {
                            session.addConnection(conn)
                        }
                    }
                    audioInput = aIn
                    audioOutput = aOut
                }
            } else {
                if session.canAddInput(aIn) {
                    session.addInput(aIn)
                    audioInput = aIn
                }
                if session.canAddOutput(aOut) {
                    session.addOutput(aOut)
                    audioOutput = aOut
                }
            }
        } catch {
            postStatus("Ошибка микрофона")
        }
    }

    private func configureDeviceFormat(device: AVCaptureDevice, targetWidth: Int32, targetHeight: Int32, targetFPS: Int32, multiCam: Bool) {
        let candidates = device.formats.filter { format in
            if multiCam && !format.isMultiCamSupported { return false }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width == targetWidth && dims.height == targetHeight else { return false }
            return format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(targetFPS) }
        }

        let preferredFormat: AVCaptureDevice.Format? = {
            if let sdr = candidates.first(where: {
                let sub = CMFormatDescriptionGetMediaSubType($0.formatDescription)
                return sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            }) {
                return sdr
            }
            if let first = candidates.first {
                return first
            }
            let fallback1080 = device.formats.filter { format in
                if multiCam && !format.isMultiCamSupported { return false }
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return dims.width == 1920 && dims.height == 1080 &&
                    format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(targetFPS) }
            }
            if let sdr1080 = fallback1080.first(where: {
                let sub = CMFormatDescriptionGetMediaSubType($0.formatDescription)
                return sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            }) {
                return sdr1080
            }
            if let any1080 = fallback1080.first {
                return any1080
            }
            return device.formats.first(where: { format in
                if multiCam && !format.isMultiCamSupported { return false }
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return dims.width == 1280 && dims.height == 720
            })
        }()

        do {
            try device.lockForConfiguration()
            if let fmt = preferredFormat {
                device.activeFormat = fmt
                let maxRate = fmt.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
                let clampedFPS = min(Double(targetFPS), maxRate)
                let frameDuration = CMTime(value: 1, timescale: CMTimeScale(clampedFPS))
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            device.unlockForConfiguration()
        } catch {
            // Keep default format
        }
    }

    // MARK: - Seamless Camera Flip (Single Mode, works during recording)
    func flipSingleCamera() {
        sessionQueue.async { [weak self] in
            guard let self = self, self._cameraMode == .single, !self.isSwitchingCamera else { return }
            guard let session = self.captureSession, let currentInput = self.singleVideoInput else { return }

            self.isSwitchingCamera = true
            let nextIsFront = !self._isFrontCamera
            guard let nextDevice = nextIsFront ? self.bestFrontDevice() : self.bestSingleBackDevice() else {
                self.isSwitchingCamera = false
                return
            }

            do {
                let nextInput = try AVCaptureDeviceInput(device: nextDevice)

                session.beginConfiguration()
                session.removeInput(currentInput)
                if session.canAddInput(nextInput) {
                    session.addInput(nextInput)
                    self.singleVideoInput = nextInput
                    self.activeVideoDevice = nextDevice
                    self._isFrontCamera = nextIsFront
                } else {
                    session.addInput(currentInput)
                }

                let dims = self._resolution.sensorLandscapeDimensions
                self.configureDeviceFormat(device: nextDevice, targetWidth: dims.width, targetHeight: dims.height, targetFPS: 60, multiCam: false)
                self.setupZoomCapabilities(for: nextDevice, isDualMode: false, isFront: nextIsFront)

                if let conn = self.singleVideoOutput?.connection(with: .video) {
                    if conn.isVideoRotationAngleSupported(90) {
                        conn.videoRotationAngle = 90
                    }
                    if conn.isVideoMirroringSupported {
                        conn.isVideoMirrored = nextIsFront ? self._mirrorFrontCamera : false
                    }
                    if conn.isVideoStabilizationSupported {
                        conn.preferredVideoStabilizationMode = .standard
                    }
                }
                session.commitConfiguration()

                DispatchQueue.main.async {
                    self.isFrontCamera = nextIsFront
                    self.isAEAFLocked = false
                    self.exposureBias = 0
                }
            } catch {
                self.postStatus("Не удалось переключить камеру")
            }
            self.isSwitchingCamera = false
        }
    }

    // MARK: - Zoom & Lenses
    private func setupZoomCapabilities(for device: AVCaptureDevice, isDualMode: Bool, isFront: Bool) {
        if isFront {
            wideBaseZoomFactor = 1.0
            applyHardwareZoom(device: device, displayZoom: 1.0)
            DispatchQueue.main.async {
                self.availableZoomPresets = [1.0]
                self.currentZoomDisplay = 1.0
            }
            return
        }

        if isDualMode {
            wideBaseZoomFactor = 1.0
            let maxDualZoom = min(3.0, device.maxAvailableVideoZoomFactor)
            var presets: [CGFloat] = [1.0]
            if maxDualZoom >= 2.0 { presets.append(2.0) }
            if maxDualZoom >= 3.0 { presets.append(3.0) }
            applyHardwareZoom(device: device, displayZoom: 1.0)
            DispatchQueue.main.async {
                self.availableZoomPresets = presets
                self.currentZoomDisplay = 1.0
            }
            return
        }

        let switchOvers = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
        let hasUltraWide = (device.deviceType == .builtInTripleCamera || device.deviceType == .builtInDualWideCamera)
        let baseWide: CGFloat = hasUltraWide ? (switchOvers.first ?? 2.0) : 1.0
        wideBaseZoomFactor = baseWide

        let maxHardware = device.maxAvailableVideoZoomFactor
        var presets: [CGFloat] = []
        if hasUltraWide {
            presets.append(0.5)
        }
        presets.append(1.0)
        if baseWide * 2.0 <= maxHardware {
            presets.append(2.0)
        }
        if baseWide * 5.0 <= maxHardware {
            presets.append(5.0)
        }

        applyHardwareZoom(device: device, displayZoom: 1.0)
        DispatchQueue.main.async {
            self.availableZoomPresets = presets
            self.currentZoomDisplay = 1.0
        }
    }

    func setDisplayZoom(_ displayZoom: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            let targetDevice = (self._cameraMode == .dual) ? self.dualBackDevice : self.activeVideoDevice
            guard let device = targetDevice else { return }
            if self._cameraMode == .single && self._isFrontCamera { return }
            self.applyHardwareZoom(device: device, displayZoom: displayZoom)
        }
    }

    func beginPinchZoom() {
        pinchStartDisplayZoom = currentZoomDisplay
    }

    func updatePinchZoom(scale: CGFloat) {
        let proposed = pinchStartDisplayZoom * scale
        setDisplayZoom(proposed)
    }

    func resetZoomTo1x() {
        setDisplayZoom(1.0)
    }

    private func applyHardwareZoom(device: AVCaptureDevice, displayZoom: CGFloat) {
        let minDisplay: CGFloat = (wideBaseZoomFactor > 1.1) ? (1.0 / wideBaseZoomFactor) : 1.0
        let maxDisplay: CGFloat
        if _cameraMode == .dual {
            maxDisplay = min(3.0, device.maxAvailableVideoZoomFactor)
        } else {
            maxDisplay = min(10.0, device.maxAvailableVideoZoomFactor / wideBaseZoomFactor)
        }

        let clampedDisplay = max(minDisplay, min(maxDisplay, displayZoom))
        let hardwareFactor = max(
            device.minAvailableVideoZoomFactor,
            min(device.maxAvailableVideoZoomFactor, clampedDisplay * wideBaseZoomFactor)
        )

        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = hardwareFactor
            device.unlockForConfiguration()

            let actualDisplay = hardwareFactor / wideBaseZoomFactor
            DispatchQueue.main.async {
                self.currentZoomDisplay = actualDisplay
            }
        } catch {
            // Ignore transient zoom lock errors
        }
    }

    // MARK: - HorizonLock (CoreMotion 100Hz)
    func toggleHorizonLock() {
        setHorizonLockEnabled(!isHorizonLockActive)
    }

    func setHorizonLockEnabled(_ enabled: Bool) {
        stateLock.lock()
        _horizonLockActive = enabled
        if !enabled {
            _horizonRollRadians = 0
        }
        stateLock.unlock()

        DispatchQueue.main.async {
            self.isHorizonLockActive = enabled
            if !enabled {
                self.horizonRollRadians = 0
            }
        }

        if enabled {
            startMotionUpdates()
        } else {
            stopMotionUpdates()
        }
    }

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else { return }
        if motionManager.isDeviceMotionActive { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 100.0
        motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] motion, _ in
            guard let self = self, let motion = motion else { return }
            let g = motion.gravity
            let roll: Double
            if abs(g.z) > 0.92 {
                roll = motion.attitude.roll
            } else {
                roll = atan2(g.x, -g.y)
            }

            self.stateLock.lock()
            let prev = self._horizonRollRadians
            let smoothed = prev + 0.35 * (roll - prev)
            self._horizonRollRadians = smoothed
            self.stateLock.unlock()

            let now = CACurrentMediaTime()
            if now - self.lastMotionUIUpdate > 0.033 {
                self.lastMotionUIUpdate = now
                DispatchQueue.main.async {
                    self.horizonRollRadians = smoothed
                }
            }
        }
    }

    private func stopMotionUpdates() {
        if motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
    }

    // MARK: - Focus, Exposure & AE/AF/WB Lock
    func focusAndExpose(at normalizedPoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            let device = (self._cameraMode == .dual) ? self.dualBackDevice : self.activeVideoDevice
            guard let device = device else { return }

            let devicePoint = self.convertToDevicePoint(normalizedPoint, isFront: self._cameraMode == .single && self._isFrontCamera)
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    if device.isFocusModeSupported(.autoFocus) {
                        device.focusMode = .autoFocus
                    } else if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                device.setExposureTargetBias(0, completionHandler: nil)
                device.unlockForConfiguration()

                DispatchQueue.main.async {
                    self.isAEAFLocked = false
                    self.exposureBias = 0
                }
            } catch {
                // Ignore lock error
            }
        }
    }

    func lockAEAFWB(at normalizedPoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            let device = (self._cameraMode == .dual) ? self.dualBackDevice : self.activeVideoDevice
            guard let device = device else { return }

            let devicePoint = self.convertToDevicePoint(normalizedPoint, isFront: self._cameraMode == .single && self._isFrontCamera)
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                }
                if device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                }
                if device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                }
                if device.isWhiteBalanceModeSupported(.locked) {
                    device.whiteBalanceMode = .locked
                }
                device.unlockForConfiguration()

                DispatchQueue.main.async {
                    self.isAEAFLocked = true
                }
            } catch {
                // Ignore lock error
            }
        }
    }

    func setExposureBias(_ bias: Float) {
        let clampedUI = max(-2.0, min(2.0, bias))
        DispatchQueue.main.async {
            self.exposureBias = clampedUI
        }
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            let device = (self._cameraMode == .dual) ? self.dualBackDevice : self.activeVideoDevice
            guard let device = device else { return }
            let clamped = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, clampedUI))
            do {
                try device.lockForConfiguration()
                device.setExposureTargetBias(clamped, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {
                // Ignore lock error
            }
        }
    }

    func resetFocusAndExposureToAuto() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            let device = (self._cameraMode == .dual) ? self.dualBackDevice : self.activeVideoDevice
            guard let device = device else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                device.setExposureTargetBias(0, completionHandler: nil)
                device.unlockForConfiguration()

                DispatchQueue.main.async {
                    self.isAEAFLocked = false
                    self.exposureBias = 0
                }
            } catch {
                // Ignore lock error
            }
        }
    }

    private func convertToDevicePoint(_ normalizedPortraitPoint: CGPoint, isFront: Bool) -> CGPoint {
        let x = max(0.0, min(1.0, normalizedPortraitPoint.x))
        let y = max(0.0, min(1.0, normalizedPortraitPoint.y))
        if isFront {
            let mirroredX = _mirrorFrontCamera ? (1.0 - x) : x
            return CGPoint(x: y, y: mirroredX)
        } else {
            return CGPoint(x: y, y: 1.0 - x)
        }
    }

    // MARK: - Recording (AVAssetWriter)
    func startRecording(codec: VideoCodecOption, bitrateMbps: Int) {
        videoQueue.async { [weak self] in
            guard let self = self, !self._isRecording else { return }

            let filename = "SwitchCam60_\(Int(Date().timeIntervalSince1970)).mp4"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
            try? FileManager.default.removeItem(at: url)

            do {
                let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
                let width = Int(self.outputSize.width)
                let height = Int(self.outputSize.height)
                let expectedFPS = (self._cameraMode == .single) ? 60 : 30

                let videoSettings: [String: Any] = [
                    AVVideoCodecKey: codec.avCodec,
                    AVVideoWidthKey: width,
                    AVVideoHeightKey: height,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: bitrateMbps * 1_000_000,
                        AVVideoExpectedSourceFrameRateKey: expectedFPS,
                        AVVideoMaxKeyFrameIntervalKey: expectedFPS
                    ]
                ]

                let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                vInput.expectsMediaDataInRealTime = true

                let adaptorAttrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height
                ]
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: vInput,
                    sourcePixelBufferAttributes: adaptorAttrs
                )

                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 128000
                ]
                let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                aInput.expectsMediaDataInRealTime = true

                if writer.canAdd(vInput) { writer.add(vInput) }
                if writer.canAdd(aInput) { writer.add(aInput) }

                guard writer.startWriting() else {
                    self.postStatus("Не удалось начать запись")
                    return
                }

                self.assetWriter = writer
                self.videoWriterInput = vInput
                self.pixelBufferAdaptor = adaptor
                self.audioWriterInput = aInput
                self.recordingURL = url
                self.writerSessionStarted = false
                self.recordingStartPTS = .invalid
                self.lastVideoPTS = .invalid
                self.lastAudioPTS = .invalid
                self._isRecording = true

                DispatchQueue.main.async {
                    self.isRecording = true
                    self.recordingDuration = 0
                    self.recordingWallStart = Date()
                    self.durationTimer?.invalidate()
                    self.durationTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                        guard let self = self, let start = self.recordingWallStart else { return }
                        self.recordingDuration = Date().timeIntervalSince(start)
                    }
                }
            } catch {
                self.postStatus("Ошибка создания файла записи")
            }
        }
    }

    func stopRecording() {
        videoQueue.async { [weak self] in
            self?.finishRecordingInternal()
        }
    }

    private func finishRecordingInternal() {
        guard _isRecording, let writer = assetWriter else { return }
        _isRecording = false
        let savedURL = recordingURL

        videoWriterInput?.markAsFinished()
        audioWriterInput?.markAsFinished()

        assetWriter = nil
        videoWriterInput = nil
        pixelBufferAdaptor = nil
        audioWriterInput = nil
        recordingURL = nil
        writerSessionStarted = false

        DispatchQueue.main.async {
            self.isRecording = false
            self.durationTimer?.invalidate()
            self.durationTimer = nil
        }

        writer.finishWriting { [weak self] in
            guard let self = self, let url = savedURL else { return }
            if writer.status == .completed {
                self.saveVideoToPhotos(url: url)
            } else {
                try? FileManager.default.removeItem(at: url)
                self.postStatus("Ошибка сохранения видео")
            }
        }
    }

    private func saveVideoToPhotos(url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else {
                try? FileManager.default.removeItem(at: url)
                self?.postStatus("Нет доступа к Фото")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { [weak self] success, _ in
                try? FileManager.default.removeItem(at: url)
                self?.postStatus(success ? "Видео сохранено" : "Не удалось сохранить")
            }
        }
    }

    private func postStatus(_ text: String) {
        DispatchQueue.main.async {
            self.statusMessage = text
        }
    }

    // MARK: - GPU Frame Rendering
    private func allocateOutputBuffer() -> CVPixelBuffer? {
        guard let pool = pixelBufferPool else { return nil }
        var pb: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        return status == kCVReturnSuccess ? pb : nil
    }

    private func aspectFill(_ image: CIImage, into rect: CGRect) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let scaleX = rect.width / extent.width
        let scaleY = rect.height / extent.height
        let scale = max(scaleX, scaleY)

        let scaledW = extent.width * scale
        let scaledH = extent.height * scale
        let tx = rect.minX + (rect.width - scaledW) / 2.0 - extent.minX * scale
        let ty = rect.minY + (rect.height - scaledH) / 2.0 - extent.minY * scale

        let transform = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: tx, y: ty))
        return image.transformed(by: transform).cropped(to: rect)
    }

    private func applyHorizonLock(to image: CIImage, roll: Double, targetSize: CGSize) -> CIImage {
        let maxTilt: Double = 40.0 * .pi / 180.0
        let clampedRoll = max(-maxTilt, min(maxTilt, roll))
        let angle = CGFloat(-clampedRoll)

        let extent = image.extent
        let targetRect = CGRect(origin: .zero, size: targetSize)
        guard extent.width > 0, extent.height > 0 else { return image }

        let baseFill = max(targetSize.width / extent.width, targetSize.height / extent.height)
        let aspectRatio = targetSize.height / targetSize.width
        let neededScale = abs(cos(angle)) + aspectRatio * abs(sin(angle))
        let zoomScale = max(1.22, min(2.35, neededScale))

        let transform = CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
            .concatenating(CGAffineTransform(scaleX: baseFill, y: baseFill))
            .concatenating(CGAffineTransform(rotationAngle: angle))
            .concatenating(CGAffineTransform(scaleX: zoomScale, y: zoomScale))
            .concatenating(CGAffineTransform(translationX: targetSize.width / 2.0, y: targetSize.height / 2.0))

        return image.transformed(by: transform).cropped(to: targetRect)
    }

    private func renderSingleFrame(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard let outBuffer = allocateOutputBuffer() else { return }

        stateLock.lock()
        let horizonOn = _horizonLockActive
        let roll = _horizonRollRadians
        stateLock.unlock()

        let fullRect = CGRect(origin: .zero, size: outputSize)
        let source = CIImage(cvPixelBuffer: pixelBuffer)
        let rendered: CIImage
        if horizonOn {
            rendered = applyHorizonLock(to: source, roll: roll, targetSize: outputSize)
        } else {
            rendered = aspectFill(source, into: fullRect)
        }

        ciContext.render(rendered, to: outBuffer, bounds: fullRect, colorSpace: colorSpace)
        deliverOutputBuffer(outBuffer, pts: pts)
    }

    private func renderDualFrame(backBuffer: CVPixelBuffer, pts: CMTime) {
        guard let outBuffer = allocateOutputBuffer() else { return }

        stateLock.lock()
        let layout = _dualLayout
        let corner = _pipCorner
        let swapped = _isDualSwapped
        let horizonOn = _horizonLockActive
        let roll = _horizonRollRadians
        stateLock.unlock()

        let fullRect = CGRect(origin: .zero, size: outputSize)
        let backRaw = CIImage(cvPixelBuffer: backBuffer)
        let frontRaw = latestFrontPixelBuffer.map { CIImage(cvPixelBuffer: $0) }

        let backPrepared: CIImage = horizonOn
            ? applyHorizonLock(to: backRaw, roll: roll, targetSize: outputSize)
            : aspectFill(backRaw, into: fullRect)

        guard let frontImg = frontRaw else {
            ciContext.render(backPrepared, to: outBuffer, bounds: fullRect, colorSpace: colorSpace)
            deliverOutputBuffer(outBuffer, pts: pts)
            return
        }

        let mainImg = swapped ? aspectFill(frontImg, into: fullRect) : backPrepared
        let secRaw = swapped ? backPrepared : frontImg

        let composite: CIImage
        switch layout {
        case .pip:
            let pipW = outputSize.width * 0.30
            let pipH = outputSize.height * 0.30
            let sideMargin = outputSize.width * 0.05
            let verticalMargin = outputSize.height * 0.09

            let pipOrigin: CGPoint
            switch corner {
            case .topLeft:
                pipOrigin = CGPoint(x: sideMargin, y: outputSize.height - verticalMargin - pipH)
            case .topRight:
                pipOrigin = CGPoint(x: outputSize.width - sideMargin - pipW, y: outputSize.height - verticalMargin - pipH)
            case .bottomRight:
                pipOrigin = CGPoint(x: outputSize.width - sideMargin - pipW, y: verticalMargin)
            case .bottomLeft:
                pipOrigin = CGPoint(x: sideMargin, y: verticalMargin)
            }

            let pipRect = CGRect(origin: pipOrigin, size: CGSize(width: pipW, height: pipH))
            let secFitted = aspectFill(secRaw, into: pipRect)

            if cachedPipRect != pipRect || cachedPipMask == nil {
                cachedPipRect = pipRect
                cachedPipMask = makeRoundedRectImage(rect: pipRect, radius: 28, color: .white)
                cachedPipBorder = makeRoundedRectImage(
                    rect: pipRect.insetBy(dx: -3, dy: -3),
                    radius: 31,
                    color: CIColor(red: 1, green: 1, blue: 1, alpha: 0.85)
                )
            }

            var base = mainImg
            if let border = cachedPipBorder {
                base = border.composited(over: base)
            }
            if let mask = cachedPipMask,
               let blend = CIFilter(name: "CIBlendWithAlphaMask", parameters: [
                   kCIInputImageKey: secFitted,
                   kCIInputBackgroundImageKey: base,
                   kCIInputMaskImageKey: mask
               ]),
               let output = blend.outputImage {
                composite = output.cropped(to: fullRect)
            } else {
                composite = secFitted.composited(over: base).cropped(to: fullRect)
            }

        case .split:
            let halfH = outputSize.height / 2.0
            let topRect = CGRect(x: 0, y: halfH, width: outputSize.width, height: halfH)
            let bottomRect = CGRect(x: 0, y: 0, width: outputSize.width, height: halfH)

            let topImg = aspectFill(mainImg, into: topRect)
            let bottomImg = aspectFill(secRaw, into: bottomRect)
            composite = topImg.composited(over: bottomImg).cropped(to: fullRect)
        }

        ciContext.render(composite, to: outBuffer, bounds: fullRect, colorSpace: colorSpace)
        deliverOutputBuffer(outBuffer, pts: pts)
    }

    private func makeRoundedRectImage(rect: CGRect, radius: CGFloat, color: CIColor) -> CIImage? {
        guard let filter = CIFilter(name: "CIRoundedRectangleGenerator") else { return nil }
        filter.setValue(CIVector(cgRect: rect), forKey: "inputExtent")
        filter.setValue(radius, forKey: "inputRadius")
        filter.setValue(color, forKey: "inputColor")
        return filter.outputImage
    }

    private func deliverOutputBuffer(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        if let sb = makeSampleBuffer(from: pixelBuffer, pts: pts) {
            previewRelay.enqueue(sb)
        }

        fpsFrameCount += 1
        let now = CACurrentMediaTime()
        if fpsLastTimestamp == 0 {
            fpsLastTimestamp = now
        } else if now - fpsLastTimestamp >= 0.5 {
            let measured = Int(round(Double(fpsFrameCount) / (now - fpsLastTimestamp)))
            fpsFrameCount = 0
            fpsLastTimestamp = now
            DispatchQueue.main.async {
                self.currentFPS = measured
            }
        }

        if _isRecording, let writer = assetWriter, writer.status == .writing {
            if !writerSessionStarted {
                writer.startSession(atSourceTime: pts)
                writerSessionStarted = true
                recordingStartPTS = pts
            }
            if lastVideoPTS.isValid && pts <= lastVideoPTS {
                return
            }
            if let vInput = videoWriterInput, let adaptor = pixelBufferAdaptor, vInput.isReadyForMoreMediaData {
                if adaptor.append(pixelBuffer, withPresentationTime: pts) {
                    lastVideoPTS = pts
                }
            }
        }
    }

    private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer, pts: CMTime) -> CMSampleBuffer? {
        var formatDesc: CMVideoFormatDescription?
        let descStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard descStatus == noErr, let desc = formatDesc else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sb
    }

    // MARK: - Audio Metering (vDSP RMS)
    private func processAudioMeter(sampleBuffer: CMSampleBuffer) {
        stateLock.lock()
        let meterOn = _audioMeterEnabled
        stateLock.unlock()
        guard meterOn else { return }

        let now = CACurrentMediaTime()
        guard now - lastAudioUIUpdate >= 0.05 else { return }
        lastAudioUIUpdate = now

        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee,
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let ptr = dataPointer, totalLength > 0 else { return }

        var rmsNorm: Float = 0
        var peakNorm: Float = 0

        if asbd.mBitsPerChannel == 16 && (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 {
            let count = totalLength / MemoryLayout<Int16>.size
            guard count > 0 else { return }
            ptr.withMemoryRebound(to: Int16.self, capacity: count) { int16Ptr in
                var floats = [Float](repeating: 0, count: count)
                vDSP_vflt16(int16Ptr, 1, &floats, 1, vDSP_Length(count))
                var rms: Float = 0
                var maxMag: Float = 0
                vDSP_rmsqv(floats, 1, &rms, vDSP_Length(count))
                vDSP_maxmgv(floats, 1, &maxMag, vDSP_Length(count))
                rmsNorm = rms / 32768.0
                peakNorm = maxMag / 32768.0
            }
        } else if asbd.mBitsPerChannel == 32 && (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 {
            let count = totalLength / MemoryLayout<Float>.size
            guard count > 0 else { return }
            ptr.withMemoryRebound(to: Float.self, capacity: count) { floatPtr in
                var rms: Float = 0
                var maxMag: Float = 0
                vDSP_rmsqv(floatPtr, 1, &rms, vDSP_Length(count))
                vDSP_maxmgv(floatPtr, 1, &maxMag, vDSP_Length(count))
                rmsNorm = rms
                peakNorm = maxMag
            }
        } else {
            return
        }

        let db = 20.0 * log10(max(rmsNorm, 1e-6))
        let minDb: Float = -50.0
        let normalized = max(0.0, min(1.0, (db - minDb) / -minDb))
        let clipping = peakNorm >= 0.92

        DispatchQueue.main.async {
            self.audioLevel = normalized
            self.isAudioClipping = clipping
        }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate & AVCaptureAudioDataOutputSampleBufferDelegate
extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            processAudioMeter(sampleBuffer: sampleBuffer)
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            videoQueue.async { [weak self] in
                guard let self = self,
                      self._isRecording,
                      self.writerSessionStarted,
                      let writer = self.assetWriter,
                      writer.status == .writing,
                      let aInput = self.audioWriterInput,
                      aInput.isReadyForMoreMediaData else { return }
                if self.recordingStartPTS.isValid && pts < self.recordingStartPTS { return }
                if self.lastAudioPTS.isValid && pts <= self.lastAudioPTS { return }
                if aInput.append(sampleBuffer) {
                    self.lastAudioPTS = pts
                }
            }
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        if output === singleVideoOutput {
            renderSingleFrame(pixelBuffer: pixelBuffer, pts: pts)
        } else if output === frontDualOutput {
            latestFrontPixelBuffer = pixelBuffer
        } else if output === backDualOutput {
            renderDualFrame(backBuffer: pixelBuffer, pts: pts)
        }
    }
}
