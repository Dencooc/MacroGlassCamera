import SwiftUI
import AVFoundation
import Photos
import Observation
import Accelerate
import CoreImage
import CoreMotion
import CoreLocation
import Vision
import UIKit

// MARK: - Точка входа приложения

@main
struct MacroGlassCameraApp: App {
    var body: some Scene {
        WindowGroup {
            MacroCameraView()
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - Модели данных

enum CameraUIStyle: String, CaseIterable, Identifiable {
    case liquidGlass = "Жидкое стекло"
    case frosted = "Матовое"
    case transparent = "Прозрачное"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .liquidGlass: return "Усиленный эффект iOS 26 с каплями и преломлением"
        case .frosted: return "Классическое матовое размытие"
        case .transparent: return "Минималистичная прозрачная подложка"
        }
    }
}

enum CaptureEffectStyle: String, CaseIterable, Identifiable {
    case edgeWave = "Радужная волна"
    case liquidDrop = "Пузырь жидкого стекла"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .edgeWave: return "Цветное свечение по краям экрана"
        case .liquidDrop: return "Весь снимок сворачивается в пузырь жидкого стекла и уходит в левый нижний угол"
        }
    }
}

enum FocusPeakingColor: String, CaseIterable, Identifiable {
    case cyan = "Циан"
    case yellow = "Жёлтый"
    case red = "Красный"

    var id: String { rawValue }

    var swiftUIColor: Color {
        switch self {
        case .cyan: return .cyan
        case .yellow: return .yellow
        case .red: return .red
        }
    }

    var rgbComponents: (CGFloat, CGFloat, CGFloat) {
        switch self {
        case .cyan: return (0.0, 0.95, 1.0)
        case .yellow: return (1.0, 0.92, 0.15)
        case .red: return (1.0, 0.22, 0.22)
        }
    }
}

enum FocusStackStage: Equatable {
    case idle
    case capturing(current: Int, total: Int)
    case aligning(current: Int, total: Int)
    case merging(current: Int, total: Int)

    var isActive: Bool {
        if case .idle = self { return false }
        return true
    }

    var title: String {
        switch self {
        case .idle:
            return ""
        case .capturing(let cur, let total):
            return "Съёмка стека: \(cur) из \(total)"
        case .aligning(let cur, let total):
            return "Выравнивание (Vision): \(cur)/\(total)"
        case .merging(let cur, let total):
            return "Слияние резкости: \(cur)/\(total)"
        }
    }

    var progress: Double {
        switch self {
        case .idle:
            return 0
        case .capturing(let cur, let total):
            return (Double(cur) / Double(max(total, 1))) * 0.45
        case .aligning(let cur, let total):
            return 0.45 + (Double(cur) / Double(max(total, 1))) * 0.25
        case .merging(let cur, let total):
            return 0.70 + (Double(cur) / Double(max(total, 1))) * 0.30
        }
    }
}

enum MacroFocusMode: String, CaseIterable, Identifiable {
    case auto = "Авто"
    case manual = "Ручной"

    var id: String { rawValue }
}

enum PhotoCaptureFormat: String, CaseIterable, Identifiable {
    case heic = "HEIC"
    case raw = "RAW"

    var id: String { rawValue }
}

enum PhotoResolutionOption: Int, CaseIterable, Identifiable {
    case mp12 = 12
    case mp48 = 48

    var id: Int { rawValue }

    var shortLabel: String { "\(rawValue) МП" }
    var compactBadge: String { "\(rawValue)" }
}

enum AspectRatioOption: String, CaseIterable, Identifiable {
    case ratio4x3 = "4:3"
    case ratio3x2 = "3:2"
    case ratio1x1 = "1:1"
    case ratio16x9 = "16:9"

    var id: String { rawValue }

    var portraitWidthToHeight: CGFloat {
        switch self {
        case .ratio4x3: return 3.0 / 4.0
        case .ratio3x2: return 2.0 / 3.0
        case .ratio1x1: return 1.0
        case .ratio16x9: return 9.0 / 16.0
        }
    }
}

enum CameraLensOption: String, CaseIterable, Identifiable {
    case ultraWide
    case wide
    case telephoto

    var id: String { rawValue }

    func shortLabel(teleZoom: Int) -> String {
        switch self {
        case .ultraWide: return "x0.5"
        case .wide: return "x1"
        case .telephoto: return "x\(teleZoom)"
        }
    }

    func fullTitle(teleZoom: Int) -> String {
        switch self {
        case .ultraWide: return "Ultra Wide (Макро x0.5)"
        case .wide: return "Основная (x1)"
        case .telephoto: return "Телефото (x\(teleZoom))"
        }
    }

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide: return .builtInWideAngleCamera
        case .telephoto: return .builtInTelephotoCamera
        }
    }
}

struct CapturedMacroPhoto: Identifiable, Equatable {
    let id = UUID()
    let image: UIImage
    var assetLocalIdentifier: String?
    let capturedAt: Date
    let focusInfo: String
    let megapixelsText: String
    let pixelDimensionsText: String
    let formatName: String
    let lensLabel: String
    let aspectRatioLabel: String
    let location: CLLocation?
    var beforeImage: UIImage? = nil
    var stackSummary: String? = nil

    static func == (lhs: CapturedMacroPhoto, rhs: CapturedMacroPhoto) -> Bool {
        lhs.id == rhs.id && lhs.assetLocalIdentifier == rhs.assetLocalIdentifier
    }
}

struct FocusIndicatorState: Equatable {
    let id = UUID()
    var point: CGPoint
    var isLocked: Bool
}

struct HistogramData: Equatable {
    var luma: [Float] = Array(repeating: 0, count: 40)
    var shadowClipRatio: Float = 0
    var highlightClipRatio: Float = 0
    var meanBrightnessPercent: Int = 50

    var exposureStatus: String {
        if highlightClipRatio > 0.03 { return "Пересвет" }
        if shadowClipRatio > 0.08 && meanBrightnessPercent < 25 { return "Темно" }
        return "Норма"
    }
}

// MARK: - Адаптивный модификатор стиля (усиленный Liquid Glass / Матовый / Прозрачный)

struct AdaptiveGlassModifier<S: InsettableShape>: ViewModifier {
    let style: CameraUIStyle
    let shape: S
    let interactive: Bool
    let tint: Color?

    @ViewBuilder
    func body(content: Content) -> some View {
        switch style {
        case .liquidGlass:
            if #available(iOS 26.0, *) {
                let baseGlass: Glass = {
                    var g = Glass.regular
                    if let tint {
                        g = g.tint(tint)
                    }
                    if interactive {
                        g = g.interactive()
                    }
                    return g
                }()
                content.glassEffect(baseGlass, in: shape)
            } else {
                content
                    .background(.ultraThinMaterial, in: shape)
                    .overlay(shape.stroke(Color.white.opacity(0.35), lineWidth: 1.0))
            }

        case .frosted:
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.stroke(
                        (tint ?? Color.white).opacity(tint == nil ? 0.24 : 0.55),
                        lineWidth: 0.9
                    )
                )

        case .transparent:
            content
                .background(
                    (tint ?? Color.black).opacity(tint == nil ? 0.28 : 0.32),
                    in: shape
                )
                .overlay(
                    shape.stroke(
                        (tint ?? Color.white).opacity(0.45),
                        lineWidth: 0.9
                    )
                )
        }
    }
}

struct AdaptiveGlassMaterializeModifier: ViewModifier {
    let style: CameraUIStyle

    @ViewBuilder
    func body(content: Content) -> some View {
        if style == .liquidGlass, #available(iOS 26.0, *) {
            content.glassEffectTransition(.materialize)
        } else {
            content
        }
    }
}

extension View {
    func adaptiveCameraGlass<S: InsettableShape>(
        style: CameraUIStyle,
        in shape: S = Capsule(),
        interactive: Bool = true,
        tint: Color? = nil
    ) -> some View {
        modifier(AdaptiveGlassModifier(style: style, shape: shape, interactive: interactive, tint: tint))
    }

    func adaptiveDropletTransition(style: CameraUIStyle) -> some View {
        modifier(AdaptiveGlassMaterializeModifier(style: style))
            .transition(
                .scale(scale: 0.35, anchor: .bottom)
                .combined(with: .offset(y: 26))
                .combined(with: .opacity)
            )
    }
}

struct AdaptiveGlassContainer<Content: View>: View {
    let style: CameraUIStyle
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        if style == .liquidGlass, #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

// MARK: - Движок макро-камеры (AVFoundation + ProRAW/48MP + Стабилизация с градиентом и таймером)

@Observable
final class MacroCameraManager: NSObject {
    let session = AVCaptureSession()

    var focusMode: MacroFocusMode = .auto
    var isFocusLocked: Bool = false
    var lensPosition: Float = 0.0

    var availableLenses: [CameraLensOption] = []
    var activeLens: CameraLensOption = .ultraWide
    var telephotoZoomMultiplier: Int = 4
    var isSwitchingLens: Bool = false

    var photoFormat: PhotoCaptureFormat = .heic
    var photoResolution: PhotoResolutionOption = .mp12
    var aspectRatio: AspectRatioOption = .ratio4x3
    var supports48MP: Bool = false
    var supportsRAW: Bool = false

    // Принудительная стабилизация: включена всегда по умолчанию (отключается только через Настройки)
    var isStabilizationEnabled: Bool = true
    /// Сглаженная сила тряски от 0.0 (идеально устойчиво — белый градиент) до 1.0 (сильная тряска — красный)
    var shakeIntensity: Double = 0.0
    var isHandSteady: Bool { shakeIntensity < 0.15 }
    var hasOpticalStabilizationOnActiveLens: Bool {
        activeLens == .wide || activeLens == .telephoto
    }

    /// Сколько секунд таймера нужно при текущей силе тряски (0 = сразу, 2–5 = легкая, 5–10 = сильная)
    func recommendedStabilizationDelaySeconds() -> Int {
        guard isStabilizationEnabled else { return 0 }
        let s = shakeIntensity
        if s < 0.15 {
            return 0
        } else if s < 0.55 {
            // 2...5 секунд пропорционально легкой тряске
            let norm = (s - 0.15) / 0.40
            return min(max(Int(round(2.0 + norm * 3.0)), 2), 5)
        } else {
            // 5...10 секунд пропорционально сильной тряске
            let norm = min((s - 0.55) / 0.45, 1.0)
            return min(max(Int(round(5.0 + norm * 5.0)), 5), 10)
        }
    }

    var histogramEnabled: Bool = true
    var histogram = HistogramData()

    // Focus Peaking (подсветка зоны резкости в реальном времени)
    var focusPeakingEnabled: Bool = false
    var focusPeakingColor: FocusPeakingColor = .cyan
    var peakingImage: CGImage? = nil

    // Focus Stacking (A -> B серийная съемка + выравнивание Vision + Winner-Take-All слияние резкости)
    var isFocusStackMode: Bool = false
    var stackPointA: Float = 0.12
    var stackPointB: Float = 0.48
    var stackFrameCount: Int = 8
    var stackStage: FocusStackStage = .idle

    var canStartFocusStack: Bool {
        abs(stackPointB - stackPointA) >= 0.02 && !stackStage.isActive && !isCapturing && !isSwitchingLens
    }

    var minimumFocusDistanceMM: Int?
    var isMacroSupported: Bool = false
    var activeLensName: String = "Определение камеры..."
    var isTorchOn: Bool = false
    var isAutoTorchEnabled: Bool = false
    var currentTorchLevel: Float = 0.0
    var currentLocation: CLLocation?
    var locationAuthorized: Bool = false
    var isCapturing: Bool = false
    var capturedPhotos: [CapturedMacroPhoto] = []
    var lastCaptureEventID: UUID?
    var statusMessage: String?
    var cameraAuthorized: Bool = false

    var lastCapturedImage: UIImage? {
        capturedPhotos.first?.image
    }

    var effectiveResolution: PhotoResolutionOption {
        (photoResolution == .mp48 && supports48MP) ? .mp48 : .mp12
    }

    var effectiveFormat: PhotoCaptureFormat {
        (photoFormat == .raw && supportsRAW) ? .raw : .heic
    }

    private let sessionQueue = DispatchQueue(label: "com.macroglass.camera.session")
    private let videoOutputQueue = DispatchQueue(label: "com.macroglass.camera.histogram", qos: .utility)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let ciContext = CIContext()
    private let motionManager = CMMotionManager()
    private let motionQueue = OperationQueue()
    private let locationManager = CLLocationManager()
    private var lastTorchAdjustTime: CFAbsoluteTime = 0

    private var currentInput: AVCaptureDeviceInput?
    private var videoDevice: AVCaptureDevice?
    private var devicesByLens: [CameraLensOption: AVCaptureDevice] = [:]
    private var cached12MPDims: CMVideoDimensions?
    private var cached48MPDims: CMVideoDimensions?
    private var lastHistogramTime: CFAbsoluteTime = 0
    private var lastPeakingTime: CFAbsoluteTime = 0
    private var pendingCaptureAspectRatio: AspectRatioOption = .ratio4x3

    // Внутреннее состояние серийной съемки стека
    private var isCapturingStackSequence: Bool = false
    private var stackCancelled: Bool = false
    private var stackTargetPositions: [Float] = []
    private var stackCurrentIndex: Int = 0
    private var stackCapturedFrames: [UIImage] = []
    private var stackAspectRatioSnapshot: AspectRatioOption = .ratio4x3
    private var smoothedRotationRate: Double = 0.0
    private var isConfigured = false

    func checkPermissionsAndStart() {
        configureLocationManager()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraAuthorized = true
            startSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.cameraAuthorized = granted
                    if granted {
                        self?.startSession()
                    } else {
                        self?.statusMessage = "Нет доступа к камере. Разрешите доступ в Настройках."
                    }
                }
            }
        default:
            cameraAuthorized = false
            statusMessage = "Нет доступа к камере. Разрешите доступ в Настройках."
        }
    }

    func startSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.isConfigured {
                self.configureSession()
            }
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
        if isStabilizationEnabled {
            startGyroMonitoring()
        }
        startLocationIfAuthorized()
    }

    func stopSession() {
        stopGyroMonitoring()
        locationManager.stopUpdatingLocation()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if let torchDev = self.resolveTorchDevice(), torchDev.torchMode != .off {
                try? torchDev.lockForConfiguration()
                torchDev.torchMode = .off
                torchDev.unlockForConfiguration()
            }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    private func configureLocationManager() {
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.distanceFilter = 5
        let status = locationManager.authorizationStatus
        if status == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        } else {
            updateLocationAuthorization(status)
        }
    }

    private func updateLocationAuthorization(_ status: CLAuthorizationStatus) {
        let allowed = (status == .authorizedWhenInUse || status == .authorizedAlways)
        DispatchQueue.main.async {
            self.locationAuthorized = allowed
        }
        if allowed {
            locationManager.startUpdatingLocation()
        } else {
            locationManager.stopUpdatingLocation()
            DispatchQueue.main.async {
                self.currentLocation = nil
            }
        }
    }

    private func startLocationIfAuthorized() {
        let status = locationManager.authorizationStatus
        if status == .authorizedWhenInUse || status == .authorizedAlways {
            locationManager.startUpdatingLocation()
        }
    }

    // MARK: - Стабилизация и измерение силы тряски по гироскопу

    func setStabilizationEnabled(_ enabled: Bool) {
        isStabilizationEnabled = enabled
        if enabled {
            startGyroMonitoring()
        } else {
            stopGyroMonitoring()
            shakeIntensity = 0.0
        }
        applyVideoStabilizationSetting()
    }

    private func startGyroMonitoring() {
        guard motionManager.isGyroAvailable, !motionManager.isGyroActive else { return }
        motionManager.gyroUpdateInterval = 1.0 / 30.0
        motionManager.startGyroUpdates(to: motionQueue) { [weak self] data, _ in
            guard let self, let rate = data?.rotationRate else { return }
            let rawMagnitude = sqrt(rate.x * rate.x + rate.y * rate.y + rate.z * rate.z)
            // Плавное сглаживание (EMA), чтобы градиент перетекал мягко без мерцания
            self.smoothedRotationRate = self.smoothedRotationRate * 0.78 + rawMagnitude * 0.22

            // Порог покоя ~0.07 рад/с; полная «красная» тряска ~1.10 рад/с
            let normalized: Double
            if self.smoothedRotationRate <= 0.07 {
                normalized = 0.0
            } else {
                normalized = min((self.smoothedRotationRate - 0.07) / 1.03, 1.0)
            }

            DispatchQueue.main.async {
                self.shakeIntensity = normalized
            }
        }
    }

    private func stopGyroMonitoring() {
        if motionManager.isGyroActive {
            motionManager.stopGyroUpdates()
        }
        smoothedRotationRate = 0.0
    }

    private func applyVideoStabilizationSetting() {
        let enabled = isStabilizationEnabled
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if let connection = self.videoOutput.connection(with: .video),
               connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = enabled ? .standard : .off
            }
        }
    }

    private func detectTelephotoMultiplier() -> Int {
        if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) {
            let factors = triple.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue }
            if factors.count >= 2, factors[0] > 0 {
                let ratio = Int(round(factors[1] / factors[0]))
                if (2...10).contains(ratio) {
                    return ratio
                }
            }
        }
        return 4
    }

    private func configureSession() {
        let teleZoom = detectTelephotoMultiplier()

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video,
            position: .back
        )

        var foundMap: [CameraLensOption: AVCaptureDevice] = [:]
        var foundList: [CameraLensOption] = []

        for option in CameraLensOption.allCases {
            if let device = discovery.devices.first(where: { $0.deviceType == option.deviceType }) {
                foundMap[option] = device
                foundList.append(option)
            }
        }

        devicesByLens = foundMap

        let initialLens: CameraLensOption
        if foundMap[.ultraWide] != nil {
            initialLens = .ultraWide
        } else if let first = foundList.first {
            initialLens = first
        } else {
            DispatchQueue.main.async {
                self.statusMessage = "Камера не найдена (для теста нужен реальный iPhone)."
            }
            return
        }

        guard let device = foundMap[initialLens] else { return }

        session.beginConfiguration()
        session.sessionPreset = .photo

        do {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) {
                session.addInput(input)
                currentInput = input
            }
            if session.canAddOutput(photoOutput) {
                session.addOutput(photoOutput)
                photoOutput.maxPhotoQualityPrioritization = .quality
            }

            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoOutputQueue)
            if session.canAddOutput(videoOutput) {
                session.addOutput(videoOutput)
            }

            videoDevice = device
            configurePhotoCapabilitiesOnQueue(for: device)
            isConfigured = true
        } catch {
            DispatchQueue.main.async {
                self.statusMessage = "Ошибка инициализации камеры: \(error.localizedDescription)"
            }
        }

        session.commitConfiguration()

        DispatchQueue.main.async {
            self.telephotoZoomMultiplier = teleZoom
            self.availableLenses = foundList
            self.activeLens = initialLens
        }
        publishLensMetrics(for: device, lens: initialLens, teleZoom: teleZoom)
        applyFocusMode(.auto, lensPosition: lensPosition)
        applyVideoStabilizationSetting()
    }

    private func configurePhotoCapabilitiesOnQueue(for device: AVCaptureDevice) {
        let supported = device.activeFormat.supportedMaxPhotoDimensions
        let sorted = supported.sorted { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }

        let maxDims = sorted.last
        let dims48 = sorted.last(where: { Int($0.width) * Int($0.height) >= 30_000_000 })
        let dims12 = sorted.last(where: { Int($0.width) * Int($0.height) <= 16_000_000 }) ?? sorted.first

        if let maxDims {
            photoOutput.maxPhotoDimensions = maxDims
        }

        if photoOutput.isAppleProRAWSupported {
            photoOutput.isAppleProRAWEnabled = true
        }

        let rawAvailable = !photoOutput.availableRawPhotoPixelFormatTypes.isEmpty
        cached48MPDims = dims48
        cached12MPDims = dims12

        DispatchQueue.main.async {
            self.supports48MP = (dims48 != nil)
            self.supportsRAW = rawAvailable
        }
    }

    func switchLens(to lens: CameraLensOption) {
        guard lens != activeLens, !isSwitchingLens else { return }
        isSwitchingLens = true
        isFocusLocked = false
        statusMessage = nil

        let targetFocusMode = focusMode
        let targetLensPosition = lensPosition
        let keepTorchOn = isTorchOn
        let teleZoom = telephotoZoomMultiplier

        sessionQueue.async { [weak self] in
            guard let self, let newDevice = self.devicesByLens[lens] else {
                DispatchQueue.main.async { self?.isSwitchingLens = false }
                return
            }

            if let oldDevice = self.videoDevice, oldDevice.hasTorch, oldDevice.torchMode != .off {
                try? oldDevice.lockForConfiguration()
                oldDevice.torchMode = .off
                oldDevice.unlockForConfiguration()
            }

            self.session.beginConfiguration()
            if let oldInput = self.currentInput {
                self.session.removeInput(oldInput)
            }

            do {
                let newInput = try AVCaptureDeviceInput(device: newDevice)
                if self.session.canAddInput(newInput) {
                    self.session.addInput(newInput)
                    self.currentInput = newInput
                    self.videoDevice = newDevice
                    self.configurePhotoCapabilitiesOnQueue(for: newDevice)
                } else if let oldInput = self.currentInput, self.session.canAddInput(oldInput) {
                    self.session.addInput(oldInput)
                }
            } catch {
                if let oldInput = self.currentInput, self.session.canAddInput(oldInput) {
                    self.session.addInput(oldInput)
                }
                DispatchQueue.main.async {
                    self.statusMessage = "Не удалось переключить объектив."
                }
            }

            self.session.commitConfiguration()

            if let activeDevice = self.videoDevice {
                self.publishLensMetrics(for: activeDevice, lens: lens, teleZoom: teleZoom)
                self.applyFocusModeOnQueue(device: activeDevice, mode: targetFocusMode, lensPosition: targetLensPosition)

                if keepTorchOn, activeDevice.hasTorch {
                    let level = max(min(self.currentTorchLevel, 1.0), 0.15)
                    do {
                        try activeDevice.lockForConfiguration()
                        try activeDevice.setTorchModeOn(level: level)
                        activeDevice.unlockForConfiguration()
                    } catch {
                        DispatchQueue.main.async {
                            self.isTorchOn = false
                            self.currentTorchLevel = 0.0
                        }
                    }
                }
            }

            DispatchQueue.main.async {
                self.activeLens = lens
                self.isSwitchingLens = false
            }
            self.applyVideoStabilizationSetting()
        }
    }

    private func publishLensMetrics(for device: AVCaptureDevice, lens: CameraLensOption, teleZoom: Int) {
        let minDist = device.minimumFocusDistance
        let isMacro = (lens == .ultraWide) && device.isFocusModeSupported(.locked) && (minDist > 0 && minDist <= 50)

        DispatchQueue.main.async {
            self.minimumFocusDistanceMM = minDist > 0 ? minDist : nil
            self.isMacroSupported = isMacro
            self.activeLensName = lens.fullTitle(teleZoom: teleZoom)
        }
    }

    func setManualLensPosition(_ position: Float) {
        let clamped = min(max(position, 0.0), 1.0)
        lensPosition = clamped
        focusMode = .manual
        isFocusLocked = false
        applyFocusMode(.manual, lensPosition: clamped)
    }

    func resetToContinuousAutoFocus() {
        focusMode = .auto
        isFocusLocked = false
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func focusAt(devicePoint: CGPoint, lock: Bool) {
        focusMode = .auto
        isFocusLocked = lock
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    if lock {
                        if device.isFocusModeSupported(.autoFocus) {
                            device.focusMode = .autoFocus
                        }
                    } else if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    if lock {
                        if device.isExposureModeSupported(.autoExpose) {
                            device.exposureMode = .autoExpose
                        }
                    } else if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                let currentPos = device.lensPosition
                device.unlockForConfiguration()

                DispatchQueue.main.async {
                    self.lensPosition = currentPos
                }
            } catch {}
        }
    }

    private func applyFocusMode(_ mode: MacroFocusMode, lensPosition: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.applyFocusModeOnQueue(device: device, mode: mode, lensPosition: lensPosition)
        }
    }

    private func applyFocusModeOnQueue(device: AVCaptureDevice, mode: MacroFocusMode, lensPosition: Float) {
        do {
            try device.lockForConfiguration()
            switch mode {
            case .auto:
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
            case .manual:
                if device.isFocusModeSupported(.locked) {
                    device.setFocusModeLocked(lensPosition: lensPosition, completionHandler: nil)
                }
            }
            device.unlockForConfiguration()
        } catch {
            DispatchQueue.main.async {
                self.statusMessage = "Не удалось изменить фокус: \(error.localizedDescription)"
            }
        }
    }

    func toggleTorch() {
        let nextEnabled = !isAutoTorchEnabled
        isAutoTorchEnabled = nextEnabled
        if nextEnabled {
            lastTorchAdjustTime = 0
            let iso = videoDevice?.iso ?? 100
            adjustAutoTorch(histogram: histogram, iso: iso, forceImmediate: true)
        } else {
            applyTorchLevel(0.0)
        }
    }

    /// Находит модуль, управляющий светодиодной вспышкой (на Ultra Wide iPhone часто нужен fallback на основной модуль)
    private func resolveTorchDevice() -> AVCaptureDevice? {
        if let current = videoDevice, current.hasTorch, current.isTorchAvailable {
            return current
        }
        if let wide = devicesByLens[.wide], wide.hasTorch, wide.isTorchAvailable {
            return wide
        }
        if let fallback = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
           fallback.hasTorch, fallback.isTorchAvailable {
            return fallback
        }
        if let anyBack = AVCaptureDevice.default(for: .video), anyBack.hasTorch, anyBack.isTorchAvailable {
            return anyBack
        }
        return nil
    }

    private func applyTorchLevel(_ level: Float) {
        // Жёсткое ограничение диапазона: либо выкл (0), либо мягкая подсветка 10%–50% без пересвета
        let clamped: Float = level < 0.09 ? 0.0 : min(max(level, 0.10), 0.50)
        sessionQueue.async { [weak self] in
            guard let self, let device = self.resolveTorchDevice() else {
                DispatchQueue.main.async {
                    self?.isTorchOn = false
                    self?.currentTorchLevel = 0.0
                }
                return
            }
            do {
                try device.lockForConfiguration()
                if clamped >= 0.10 {
                    try device.setTorchModeOn(level: clamped)
                } else {
                    device.torchMode = .off
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.currentTorchLevel = clamped
                    self.isTorchOn = clamped >= 0.10
                }
            } catch {
                DispatchQueue.main.async {
                    self.isTorchOn = false
                    self.currentTorchLevel = 0.0
                }
            }
        }
    }

    /// Умная подсветка 10%–50% по гистограмме + ISO с жёсткой защитой от пересвета
    private func adjustAutoTorch(histogram data: HistogramData, iso: Float, forceImmediate: Bool = false) {
        guard isAutoTorchEnabled else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if !forceImmediate && (now - lastTorchAdjustTime < 0.30) { return }
        lastTorchAdjustTime = now

        let current = currentTorchLevel
        let brightness = data.meanBrightnessPercent
        let shadowClip = data.shadowClipRatio
        let highlightClip = data.highlightClipRatio

        // 1. Главный приоритет — защита от пересвета по гистограмме!
        if highlightClip > 0.02 || brightness > 70 {
            let reduced = current - 0.08
            applyTorchLevel(reduced < 0.10 ? 0.0 : reduced)
            return
        }

        // 2. Оценка нехватки света: гистограмма (яркость + провал теней) + реальное ISO камеры
        let histDarkness = max(0.0, Float(48 - brightness) / 48.0) + min(shadowClip * 2.5, 0.35)
        let isoDarkness = min(max((iso - 350.0) / 1150.0, 0.0), 1.0)
        let combinedDarkness = min(max(histDarkness, isoDarkness * 0.85), 1.0)

        let needsLight = (brightness < 44) || (shadowClip > 0.06) || (iso >= 520) || (combinedDarkness >= 0.16)
        let isPlentyBright = (brightness >= 58) && (iso < 320) && (shadowClip < 0.03)

        var target = current

        if needsLight && highlightClip <= 0.012 {
            // Масштабируем нехватку света строго в диапазон 10%..50% (0.10...0.50)
            let norm = min(max((combinedDarkness - 0.14) / 0.72, 0.0), 1.0)
            let desired = 0.10 + norm * 0.40 // 0.10 (10%) ... 0.50 (50%)

            if forceImmediate || current < 0.10 {
                target = desired
            } else {
                // Плавный шаг без скачков и мерцания
                let delta = desired - current
                if abs(delta) >= 0.04 {
                    target = current + max(-0.06, min(0.06, delta))
                }
            }
            target = min(max(target, 0.10), 0.50)
        } else if isPlentyBright && current >= 0.10 {
            let reduced = current - 0.07
            target = reduced < 0.10 ? 0.0 : reduced
        }

        if abs(target - current) >= 0.03 || (target == 0.0 && current > 0.0) || (forceImmediate && target >= 0.10) {
            applyTorchLevel(target)
        }
    }

    func capturePhotoNow() {
        guard !isCapturing, !isSwitchingLens else { return }
        isCapturing = true
        statusMessage = nil

        let requestedFormat = photoFormat
        let requestedRes = photoResolution
        pendingCaptureAspectRatio = aspectRatio

        sessionQueue.async { [weak self] in
            guard let self else { return }

            let settings: AVCapturePhotoSettings
            if requestedFormat == .raw,
               let rawType = self.photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
                   AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
               }) ?? self.photoOutput.availableRawPhotoPixelFormatTypes.first {
                settings = AVCapturePhotoSettings(rawPixelFormatType: rawType)
            } else if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings()
            }

            let targetDims: CMVideoDimensions? = (requestedRes == .mp48)
                ? (self.cached48MPDims ?? self.cached12MPDims)
                : self.cached12MPDims

            if let targetDims {
                let maxAllowed = self.photoOutput.maxPhotoDimensions
                if Int(targetDims.width) <= Int(maxAllowed.width) && Int(targetDims.height) <= Int(maxAllowed.height) {
                    settings.maxPhotoDimensions = targetDims
                }
            }

            settings.photoQualityPrioritization = .quality
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    // MARK: - Focus Stacking (A -> B) + Гомографическое выравнивание (Vision) + Резкая склейка (WTA)

    func updateStackPointA(_ pos: Float) {
        let clamped = min(max(pos, 0.0), 0.98)
        stackPointA = clamped
        if stackPointB < clamped + 0.02 {
            stackPointB = min(1.0, clamped + 0.02)
        }
        setManualLensPosition(clamped)
    }

    func updateStackPointB(_ pos: Float) {
        let clamped = min(max(pos, 0.02), 1.0)
        stackPointB = clamped
        if stackPointA > clamped - 0.02 {
            stackPointA = max(0.0, clamped - 0.02)
        }
        setManualLensPosition(clamped)
    }

    func resetStackRange() {
        stackPointA = 0.12
        stackPointB = 0.48
        setManualLensPosition(stackPointA)
    }

    func cycleStackFrameCount() {
        let options = [5, 8, 12, 15]
        if let idx = options.firstIndex(of: stackFrameCount) {
            stackFrameCount = options[(idx + 1) % options.count]
        } else {
            stackFrameCount = 8
        }
    }

    func cancelFocusStack() {
        stackCancelled = true
        isCapturingStackSequence = false
        stackCapturedFrames.removeAll()
        stackTargetPositions.removeAll()
        DispatchQueue.main.async {
            self.stackStage = .idle
            self.isCapturing = false
        }
        unlockExposureAndWB()
    }

    func startFocusStackCapture() {
        let a = min(stackPointA, stackPointB)
        let b = max(stackPointA, stackPointB)
        guard abs(b - a) >= 0.02 else {
            statusMessage = "Разведите деления A и B на ползунке фокуса."
            return
        }
        guard !isCapturing, !isSwitchingLens, !stackStage.isActive else { return }

        let total = max(3, min(stackFrameCount, 15))
        var positions: [Float] = []
        for i in 0..<total {
            let t = Float(i) / Float(total - 1)
            positions.append(a + (b - a) * t)
        }

        statusMessage = nil
        isCapturing = true
        isCapturingStackSequence = true
        stackCancelled = false
        stackTargetPositions = positions
        stackCurrentIndex = 0
        stackCapturedFrames.removeAll(keepingCapacity: true)
        stackAspectRatioSnapshot = aspectRatio
        stackStage = .capturing(current: 1, total: total)

        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else {
                self?.cancelFocusStack()
                return
            }
            // Фиксируем экспозицию и баланс белого на время всей серии
            do {
                try device.lockForConfiguration()
                if device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                }
                if device.isWhiteBalanceModeSupported(.locked) {
                    device.whiteBalanceMode = .locked
                }
                device.unlockForConfiguration()
            } catch {}

            self.captureNextStackFrameOnQueue()
        }
    }

    private func unlockExposureAndWB() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    private func captureNextStackFrameOnQueue() {
        guard !stackCancelled, isCapturingStackSequence else { return }
        guard stackCurrentIndex < stackTargetPositions.count, let device = videoDevice else {
            finishStackCaptureAndMerge()
            return
        }

        let targetPos = stackTargetPositions[stackCurrentIndex]
        let stepHuman = stackCurrentIndex + 1
        let total = stackTargetPositions.count

        DispatchQueue.main.async {
            self.lensPosition = targetPos
            self.focusMode = .manual
            self.stackStage = .capturing(current: stepHuman, total: total)
        }

        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.locked) {
                device.setFocusModeLocked(lensPosition: targetPos) { [weak self] _ in
                    guard let self else { return }
                    // 220 мс пауза после достижения позиции, чтобы оптика полностью успокоилась без смаза
                    self.sessionQueue.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                        guard let self, !self.stackCancelled, self.isCapturingStackSequence else { return }
                        let settings: AVCapturePhotoSettings
                        if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                        } else {
                            settings = AVCapturePhotoSettings()
                        }
                        if let dims12 = self.cached12MPDims {
                            let maxAllowed = self.photoOutput.maxPhotoDimensions
                            if Int(dims12.width) <= Int(maxAllowed.width) && Int(dims12.height) <= Int(maxAllowed.height) {
                                settings.maxPhotoDimensions = dims12
                            }
                        }
                        settings.photoQualityPrioritization = .quality
                        self.photoOutput.capturePhoto(with: settings, delegate: self)
                    }
                }
            }
            device.unlockForConfiguration()
        } catch {
            cancelFocusStack()
        }
    }

    private func finishStackCaptureAndMerge() {
        isCapturingStackSequence = false
        unlockExposureAndWB()

        let frames = stackCapturedFrames
        stackCapturedFrames.removeAll()
        let ratio = stackAspectRatioSnapshot
        let pointA = min(stackPointA, stackPointB)
        let pointB = max(stackPointA, stackPointB)
        let capturedLoc = locationAuthorized ? currentLocation : nil
        let lensTitle = activeLens.fullTitle(teleZoom: telephotoZoomMultiplier)
        let lensShort = activeLens.shortLabel(teleZoom: telephotoZoomMultiplier)

        guard frames.count >= 2, !stackCancelled else {
            DispatchQueue.main.async {
                self.stackStage = .idle
                self.isCapturing = false
            }
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let mergedResult = self.alignAndMergeFocusStack(frames: frames)

            guard let (mergedImage, referenceSingle) = mergedResult, !self.stackCancelled else {
                DispatchQueue.main.async {
                    self.stackStage = .idle
                    self.isCapturing = false
                    if !self.stackCancelled {
                        self.statusMessage = "Не удалось собрать стек фокуса."
                    }
                }
                return
            }

            guard let rawHEIC = self.encodeImageToHEICOrJPEG(mergedImage) else {
                DispatchQueue.main.async {
                    self.stackStage = .idle
                    self.isCapturing = false
                }
                return
            }

            let cropped = self.cropHEICDataIfNeeded(rawHEIC, to: ratio)
            let finalData = cropped.0
            let finalImage = cropped.1 ?? mergedImage

            var finalBefore = referenceSingle
            if ratio != .ratio4x3, let refData = self.encodeImageToHEICOrJPEG(referenceSingle) {
                let refCropped = self.cropHEICDataIfNeeded(refData, to: ratio)
                if let img = refCropped.1 {
                    finalBefore = img
                }
            }

            let pixelW = Int(round(finalImage.size.width * finalImage.scale))
            let pixelH = Int(round(finalImage.size.height * finalImage.scale))
            let exactMP = Double(pixelW * pixelH) / 1_000_000.0
            let mpFormatted = String(format: "%.1f МП", exactMP)
            let dimsFormatted = "\(pixelW) × \(pixelH) px"
            let summary = "Стек \(frames.count) кадров (A \(String(format: "%.2f", pointA)) → B \(String(format: "%.2f", pointB)))"
            let focusLabel = "\(lensShort) • СТЕК \(frames.count) • \(ratio.rawValue)"

            let item = CapturedMacroPhoto(
                image: finalImage,
                assetLocalIdentifier: nil,
                capturedAt: Date(),
                focusInfo: focusLabel,
                megapixelsText: mpFormatted,
                pixelDimensionsText: dimsFormatted,
                formatName: "HEIC (Focus Stack)",
                lensLabel: lensTitle,
                aspectRatioLabel: ratio.rawValue,
                location: capturedLoc,
                beforeImage: finalBefore,
                stackSummary: summary
            )

            DispatchQueue.main.async {
                self.capturedPhotos.insert(item, at: 0)
                if self.capturedPhotos.count > 20 {
                    self.capturedPhotos.removeLast()
                }
                self.lastCaptureEventID = item.id
                self.stackStage = .idle
                self.isCapturing = false
            }
            self.saveToPhotoLibrary(finalData, photoID: item.id, location: capturedLoc)
        }
    }

    private func encodeImageToHEICOrJPEG(_ image: UIImage) -> Data? {
        guard let cg = image.cgImage else { return image.jpegData(compressionQuality: 0.95) }
        let ci = CIImage(cgImage: cg)
        let cs = cg.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        if let heif = ciContext.heifRepresentation(of: ci, format: .RGBA8, colorSpace: cs, options: [:]) {
            return heif
        }
        return image.jpegData(compressionQuality: 0.95)
    }

    private func normalizedCGImage(from image: UIImage, maxLongEdge: CGFloat) -> CGImage? {
        let origW = image.size.width * image.scale
        let origH = image.size.height * image.scale
        let longEdge = max(origW, origH)
        let scaleFactor = longEdge > maxLongEdge ? (maxLongEdge / longEdge) : 1.0
        let targetW = max(1, Int(round(origW * scaleFactor)))
        let targetH = max(1, Int(round(origH * scaleFactor)))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: targetW, height: targetH), format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        }
        return rendered.cgImage
    }

    /// Последовательное выравнивание соседних кадров с проверкой MAD + 5-уровневая пирамида Лапласа (PMax)
    private func alignAndMergeFocusStack(frames: [UIImage]) -> (UIImage, UIImage)? {
        let total = frames.count
        let refIndex = total / 2
        let maxEdge: CGFloat = 2048

        guard let rawRefCG = normalizedCGImage(from: frames[refIndex], maxLongEdge: maxEdge) else { return nil }
        // Округляем размеры до кратности 16 для чистой 5-уровневой пирамиды Лапласа
        let width = max(64, (rawRefCG.width / 16) * 16)
        let height = max(64, (rawRefCG.height / 16) * 16)
        let refExtent = CGRect(x: 0, y: 0, width: width, height: height)

        guard let refCG = renderCGImage(rawRefCG, width: width, height: height) else { return nil }
        let referenceUIImage = UIImage(cgImage: refCG)

        // Шаг 1: Цепочечное выравнивание соседних кадров от центра (refIndex) к краям с MAD-проверкой
        var alignedCGs = [CGImage?](repeating: nil, count: total)
        alignedCGs[refIndex] = refCG

        var alignDone = 1
        DispatchQueue.main.async {
            self.stackStage = .aligning(current: alignDone, total: total)
        }

        // Вверх от середины: refIndex + 1 ... total - 1
        if refIndex + 1 < total {
            for idx in (refIndex + 1)..<total {
                if stackCancelled { return nil }
                autoreleasepool {
                    if let prevCG = alignedCGs[idx - 1],
                       let srcRaw = normalizedCGImage(from: frames[idx], maxLongEdge: maxEdge),
                       let srcCG = renderCGImage(srcRaw, width: width, height: height) {
                        alignedCGs[idx] = alignFrameSafely(srcCG, toTarget: prevCG, extent: refExtent)
                    }
                }
                alignDone += 1
                DispatchQueue.main.async {
                    self.stackStage = .aligning(current: alignDone, total: total)
                }
            }
        }

        // Вниз от середины: refIndex - 1 ... 0
        if refIndex > 0 {
            for idx in stride(from: refIndex - 1, through: 0, by: -1) {
                if stackCancelled { return nil }
                autoreleasepool {
                    if let nextCG = alignedCGs[idx + 1],
                       let srcRaw = normalizedCGImage(from: frames[idx], maxLongEdge: maxEdge),
                       let srcCG = renderCGImage(srcRaw, width: width, height: height) {
                        alignedCGs[idx] = alignFrameSafely(srcCG, toTarget: nextCG, extent: refExtent)
                    }
                }
                alignDone += 1
                DispatchQueue.main.async {
                    self.stackStage = .aligning(current: alignDone, total: total)
                }
            }
        }

        // Шаг 2: 5-уровневая пирамида Лапласа (Burt & Adelson / PMax)
        // Уровни 0..3 — детали разного масштаба (выбирается максимально резкий кадр),
        // Уровень 4 — базовый цвет/освещение (плавное усреднение без швов и ореолов).
        let numLevels = 5
        var levelSizes: [(Int, Int)] = []
        var cw = width
        var ch = height
        for _ in 0..<numLevels {
            levelSizes.append((cw, ch))
            cw /= 2
            ch /= 2
        }

        var fusedR = levelSizes.map { [Float](repeating: 0, count: $0.0 * $0.1) }
        var fusedG = levelSizes.map { [Float](repeating: 0, count: $0.0 * $0.1) }
        var fusedB = levelSizes.map { [Float](repeating: 0, count: $0.0 * $0.1) }
        var bestEnergy = levelSizes.dropLast().map { [Float](repeating: -1.0, count: $0.0 * $0.1) }

        var smooth5x5: [Float] = [
            1,  4,  6,  4, 1,
            4, 16, 24, 16, 4,
            6, 24, 36, 24, 6,
            4, 16, 24, 16, 4,
            1,  4,  6,  4, 1
        ].map { $0 / 256.0 }

        var mergedCount = 0
        for idx in 0..<total {
            if stackCancelled { return nil }
            guard let frameCG = alignedCGs[idx] else { continue }
            // Освобождаем ссылку сразу после обработки, чтобы экономить память
            alignedCGs[idx] = nil

            autoreleasepool {
                DispatchQueue.main.async {
                    self.stackStage = .merging(current: idx + 1, total: total)
                }

                let (r0, g0, b0) = extractRGBFloatPlanes(from: frameCG, width: width, height: height)

                // Строим пирамиду Гаусса (уровни 0...4)
                var gR = [r0]
                var gG = [g0]
                var gB = [b0]
                for lv in 0..<(numLevels - 1) {
                    let (sw, sh) = levelSizes[lv]
                    let (dw, dh) = levelSizes[lv + 1]
                    gR.append(scalePlaneF(gR[lv], srcW: sw, srcH: sh, dstW: dw, dstH: dh))
                    gG.append(scalePlaneF(gG[lv], srcW: sw, srcH: sh, dstW: dw, dstH: dh))
                    gB.append(scalePlaneF(gB[lv], srcW: sw, srcH: sh, dstW: dw, dstH: dh))
                }

                // Базовый уровень 4: плавно накапливаем общий цвет/свет без артефактов границ
                let baseCount = levelSizes[numLevels - 1].0 * levelSizes[numLevels - 1].1
                fusedR[numLevels - 1].withUnsafeMutableBufferPointer { dst in
                    if let dp = dst.baseAddress {
                        vDSP_vadd(dp, 1, gR[numLevels - 1], 1, dp, 1, vDSP_Length(baseCount))
                    }
                }
                fusedG[numLevels - 1].withUnsafeMutableBufferPointer { dst in
                    if let dp = dst.baseAddress {
                        vDSP_vadd(dp, 1, gG[numLevels - 1], 1, dp, 1, vDSP_Length(baseCount))
                    }
                }
                fusedB[numLevels - 1].withUnsafeMutableBufferPointer { dst in
                    if let dp = dst.baseAddress {
                        vDSP_vadd(dp, 1, gB[numLevels - 1], 1, dp, 1, vDSP_Length(baseCount))
                    }
                }
                mergedCount += 1

                // Уровни деталей 0...3: пирамида Лапласа = g[lv] - upsample(g[lv+1])
                for lv in 0..<(numLevels - 1) {
                    let (w, h) = levelSizes[lv]
                    let (nw, nh) = levelSizes[lv + 1]
                    let count = w * h

                    let upR = scalePlaneF(gR[lv + 1], srcW: nw, srcH: nh, dstW: w, dstH: h)
                    let upG = scalePlaneF(gG[lv + 1], srcW: nw, srcH: nh, dstW: w, dstH: h)
                    let upB = scalePlaneF(gB[lv + 1], srcW: nw, srcH: nh, dstW: w, dstH: h)

                    var lapR = [Float](repeating: 0, count: count)
                    var lapG = [Float](repeating: 0, count: count)
                    var lapB = [Float](repeating: 0, count: count)
                    // vDSP_vsub(B, 1, A, 1, C, 1, N) => C = A - B
                    vDSP_vsub(upR, 1, gR[lv], 1, &lapR, 1, vDSP_Length(count))
                    vDSP_vsub(upG, 1, gG[lv], 1, &lapG, 1, vDSP_Length(count))
                    vDSP_vsub(upB, 1, gB[lv], 1, &lapB, 1, vDSP_Length(count))

                    // Энергия резкости на данном масштабе: |Luma(lap)| с лёгким сглаживанием 5x5
                    var rawEnergy = [Float](repeating: 0, count: count)
                    var cR: Float = 0.299
                    var cG: Float = 0.587
                    var cB: Float = 0.114
                    rawEnergy.withUnsafeMutableBufferPointer { ePtr in
                        guard let ep = ePtr.baseAddress else { return }
                        vDSP_vsmul(lapR, 1, &cR, ep, 1, vDSP_Length(count))
                        vDSP_vsma(lapG, 1, &cG, ep, 1, ep, 1, vDSP_Length(count))
                        vDSP_vsma(lapB, 1, &cB, ep, 1, ep, 1, vDSP_Length(count))
                        vDSP_vabs(ep, 1, ep, 1, vDSP_Length(count))
                    }

                    var smoothEnergy = [Float](repeating: 0, count: count)
                    rawEnergy.withUnsafeMutableBufferPointer { sPtr in
                        smoothEnergy.withUnsafeMutableBufferPointer { dPtr in
                            var srcBuf = vImage_Buffer(
                                data: sPtr.baseAddress,
                                height: vImagePixelCount(h),
                                width: vImagePixelCount(w),
                                rowBytes: w * MemoryLayout<Float>.stride
                            )
                            var dstBuf = vImage_Buffer(
                                data: dPtr.baseAddress,
                                height: vImagePixelCount(h),
                                width: vImagePixelCount(w),
                                rowBytes: w * MemoryLayout<Float>.stride
                            )
                            vImageConvolve_PlanarF(
                                &srcBuf,
                                &dstBuf,
                                nil,
                                0,
                                0,
                                &smooth5x5,
                                5,
                                5,
                                0,
                                vImage_Flags(kvImageEdgeExtend)
                            )
                        }
                    }

                    // Выбираем самую резкую деталь этого масштаба для каждого пикселя
                    smoothEnergy.withUnsafeBufferPointer { enPtr in
                        bestEnergy[lv].withUnsafeMutableBufferPointer { bestPtr in
                            lapR.withUnsafeBufferPointer { lrPtr in
                                lapG.withUnsafeBufferPointer { lgPtr in
                                    lapB.withUnsafeBufferPointer { lbPtr in
                                        fusedR[lv].withUnsafeMutableBufferPointer { frPtr in
                                            fusedG[lv].withUnsafeMutableBufferPointer { fgPtr in
                                                fusedB[lv].withUnsafeMutableBufferPointer { fbPtr in
                                                    guard let ep = enPtr.baseAddress,
                                                          let bp = bestPtr.baseAddress,
                                                          let lr = lrPtr.baseAddress,
                                                          let lg = lgPtr.baseAddress,
                                                          let lb = lbPtr.baseAddress,
                                                          let fr = frPtr.baseAddress,
                                                          let fg = fgPtr.baseAddress,
                                                          let fb = fbPtr.baseAddress else { return }
                                                    for p in 0..<count {
                                                        let e = ep[p]
                                                        if e > bp[p] {
                                                            bp[p] = e
                                                            fr[p] = lr[p]
                                                            fg[p] = lg[p]
                                                            fb[p] = lb[p]
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        guard mergedCount > 0 else { return nil }

        // Шаг 3: Сборка (реконструкция) итогового изображения из пирамиды Лапласа
        var invN = 1.0 / Float(mergedCount)
        var curR = fusedR[numLevels - 1]
        var curG = fusedG[numLevels - 1]
        var curB = fusedB[numLevels - 1]
        let baseLen = vDSP_Length(curR.count)
        curR.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vsmul(p, 1, &invN, p, 1, baseLen) } }
        curG.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vsmul(p, 1, &invN, p, 1, baseLen) } }
        curB.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vsmul(p, 1, &invN, p, 1, baseLen) } }

        for lv in stride(from: numLevels - 2, through: 0, by: -1) {
            let (dw, dh) = levelSizes[lv]
            let (sw, sh) = levelSizes[lv + 1]
            let count = dw * dh

            var upR = scalePlaneF(curR, srcW: sw, srcH: sh, dstW: dw, dstH: dh)
            var upG = scalePlaneF(curG, srcW: sw, srcH: sh, dstW: dw, dstH: dh)
            var upB = scalePlaneF(curB, srcW: sw, srcH: sh, dstW: dw, dstH: dh)

            upR.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vadd(p, 1, fusedR[lv], 1, p, 1, vDSP_Length(count)) } }
            upG.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vadd(p, 1, fusedG[lv], 1, p, 1, vDSP_Length(count)) } }
            upB.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vadd(p, 1, fusedB[lv], 1, p, 1, vDSP_Length(count)) } }

            curR = upR
            curG = upG
            curB = upB
        }

        let pixelCount = width * height
        var lo: Float = 0
        var hi: Float = 255
        curR.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vclip(p, 1, &lo, &hi, p, 1, vDSP_Length(pixelCount)) } }
        curG.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vclip(p, 1, &lo, &hi, p, 1, vDSP_Length(pixelCount)) } }
        curB.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vclip(p, 1, &lo, &hi, p, 1, vDSP_Length(pixelCount)) } }

        var outBytes = [UInt8](repeating: 255, count: pixelCount * 4)
        outBytes.withUnsafeMutableBufferPointer { dstPtr in
            guard let base = dstPtr.baseAddress else { return }
            vDSP_vfixu8(curR, 1, base, 4, vDSP_Length(pixelCount))
            vDSP_vfixu8(curG, 1, base.advanced(by: 1), 4, vDSP_Length(pixelCount))
            vDSP_vfixu8(curB, 1, base.advanced(by: 2), 4, vDSP_Length(pixelCount))
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let outData = Data(outBytes)
        guard let provider = CGDataProvider(data: outData as CFData),
              let finalCG = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return nil
        }

        return (UIImage(cgImage: finalCG), referenceUIImage)
    }

    private func renderCGImage(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        if image.width == width && image.height == height { return image }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private func extractRGBFloatPlanes(from cgImage: CGImage, width: Int, height: Int) -> ([Float], [Float], [Float]) {
        let count = width * height
        var rgba = [UInt8](repeating: 0, count: count * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        rgba.withUnsafeMutableBytes { rawBuf in
            if let ctx = CGContext(
                data: rawBuf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        var r = [Float](repeating: 0, count: count)
        var g = [Float](repeating: 0, count: count)
        var b = [Float](repeating: 0, count: count)
        rgba.withUnsafeBufferPointer { srcPtr in
            guard let base = srcPtr.baseAddress else { return }
            vDSP_vfltu8(base, 4, &r, 1, vDSP_Length(count))
            vDSP_vfltu8(base.advanced(by: 1), 4, &g, 1, vDSP_Length(count))
            vDSP_vfltu8(base.advanced(by: 2), 4, &b, 1, vDSP_Length(count))
        }
        return (r, g, b)
    }

    private func scalePlaneF(_ src: [Float], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [Float] {
        var srcCopy = src
        var dst = [Float](repeating: 0, count: dstW * dstH)
        srcCopy.withUnsafeMutableBufferPointer { sPtr in
            dst.withUnsafeMutableBufferPointer { dPtr in
                var srcBuf = vImage_Buffer(
                    data: sPtr.baseAddress,
                    height: vImagePixelCount(srcH),
                    width: vImagePixelCount(srcW),
                    rowBytes: srcW * MemoryLayout<Float>.stride
                )
                var dstBuf = vImage_Buffer(
                    data: dPtr.baseAddress,
                    height: vImagePixelCount(dstH),
                    width: vImagePixelCount(dstW),
                    rowBytes: dstW * MemoryLayout<Float>.stride
                )
                vImageScale_PlanarF(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        return dst
    }

    /// Измеряет среднее расхождение двух кадров на миниатюре 96x96, чтобы принимать только реально улучшающее выравнивание
    private func alignmentErrorMAD(_ a: CGImage, _ b: CGImage) -> Float {
        let s = 96
        let cs = CGColorSpaceCreateDeviceGray()
        var bufA = [UInt8](repeating: 0, count: s * s)
        var bufB = [UInt8](repeating: 0, count: s * s)
        bufA.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(data: raw.baseAddress, width: s, height: s, bitsPerComponent: 8, bytesPerRow: s, space: cs, bitmapInfo: 0) {
                ctx.draw(a, in: CGRect(x: 0, y: 0, width: s, height: s))
            }
        }
        bufB.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(data: raw.baseAddress, width: s, height: s, bitsPerComponent: 8, bytesPerRow: s, space: cs, bitmapInfo: 0) {
                ctx.draw(b, in: CGRect(x: 0, y: 0, width: s, height: s))
            }
        }
        // Считаем ошибку по центральной 70% области (игнорируя края кадра)
        var totalDiff: Int = 0
        var n: Int = 0
        for y in 14..<(s - 14) {
            let row = y * s
            for x in 14..<(s - 14) {
                totalDiff += abs(Int(bufA[row + x]) - Int(bufB[row + x]))
                n += 1
            }
        }
        return Float(totalDiff) / Float(max(n, 1))
    }

    /// Безопасное выравнивание соседнего кадра: проверяет направление трансформации и применяет только если ошибка MAD уменьшилась
    private func alignFrameSafely(_ floatingCG: CGImage, toTarget targetCG: CGImage, extent: CGRect) -> CGImage {
        let baselineMAD = alignmentErrorMAD(floatingCG, targetCG)
        var bestCG = floatingCG
        var bestMAD = baselineMAD

        let handler = VNImageRequestHandler(cgImage: floatingCG, options: [:])
        let transReq = VNTranslationalImageRegistrationRequest(targetedCGImage: targetCG, options: [:])

        if (try? handler.perform([transReq])) != nil,
           let obs = transReq.results?.first {
            let t = obs.alignmentTransform
            if abs(t.tx) < extent.width * 0.08 && abs(t.ty) < extent.height * 0.08 {
                // Проверяем оба направления (t и inverted), оставляя только то, что реально уменьшает расхождение!
                for candidate in [t, t.inverted()] {
                    let ci = CIImage(cgImage: floatingCG)
                        .transformed(by: candidate)
                        .clampedToExtent()
                        .cropped(to: extent)
                    if let warped = ciContext.createCGImage(ci, from: extent) {
                        let mad = alignmentErrorMAD(warped, targetCG)
                        if mad < bestMAD * 0.985 {
                            bestMAD = mad
                            bestCG = warped
                        }
                    }
                }
            }
        }

        // Компенсация «дыхания фокуса» (легкий масштаб ±3.5% вокруг центра): проверяем, улучшает ли масштаб совпадение
        let cx = extent.width / 2.0
        let cy = extent.height / 2.0
        let scaleCandidates: [CGFloat] = [0.985, 0.992, 0.996, 1.004, 1.008, 1.015]
        let baseForScale = bestCG
        for sc in scaleCandidates {
            let tScale = CGAffineTransform(translationX: cx, y: cy)
                .scaledBy(x: sc, y: sc)
                .translatedBy(x: -cx, y: -cy)
            let ci = CIImage(cgImage: baseForScale)
                .transformed(by: tScale)
                .clampedToExtent()
                .cropped(to: extent)
            if let scaledCG = ciContext.createCGImage(ci, from: extent) {
                let mad = alignmentErrorMAD(scaledCG, targetCG)
                if mad < bestMAD * 0.985 {
                    bestMAD = mad
                    bestCG = scaledCG
                }
            }
        }

        return bestCG
    }

    private func cropHEICDataIfNeeded(_ data: Data, to ratio: AspectRatioOption) -> (Data, UIImage?) {
        guard ratio != .ratio4x3,
              let baseCI = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            return (data, UIImage(data: data))
        }

        let extent = baseCI.extent
        let currentAspect = extent.width / extent.height
        let targetAspect = ratio.portraitWidthToHeight

        let cropRect: CGRect
        if currentAspect > targetAspect {
            let newWidth = extent.height * targetAspect
            let xOffset = extent.minX + (extent.width - newWidth) / 2.0
            cropRect = CGRect(x: xOffset, y: extent.minY, width: newWidth, height: extent.height).integral
        } else {
            let newHeight = extent.width / targetAspect
            let yOffset = extent.minY + (extent.height - newHeight) / 2.0
            cropRect = CGRect(x: extent.minX, y: yOffset, width: extent.width, height: newHeight).integral
        }

        let croppedCI = baseCI.cropped(to: cropRect)
        let colorSpace = croppedCI.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

        let outData: Data
        if let heif = ciContext.heifRepresentation(of: croppedCI, format: .RGBA8, colorSpace: colorSpace, options: [:]) {
            outData = heif
        } else if let jpeg = ciContext.jpegRepresentation(of: croppedCI, colorSpace: colorSpace, options: [:]) {
            outData = jpeg
        } else {
            outData = data
        }

        let preview: UIImage?
        if let cg = ciContext.createCGImage(croppedCI, from: croppedCI.extent) {
            preview = UIImage(cgImage: cg)
        } else {
            preview = UIImage(data: outData)
        }

        return (outData, preview)
    }

    private func saveToPhotoLibrary(_ data: Data, photoID: UUID, location: CLLocation?) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self?.statusMessage = "Нет разрешения на сохранение в Фото."
                }
                return
            }

            var createdIdentifier: String?
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
                if let location {
                    request.location = location
                }
                createdIdentifier = request.placeholderForCreatedAsset?.localIdentifier
            } completionHandler: { success, error in
                DispatchQueue.main.async {
                    if success, let createdIdentifier,
                       let idx = self?.capturedPhotos.firstIndex(where: { $0.id == photoID }) {
                        self?.capturedPhotos[idx].assetLocalIdentifier = createdIdentifier
                    } else if let error {
                        self?.statusMessage = "Ошибка сохранения: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    func deletePhoto(_ photo: CapturedMacroPhoto, completion: @escaping (Bool) -> Void) {
        guard let localID = photo.assetLocalIdentifier else {
            capturedPhotos.removeAll { $0.id == photo.id }
            completion(true)
            return
        }

        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self?.capturedPhotos.removeAll { $0.id == photo.id }
                    completion(true)
                }
                return
            }

            let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil)
            guard assets.count > 0 else {
                DispatchQueue.main.async {
                    self?.capturedPhotos.removeAll { $0.id == photo.id }
                    completion(true)
                }
                return
            }

            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            } completionHandler: { success, _ in
                DispatchQueue.main.async {
                    if success {
                        self?.capturedPhotos.removeAll { $0.id == photo.id }
                    }
                    completion(success)
                }
            }
        }
    }
}

// MARK: - Делегат фотосъемки

extension MacroCameraManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        // Ветка серийной съёмки Focus Stacking
        if isCapturingStackSequence {
            if let error {
                DispatchQueue.main.async {
                    self.statusMessage = "Ошибка кадра стека: \(error.localizedDescription)"
                }
                cancelFocusStack()
                return
            }
            if let data = photo.fileDataRepresentation(), let img = UIImage(data: data) {
                stackCapturedFrames.append(img)
            }
            stackCurrentIndex += 1
            sessionQueue.async { [weak self] in
                self?.captureNextStackFrameOnQueue()
            }
            return
        }

        defer {
            DispatchQueue.main.async {
                self.isCapturing = false
            }
        }

        if let error {
            DispatchQueue.main.async {
                self.statusMessage = "Ошибка съемки: \(error.localizedDescription)"
            }
            return
        }

        guard let rawData = photo.fileDataRepresentation() else { return }

        let finalData: Data
        let previewImage: UIImage?

        if photo.isRawPhoto {
            finalData = rawData
            if let direct = UIImage(data: rawData) {
                previewImage = direct
            } else if let ci = CIImage(data: rawData, options: [.applyOrientationProperty: true]),
                      let cg = ciContext.createCGImage(ci, from: ci.extent) {
                previewImage = UIImage(cgImage: cg)
            } else {
                previewImage = nil
            }
        } else {
            let cropped = cropHEICDataIfNeeded(rawData, to: pendingCaptureAspectRatio)
            finalData = cropped.0
            previewImage = cropped.1
        }

        guard let image = previewImage else { return }

        let pixelW = Int(round(image.size.width * image.scale))
        let pixelH = Int(round(image.size.height * image.scale))
        let exactMP = Double(pixelW * pixelH) / 1_000_000.0
        let formatTag = photo.isRawPhoto ? "RAW" : "HEIC"
        let formatFull = photo.isRawPhoto ? "RAW (Apple ProRAW)" : "HEIC"
        let resTag = exactMP >= 30.0 ? "48 МП" : "12 МП"
        let mpFormatted = String(format: "%.1f МП", exactMP)
        let dimsFormatted = "\(pixelW) × \(pixelH) px"
        let ratioTag = photo.isRawPhoto ? "4:3" : pendingCaptureAspectRatio.rawValue
        let lensTag = activeLens.shortLabel(teleZoom: telephotoZoomMultiplier)
        let focusLabel = "\(lensTag) • \(formatTag) • \(resTag) • \(ratioTag)"
        let capturedLoc = locationAuthorized ? currentLocation : nil

        let item = CapturedMacroPhoto(
            image: image,
            assetLocalIdentifier: nil,
            capturedAt: Date(),
            focusInfo: focusLabel,
            megapixelsText: mpFormatted,
            pixelDimensionsText: dimsFormatted,
            formatName: formatFull,
            lensLabel: activeLens.fullTitle(teleZoom: telephotoZoomMultiplier),
            aspectRatioLabel: ratioTag,
            location: capturedLoc
        )

        DispatchQueue.main.async {
            self.capturedPhotos.insert(item, at: 0)
            if self.capturedPhotos.count > 20 {
                self.capturedPhotos.removeLast()
            }
            self.lastCaptureEventID = item.id
        }
        saveToPhotoLibrary(finalData, photoID: item.id, location: capturedLoc)
    }
}

// MARK: - Делегат видеопотока: расчет белой гистограммы

extension MacroCameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let needHistOrTorch = histogramEnabled || isAutoTorchEnabled
        let needPeaking = focusPeakingEnabled
        guard needHistOrTorch || needPeaking else { return }

        let now = CFAbsoluteTimeGetCurrent()
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // 1. Подсветка резкости (Focus Peaking) ~10 FPS на уменьшенном кадре GPU
        if needPeaking && (now - lastPeakingTime >= 0.10) {
            lastPeakingTime = now
            if let peakingCG = computeFocusPeakingImage(from: pixelBuffer, color: focusPeakingColor) {
                DispatchQueue.main.async {
                    self.peakingImage = peakingCG
                }
            }
        } else if !needPeaking && peakingImage != nil {
            DispatchQueue.main.async {
                self.peakingImage = nil
            }
        }

        guard needHistOrTorch && (now - lastHistogramTime >= 0.10) else { return }
        lastHistogramTime = now
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        var srcBuffer = vImage_Buffer(
            data: baseAddress,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: bytesPerRow
        )

        var histB = [vImagePixelCount](repeating: 0, count: 256)
        var histG = [vImagePixelCount](repeating: 0, count: 256)
        var histR = [vImagePixelCount](repeating: 0, count: 256)
        var histA = [vImagePixelCount](repeating: 0, count: 256)

        let err: vImage_Error = histB.withUnsafeMutableBufferPointer { bPtr in
            histG.withUnsafeMutableBufferPointer { gPtr in
                histR.withUnsafeMutableBufferPointer { rPtr in
                    histA.withUnsafeMutableBufferPointer { aPtr in
                        var ptrs: [UnsafeMutablePointer<vImagePixelCount>?] = [
                            bPtr.baseAddress, gPtr.baseAddress, rPtr.baseAddress, aPtr.baseAddress
                        ]
                        return vImageHistogramCalculation_ARGB8888(&srcBuffer, &ptrs, vImage_Flags(kvImageNoFlags))
                    }
                }
            }
        }
        guard err == kvImageNoError else { return }

        var luma256 = [Double](repeating: 0, count: 256)
        var totalPixels: Double = 0
        var weightedSum: Double = 0

        for i in 0..<256 {
            let v = 0.299 * Double(histR[i]) + 0.587 * Double(histG[i]) + 0.114 * Double(histB[i])
            luma256[i] = v
            totalPixels += v
            weightedSum += v * Double(i)
        }
        guard totalPixels > 0 else { return }

        let shadowPixels = luma256[0...6].reduce(0, +)
        let highlightPixels = luma256[249...255].reduce(0, +)
        let shadowRatio = Float(shadowPixels / totalPixels)
        let highlightRatio = Float(highlightPixels / totalPixels)
        let meanBright = Int(round((weightedSum / totalPixels) / 255.0 * 100.0))

        let binCount = 40
        var bins = [Float](repeating: 0, count: binCount)
        for i in 0..<binCount {
            let start = Int(Double(i) * 256.0 / Double(binCount))
            let end = max(start + 1, Int(Double(i + 1) * 256.0 / Double(binCount)))
            var sum: Double = 0
            for j in start..<min(end, 256) {
                sum += luma256[j]
            }
            bins[i] = Float(sum)
        }

        let sortedBins = bins.sorted()
        let refIndex = min(Int(Double(sortedBins.count) * 0.94), max(sortedBins.count - 1, 0))
        let maxVal = max(sortedBins[refIndex], 1.0)
        for i in 0..<binCount {
            bins[i] = min(bins[i] / maxVal, 1.0)
        }

        let result = HistogramData(
            luma: bins,
            shadowClipRatio: shadowRatio,
            highlightClipRatio: highlightRatio,
            meanBrightnessPercent: meanBright
        )
        let currentISO = self.videoDevice?.iso ?? 100
        DispatchQueue.main.async {
            self.histogram = result
            if self.isAutoTorchEnabled {
                self.adjustAutoTorch(histogram: result, iso: currentISO)
            }
        }
    }

    private func computeFocusPeakingImage(from pixelBuffer: CVPixelBuffer, color: FocusPeakingColor) -> CGImage? {
        let baseCI = CIImage(cvPixelBuffer: pixelBuffer).oriented(.right)
        let targetW: CGFloat = 360
        let scale = targetW / max(baseCI.extent.width, 1)
        let small = baseCI.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        guard let edgesFilter = CIFilter(name: "CIEdges") else { return nil }
        edgesFilter.setValue(small, forKey: kCIInputImageKey)
        edgesFilter.setValue(6.5, forKey: kCIInputIntensityKey)
        guard let edgesOut = edgesFilter.outputImage else { return nil }

        // Оставляем только самые резкие грани и красим их в выбранный цвет (прозрачный фон для нерезких зон)
        let (r, g, b) = color.rgbComponents
        guard let matrixFilter = CIFilter(name: "CIColorMatrix") else { return nil }
        matrixFilter.setValue(edgesOut, forKey: kCIInputImageKey)
        matrixFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputRVector")
        matrixFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputGVector")
        matrixFilter.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBVector")
        // Альфа-канал пропорционален яркости контура минус порог (отсекает слабые/размытые грани)
        matrixFilter.setValue(CIVector(x: 0.9, y: 1.5, z: 0.4, w: 0), forKey: "inputAVector")
        matrixFilter.setValue(CIVector(x: r, y: g, z: b, w: -0.42), forKey: "inputBiasVector")

        guard let tinted = matrixFilter.outputImage?.cropped(to: small.extent) else { return nil }
        return ciContext.createCGImage(tinted, from: small.extent)
    }
}

// MARK: - Делегат геолокации (CoreLocation)

extension MacroCameraManager: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        updateLocationAuthorization(manager.authorizationStatus)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        DispatchQueue.main.async {
            self.currentLocation = latest
        }
    }
}

// MARK: - Превью камеры с тапом и долгим нажатием

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let onTap: (_ devicePoint: CGPoint, _ viewPoint: CGPoint) -> Void
    let onLongPress: (_ devicePoint: CGPoint, _ viewPoint: CGPoint) -> Void

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.45
        tap.require(toFail: longPress)

        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(longPress)
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap, onLongPress: onLongPress)
    }

    final class Coordinator: NSObject {
        let onTap: (CGPoint, CGPoint) -> Void
        let onLongPress: (CGPoint, CGPoint) -> Void

        init(onTap: @escaping (CGPoint, CGPoint) -> Void, onLongPress: @escaping (CGPoint, CGPoint) -> Void) {
            self.onTap = onTap
            self.onLongPress = onLongPress
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view as? PreviewUIView else { return }
            let location = recognizer.location(in: view)
            let devicePoint = view.previewLayer.captureDevicePointConverted(fromLayerPoint: location)
            onTap(devicePoint, location)
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began, let view = recognizer.view as? PreviewUIView else { return }
            let location = recognizer.location(in: view)
            let devicePoint = view.previewLayer.captureDevicePointConverted(fromLayerPoint: location)
            onLongPress(devicePoint, location)
        }
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

// MARK: - Рамка кадрирования под выбранное соотношение сторон

struct AspectRatioMaskOverlay: View {
    let aspectRatio: AspectRatioOption

    var body: some View {
        GeometryReader { geo in
            if aspectRatio == .ratio16x9 {
                EmptyView()
            } else {
                let targetW = geo.size.width
                let targetH = min(geo.size.height, targetW / aspectRatio.portraitWidthToHeight)
                let verticalMask = max((geo.size.height - targetH) / 2.0, 0)

                VStack(spacing: 0) {
                    Color.black.opacity(0.45)
                        .frame(height: verticalMask)
                    Rectangle()
                        .stroke(Color.white.opacity(0.28), lineWidth: 0.7)
                        .frame(width: targetW, height: targetH)
                    Color.black.opacity(0.45)
                        .frame(height: verticalMask)
                }
                .animation(.spring(duration: 0.32), value: aspectRatio)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

// MARK: - Информативная белая гистограмма

struct LiveHistogramView: View {
    let data: HistogramData
    let uiStyle: CameraUIStyle

    private var hasHighlightClip: Bool { data.highlightClipRatio > 0.03 }
    private var hasShadowClip: Bool { data.shadowClipRatio > 0.08 }

    var body: some View {
        VStack(spacing: 3) {
            Canvas { context, size in
                for frac in [0.25, 0.5, 0.75] {
                    let x = size.width * frac
                    var guide = Path()
                    guide.move(to: CGPoint(x: x, y: 0))
                    guide.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(
                        guide,
                        with: .color(Color.white.opacity(0.18)),
                        style: StrokeStyle(lineWidth: 0.6, dash: [2, 2])
                    )
                }

                guard data.luma.count > 1 else { return }
                var fillPath = Path()
                var strokePath = Path()
                let stepX = size.width / CGFloat(data.luma.count - 1)

                fillPath.move(to: CGPoint(x: 0, y: size.height))
                for i in 0..<data.luma.count {
                    let x = CGFloat(i) * stepX
                    let y = size.height - CGFloat(data.luma[i]) * (size.height - 2)
                    fillPath.addLine(to: CGPoint(x: x, y: y))
                    if i == 0 {
                        strokePath.move(to: CGPoint(x: x, y: y))
                    } else {
                        strokePath.addLine(to: CGPoint(x: x, y: y))
                    }
                }
                fillPath.addLine(to: CGPoint(x: size.width, y: size.height))
                fillPath.closeSubpath()

                context.fill(
                    fillPath,
                    with: .linearGradient(
                        Gradient(colors: [Color.white.opacity(0.75), Color.white.opacity(0.18)]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )
                context.stroke(strokePath, with: .color(Color.white.opacity(0.95)), lineWidth: 1.1)

                if hasShadowClip {
                    let leftBar = CGRect(x: 0, y: 0, width: 2.5, height: size.height)
                    context.fill(Path(leftBar), with: .color(.cyan))
                }
                if hasHighlightClip {
                    let rightBar = CGRect(x: size.width - 2.5, y: 0, width: 2.5, height: size.height)
                    context.fill(Path(rightBar), with: .color(.orange))
                }
            }
            .frame(height: 28)

            HStack(spacing: 4) {
                Circle()
                    .fill(hasHighlightClip ? Color.orange : (hasShadowClip ? Color.cyan : Color.white.opacity(0.85)))
                    .frame(width: 5, height: 5)
                Text(data.exposureStatus)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(hasHighlightClip ? .orange : .white.opacity(0.9))
                Spacer(minLength: 2)
                Text("\(data.meanBrightnessPercent)%")
                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(width: 112, height: 52)
        .adaptiveCameraGlass(
            style: uiStyle,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
            interactive: false
        )
    }
}

// MARK: - Цветная волна по краям экрана при нажатии спуска

struct ScreenEdgeColorWaveView: View {
    let triggerID: UUID

    @State private var opacity: Double = 0
    @State private var rotation: Double = 0
    @State private var lineWidth: CGFloat = 6

    private let rainbowColors: [Color] = [
        .cyan, .blue, .indigo, .purple, .pink, .orange, .yellow, .mint, .cyan
    ]

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 48, style: .continuous)
                .stroke(
                    AngularGradient(
                        colors: rainbowColors,
                        center: .center,
                        angle: .degrees(rotation)
                    ),
                    lineWidth: lineWidth * 2.2
                )
                .blur(radius: 16)
                .opacity(opacity * 0.9)

            RoundedRectangle(cornerRadius: 48, style: .continuous)
                .stroke(
                    AngularGradient(
                        colors: rainbowColors,
                        center: .center,
                        angle: .degrees(rotation)
                    ),
                    lineWidth: lineWidth
                )
                .blur(radius: 3)
                .opacity(opacity)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onChange(of: triggerID) { _, _ in
            runWaveAnimation()
        }
    }

    private func runWaveAnimation() {
        rotation = 0
        lineWidth = 4
        withAnimation(.easeOut(duration: 0.16)) {
            opacity = 1.0
            lineWidth = 10
        }
        withAnimation(.easeInOut(duration: 0.85)) {
            rotation = 260
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            withAnimation(.easeOut(duration: 0.55)) {
                opacity = 0.0
                lineWidth = 3
            }
        }
    }
}

// MARK: - Эффект съемки: весь снимок превращается в пузырь жидкого стекла и уходит в левый нижний угол

struct LiquidBubbleCaptureEffectView: View {
    let triggerID: UUID
    let capturedImage: UIImage?

    @State private var isAnimating = false
    @State private var morphToBubble: CGFloat = 0.0   // 0 = весь экран, 1 = пузырь в центре
    @State private var glideToCorner: CGFloat = 0.0   // 0 = центр, 1 = левый нижний угол (галерея)
    @State private var bubbleOpacity: Double = 0.0
    @State private var sheenRotation: Double = 0.0

    var body: some View {
        GeometryReader { geo in
            if isAnimating {
                let fullW = geo.size.width
                let fullH = geo.size.height
                let bubbleMidSize: CGFloat = 136
                let gallerySize: CGFloat = 46

                // Этап 1: весь экран стягивается в идеальный пузырь
                let stage1W = fullW + (bubbleMidSize - fullW) * morphToBubble
                let stage1H = fullH + (bubbleMidSize - fullH) * morphToBubble

                // Этап 2: пузырь плавно уменьшается и влетает в миниатюру галереи (левый нижний угол)
                let currentW = stage1W + (gallerySize - bubbleMidSize) * glideToCorner
                let currentH = stage1H + (gallerySize - bubbleMidSize) * glideToCorner

                let maxCorner = min(currentW, currentH) / 2.0
                let cornerRadius = maxCorner * min(morphToBubble * 1.15, 1.0)

                // Координаты: центр экрана -> левый нижний угол (миниатюра галереи)
                let centerX = fullW / 2.0
                let centerY = fullH / 2.0
                let targetX: CGFloat = 41.0
                let targetY = fullH - 56.0

                // Лёгкая дуга при перелёте пузыря
                let arcLift = sin(glideToCorner * .pi) * 28.0
                let curX = centerX + (targetX - centerX) * glideToCorner
                let curY = centerY + (targetY - centerY) * glideToCorner - arcLift

                // Эластичное растяжение пузыря в полёте
                let stretchX = 1.0 + sin(glideToCorner * .pi) * 0.08
                let stretchY = 1.0 - sin(glideToCorner * .pi) * 0.06

                ZStack {
                    // Внешнее мягкое свечение пузыря
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.cyan.opacity(0.22 * morphToBubble))
                        .frame(width: currentW + 14, height: currentH + 14)
                        .blur(radius: 16)

                    // Основной пузырь со снимком внутри
                    ZStack {
                        if let capturedImage {
                            Image(uiImage: capturedImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: currentW, height: currentH)
                                .scaleEffect(1.0 + 0.12 * morphToBubble)
                        } else {
                            LinearGradient(
                                colors: [Color.white.opacity(0.45), Color.cyan.opacity(0.35), Color.indigo.opacity(0.35)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        }

                        // Стеклянный объём пузыря (выпуклая линза)
                        RadialGradient(
                            colors: [
                                Color.clear,
                                Color.white.opacity(0.14 * morphToBubble),
                                Color.cyan.opacity(0.26 * morphToBubble),
                                Color.white.opacity(0.45 * morphToBubble)
                            ],
                            center: .center,
                            startRadius: min(currentW, currentH) * 0.18,
                            endRadius: min(currentW, currentH) * 0.54
                        )

                        // Верхний левый блик мыльного/стеклянного пузыря
                        Ellipse()
                            .fill(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.82), Color.white.opacity(0.05)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: currentW * 0.42, height: currentH * 0.22)
                            .rotationEffect(.degrees(-32))
                            .offset(x: -currentW * 0.17, y: -currentH * 0.24)
                            .opacity(morphToBubble)

                        // Нижний правый отражённый блик
                        Ellipse()
                            .fill(Color.cyan.opacity(0.42))
                            .frame(width: currentW * 0.22, height: currentH * 0.11)
                            .rotationEffect(.degrees(-30))
                            .offset(x: currentW * 0.20, y: currentH * 0.26)
                            .blur(radius: 2)
                            .opacity(morphToBubble)

                        // Радужный контур жидкого стекла
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .stroke(
                                AngularGradient(
                                    colors: [.white, .cyan, .purple, .pink, .mint, .white],
                                    center: .center,
                                    angle: .degrees(sheenRotation)
                                ),
                                lineWidth: 2.6 * morphToBubble + 1.0
                            )
                    }
                    .frame(width: max(currentW, 20), height: max(currentH, 20))
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .scaleEffect(x: stretchX, y: stretchY)
                    .shadow(color: Color.white.opacity(0.32 * morphToBubble), radius: 12)
                }
                .position(x: curX, y: curY)
                .opacity(bubbleOpacity)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onChange(of: triggerID) { _, _ in
            runBubbleAnimation()
        }
    }

    private func runBubbleAnimation() {
        morphToBubble = 0.0
        glideToCorner = 0.0
        sheenRotation = 0.0
        bubbleOpacity = 1.0
        isAnimating = true

        // Этап 1: весь кадр быстро стягивается в пузырь жидкого стекла
        withAnimation(.spring(duration: 0.34, bounce: 0.22)) {
            morphToBubble = 1.0
        }
        withAnimation(.linear(duration: 0.85)) {
            sheenRotation = 220
        }

        // Этап 2: пузырь уплывает в левый нижний угол (в галерею)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            withAnimation(.timingCurve(0.28, 0.88, 0.32, 1.0, duration: 0.48)) {
                glideToCorner = 1.0
            }
        }

        // Мягкое растворение при слиянии с иконкой галереи
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.62) {
            withAnimation(.easeOut(duration: 0.16)) {
                bubbleOpacity = 0.0
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.80) {
            isAnimating = false
            morphToBubble = 0.0
            glideToCorner = 0.0
        }
    }
}

// MARK: - Анимация капли жидкого стекла в точке фокусировки на экране

struct LiquidFocusPointView: View {
    let state: FocusIndicatorState
    let uiStyle: CameraUIStyle

    @State private var scale: CGFloat = 1.55
    @State private var ringOpacity: Double = 0.0
    @State private var rippleScale: CGFloat = 0.6
    @State private var rippleOpacity: Double = 0.8

    var body: some View {
        ZStack {
            Circle()
                .stroke(
                    (state.isLocked ? Color.yellow : Color.white).opacity(0.65),
                    lineWidth: 2
                )
                .frame(width: 78, height: 78)
                .scaleEffect(rippleScale)
                .opacity(rippleOpacity)

            ZStack {
                Circle()
                    .fill(Color.clear)
                    .frame(width: 68, height: 68)
                    .adaptiveCameraGlass(
                        style: uiStyle,
                        in: Circle(),
                        interactive: false,
                        tint: state.isLocked ? .yellow.opacity(0.32) : .white.opacity(0.14)
                    )

                Circle()
                    .stroke(
                        state.isLocked ? Color.yellow : Color.white.opacity(0.9),
                        lineWidth: state.isLocked ? 2.2 : 1.4
                    )
                    .frame(width: 68, height: 68)

                if state.isLocked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.yellow)
                } else {
                    Circle()
                        .fill(Color.white.opacity(0.95))
                        .frame(width: 6, height: 6)
                }
            }
            .scaleEffect(scale)
            .opacity(ringOpacity)
        }
        .position(state.point)
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.spring(duration: 0.42, bounce: 0.38)) {
                scale = 1.0
                ringOpacity = 1.0
            }
            withAnimation(.easeOut(duration: 0.55)) {
                rippleScale = 1.55
                rippleOpacity = 0.0
            }
        }
    }
}

// MARK: - Минималистичный ползунок фокуса без надписей

struct MinimalFocusSlider: View {
    @Binding var value: Float
    let isManualActive: Bool
    let uiStyle: CameraUIStyle
    var stackPointA: Float? = nil
    var stackPointB: Float? = nil
    let onDragChanged: (Float) -> Void
    let onDoubleTapResetAuto: () -> Void

    var body: some View {
        GeometryReader { geo in
            let horizontalInset: CGFloat = 18
            let trackWidth = max(geo.size.width - horizontalInset * 2, 1)
            let clamped = CGFloat(min(max(value, 0), 1))
            let thumbX = horizontalInset + clamped * trackWidth

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.24))
                    .frame(height: 5)
                    .padding(.horizontal, horizontalInset)

                Capsule()
                    .fill(isManualActive ? Color.yellow : Color.white.opacity(0.55))
                    .frame(width: max(clamped * trackWidth, 4), height: 5)
                    .padding(.leading, horizontalInset)

                // Диапазон A -> B для Focus Stacking
                if let a = stackPointA, let b = stackPointB {
                    let lo = CGFloat(min(a, b))
                    let hi = CGFloat(max(a, b))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [.yellow, .cyan],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max((hi - lo) * trackWidth, 4), height: 7)
                        .offset(x: horizontalInset + lo * trackWidth)
                }

                if let a = stackPointA {
                    Capsule()
                        .fill(Color.yellow)
                        .frame(width: 4, height: 16)
                        .position(x: horizontalInset + CGFloat(a) * trackWidth, y: geo.size.height / 2)
                }

                if let b = stackPointB {
                    Capsule()
                        .fill(Color.cyan)
                        .frame(width: 4, height: 16)
                        .position(x: horizontalInset + CGFloat(b) * trackWidth, y: geo.size.height / 2)
                }

                Circle()
                    .fill(isManualActive ? Color.yellow : Color.white.opacity(0.9))
                    .frame(width: 24, height: 24)
                    .shadow(color: (isManualActive ? Color.yellow : Color.white).opacity(0.45), radius: 6)
                    .position(x: thumbX, y: geo.size.height / 2)
            }
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let progress = (gesture.location.x - horizontalInset) / trackWidth
                        let next = Float(min(max(progress, 0), 1))
                        value = next
                        onDragChanged(next)
                    }
            )
            .onTapGesture(count: 2) {
                onDoubleTapResetAuto()
            }
        }
        .frame(height: 44)
        .adaptiveCameraGlass(
            style: uiStyle,
            in: Capsule(),
            interactive: true,
            tint: isManualActive ? .yellow.opacity(0.18) : nil
        )
    }
}

// MARK: - Двойной ползунок диапазона фокуса A <-> B для Focus Stacking

struct FocusRangeSlider: View {
    @Binding var pointA: Float
    @Binding var pointB: Float
    let uiStyle: CameraUIStyle
    let onDragA: (Float) -> Void
    let onDragB: (Float) -> Void
    let onDoubleTapReset: () -> Void

    @State private var activeThumb: ActiveThumb? = nil

    private enum ActiveThumb {
        case a, b
    }

    var body: some View {
        GeometryReader { geo in
            let inset: CGFloat = 22
            let trackWidth = max(geo.size.width - inset * 2, 1)
            let aNorm = CGFloat(min(max(pointA, 0), 1))
            let bNorm = CGFloat(min(max(pointB, 0), 1))
            let aX = inset + aNorm * trackWidth
            let bX = inset + bNorm * trackWidth
            let loX = min(aX, bX)
            let hiX = max(aX, bX)

            ZStack(alignment: .leading) {
                // Базовая дорожка
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: 6)
                    .padding(.horizontal, inset)

                // Подсвеченный диапазон между A и B
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [.yellow, .cyan],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(hiX - loX, 6), height: 6)
                    .offset(x: loX)

                // Бегунок A (жёлтый)
                ZStack {
                    Circle()
                        .fill(Color.yellow)
                        .frame(width: activeThumb == .a ? 32 : 28, height: activeThumb == .a ? 32 : 28)
                        .shadow(color: .yellow.opacity(0.55), radius: 6)
                    Text("A")
                        .font(.caption.weight(.black))
                        .foregroundStyle(.black)
                }
                .position(x: aX, y: geo.size.height / 2)

                // Бегунок B (голубой)
                ZStack {
                    Circle()
                        .fill(Color.cyan)
                        .frame(width: activeThumb == .b ? 32 : 28, height: activeThumb == .b ? 32 : 28)
                        .shadow(color: .cyan.opacity(0.55), radius: 6)
                    Text("B")
                        .font(.caption.weight(.black))
                        .foregroundStyle(.black)
                }
                .position(x: bX, y: geo.size.height / 2)
            }
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let progress = Float(min(max((gesture.location.x - inset) / trackWidth, 0), 1))
                        if activeThumb == nil {
                            let distA = abs(gesture.location.x - aX)
                            let distB = abs(gesture.location.x - bX)
                            activeThumb = (distA <= distB) ? .a : .b
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        }
                        switch activeThumb {
                        case .a:
                            let clampedA = min(progress, max(pointB - 0.03, 0.0))
                            pointA = clampedA
                            onDragA(clampedA)
                        case .b:
                            let clampedB = max(progress, min(pointA + 0.03, 1.0))
                            pointB = clampedB
                            onDragB(clampedB)
                        case .none:
                            break
                        }
                    }
                    .onEnded { _ in
                        activeThumb = nil
                    }
            )
            .onTapGesture(count: 2) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                onDoubleTapReset()
            }
        }
        .frame(height: 48)
        .adaptiveCameraGlass(
            style: uiStyle,
            in: Capsule(),
            interactive: true,
            tint: .cyan.opacity(0.14)
        )
    }
}

// MARK: - Главный экран камеры

struct MacroCameraView: View {
    @State private var camera = MacroCameraManager()
    @AppStorage("macro.ui.style") private var uiStyleRaw: String = CameraUIStyle.liquidGlass.rawValue
    @AppStorage("macro.show.histogram") private var showHistogram: Bool = true
    @AppStorage("macro.forced.stabilization") private var forcedStabilization: Bool = true
    @AppStorage("macro.capture.effect") private var captureEffectRaw: String = CaptureEffectStyle.edgeWave.rawValue
    @AppStorage("macro.focus.peaking") private var focusPeakingEnabled: Bool = false
    @AppStorage("macro.focus.peaking.color") private var peakingColorRaw: String = FocusPeakingColor.cyan.rawValue

    @State private var showSettings = false
    @State private var showPhotoViewer = false
    @State private var showShutterFlash = false
    @State private var isShutterGlowing = false
    @State private var edgeWaveTrigger = UUID()
    @State private var dropEffectTrigger = UUID()
    @State private var isCleanMode = false
    @State private var autoHiddenForWideAspect = false

    @State private var isLensMenuExpanded = false
    @State private var isFormatMenuExpanded = false
    @State private var isAspectMenuExpanded = false
    @State private var focusIndicator: FocusIndicatorState?
    @State private var focusFadeTask: DispatchWorkItem?

    // Состояние адаптивного таймера стабилизации (2–5 сек при легкой, 5–10 сек при сильной тряске)
    @State private var countdownSeconds: Int?
    @State private var countdownTimer: Timer?

    private var uiStyle: CameraUIStyle {
        CameraUIStyle(rawValue: uiStyleRaw) ?? .liquidGlass
    }

    private var captureEffect: CaptureEffectStyle {
        CaptureEffectStyle(rawValue: captureEffectRaw) ?? .edgeWave
    }

    private var peakingColor: FocusPeakingColor {
        FocusPeakingColor(rawValue: peakingColorRaw) ?? .cyan
    }

    /// Цвет верхнего и нижнего градиентов: белый в покое, плавно переходит в красный пропорционально тряске
    private var stabilityGradientTint: Color {
        let shake = camera.isStabilizationEnabled ? camera.shakeIntensity : 0.0
        return Color(
            red: 1.0,
            green: max(0.12, 1.0 - shake * 0.88),
            blue: max(0.12, 1.0 - shake * 0.88)
        )
    }

    private var topGradientOpacity: Double {
        let shake = camera.isStabilizationEnabled ? camera.shakeIntensity : 0.0
        return 0.22 + shake * 0.26
    }

    private var bottomGradientOpacity: Double {
        let shake = camera.isStabilizationEnabled ? camera.shakeIntensity : 0.0
        return 0.24 + shake * 0.28
    }

    var body: some View {
        ZStack {
            CameraPreviewView(
                session: camera.session,
                onTap: { devicePoint, viewPoint in
                    handleScreenTap(devicePoint: devicePoint, viewPoint: viewPoint)
                },
                onLongPress: { devicePoint, viewPoint in
                    handleScreenLongPress(devicePoint: devicePoint, viewPoint: viewPoint)
                }
            )
            .ignoresSafeArea()

            // Подсветка резкости (Focus Peaking) — строго в границах экрана, чтобы не растягивать ZStack
            if focusPeakingEnabled, let peakingCG = camera.peakingImage {
                GeometryReader { geo in
                    Image(decorative: peakingCG, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }

            AspectRatioMaskOverlay(aspectRatio: camera.aspectRatio)

            // Адаптивный градиент сверху и снизу: белый (стабильно) -> красный (тряска)
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [
                        stabilityGradientTint.opacity(topGradientOpacity),
                        stabilityGradientTint.opacity(topGradientOpacity * 0.35),
                        Color.clear
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 165)

                Spacer()

                LinearGradient(
                    colors: [
                        Color.clear,
                        stabilityGradientTint.opacity(bottomGradientOpacity * 0.38),
                        stabilityGradientTint.opacity(bottomGradientOpacity)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 230)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .animation(.easeOut(duration: 0.14), value: camera.shakeIntensity)
            .animation(.easeOut(duration: 0.2), value: camera.isStabilizationEnabled)

            Group {
                if let indicator = focusIndicator {
                    LiquidFocusPointView(state: indicator, uiStyle: uiStyle)
                        .id(indicator.id)
                        .ignoresSafeArea()
                }

            // Крупный стеклянный счетчик таймера по центру экрана при отсчете
            if let seconds = countdownSeconds {
                Text("\(seconds)")
                    .font(.system(size: 64, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(width: 112, height: 112)
                    .adaptiveCameraGlass(
                        style: uiStyle,
                        in: Circle(),
                        interactive: false,
                        tint: stabilityGradientTint.opacity(0.28)
                    )
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
                    .allowsHitTesting(false)
            }

            // Стеклянный прогресс сборки Focus Stacking по центру экрана
            if camera.stackStage.isActive {
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.22), lineWidth: 5)
                            .frame(width: 66, height: 66)
                        Circle()
                            .trim(from: 0, to: camera.stackStage.progress)
                            .stroke(
                                LinearGradient(colors: [.yellow, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing),
                                style: StrokeStyle(lineWidth: 5, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                            .frame(width: 66, height: 66)
                            .animation(.easeOut(duration: 0.25), value: camera.stackStage.progress)

                        Text("\(Int(round(camera.stackStage.progress * 100)))%")
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                    }

                    Text(camera.stackStage.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)

                    if case .capturing = camera.stackStage {
                        Button("Отмена") {
                            camera.cancelFocusStack()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Color.red.opacity(0.18), in: Capsule())
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .adaptiveCameraGlass(
                    style: uiStyle,
                    in: RoundedRectangle(cornerRadius: 26, style: .continuous),
                    interactive: false
                )
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            }

            if showShutterFlash {
                Color.black.opacity(0.32)
                    .ignoresSafeArea()
                    .transition(.opacity)
            }

                ScreenEdgeColorWaveView(triggerID: edgeWaveTrigger)
                LiquidBubbleCaptureEffectView(triggerID: dropEffectTrigger, capturedImage: camera.lastCapturedImage)
            }

            VStack(spacing: 12) {
                if !isCleanMode {
                    topBar
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if !isCleanMode, let message = camera.statusMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: false)
                }

                Spacer()

                bottomControls
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
        .onAppear {
            camera.histogramEnabled = showHistogram
            camera.focusPeakingEnabled = focusPeakingEnabled
            camera.focusPeakingColor = peakingColor
            camera.setStabilizationEnabled(forcedStabilization)
            camera.checkPermissionsAndStart()
        }
        .onChange(of: showHistogram) { _, newValue in
            camera.histogramEnabled = newValue
        }
        .onChange(of: focusPeakingEnabled) { _, newValue in
            camera.focusPeakingEnabled = newValue
            if !newValue { camera.peakingImage = nil }
        }
        .onChange(of: peakingColorRaw) { _, _ in
            camera.focusPeakingColor = peakingColor
        }
        .onChange(of: forcedStabilization) { _, newValue in
            if !newValue {
                cancelCountdown()
            }
            withAnimation(.easeOut(duration: 0.25)) {
                camera.setStabilizationEnabled(newValue)
            }
        }
        .onChange(of: camera.lastCaptureEventID) { _, newID in
            guard newID != nil else { return }
            if captureEffect == .liquidDrop {
                dropEffectTrigger = UUID()
            }
            if autoHiddenForWideAspect {
                let delay: Double = (captureEffect == .liquidDrop) ? 0.68 : 0.25
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    withAnimation(.spring(duration: 0.38, bounce: 0.18)) {
                        isCleanMode = false
                        autoHiddenForWideAspect = false
                    }
                }
            }
        }
        .onDisappear {
            cancelCountdown()
            camera.stopSession()
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheetView(
                selectedStyleRaw: $uiStyleRaw,
                showHistogram: $showHistogram,
                forcedStabilization: $forcedStabilization,
                captureEffectRaw: $captureEffectRaw,
                focusPeakingEnabled: $focusPeakingEnabled,
                peakingColorRaw: $peakingColorRaw,
                camera: camera
            )
            .presentationDetents([.medium, .large])
        }
        .fullScreenCover(isPresented: $showPhotoViewer) {
            PhotoViewerSheet(camera: camera, uiStyle: uiStyle)
        }
    }

    // MARK: - Верхняя панель (гистограмма в левом верхнем углу, фонарик и настройки в правом верхнем)

    private var topBar: some View {
        AdaptiveGlassContainer(style: uiStyle, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                if showHistogram {
                    LiveHistogramView(data: camera.histogram, uiStyle: uiStyle)
                        .transition(.scale(scale: 0.9, anchor: .topLeading).combined(with: .opacity))
                }

                Spacer()

                HStack(spacing: 10) {
                    // Кнопка режима Focus Stacking (стекинг фокуса A -> B)
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.spring(duration: 0.35, bounce: 0.22)) {
                            camera.isFocusStackMode.toggle()
                            if camera.isFocusStackMode {
                                if !focusPeakingEnabled {
                                    focusPeakingEnabled = true
                                }
                                camera.setManualLensPosition(camera.stackPointA)
                            } else {
                                camera.resetToContinuousAutoFocus()
                            }
                        }
                    } label: {
                        Image(systemName: "square.3.layers.3d")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(camera.isFocusStackMode ? .cyan : .white)
                            .frame(width: 42, height: 42)
                    }
                    .adaptiveCameraGlass(
                        style: uiStyle,
                        in: Circle(),
                        interactive: true,
                        tint: camera.isFocusStackMode ? .cyan.opacity(0.32) : nil
                    )

                    // Умная авто-вспышка (интенсивность зависит от яркости по гистограмме)
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        camera.toggleTorch()
                    } label: {
                        ZStack(alignment: .bottomTrailing) {
                            Image(systemName: camera.isAutoTorchEnabled ? (camera.isTorchOn ? "flashlight.on.fill" : "bolt.badge.automatic.fill") : "flashlight.off.fill")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(camera.isAutoTorchEnabled ? .yellow : .white)
                                .frame(width: 42, height: 42)

                            if camera.isAutoTorchEnabled {
                                Text(camera.currentTorchLevel >= 0.10 ? "\(Int(round(camera.currentTorchLevel * 100)))%" : "A")
                                    .font(.system(size: 7.5, weight: .heavy).monospacedDigit())
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 3.5)
                                    .padding(.vertical, 0.5)
                                    .background(Color.yellow, in: Capsule())
                                    .offset(x: 2, y: 1)
                            }
                        }
                    }
                    .adaptiveCameraGlass(
                        style: uiStyle,
                        in: Circle(),
                        interactive: true,
                        tint: camera.isAutoTorchEnabled ? .yellow.opacity(camera.isTorchOn ? 0.38 : 0.2) : nil
                    )

                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 42, height: 42)
                    }
                    .adaptiveCameraGlass(style: uiStyle, in: Circle(), interactive: true)
                }
            }
        }
    }

    // MARK: - Нижняя панель

    private var bottomControls: some View {
        VStack(spacing: 12) {
            if !isCleanMode && camera.isFocusStackMode {
                focusStackControlBar
                    .transition(.scale(scale: 0.9, anchor: .bottom).combined(with: .opacity))
            }

            if !isCleanMode {
                HStack(spacing: 12) {
                    if camera.isFocusStackMode {
                        FocusRangeSlider(
                            pointA: Binding(
                                get: { camera.stackPointA },
                                set: { camera.stackPointA = $0 }
                            ),
                            pointB: Binding(
                                get: { camera.stackPointB },
                                set: { camera.stackPointB = $0 }
                            ),
                            uiStyle: uiStyle,
                            onDragA: { pos in
                                collapseBottomMenus()
                                focusIndicator = nil
                                camera.updateStackPointA(pos)
                            },
                            onDragB: { pos in
                                collapseBottomMenus()
                                focusIndicator = nil
                                camera.updateStackPointB(pos)
                            },
                            onDoubleTapReset: {
                                withAnimation(.spring(duration: 0.3)) {
                                    camera.resetStackRange()
                                }
                            }
                        )
                    } else {
                        MinimalFocusSlider(
                            value: Binding(
                                get: { camera.lensPosition },
                                set: { camera.lensPosition = $0 }
                            ),
                            isManualActive: camera.focusMode == .manual,
                            uiStyle: uiStyle,
                            onDragChanged: { pos in
                                collapseBottomMenus()
                                focusIndicator = nil
                                camera.setManualLensPosition(pos)
                            },
                            onDoubleTapResetAuto: {
                                withAnimation(.spring(duration: 0.3)) {
                                    camera.resetToContinuousAutoFocus()
                                }
                            }
                        )
                    }

                    aspectRatioDropletPicker
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            ZStack {
                HStack(spacing: 8) {
                    if !isCleanMode {
                        Button {
                            if !camera.capturedPhotos.isEmpty {
                                showPhotoViewer = true
                            }
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                Group {
                                    if let img = camera.lastCapturedImage {
                                        Image(uiImage: img)
                                            .resizable()
                                            .scaledToFill()
                                    } else {
                                        Image(systemName: "photo")
                                            .foregroundStyle(.white.opacity(0.75))
                                    }
                                }
                                .frame(width: 50, height: 50)
                                .clipShape(Circle())

                                if camera.capturedPhotos.count > 1 {
                                    Text("\(camera.capturedPhotos.count)")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.yellow, in: Capsule())
                                        .offset(x: 4, y: -4)
                                }
                            }
                        }
                        .adaptiveCameraGlass(style: uiStyle, in: Circle(), interactive: true)
                        .disabled(camera.capturedPhotos.isEmpty)
                        .transition(.scale(scale: 0.7).combined(with: .opacity))
                    } else {
                        Color.clear.frame(width: 50, height: 50)
                    }

                    // Кнопка скрытия/возврата всех элементов кроме спуска (левее кнопки затвора)
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        collapseBottomMenus()
                        withAnimation(.spring(duration: 0.35, bounce: 0.18)) {
                            isCleanMode.toggle()
                            if !isCleanMode {
                                autoHiddenForWideAspect = false
                            }
                        }
                    } label: {
                        Image(systemName: isCleanMode ? "eye.fill" : "eye.slash")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(isCleanMode ? .yellow : .white.opacity(0.95))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .adaptiveCameraGlass(
                        style: uiStyle,
                        in: Circle(),
                        interactive: true,
                        tint: isCleanMode ? .yellow.opacity(0.22) : nil
                    )

                    Spacer()
                }
                .zIndex(20)

                // Овальная кнопка спуска (при активном таймере показывает отсчет и повторным нажатием отменяет его)
                Button {
                    handleShutterTap()
                } label: {
                    ZStack {
                        Capsule()
                            .stroke(
                                AngularGradient(
                                    colors: [.cyan, .blue, .purple, .pink, .orange, .yellow, .cyan],
                                    center: .center
                                ),
                                lineWidth: isShutterGlowing ? 8 : 0
                            )
                            .frame(width: 96, height: 62)
                            .blur(radius: 10)
                            .opacity(isShutterGlowing ? 0.95 : 0.0)

                        Capsule()
                            .stroke(
                                isShutterGlowing
                                ? AnyShapeStyle(
                                    AngularGradient(
                                        colors: [.cyan, .blue, .purple, .pink, .orange, .yellow, .cyan],
                                        center: .center
                                    )
                                )
                                : AnyShapeStyle(countdownSeconds != nil ? Color.red.opacity(0.95) : Color.white.opacity(0.92)),
                                lineWidth: 3
                            )
                            .frame(width: 94, height: 60)

                        Capsule()
                            .fill(countdownSeconds != nil ? Color.red.opacity(0.88) : Color.white)
                            .frame(width: 78, height: 46)
                            .scaleEffect(camera.isCapturing ? 0.9 : 1.0)

                        if let sec = countdownSeconds {
                            Text("\(sec)с")
                                .font(.headline.weight(.bold).monospacedDigit())
                                .foregroundStyle(.white)
                        } else if camera.isFocusStackMode {
                            Image(systemName: "square.3.layers.3d")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(camera.canStartFocusStack ? .black : .gray)
                        }
                    }
                }
                .buttonStyle(.plain)
                .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: true)
                .disabled(camera.isCapturing || camera.isSwitchingLens)

                if !isCleanMode {
                    HStack(spacing: 10) {
                        Spacer()
                        formatDropletPicker
                        lensDropletPicker
                    }
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
                }
            }
            .frame(height: 64)
        }
    }

    // MARK: - Компактная панель Focus Stacking (число кадров и Focus Peaking)

    private var focusStackControlBar: some View {
        AdaptiveGlassContainer(style: uiStyle, spacing: 8) {
            HStack(spacing: 8) {
                Text("Тяните A и B на ползунке")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: false)

                Spacer(minLength: 4)

                // Число кадров в стеке (5 / 8 / 12 / 15)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    camera.cycleStackFrameCount()
                } label: {
                    Text("\(camera.stackFrameCount) кадр.")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .lineLimit(1)
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 11)
                        .frame(height: 34)
                }
                .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: true, tint: .cyan.opacity(0.18))

                // Быстрый переключатель Focus Peaking
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    focusPeakingEnabled.toggle()
                } label: {
                    Image(systemName: "scope")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(focusPeakingEnabled ? peakingColor.swiftUIColor : .white.opacity(0.75))
                        .frame(width: 34, height: 34)
                }
                .adaptiveCameraGlass(
                    style: uiStyle,
                    in: Circle(),
                    interactive: true,
                    tint: focusPeakingEnabled ? peakingColor.swiftUIColor.opacity(0.25) : nil
                )
            }
        }
    }

    // MARK: - Кнопка соотношения сторон

    private var aspectRatioDropletPicker: some View {
        Color.clear
            .frame(width: 52, height: 44)
            .overlay(alignment: .bottom) {
                AdaptiveGlassContainer(style: uiStyle, spacing: 26) {
                    VStack(spacing: 8) {
                        if isAspectMenuExpanded {
                            VStack(spacing: 6) {
                                ForEach(AspectRatioOption.allCases) { ratio in
                                    let isSelected = camera.aspectRatio == ratio
                                    Button {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        withAnimation(.spring(duration: 0.38, bounce: 0.22)) {
                                            camera.aspectRatio = ratio
                                            isAspectMenuExpanded = false
                                            if ratio == .ratio16x9 {
                                                isCleanMode = true
                                                autoHiddenForWideAspect = true
                                            } else {
                                                autoHiddenForWideAspect = false
                                            }
                                        }
                                    } label: {
                                        Text(ratio.rawValue)
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(isSelected ? .black : .white)
                                            .frame(width: 46, height: 30)
                                            .background(
                                                isSelected ? Color.yellow : Color.clear,
                                                in: Capsule()
                                            )
                                    }
                                }
                            }
                            .padding(5)
                            .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: true)
                            .adaptiveDropletTransition(style: uiStyle)
                        }

                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(duration: 0.42, bounce: 0.26)) {
                                isLensMenuExpanded = false
                                isFormatMenuExpanded = false
                                isAspectMenuExpanded.toggle()
                            }
                        } label: {
                            Text(camera.aspectRatio.rawValue)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(camera.aspectRatio == .ratio4x3 ? .white : .yellow)
                                .frame(width: 52, height: 44)
                        }
                        .adaptiveCameraGlass(
                            style: uiStyle,
                            in: Capsule(),
                            interactive: true,
                            tint: isAspectMenuExpanded ? .yellow.opacity(0.28) : nil
                        )
                    }
                }
            }
    }

    // MARK: - Кнопка выбора формата (HEIC/RAW) и мегапикселей (12/48)

    private var formatDropletPicker: some View {
        Color.clear
            .frame(width: 48, height: 48)
            .overlay(alignment: .bottom) {
                AdaptiveGlassContainer(style: uiStyle, spacing: 28) {
                    VStack(spacing: 10) {
                        if isFormatMenuExpanded {
                            VStack(spacing: 6) {
                                ForEach(PhotoResolutionOption.allCases) { res in
                                    let isSelected = camera.effectiveResolution == res
                                    let isAvailable = (res == .mp12) || camera.supports48MP
                                    Button {
                                        guard isAvailable else { return }
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        withAnimation(.spring(duration: 0.35)) {
                                            camera.photoResolution = res
                                        }
                                    } label: {
                                        Text("\(res.rawValue)")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(
                                                !isAvailable ? .white.opacity(0.35)
                                                : (isSelected ? .black : .white)
                                            )
                                            .frame(width: 40, height: 30)
                                            .background(
                                                isSelected ? Color.yellow : Color.clear,
                                                in: Capsule()
                                            )
                                    }
                                    .disabled(!isAvailable)
                                }
                            }
                            .padding(5)
                            .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: true)
                            .adaptiveDropletTransition(style: uiStyle)

                            VStack(spacing: 6) {
                                ForEach(PhotoCaptureFormat.allCases) { fmt in
                                    let isSelected = camera.effectiveFormat == fmt
                                    let isAvailable = (fmt == .heic) || camera.supportsRAW
                                    Button {
                                        guard isAvailable else { return }
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        withAnimation(.spring(duration: 0.35)) {
                                            camera.photoFormat = fmt
                                        }
                                    } label: {
                                        Text(fmt.rawValue)
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(
                                                !isAvailable ? .white.opacity(0.35)
                                                : (isSelected ? .black : .white)
                                            )
                                            .frame(width: 42, height: 30)
                                            .background(
                                                isSelected ? Color.yellow : Color.clear,
                                                in: Capsule()
                                            )
                                    }
                                    .disabled(!isAvailable)
                                }
                            }
                            .padding(5)
                            .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: true)
                            .adaptiveDropletTransition(style: uiStyle)
                        }

                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(duration: 0.44, bounce: 0.26)) {
                                isLensMenuExpanded = false
                                isAspectMenuExpanded = false
                                isFormatMenuExpanded.toggle()
                            }
                        } label: {
                            VStack(spacing: 0) {
                                Text(camera.effectiveFormat.rawValue)
                                    .font(.system(size: 9, weight: .bold))
                                Text(camera.effectiveResolution.compactBadge)
                                    .font(.system(size: 13, weight: .heavy))
                            }
                            .foregroundStyle(
                                (camera.effectiveFormat == .raw || camera.effectiveResolution == .mp48)
                                ? .yellow : .white
                            )
                            .frame(width: 48, height: 48)
                        }
                        .adaptiveCameraGlass(
                            style: uiStyle,
                            in: Circle(),
                            interactive: true,
                            tint: isFormatMenuExpanded ? .yellow.opacity(0.28) : nil
                        )
                    }
                }
            }
    }

    // MARK: - Кнопка объектива (x0.5 / x1 / x4-x5)

    private var lensDropletPicker: some View {
        Color.clear
            .frame(width: 52, height: 52)
            .overlay(alignment: .bottom) {
                AdaptiveGlassContainer(style: uiStyle, spacing: 30) {
                    VStack(spacing: 10) {
                        if isLensMenuExpanded {
                            VStack(spacing: 10) {
                                ForEach(camera.availableLenses.reversed()) { lens in
                                    let isSelected = camera.activeLens == lens
                                    Button {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        cancelCountdown()
                                        withAnimation(.spring(duration: 0.42, bounce: 0.22)) {
                                            isLensMenuExpanded = false
                                        }
                                        camera.switchLens(to: lens)
                                    } label: {
                                        Text(lens.shortLabel(teleZoom: camera.telephotoZoomMultiplier))
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(isSelected ? .black : (lens == .ultraWide ? .yellow : .white))
                                            .frame(width: 48, height: 48)
                                            .background(isSelected ? Color.yellow : Color.clear, in: Circle())
                                    }
                                    .adaptiveCameraGlass(
                                        style: uiStyle,
                                        in: Circle(),
                                        interactive: true,
                                        tint: isSelected ? .yellow.opacity(0.3) : nil
                                    )
                                }
                            }
                            .adaptiveDropletTransition(style: uiStyle)
                        }

                        Button {
                            guard camera.availableLenses.count > 1 else { return }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(duration: 0.45, bounce: 0.28)) {
                                isFormatMenuExpanded = false
                                isAspectMenuExpanded = false
                                isLensMenuExpanded.toggle()
                            }
                        } label: {
                            Text(camera.activeLens.shortLabel(teleZoom: camera.telephotoZoomMultiplier))
                                .font(.caption.weight(.heavy))
                                .foregroundStyle(camera.activeLens == .ultraWide ? .yellow : .white)
                                .frame(width: 52, height: 52)
                        }
                        .adaptiveCameraGlass(
                            style: uiStyle,
                            in: Circle(),
                            interactive: true,
                            tint: camera.activeLens == .ultraWide ? .yellow.opacity(0.24) : nil
                        )
                        .disabled(camera.isSwitchingLens || camera.availableLenses.isEmpty)
                    }
                }
            }
    }

    // MARK: - Обработка жестов и логика спуска с адаптивным таймером

    private func collapseBottomMenus() {
        if isLensMenuExpanded || isFormatMenuExpanded || isAspectMenuExpanded {
            withAnimation(.spring(duration: 0.35, bounce: 0.22)) {
                isLensMenuExpanded = false
                isFormatMenuExpanded = false
                isAspectMenuExpanded = false
            }
        }
    }

    private func handleScreenTap(devicePoint: CGPoint, viewPoint: CGPoint) {
        if isLensMenuExpanded || isFormatMenuExpanded || isAspectMenuExpanded {
            collapseBottomMenus()
            return
        }

        focusFadeTask?.cancel()
        camera.focusAt(devicePoint: devicePoint, lock: false)
        focusIndicator = FocusIndicatorState(point: viewPoint, isLocked: false)

        let task = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.35)) {
                if focusIndicator?.isLocked == false {
                    focusIndicator = nil
                }
            }
        }
        focusFadeTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.35, execute: task)
    }

    private func handleScreenLongPress(devicePoint: CGPoint, viewPoint: CGPoint) {
        collapseBottomMenus()
        focusFadeTask?.cancel()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        camera.focusAt(devicePoint: devicePoint, lock: true)
        focusIndicator = FocusIndicatorState(point: viewPoint, isLocked: true)
    }

    private func handleShutterTap() {
        collapseBottomMenus()

        // Если таймер уже идет — повторное нажатие отменяет его
        if countdownSeconds != nil {
            cancelCountdown()
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            return
        }

        let delay = camera.recommendedStabilizationDelaySeconds()
        if delay <= 0 {
            executeCaptureWithEffects()
        } else {
            startCountdown(seconds: delay)
        }
    }

    private func startCountdown(seconds: Int) {
        cancelCountdown()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.spring(duration: 0.3)) {
            countdownSeconds = seconds
        }

        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { timer in
            guard let current = countdownSeconds else {
                timer.invalidate()
                return
            }
            if current <= 1 {
                timer.invalidate()
                countdownTimer = nil
                withAnimation(.easeOut(duration: 0.15)) {
                    countdownSeconds = nil
                }
                executeCaptureWithEffects()
            } else {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.spring(duration: 0.25)) {
                    countdownSeconds = current - 1
                }
            }
        }
    }

    private func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        if countdownSeconds != nil {
            withAnimation(.easeOut(duration: 0.2)) {
                countdownSeconds = nil
            }
        }
    }

    private func executeCaptureWithEffects() {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        if captureEffect == .edgeWave {
            edgeWaveTrigger = UUID()
        }

        withAnimation(.easeOut(duration: 0.12)) {
            showShutterFlash = true
            isShutterGlowing = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            withAnimation(.easeIn(duration: 0.15)) {
                showShutterFlash = false
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            withAnimation(.easeOut(duration: 0.38)) {
                isShutterGlowing = false
            }
        }
        if camera.isFocusStackMode {
            camera.startFocusStackCapture()
        } else {
            camera.capturePhotoNow()
        }
    }
}

// MARK: - Просмотрщик снятых фото с зумом и удалением

struct PhotoViewerSheet: View {
    let camera: MacroCameraManager
    let uiStyle: CameraUIStyle

    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: UUID?
    @State private var isDeleting = false
    @State private var showPhotoInfo = false
    @State private var showBeforeOriginal = false

    private var currentPhoto: CapturedMacroPhoto? {
        if let selectedID, let found = camera.capturedPhotos.first(where: { $0.id == selectedID }) {
            return found
        }
        return camera.capturedPhotos.first
    }

    private var currentIndex: Int {
        guard let currentPhoto else { return 0 }
        return camera.capturedPhotos.firstIndex(where: { $0.id == currentPhoto.id }) ?? 0
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if camera.capturedPhotos.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.6))
                    Text("Нет снятых фото")
                        .foregroundStyle(.white.opacity(0.8))
                }
            } else {
                TabView(selection: Binding(
                    get: { selectedID ?? camera.capturedPhotos.first?.id },
                    set: { selectedID = $0 }
                )) {
                    ForEach(camera.capturedPhotos) { item in
                        let displayImage = (showBeforeOriginal && item.beforeImage != nil) ? item.beforeImage! : item.image
                        ZoomableMacroImageView(image: displayImage)
                            .tag(Optional(item.id))
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
            }

            VStack {
                AdaptiveGlassContainer(style: uiStyle, spacing: 12) {
                    HStack {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                        }
                        .adaptiveCameraGlass(style: uiStyle, in: Circle(), interactive: true)

                        Spacer()

                        if let currentPhoto {
                            VStack(spacing: 2) {
                                Text("\(currentIndex + 1) из \(camera.capturedPhotos.count)")
                                    .font(.caption.weight(.semibold))
                                Text(currentPhoto.focusInfo)
                                    .font(.caption2)
                                    .foregroundStyle(.yellow)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: false)
                        }

                        Spacer()

                        if currentPhoto != nil {
                            Button {
                                showPhotoInfo = true
                            } label: {
                                Image(systemName: "info.circle")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 44, height: 44)
                            }
                            .adaptiveCameraGlass(style: uiStyle, in: Circle(), interactive: true)
                        } else {
                            Color.clear.frame(width: 44, height: 44)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)

                Spacer()

                if let currentPhoto {
                    AdaptiveGlassContainer(style: uiStyle, spacing: 16) {
                        HStack(spacing: 16) {
                            if currentPhoto.beforeImage != nil {
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        showBeforeOriginal.toggle()
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: showBeforeOriginal ? "square" : "square.3.layers.3d")
                                        Text(showBeforeOriginal ? "До (1 кадр)" : "После (Стек)")
                                            .font(.caption.weight(.bold))
                                    }
                                    .foregroundStyle(showBeforeOriginal ? .white : .cyan)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 10)
                                }
                                .adaptiveCameraGlass(
                                    style: uiStyle,
                                    in: Capsule(),
                                    interactive: true,
                                    tint: showBeforeOriginal ? nil : .cyan.opacity(0.28)
                                )
                            } else {
                                Text("Двойной тап или щипок — зум")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.8))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: false)
                            }

                            Spacer()

                            Button {
                                deleteCurrentPhoto(currentPhoto)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "trash")
                                    Text("Удалить")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .foregroundStyle(.red)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                            }
                            .adaptiveCameraGlass(
                                style: uiStyle,
                                in: Capsule(),
                                interactive: true,
                                tint: .red.opacity(0.25)
                            )
                            .disabled(isDeleting)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 24)
                }
            }
        }
        .onAppear {
            selectedID = camera.capturedPhotos.first?.id
        }
        .onChange(of: selectedID) { _, _ in
            showBeforeOriginal = false
        }
        .sheet(isPresented: $showPhotoInfo) {
            if let photo = currentPhoto {
                PhotoInfoSheet(photo: photo, locationAuthorized: camera.locationAuthorized)
                    .presentationDetents([.medium])
            }
        }
    }

    private func deleteCurrentPhoto(_ photo: CapturedMacroPhoto) {
        isDeleting = true
        camera.deletePhoto(photo) { deleted in
            isDeleting = false
            if deleted {
                if camera.capturedPhotos.isEmpty {
                    dismiss()
                } else {
                    selectedID = camera.capturedPhotos.first?.id
                }
            }
        }
    }
}

/// Просмотр фото с приближением (щипок и двойной тап) для проверки резкости макро
struct ZoomableMacroImageView: View {
    let image: UIImage

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            let next = lastScale * value
                            scale = min(max(next, 1.0), 6.0)
                        }
                        .onEnded { _ in
                            lastScale = scale
                            if scale <= 1.02 {
                                resetZoom()
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            guard scale > 1.02 else { return }
                            offset = CGSize(
                                width: lastOffset.width + value.translation.width,
                                height: lastOffset.height + value.translation.height
                            )
                        }
                        .onEnded { _ in
                            if scale > 1.02 {
                                lastOffset = offset
                            }
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.spring(duration: 0.28)) {
                        if scale > 1.05 {
                            resetZoom()
                        } else {
                            scale = 3.0
                            lastScale = 3.0
                        }
                    }
                }
        }
    }

    private func resetZoom() {
        scale = 1.0
        lastScale = 1.0
        offset = .zero
        lastOffset = .zero
    }
}

// MARK: - Карточка информации о снимке (кнопка i)

struct PhotoInfoSheet: View {
    let photo: CapturedMacroPhoto
    let locationAuthorized: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var placeDescription: String?

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "ru_RU")
        df.dateStyle = .long
        df.timeStyle = .medium
        return df
    }()

    var body: some View {
        NavigationStack {
            Form {
                Section("Параметры снимка") {
                    LabeledContent("Разрешение", value: photo.megapixelsText)
                    LabeledContent("Размер в пикселях", value: photo.pixelDimensionsText)
                    LabeledContent("Формат файла", value: photo.formatName)
                    if let stackSummary = photo.stackSummary {
                        LabeledContent("Focus Stacking", value: stackSummary)
                    }
                    LabeledContent("Соотношение сторон", value: photo.aspectRatioLabel)
                    LabeledContent("Объектив", value: photo.lensLabel)
                    LabeledContent("Время съёмки", value: Self.dateFormatter.string(from: photo.capturedAt))
                }

                Section("Геоданные") {
                    if let loc = photo.location {
                        if let placeDescription {
                            LabeledContent("Место", value: placeDescription)
                        }
                        LabeledContent(
                            "Координаты",
                            value: String(format: "%.5f, %.5f", loc.coordinate.latitude, loc.coordinate.longitude)
                        )
                    } else if locationAuthorized {
                        Text("Координаты не успели определиться в момент съёмки.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Доступ к геолокации не выдан. Разрешите геолокацию в Настройках iPhone, чтобы записывать место съёмки.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("О снимке")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .task {
                guard let loc = photo.location else { return }
                let geocoder = CLGeocoder()
                if let placemark = (try? await geocoder.reverseGeocodeLocation(loc))?.first {
                    let parts = [placemark.locality, placemark.thoroughfare, placemark.country].compactMap { $0 }
                    if !parts.isEmpty {
                        placeDescription = parts.joined(separator: ", ")
                    }
                }
            }
        }
    }
}

// MARK: - Экран настроек внешнего вида интерфейса

struct SettingsSheetView: View {
    @Binding var selectedStyleRaw: String
    @Binding var showHistogram: Bool
    @Binding var forcedStabilization: Bool
    @Binding var captureEffectRaw: String
    @Binding var focusPeakingEnabled: Bool
    @Binding var peakingColorRaw: String
    let camera: MacroCameraManager
    @Environment(\.dismiss) private var dismiss

    @State private var showDisableStabilizationAlert = false

    private var forcedStabilizationBinding: Binding<Bool> {
        Binding(
            get: { forcedStabilization },
            set: { newValue in
                if newValue {
                    forcedStabilization = true
                } else {
                    showDisableStabilizationAlert = true
                }
            }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: forcedStabilizationBinding) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Принудительная стабилизация")
                            Text("Рекомендуется включить")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.green)
                        }
                    }
                    .tint(.yellow)
                } header: {
                    Text("Стабилизация")
                } footer: {
                    Text("Контролирует дрожание рук по гироскопу: подсвечивает градиент красным и автоматически включает таймер 2–10 сек для идеально резких макроснимков.")
                }

                Section("Стиль интерфейса") {
                    ForEach(CameraUIStyle.allCases) { style in
                        Button {
                            selectedStyleRaw = style.rawValue
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(style.rawValue)
                                        .foregroundStyle(.primary)
                                    Text(style.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selectedStyleRaw == style.rawValue {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.yellow)
                                }
                            }
                        }
                    }
                }

                Section("Эффект съёмки") {
                    ForEach(CaptureEffectStyle.allCases) { effect in
                        Button {
                            captureEffectRaw = effect.rawValue
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(effect.rawValue)
                                        .foregroundStyle(.primary)
                                    Text(effect.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if captureEffectRaw == effect.rawValue {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.yellow)
                                }
                            }
                        }
                    }
                }

                Section("Отображение и фокус") {
                    Toggle("Живая гистограмма", isOn: $showHistogram)
                        .tint(.yellow)
                    Toggle("Подсветка резкости (Focus Peaking)", isOn: $focusPeakingEnabled)
                        .tint(.cyan)
                    if focusPeakingEnabled {
                        Picker("Цвет подсветки резкости", selection: $peakingColorRaw) {
                            ForEach(FocusPeakingColor.allCases) { color in
                                Text(color.rawValue).tag(color.rawValue)
                            }
                        }
                    }
                }

                Section("Информация об объективе") {
                    LabeledContent("Активный модуль", value: camera.activeLensName)
                    if let mm = camera.minimumFocusDistanceMM {
                        LabeledContent("Аппаратная МДФ", value: "\(mm) мм")
                    }
                    LabeledContent("Оптическая OIS", value: camera.hasOpticalStabilizationOnActiveLens ? "Есть" : "Нет (анти-смаз по гироскопу)")
                    LabeledContent("48 МП", value: camera.supports48MP ? "Поддерживается" : "Только 12 МП")
                    LabeledContent("RAW / ProRAW", value: camera.supportsRAW ? "Поддерживается" : "Недоступен")
                }
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .alert("Отключить принудительную стабилизацию?", isPresented: $showDisableStabilizationAlert) {
                Button("Оставить включённой", role: .cancel) {}
                Button("Всё равно отключить", role: .destructive) {
                    forcedStabilization = false
                }
            } message: {
                Text("При макросъёмке глубина резкости составляет всего 1–2 мм, а у сверхширокоугольного модуля нет оптической стабилизации (OIS). Принудительная стабилизация заранее предупреждает о дрожании рук красным градиентом и запускает адаптивный таймер (2–10 сек), чтобы исключить микросмаз в момент нажатия кнопки спуска. Рекомендуем оставить эту функцию включённой для максимально чётких кадров.")
            }
        }
    }
}
