import SwiftUI
import AVFoundation

enum FrameGuideMode: String, CaseIterable, Identifiable {
    case off = "off"
    case grid3x3 = "grid3x3"
    case safeArea916 = "safeArea916"
    case center = "center"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Выкл"
        case .grid3x3: return "Сетка 3×3"
        case .safeArea916: return "Безопасная зона 9:16 (только на 1x)"
        case .center: return "Центр"
        }
    }
}

enum VideoCodecOption: String, CaseIterable, Identifiable {
    case h264 = "h264"
    case hevc = "hevc"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC (H.265)"
        }
    }

    var avCodec: AVVideoCodecType {
        switch self {
        case .h264: return .h264
        case .hevc: return .hevc
        }
    }
}

enum VideoBitrateOption: Int, CaseIterable, Identifiable {
    case standard = 16
    case high = 28
    case maximum = 50

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .standard: return "Стандарт (16 Мбит/с)"
        case .high: return "Высокий (28 Мбит/с)"
        case .maximum: return "Максимум (50 Мбит/с)"
        }
    }
}

struct MicrophoneOption: Identifiable, Hashable {
    let id: String
    let name: String
}

struct SettingsView: View {
    @ObservedObject var manager: CameraManager
    @Environment(\.dismiss) private var dismiss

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

    var body: some View {
        NavigationStack {
            Form {
                Section("Инструменты на экране") {
                    Toggle("Кнопки зума (0.5x – 5x)", isOn: $enableZoomControls)
                    Toggle("Блокировка горизонта (HorizonLock)", isOn: $enableHorizonLockFeature)
                    Toggle("Фокус и экспозиция по тапу", isOn: $enableTapFocus)
                    Toggle("Индикатор уровня звука", isOn: $enableAudioMeter)
                    Toggle("Блокировка экрана при записи (тройной тап)", isOn: $enableTouchLock)
                }

                Section("Кадр и таймер") {
                    Picker("Разметка кадра", selection: $frameGuideModeRaw) {
                        ForEach(FrameGuideMode.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }

                    Picker("Таймер старта записи", selection: $startTimerSeconds) {
                        Text("Выкл").tag(0)
                        Text("3 сек").tag(3)
                        Text("5 сек").tag(5)
                    }
                    .pickerStyle(.segmented)
                }

                Section("Видео и звук") {
                    Picker("Видеокодек", selection: $videoCodecRaw) {
                        ForEach(VideoCodecOption.allCases) { codec in
                            Text(codec.title).tag(codec.rawValue)
                        }
                    }

                    Picker("Битрейт записи", selection: $videoBitrateMbps) {
                        ForEach(VideoBitrateOption.allCases) { bitrate in
                            Text(bitrate.title).tag(bitrate.rawValue)
                        }
                    }

                    Picker("Микрофон", selection: $selectedMicrophoneUID) {
                        ForEach(manager.availableMicrophones) { mic in
                            Text(mic.name).tag(mic.id)
                        }
                    }

                    Toggle("Зеркалирование фронтальной камеры", isOn: $mirrorFrontCamera)
                }
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                manager.refreshMicrophones()
            }
        }
        .preferredColorScheme(.dark)
    }
}
