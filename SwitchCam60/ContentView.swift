import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var manager = CameraManager()

    // MARK: - AppStorage Settings
    @AppStorage("enableZoomControls") private var enableZoomControls: Bool = true
    @AppStorage("enableHorizonLockFeature") private var enableHorizonLockFeature: Bool = true
    @AppStorage("enableTapFocus") private var enableTapFocus: Bool = true
    @AppStorage("enableAudioMeter") private var enableAudioMeter: Bool = true
    @AppStorage("enableTouchLock") private var enableTouchLock: Bool = false

    @AppStorage("frameGuideMode") private var frameGuideModeRaw: String = FrameGuideMode.off.rawValue
    @AppStorage("startTimerSeconds") private var startTimerSeconds: Int = 0
    @AppStorage("videoCodec") private var videoCodecRaw: String = VideoCodecOption.h264.rawValue
    @AppStorage("videoBitrateMbps") private var videoBitrateMbps: Int = VideoBitrateOption.standard.rawValue
    @AppStorage("selectedMicrophoneUID") private var selectedMicrophoneUID: String = "auto"
    @AppStorage("mirrorFrontCamera") private var mirrorFrontCamera: Bool = true

    // MARK: - Local UI State
    @State private var showSettings = false
    @State private var focusPoint: CGPoint?
    @State private var showFocusUI = false
    @State private var focusHideWorkItem: DispatchWorkItem?
    @State private var lastTouchNormalized = CGPoint(x: 0.5, y: 0.5)

    // Countdown timer
    @State private var countdownRemaining: Int = 0
    @State private var countdownTimer: Timer?

    // Touch Lock
    @State private var isTouchLocked = false
    @State private var isHoldingUnlock = false
    @State private var unlockProgress: CGFloat = 0
    @State private var unlockTimer: Timer?

    // Toast auto-hide
    @State private var toastHideWorkItem: DispatchWorkItem?

    private var frameGuideMode: FrameGuideMode {
        FrameGuideMode(rawValue: frameGuideModeRaw) ?? .off
    }

    private var videoCodec: VideoCodecOption {
        VideoCodecOption(rawValue: videoCodecRaw) ?? .h264
    }

    private var shouldShowZoomBar: Bool {
        guard enableZoomControls else { return false }
        if manager.cameraMode == .single && manager.isFrontCamera { return false }
        return manager.availableZoomPresets.count > 1
    }

    private var shouldShowSafeArea916: Bool {
        frameGuideMode == .safeArea916 && abs(manager.currentZoomDisplay - 1.0) < 0.05
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // MARK: - Viewfinder + Gestures
            GeometryReader { geo in
                ZStack {
                    PreviewView(relay: manager.previewRelay)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()

                    // Guides Overlay
                    frameGuidesOverlay(size: geo.size)
                        .allowsHitTesting(false)

                    // Horizon Level Overlay
                    if enableHorizonLockFeature && manager.isHorizonLockActive {
                        horizonLevelOverlay
                            .allowsHitTesting(false)
                    }

                    // Focus Box & Exposure Slider
                    if enableTapFocus, showFocusUI, let pt = focusPoint {
                        focusAndExposureOverlay(at: pt, in: geo.size)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture(count: 1)
                        .onEnded { value in
                            handleTapFocus(location: value.location, in: geo.size)
                        },
                    including: (enableTapFocus && !isTouchLocked) ? .all : .none
                )
                .highPriorityGesture(
                    TapGesture(count: 2)
                        .onEnded {
                            manager.swapDualCameras()
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        },
                    including: (manager.cameraMode == .dual && !isTouchLocked) ? .all : .none
                )
                .highPriorityGesture(
                    TapGesture(count: 3)
                        .onEnded {
                            activateTouchLock()
                        },
                    including: (enableTouchLock && manager.isRecording && !isTouchLocked) ? .all : .none
                )
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.5)
                        .onEnded { _ in
                            handleLongPressLock()
                        },
                    including: (enableTapFocus && !isTouchLocked) ? .all : .none
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { value in
                            if value == 1.0 {
                                manager.beginPinchZoom()
                            } else {
                                manager.updatePinchZoom(scale: value)
                            }
                        }
                        .onEnded { _ in
                            manager.beginPinchZoom()
                        },
                    including: (enableZoomControls && !isTouchLocked && !(manager.cameraMode == .single && manager.isFrontCamera)) ? .all : .none
                )
            }
            .ignoresSafeArea()

            // MARK: - Main Controls Overlay
            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 14)
                    .padding(.top, 8)

                statusBadgesRow
                    .padding(.top, 8)

                Spacer()

                if let msg = manager.statusMessage {
                    Text(msg)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 12)
                        .transition(.opacity)
                }

                if shouldShowZoomBar {
                    zoomPillsBar
                        .padding(.bottom, 18)
                }

                bottomBar
                    .padding(.horizontal, 24)
                    .padding(.bottom, 26)
            }
            .opacity(isTouchLocked ? 0.55 : 1.0)

            // MARK: - Countdown Overlay
            if countdownRemaining > 0 {
                Text("\(countdownRemaining)")
                    .font(.system(size: 110, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.6), radius: 12)
                    .allowsHitTesting(false)
            }

            // MARK: - Permission Denied Overlay
            if manager.permissionDenied {
                permissionOverlay
            }

            // MARK: - Hidden Touch Lock Overlay
            if isTouchLocked {
                touchLockOverlay
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(manager: manager)
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            syncSettingsToManager()
            manager.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            cancelCountdown()
            manager.stop()
        }
        .onChange(of: enableZoomControls) { _, newValue in
            if !newValue { manager.resetZoomTo1x() }
        }
        .onChange(of: enableHorizonLockFeature) { _, newValue in
            if !newValue { manager.setHorizonLockEnabled(false) }
        }
        .onChange(of: enableTapFocus) { _, newValue in
            if !newValue {
                showFocusUI = false
                manager.resetFocusAndExposureToAuto()
            }
        }
        .onChange(of: enableAudioMeter) { _, newValue in
            manager.setAudioMeterEnabled(newValue)
        }
        .onChange(of: mirrorFrontCamera) { _, newValue in
            manager.setMirrorFrontCamera(newValue)
        }
        .onChange(of: selectedMicrophoneUID) { _, newValue in
            manager.applyMicrophoneSelection(newValue)
        }
        .onChange(of: manager.isRecording) { _, recording in
            if !recording {
                deactivateTouchLock()
            }
        }
        .onChange(of: manager.statusMessage) { _, msg in
            toastHideWorkItem?.cancel()
            guard msg != nil else { return }
            let item = DispatchWorkItem {
                withAnimation {
                    manager.statusMessage = nil
                }
            }
            toastHideWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
        }
    }

    // MARK: - Top Bar
    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                ForEach(CameraMode.allCases, id: \.self) { mode in
                    Button {
                        manager.setCameraMode(mode)
                    } label: {
                        Text(mode.rawValue)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(manager.cameraMode == mode ? .black : .white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                Capsule().fill(manager.cameraMode == mode ? Color.white : Color.clear)
                            )
                    }
                    .disabled(manager.isRecording || (mode == .dual && !manager.isMultiCamSupported))
                    .opacity((mode == .dual && !manager.isMultiCamSupported) ? 0.35 : 1.0)
                }
            }
            .padding(3)
            .background(.black.opacity(0.55), in: Capsule())

            if manager.cameraMode == .single {
                Button {
                    let next: VideoResolution = (manager.resolution == .p1080) ? .p4K : .p1080
                    manager.setResolution(next)
                } label: {
                    Text(manager.resolution.rawValue)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.55), in: Capsule())
                }
                .disabled(manager.isRecording)
                .opacity(manager.isRecording ? 0.5 : 1.0)
            }

            Spacer()

            if enableHorizonLockFeature {
                Button {
                    manager.toggleHorizonLock()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    Image(systemName: "level")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(manager.isHorizonLockActive ? .black : .white)
                        .frame(width: 34, height: 34)
                        .background(
                            Circle().fill(manager.isHorizonLockActive ? Color.green : Color.black.opacity(0.55))
                        )
                }
            }

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.55), in: Circle())
            }
            .disabled(manager.isRecording)
            .opacity(manager.isRecording ? 0.4 : 1.0)
        }
    }

    // MARK: - Status Row (FPS, Audio Meter, Timer, AE/AF Lock)
    private var statusBadgesRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("\(manager.currentFPS) FPS")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.9))

                if enableAudioMeter {
                    audioMeterBar
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.black.opacity(0.5), in: Capsule())

            if manager.isRecording {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                    Text(formatDuration(manager.recordingDuration))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.red.opacity(0.35), in: Capsule())
                .overlay(Capsule().stroke(Color.red.opacity(0.7), lineWidth: 1))
                .onLongPressGesture(minimumDuration: 0.5) {
                    if enableTouchLock && manager.isRecording {
                        activateTouchLock()
                    }
                }
            }

            if enableTapFocus && manager.isAEAFLocked {
                Text("AE/AF LOCK")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.yellow, in: Capsule())
            }
        }
    }

    private var audioMeterBar: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.2))
                Capsule()
                    .fill(manager.isAudioClipping ? Color.red : (manager.audioLevel > 0.72 ? Color.orange : Color.green))
                    .frame(width: max(2, g.size.width * CGFloat(manager.audioLevel)))
                    .animation(.linear(duration: 0.06), value: manager.audioLevel)
            }
        }
        .frame(width: 44, height: 5)
    }

    // MARK: - Zoom Pills Bar
    private var zoomPillsBar: some View {
        HStack(spacing: 6) {
            ForEach(manager.availableZoomPresets, id: \.self) { preset in
                let isSelected = abs(manager.currentZoomDisplay - preset) < 0.12
                Button {
                    manager.setDisplayZoom(preset)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    Text(formatZoomLabel(preset, isSelected: isSelected))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundColor(isSelected ? .yellow : .white)
                        .frame(width: 38, height: 32)
                        .background(
                            Circle().fill(isSelected ? Color.black.opacity(0.75) : Color.black.opacity(0.45))
                        )
                        .overlay(
                            Circle().stroke(isSelected ? Color.yellow.opacity(0.8) : Color.clear, lineWidth: 1)
                        )
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.black.opacity(0.35), in: Capsule())
    }

    // MARK: - Bottom Bar
    private var bottomBar: some View {
        HStack {
            Group {
                if manager.cameraMode == .dual {
                    HStack(spacing: 10) {
                        Button {
                            let next: DualLayout = (manager.dualLayout == .pip) ? .split : .pip
                            manager.setDualLayout(next)
                        } label: {
                            Image(systemName: manager.dualLayout == .pip ? "rectangle.inset.topright.filled" : "rectangle.split.1x2.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 44, height: 44)
                                .background(Color.black.opacity(0.55), in: Circle())
                        }

                        if manager.dualLayout == .pip {
                            Button {
                                manager.cyclePiPCorner()
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 44, height: 44)
                                    .background(Color.black.opacity(0.55), in: Circle())
                            }
                        }
                    }
                } else {
                    Color.clear.frame(width: 48, height: 48)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                handleRecordButtonTap()
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 4)
                        .frame(width: 76, height: 76)

                    if manager.isRecording {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.red)
                            .frame(width: 30, height: 30)
                    } else if countdownRemaining > 0 {
                        Image(systemName: "xmark")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 62, height: 62)
                            .background(Color.orange, in: Circle())
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 62, height: 62)
                    }
                }
            }

            Group {
                if manager.cameraMode == .single {
                    Button {
                        manager.flipSingleCamera()
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }
                } else {
                    Button {
                        manager.swapDualCameras()
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    // MARK: - Frame Guides Overlay
    @ViewBuilder
    private func frameGuidesOverlay(size: CGSize) -> some View {
        switch frameGuideMode {
        case .off:
            EmptyView()

        case .grid3x3:
            Path { path in
                let w = size.width
                let h = size.height
                path.move(to: CGPoint(x: w / 3, y: 0))
                path.addLine(to: CGPoint(x: w / 3, y: h))
                path.move(to: CGPoint(x: 2 * w / 3, y: 0))
                path.addLine(to: CGPoint(x: 2 * w / 3, y: h))
                path.move(to: CGPoint(x: 0, y: h / 3))
                path.addLine(to: CGPoint(x: w, y: h / 3))
                path.move(to: CGPoint(x: 0, y: 2 * h / 3))
                path.addLine(to: CGPoint(x: w, y: 2 * h / 3))
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.75)

        case .center:
            ZStack {
                Rectangle()
                    .fill(Color.white.opacity(0.6))
                    .frame(width: 24, height: 1)
                Rectangle()
                    .fill(Color.white.opacity(0.6))
                    .frame(width: 1, height: 24)
            }

        case .safeArea916:
            if shouldShowSafeArea916 {
                let topInset = size.height * 0.11
                let bottomInset = size.height * 0.22
                let rightInset = size.width * 0.16
                let leftInset = size.width * 0.04

                ZStack(alignment: .topLeading) {
                    Color.black.opacity(0.28)
                        .frame(width: size.width, height: topInset)
                    Color.black.opacity(0.28)
                        .frame(width: size.width, height: bottomInset)
                        .offset(y: size.height - bottomInset)
                    Color.black.opacity(0.28)
                        .frame(width: rightInset, height: size.height - topInset - bottomInset)
                        .offset(x: size.width - rightInset, y: topInset)

                    Rectangle()
                        .stroke(style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
                        .foregroundColor(.yellow.opacity(0.75))
                        .frame(
                            width: size.width - leftInset - rightInset,
                            height: size.height - topInset - bottomInset
                        )
                        .offset(x: leftInset, y: topInset)
                }
            }
        }
    }

    // MARK: - Horizon Level Overlay
    private var horizonLevelOverlay: some View {
        let isLevel = abs(manager.horizonRollRadians) < 0.03
        return ZStack {
            HStack(spacing: 74) {
                Rectangle()
                    .fill(Color.white.opacity(0.5))
                    .frame(width: 14, height: 1.5)
                Rectangle()
                    .fill(Color.white.opacity(0.5))
                    .frame(width: 14, height: 1.5)
            }
            Rectangle()
                .fill(isLevel ? Color.green : Color.white.opacity(0.85))
                .frame(width: 68, height: isLevel ? 2.5 : 1.5)
                .rotationEffect(.radians(-manager.horizonRollRadians))
                .shadow(color: isLevel ? .green.opacity(0.6) : .clear, radius: 4)
        }
    }

    // MARK: - Focus Square & Vertical Exposure Slider
    private func focusAndExposureOverlay(at pt: CGPoint, in size: CGSize) -> some View {
        let sliderOnRight = pt.x < size.width * 0.78
        let clampedX = max(44, min(size.width - 44, pt.x))
        let clampedY = max(110, min(size.height - 150, pt.y))

        return ZStack {
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.yellow, lineWidth: 1.5)
                .frame(width: 72, height: 72)
                .position(x: clampedX, y: clampedY)
                .allowsHitTesting(false)

            VStack(spacing: 4) {
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 13))
                    .foregroundColor(.yellow)

                ZStack {
                    Capsule()
                        .fill(Color.yellow.opacity(0.35))
                        .frame(width: 2, height: 110)

                    let normalized = CGFloat((manager.exposureBias + 2.0) / 4.0)
                    let thumbOffset = (0.5 - normalized) * 100
                    Circle()
                        .fill(Color.yellow)
                        .frame(width: 16, height: 16)
                        .offset(y: thumbOffset)
                }
                .frame(width: 34, height: 116)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            focusHideWorkItem?.cancel()
                            let progress = 1.0 - max(0, min(1, value.location.y / 116.0))
                            let ev = Float(progress * 4.0 - 2.0)
                            manager.setExposureBias(ev)
                        }
                        .onEnded { _ in
                            scheduleFocusUIHide()
                        }
                )
            }
            .position(x: clampedX + (sliderOnRight ? 54 : -54), y: clampedY)
        }
    }

    // MARK: - Hidden Touch Lock Overlay
    private var touchLockOverlay: some View {
        ZStack {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            if !isHoldingUnlock {
                                startUnlockHold()
                            }
                        }
                        .onEnded { _ in
                            cancelUnlockHold()
                        }
                )

            VStack {
                HStack {
                    Spacer()
                    Image(systemName: "lock.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.yellow)
                        .padding(8)
                        .background(.black.opacity(0.65), in: Circle())
                        .padding(.top, 56)
                        .padding(.trailing, 16)
                }
                Spacer()
            }
            .allowsHitTesting(false)

            if isHoldingUnlock {
                ZStack {
                    Circle()
                        .fill(Color.black.opacity(0.65))
                        .frame(width: 96, height: 96)
                    Circle()
                        .stroke(Color.white.opacity(0.25), lineWidth: 5)
                        .frame(width: 78, height: 78)
                    Circle()
                        .trim(from: 0, to: unlockProgress)
                        .stroke(Color.yellow, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 78, height: 78)
                    Image(systemName: "lock.open.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundColor(.white)
                }
                .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Permission Denied Overlay
    private var permissionOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 40))
                .foregroundColor(.white)
            Text("Нужен доступ к камере и микрофону")
                .font(.headline)
                .foregroundColor(.white)
            Button("Открыть настройки") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Actions & Helpers
    private func syncSettingsToManager() {
        manager.setAudioMeterEnabled(enableAudioMeter)
        manager.setMirrorFrontCamera(mirrorFrontCamera)
        manager.applyMicrophoneSelection(selectedMicrophoneUID)
        if !enableHorizonLockFeature {
            manager.setHorizonLockEnabled(false)
        }
    }

    private func handleTapFocus(location: CGPoint, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let normalized = CGPoint(x: location.x / size.width, y: location.y / size.height)
        lastTouchNormalized = normalized
        focusPoint = location
        withAnimation(.easeOut(duration: 0.15)) {
            showFocusUI = true
        }
        manager.focusAndExpose(at: normalized)
        scheduleFocusUIHide()
    }

    private func handleLongPressLock() {
        manager.lockAEAFWB(at: lastTouchNormalized)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        scheduleFocusUIHide()
    }

    private func scheduleFocusUIHide() {
        focusHideWorkItem?.cancel()
        let item = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.25)) {
                showFocusUI = false
            }
        }
        focusHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
    }

    private func handleRecordButtonTap() {
        if manager.isRecording {
            manager.stopRecording()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            return
        }

        if countdownRemaining > 0 {
            cancelCountdown()
            return
        }

        if startTimerSeconds > 0 {
            startCountdown(seconds: startTimerSeconds)
        } else {
            manager.startRecording(codec: videoCodec, bitrateMbps: videoBitrateMbps)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    private func startCountdown(seconds: Int) {
        countdownRemaining = seconds
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        countdownTimer?.invalidate()
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            if countdownRemaining > 1 {
                countdownRemaining -= 1
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else {
                cancelCountdown()
                manager.startRecording(codec: videoCodec, bitrateMbps: videoBitrateMbps)
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            }
        }
    }

    private func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownRemaining = 0
    }

    private func activateTouchLock() {
        guard enableTouchLock, manager.isRecording else { return }
        isTouchLocked = true
        showFocusUI = false
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    private func deactivateTouchLock() {
        cancelUnlockHold()
        isTouchLocked = false
    }

    private func startUnlockHold() {
        isHoldingUnlock = true
        unlockProgress = 0
        let startTime = Date()
        let duration: TimeInterval = 1.2

        unlockTimer?.invalidate()
        unlockTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
            let elapsed = Date().timeIntervalSince(startTime)
            let progress = CGFloat(min(1.0, elapsed / duration))
            unlockProgress = progress
            if progress >= 1.0 {
                cancelUnlockHold()
                isTouchLocked = false
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
    }

    private func cancelUnlockHold() {
        unlockTimer?.invalidate()
        unlockTimer = nil
        isHoldingUnlock = false
        unlockProgress = 0
    }

    private func formatDuration(_ t: TimeInterval) -> String {
        let total = Int(t)
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    private func formatZoomLabel(_ preset: CGFloat, isSelected: Bool) -> String {
        if isSelected {
            let v = manager.currentZoomDisplay
            if abs(v - round(v)) < 0.05 {
                return "\(Int(round(v)))x"
            }
            return String(format: "%.1fx", v)
        } else {
            if abs(preset - round(preset)) < 0.05 {
                return "\(Int(round(preset)))"
            }
            return String(format: "%.1f", preset)
        }
    }
}
