import SwiftUI
import AVFoundation
import Photos
import Observation
import Accelerate
import CoreImage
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

enum CameraLensOption: String, CaseIterable, Identifiable {
    case ultraWide
    case wide
    case telephoto

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .ultraWide: return "0.5×"
        case .wide: return "1×"
        case .telephoto: return "Теле"
        }
    }

    var fullTitle: String {
        switch self {
        case .ultraWide: return "Ultra Wide (Макро 0.5×)"
        case .wide: return "Основная (1×)"
        case .telephoto: return "Телефото"
        }
    }

    var iconName: String {
        switch self {
        case .ultraWide: return "camera.macro"
        case .wide: return "camera"
        case .telephoto: return "plus.magnifyingglass"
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
    var red: [Float] = Array(repeating: 0, count: 32)
    var green: [Float] = Array(repeating: 0, count: 32)
    var blue: [Float] = Array(repeating: 0, count: 32)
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

struct AdaptiveGlassIDModifier<ID: Hashable & Sendable>: ViewModifier {
    let style: CameraUIStyle
    let id: ID
    let namespace: Namespace.ID

    @ViewBuilder
    func body(content: Content) -> some View {
        if style == .liquidGlass, #available(iOS 26.0, *) {
            content
                .glassEffectID(id, in: namespace)
                .glassEffectTransition(.matchedGeometry)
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

    func adaptiveGlassMorph<ID: Hashable & Sendable>(
        style: CameraUIStyle,
        id: ID,
        in namespace: Namespace.ID
    ) -> some View {
        modifier(AdaptiveGlassIDModifier(style: style, id: id, namespace: namespace))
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

// MARK: - Движок макро-камеры (AVFoundation + ProRAW/48MP + Live Histogram)

@Observable
final class MacroCameraManager: NSObject {
    let session = AVCaptureSession()

    var focusMode: MacroFocusMode = .auto
    var isFocusLocked: Bool = false
    var lensPosition: Float = 0.0

    var availableLenses: [CameraLensOption] = []
    var activeLens: CameraLensOption = .ultraWide
    var isSwitchingLens: Bool = false

    // Настройки формата и разрешения
    var photoFormat: PhotoCaptureFormat = .heic
    var photoResolution: PhotoResolutionOption = .mp12
    var supports48MP: Bool = false
    var supportsRAW: Bool = false

    // Живая RGB-гистограмма
    var histogram = HistogramData()

    var minimumFocusDistanceMM: Int?
    var isMacroSupported: Bool = false
    var activeLensName: String = "Определение камеры..."
    var isTorchOn: Bool = false
    var isCapturing: Bool = false
    var capturedPhotos: [CapturedMacroPhoto] = []
    var statusMessage: String?
    var cameraAuthorized: Bool = false

    var lastCapturedImage: UIImage? {
        capturedPhotos.first?.image
    }

    /// Фактически активное разрешение с учетом возможностей текущего объектива
    var effectiveResolution: PhotoResolutionOption {
        (photoResolution == .mp48 && supports48MP) ? .mp48 : .mp12
    }

    /// Фактически активный формат с учетом возможностей текущего объектива
    var effectiveFormat: PhotoCaptureFormat {
        (photoFormat == .raw && supportsRAW) ? .raw : .heic
    }

    private let sessionQueue = DispatchQueue(label: "com.macroglass.camera.session")
    private let videoOutputQueue = DispatchQueue(label: "com.macroglass.camera.histogram", qos: .utility)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let ciContext = CIContext()

    private var currentInput: AVCaptureDeviceInput?
    private var videoDevice: AVCaptureDevice?
    private var devicesByLens: [CameraLensOption: AVCaptureDevice] = [:]
    private var cached12MPDims: CMVideoDimensions?
    private var cached48MPDims: CMVideoDimensions?
    private var lastHistogramTime: CFAbsoluteTime = 0
    private var isConfigured = false

    func checkPermissionsAndStart() {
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
    }

    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    private func configureSession() {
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

            // Видеопоток для расчета живой гистограммы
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
            self.availableLenses = foundList
            self.activeLens = initialLens
        }
        publishLensMetrics(for: device, lens: initialLens)
        applyFocusMode(.auto, lensPosition: lensPosition)
    }

    /// Настраивает поддержку 48 МП и Apple ProRAW для активного объектива внутри beginConfiguration/commitConfiguration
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
                self.publishLensMetrics(for: activeDevice, lens: lens)
                self.applyFocusModeOnQueue(device: activeDevice, mode: targetFocusMode, lensPosition: targetLensPosition)

                if keepTorchOn, activeDevice.hasTorch {
                    do {
                        try activeDevice.lockForConfiguration()
                        try activeDevice.setTorchModeOn(level: 0.35)
                        activeDevice.unlockForConfiguration()
                    } catch {
                        DispatchQueue.main.async { self.isTorchOn = false }
                    }
                }
            }

            DispatchQueue.main.async {
                self.activeLens = lens
                self.isSwitchingLens = false
            }
        }
    }

    private func publishLensMetrics(for device: AVCaptureDevice, lens: CameraLensOption) {
        let minDist = device.minimumFocusDistance
        let isMacro = (lens == .ultraWide) && device.isFocusModeSupported(.locked) && (minDist > 0 && minDist <= 50)

        DispatchQueue.main.async {
            self.minimumFocusDistanceMM = minDist > 0 ? minDist : nil
            self.isMacroSupported = isMacro
            self.activeLensName = lens.fullTitle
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
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice, device.hasTorch else { return }
            let targetState = !self.isTorchOn
            do {
                try device.lockForConfiguration()
                if targetState {
                    try device.setTorchModeOn(level: 0.35)
                } else {
                    device.torchMode = .off
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.isTorchOn = targetState
                }
            } catch {
                DispatchQueue.main.async {
                    self.statusMessage = "Не удалось переключить подсветку."
                }
            }
        }
    }

    func capturePhoto() {
        guard !isCapturing, !isSwitchingLens else { return }
        isCapturing = true
        statusMessage = nil

        let requestedFormat = photoFormat
        let requestedRes = photoResolution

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

            // Выбираем 48 МП или 12 МП из поддерживаемых текущим объективом размеров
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

    private func saveToPhotoLibrary(_ data: Data, photoID: UUID) {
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

// MARK: - Делегат фотосъемки (HEIC и RAW/DNG)

extension MacroCameraManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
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

        guard let data = photo.fileDataRepresentation() else { return }

        // Для DNG/RAW и больших 48 МП кадров делаем превью безопасно через UIImage или CoreImage
        let previewImage: UIImage?
        if let direct = UIImage(data: data) {
            previewImage = direct
        } else if let ci = CIImage(data: data),
                  let cg = ciContext.createCGImage(ci, from: ci.extent) {
            previewImage = UIImage(cgImage: cg)
        } else {
            previewImage = nil
        }

        guard let image = previewImage else { return }

        let formatTag = photo.isRawPhoto ? "RAW" : "HEIC"
        let mpEstimate = Int(round(Double(image.size.width * image.scale * image.size.height * image.scale) / 1_000_000.0))
        let resTag = mpEstimate >= 30 ? "48 МП" : "12 МП"
        let focusLabel = "\(activeLens.shortLabel) • \(formatTag) • \(resTag)"

        let item = CapturedMacroPhoto(
            image: image,
            assetLocalIdentifier: nil,
            capturedAt: Date(),
            focusInfo: focusLabel
        )

        DispatchQueue.main.async {
            self.capturedPhotos.insert(item, at: 0)
            if self.capturedPhotos.count > 20 {
                self.capturedPhotos.removeLast()
            }
        }
        saveToPhotoLibrary(data, photoID: item.id)
    }
}

// MARK: - Делегат видеопотока: расчет живой RGB-гистограммы через Accelerate

extension MacroCameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        // Обновляем гистограмму ~10 раз в секунду для плавности без нагрузки на батарею
        guard now - lastHistogramTime >= 0.1 else { return }
        lastHistogramTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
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

        let binCount = 32
        let groupSize = 256 / binCount
        var rBins = [Float](repeating: 0, count: binCount)
        var gBins = [Float](repeating: 0, count: binCount)
        var bBins = [Float](repeating: 0, count: binCount)

        for i in 0..<binCount {
            var rSum: UInt = 0
            var gSum: UInt = 0
            var bSum: UInt = 0
            let start = i * groupSize
            for j in start..<(start + groupSize) {
                rSum += histR[j]
                gSum += histG[j]
                bSum += histB[j]
            }
            rBins[i] = Float(rSum)
            gBins[i] = Float(gSum)
            bBins[i] = Float(bSum)
        }

        // Нормализуем по 95-му процентилю, чтобы крайние пики не «сплющивали» график
        let allValues = (rBins + gBins + bBins).sorted()
        let refIndex = min(Int(Double(allValues.count) * 0.95), max(allValues.count - 1, 0))
        let maxVal = max(allValues[refIndex], 1.0)

        for i in 0..<binCount {
            rBins[i] = min(rBins[i] / maxVal, 1.0)
            gBins[i] = min(gBins[i] / maxVal, 1.0)
            bBins[i] = min(bBins[i] / maxVal, 1.0)
        }

        let result = HistogramData(red: rBins, green: gBins, blue: bBins)
        DispatchQueue.main.async {
            self.histogram = result
        }
    }
}

// MARK: - Превью камеры с тапом и долгим нажатием для блокировки фокуса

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

// MARK: - Компактная живая RGB-гистограмма для правого верхнего угла

struct LiveHistogramView: View {
    let data: HistogramData
    let uiStyle: CameraUIStyle

    var body: some View {
        Canvas { context, size in
            drawChannel(data.red, color: Color.red.opacity(0.65), in: &context, size: size)
            drawChannel(data.green, color: Color.green.opacity(0.65), in: &context, size: size)
            drawChannel(data.blue, color: Color.cyan.opacity(0.65), in: &context, size: size)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: 96, height: 44)
        .adaptiveCameraGlass(
            style: uiStyle,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
            interactive: false
        )
    }

    private func drawChannel(_ bins: [Float], color: Color, in context: inout GraphicsContext, size: CGSize) {
        guard bins.count > 1 else { return }
        var path = Path()
        let stepX = size.width / CGFloat(bins.count - 1)

        path.move(to: CGPoint(x: 0, y: size.height))
        for i in 0..<bins.count {
            let x = CGFloat(i) * stepX
            let y = size.height - CGFloat(bins[i]) * (size.height - 2)
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()

        context.fill(path, with: .color(color))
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

// MARK: - Главный экран камеры

struct MacroCameraView: View {
    @State private var camera = MacroCameraManager()
    @AppStorage("macro.ui.style") private var uiStyleRaw: String = CameraUIStyle.liquidGlass.rawValue
    @State private var showSettings = false
    @State private var showPhotoViewer = false
    @State private var showShutterFlash = false
    @State private var isShutterGlowing = false
    @State private var edgeWaveTrigger = UUID()

    @State private var isLensMenuExpanded = false
    @State private var isFormatMenuExpanded = false
    @State private var focusIndicator: FocusIndicatorState?
    @State private var focusFadeTask: DispatchWorkItem?
    @Namespace private var lensDropNamespace
    @Namespace private var formatDropNamespace

    private var uiStyle: CameraUIStyle {
        CameraUIStyle(rawValue: uiStyleRaw) ?? .liquidGlass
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

            if let indicator = focusIndicator {
                LiquidFocusPointView(state: indicator, uiStyle: uiStyle)
                    .id(indicator.id)
                    .ignoresSafeArea()
            }

            if showShutterFlash {
                Color.black.opacity(0.32)
                    .ignoresSafeArea()
                    .transition(.opacity)
            }

            ScreenEdgeColorWaveView(triggerID: edgeWaveTrigger)

            VStack(spacing: 12) {
                topBar

                if let message = camera.statusMessage {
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
            camera.checkPermissionsAndStart()
        }
        .onDisappear {
            camera.stopSession()
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheetView(selectedStyleRaw: $uiStyleRaw, camera: camera)
                .presentationDetents([.medium])
        }
        .fullScreenCover(isPresented: $showPhotoViewer) {
            PhotoViewerSheet(camera: camera, uiStyle: uiStyle)
        }
    }

    // MARK: - Верхняя панель: слева инфо (формат + МП), справа гистограмма + компактные кнопки

    private var topBar: some View {
        VStack(spacing: 10) {
            AdaptiveGlassContainer(style: uiStyle, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    // Левый верхний угол: информационная панель формата и мегапикселей
                    HStack(spacing: 8) {
                        Text(camera.effectiveFormat.rawValue)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(camera.effectiveFormat == .raw ? .yellow : .white)

                        Circle()
                            .fill(Color.white.opacity(0.4))
                            .frame(width: 4, height: 4)

                        Text(camera.effectiveResolution.shortLabel)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(camera.effectiveResolution == .mp48 ? .yellow : .white)

                        if camera.isFocusLocked {
                            Image(systemName: "lock.fill")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.yellow)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .adaptiveCameraGlass(
                        style: uiStyle,
                        in: Capsule(),
                        interactive: false,
                        tint: camera.isFocusLocked ? .yellow.opacity(0.22) : nil
                    )
                    .onTapGesture {
                        if camera.isFocusLocked {
                            withAnimation(.spring(duration: 0.3)) {
                                camera.resetToContinuousAutoFocus()
                                focusIndicator = nil
                            }
                        }
                    }

                    Spacer()

                    // Правый верхний угол: живая RGB-гистограмма
                    LiveHistogramView(data: camera.histogram, uiStyle: uiStyle)
                }
            }

            // Компактные кнопки фонарика и настроек аккуратно под гистограммой справа
            AdaptiveGlassContainer(style: uiStyle, spacing: 10) {
                HStack(spacing: 10) {
                    Spacer()

                    Button {
                        camera.toggleTorch()
                    } label: {
                        Image(systemName: camera.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(camera.isTorchOn ? .yellow : .white)
                            .frame(width: 40, height: 40)
                    }
                    .adaptiveCameraGlass(
                        style: uiStyle,
                        in: Circle(),
                        interactive: true,
                        tint: camera.isTorchOn ? .yellow : nil
                    )

                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                    }
                    .adaptiveCameraGlass(style: uiStyle, in: Circle(), interactive: true)
                }
            }
        }
    }

    // MARK: - Нижняя панель (ползунок фокуса + центрированный затвор + правый блок формат/объектив)

    private var bottomControls: some View {
        VStack(spacing: 18) {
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
            .padding(.horizontal, 12)

            // ZStack удерживает овальную кнопку спуска строго по центру экрана
            ZStack {
                // Левый нижний угол: миниатюра последнего снимка
                HStack {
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
                            .frame(width: 52, height: 52)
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

                    Spacer()
                }

                // Центр: овальная кнопка спуска с разноцветной подсветкой
                Button {
                    triggerShutter()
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
                                : AnyShapeStyle(Color.white.opacity(0.92)),
                                lineWidth: 3
                            )
                            .frame(width: 94, height: 60)

                        Capsule()
                            .fill(Color.white)
                            .frame(width: 78, height: 46)
                            .scaleEffect(camera.isCapturing ? 0.9 : 1.0)
                    }
                }
                .buttonStyle(.plain)
                .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: true)
                .disabled(camera.isCapturing || camera.isSwitchingLens)

                // Правый нижний угол: гармоничная пара «Формат/МП» + «Объектив» с каплями Liquid Glass
                HStack(spacing: 10) {
                    Spacer()
                    formatDropletPicker
                    lensDropletPicker
                }
            }
            .frame(height: 64)
        }
    }

    // MARK: - Кнопка выбора формата (HEIC/RAW) и мегапикселей (12/48) с вытекающими каплями

    private var formatDropletPicker: some View {
        Color.clear
            .frame(width: 48, height: 48)
            .overlay(alignment: .bottom) {
                AdaptiveGlassContainer(style: uiStyle, spacing: 30) {
                    VStack(spacing: 10) {
                        if isFormatMenuExpanded {
                            // Капля выбора 12 / 48 МП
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
                            .adaptiveGlassMorph(style: uiStyle, id: "fmt-res", in: formatDropNamespace)
                            .transition(.scale(scale: 0.25, anchor: .bottom).combined(with: .offset(y: 36)).combined(with: .opacity))

                            // Капля выбора HEIC / RAW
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
                            .adaptiveGlassMorph(style: uiStyle, id: "fmt-type", in: formatDropNamespace)
                            .transition(.scale(scale: 0.25, anchor: .bottom).combined(with: .offset(y: 22)).combined(with: .opacity))
                        }

                        // Основная компактная капля настроек качества
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(duration: 0.48, bounce: 0.3)) {
                                isLensMenuExpanded = false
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
                        .adaptiveGlassMorph(style: uiStyle, id: "fmt-main", in: formatDropNamespace)
                    }
                }
            }
    }

    // MARK: - Кнопка объектива в правом нижнем углу с вытекающими каплями Liquid Glass

    private var lensDropletPicker: some View {
        let otherLenses = camera.availableLenses.filter { $0 != camera.activeLens }

        return Color.clear
            .frame(width: 52, height: 52)
            .overlay(alignment: .bottom) {
                AdaptiveGlassContainer(style: uiStyle, spacing: 34) {
                    VStack(spacing: 12) {
                        if isLensMenuExpanded {
                            ForEach(otherLenses.reversed()) { lens in
                                Button {
                                    withAnimation(.spring(duration: 0.48, bounce: 0.3)) {
                                        camera.switchLens(to: lens)
                                        isLensMenuExpanded = false
                                    }
                                } label: {
                                    Image(systemName: lens.iconName)
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundStyle(lens == .ultraWide ? .yellow : .white)
                                        .frame(width: 48, height: 48)
                                }
                                .adaptiveCameraGlass(
                                    style: uiStyle,
                                    in: Circle(),
                                    interactive: true,
                                    tint: lens == .ultraWide ? .yellow.opacity(0.24) : nil
                                )
                                .adaptiveGlassMorph(style: uiStyle, id: "drop-\(lens.rawValue)", in: lensDropNamespace)
                                .transition(.scale(scale: 0.25, anchor: .bottom).combined(with: .offset(y: 28)).combined(with: .opacity))
                            }
                        }

                        Button {
                            guard !otherLenses.isEmpty else { return }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.spring(duration: 0.5, bounce: 0.32)) {
                                isFormatMenuExpanded = false
                                isLensMenuExpanded.toggle()
                            }
                        } label: {
                            Image(systemName: camera.activeLens.iconName)
                                .font(.system(size: 19, weight: .semibold))
                                .foregroundStyle(camera.activeLens == .ultraWide ? .yellow : .white)
                                .frame(width: 52, height: 52)
                                .rotationEffect(.degrees(isLensMenuExpanded ? 12 : 0))
                        }
                        .adaptiveCameraGlass(
                            style: uiStyle,
                            in: Circle(),
                            interactive: true,
                            tint: camera.activeLens == .ultraWide ? .yellow.opacity(0.26) : nil
                        )
                        .adaptiveGlassMorph(style: uiStyle, id: "drop-main", in: lensDropNamespace)
                        .disabled(camera.isSwitchingLens || camera.availableLenses.isEmpty)
                    }
                }
            }
    }

    // MARK: - Обработка жестов и спуска

    private func collapseBottomMenus() {
        if isLensMenuExpanded || isFormatMenuExpanded {
            withAnimation(.spring(duration: 0.35, bounce: 0.25)) {
                isLensMenuExpanded = false
                isFormatMenuExpanded = false
            }
        }
    }

    private func handleScreenTap(devicePoint: CGPoint, viewPoint: CGPoint) {
        if isLensMenuExpanded || isFormatMenuExpanded {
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

    private func triggerShutter() {
        collapseBottomMenus()
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        edgeWaveTrigger = UUID()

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
        camera.capturePhoto()
    }
}

// MARK: - Просмотрщик снятых фото с зумом и удалением

struct PhotoViewerSheet: View {
    let camera: MacroCameraManager
    let uiStyle: CameraUIStyle

    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: UUID?
    @State private var isDeleting = false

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
                        ZoomableMacroImageView(image: item.image)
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

                        Color.clear.frame(width: 44, height: 44)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)

                Spacer()

                if let currentPhoto {
                    AdaptiveGlassContainer(style: uiStyle, spacing: 16) {
                        HStack(spacing: 16) {
                            Text("Двойной тап или щипок — зум")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.8))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: false)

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

// MARK: - Экран настроек внешнего вида интерфейса

struct SettingsSheetView: View {
    @Binding var selectedStyleRaw: String
    let camera: MacroCameraManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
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

                Section("Информация об объективе") {
                    LabeledContent("Активный модуль", value: camera.activeLensName)
                    if let mm = camera.minimumFocusDistanceMM {
                        LabeledContent("Аппаратная МДФ", value: "\(mm) мм")
                    }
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
        }
    }
}