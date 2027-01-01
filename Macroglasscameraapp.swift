import SwiftUI
import AVFoundation
import Photos
import Observation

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
        case .liquidGlass: return "Эффект iOS 26 с преломлением и пузырями"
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

// MARK: - Адаптивный модификатор стиля (Liquid Glass / Матовый / Прозрачный)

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
                    var g = Glass.clear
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
                    .overlay(shape.stroke(Color.white.opacity(0.28), lineWidth: 0.8))
            }

        case .frosted:
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.stroke(
                        (tint ?? Color.white).opacity(tint == nil ? 0.22 : 0.55),
                        lineWidth: 0.8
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

extension View {
    func adaptiveCameraGlass<S: InsettableShape>(
        style: CameraUIStyle,
        in shape: S = Capsule(),
        interactive: Bool = true,
        tint: Color? = nil
    ) -> some View {
        modifier(AdaptiveGlassModifier(style: style, shape: shape, interactive: interactive, tint: tint))
    }
}

/// Контейнер, объединяющий элементы Liquid Glass для плавного морфинга пузырей на iOS 26+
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

// MARK: - Движок макро-камеры (AVFoundation)

@Observable
final class MacroCameraManager: NSObject {
    let session = AVCaptureSession()

    var focusMode: MacroFocusMode = .manual
    /// 0.0 = абсолютный физический минимум дистанции фокусировки (МДФ), 1.0 = бесконечность
    var lensPosition: Float = 0.0
    var availableLenses: [CameraLensOption] = []
    var activeLens: CameraLensOption = .ultraWide
    var isSwitchingLens: Bool = false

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

    private let sessionQueue = DispatchQueue(label: "com.macroglass.camera.session")
    private let photoOutput = AVCapturePhotoOutput()
    private var currentInput: AVCaptureDeviceInput?
    private var videoDevice: AVCaptureDevice?
    private var devicesByLens: [CameraLensOption: AVCaptureDevice] = [:]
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
            videoDevice = device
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
        applyFocusMode(focusMode, lensPosition: lensPosition)
    }

    /// Переключение физического объектива прямо во время съемки
    func switchLens(to lens: CameraLensOption) {
        guard lens != activeLens, !isSwitchingLens else { return }
        isSwitchingLens = true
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

    func setFocusMode(_ mode: MacroFocusMode) {
        focusMode = mode
        applyFocusMode(mode, lensPosition: lensPosition)
    }

    func setManualLensPosition(_ position: Float) {
        let clamped = min(max(position, 0.0), 1.0)
        lensPosition = clamped
        if focusMode != .manual {
            focusMode = .manual
        }
        applyFocusMode(.manual, lensPosition: clamped)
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

    func focusAt(devicePoint: CGPoint) {
        guard focusMode == .auto else { return }
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    device.exposureMode = .autoExpose
                }
                device.unlockForConfiguration()
            } catch {
                // Игнорируем разовый сбой блокировки конфигурации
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

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let settings = AVCapturePhotoSettings()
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

        guard let data = photo.fileDataRepresentation(),
              let image = UIImage(data: data) else { return }

        let focusPart = focusMode == .auto
            ? "Авто"
            : String(format: "Фокус %.2f", lensPosition)
        let focusLabel = "\(activeLens.shortLabel) • \(focusPart)"

        let item = CapturedMacroPhoto(
            image: image,
            assetLocalIdentifier: nil,
            capturedAt: Date(),
            focusInfo: focusLabel
        )

        DispatchQueue.main.async {
            self.capturedPhotos.insert(item, at: 0)
            if self.capturedPhotos.count > 30 {
                self.capturedPhotos.removeLast()
            }
        }
        saveToPhotoLibrary(data, photoID: item.id)
    }
}

// MARK: - Превью камеры (UIViewRepresentable)

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let onTap: (CGPoint) -> Void

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap)
    }

    final class Coordinator: NSObject {
        let onTap: (CGPoint) -> Void
        init(onTap: @escaping (CGPoint) -> Void) { self.onTap = onTap }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view as? PreviewUIView else { return }
            let location = recognizer.location(in: view)
            let devicePoint = view.previewLayer.captureDevicePointConverted(fromLayerPoint: location)
            onTap(devicePoint)
        }
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

// MARK: - Главный экран камеры с интерфейсом «жидкое стекло»

struct MacroCameraView: View {
    @State private var camera = MacroCameraManager()
    @AppStorage("macro.ui.style") private var uiStyleRaw: String = CameraUIStyle.liquidGlass.rawValue
    @State private var showSettings = false
    @State private var showPhotoViewer = false
    @State private var showShutterFlash = false
    @State private var isShutterGlowing = false
    @Namespace private var focusSliderNamespace

    private var uiStyle: CameraUIStyle {
        CameraUIStyle(rawValue: uiStyleRaw) ?? .liquidGlass
    }

    var body: some View {
        ZStack {
            CameraPreviewView(session: camera.session) { devicePoint in
                camera.focusAt(devicePoint: devicePoint)
            }
            .ignoresSafeArea()

            if showShutterFlash {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()
                    .transition(.opacity)
            }

            VStack(spacing: 14) {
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

                if camera.focusMode == .manual {
                    manualFocusBubble
                        .transition(.scale(scale: 0.92).combined(with: .opacity))
                }

                bottomControls
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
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

    // MARK: - Верхняя панель (компактный значок объектива с выпадающим списком + фонарик + настройки)

    private var topBar: some View {
        AdaptiveGlassContainer(style: uiStyle, spacing: 14) {
            HStack(spacing: 10) {
                // Компактная кнопка-значок объектива без текста с выпадающим списком
                Menu {
                    ForEach(camera.availableLenses) { lens in
                        Button {
                            camera.switchLens(to: lens)
                        } label: {
                            if camera.activeLens == lens {
                                Label(lens.fullTitle, systemImage: "checkmark")
                            } else {
                                Label(lens.fullTitle, systemImage: lens.iconName)
                            }
                        }
                    }
                } label: {
                    Image(systemName: camera.activeLens.iconName)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(camera.activeLens == .ultraWide ? .yellow : .white)
                        .frame(width: 44, height: 44)
                }
                .adaptiveCameraGlass(
                    style: uiStyle,
                    in: Circle(),
                    interactive: true,
                    tint: camera.activeLens == .ultraWide ? .yellow.opacity(0.22) : nil
                )
                .disabled(camera.isSwitchingLens || camera.availableLenses.isEmpty)

                Spacer()

                Button {
                    camera.toggleTorch()
                } label: {
                    Image(systemName: camera.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(camera.isTorchOn ? .yellow : .white)
                        .frame(width: 44, height: 44)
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
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                }
                .adaptiveCameraGlass(style: uiStyle, in: Circle(), interactive: true)
            }
        }
    }

    // MARK: - Пузырь ручного фокуса

    private var manualFocusBubble: some View {
        VStack(spacing: 10) {
            HStack {
                Label("Ручной фокус", systemImage: "scope")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(focusReadoutText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.yellow)
            }
            .foregroundStyle(.white)

            HStack(spacing: 12) {
                Button("Макс. близко") {
                    withAnimation(.spring(duration: 0.25)) {
                        camera.setManualLensPosition(0.0)
                    }
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(camera.lensPosition <= 0.01 ? .black : .white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    camera.lensPosition <= 0.01 ? Color.yellow : Color.white.opacity(0.16),
                    in: Capsule()
                )

                Slider(
                    value: Binding(
                        get: { Double(camera.lensPosition) },
                        set: { camera.setManualLensPosition(Float($0)) }
                    ),
                    in: 0.0...1.0
                )
                .tint(.yellow)

                Image(systemName: "mountain.2")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .adaptiveCameraGlass(
            style: uiStyle,
            in: RoundedRectangle(cornerRadius: 24, style: .continuous),
            interactive: false
        )
    }

    private var focusReadoutText: String {
        if camera.lensPosition <= 0.01 {
            if let mm = camera.minimumFocusDistanceMM {
                return "0.00 (предел ~\(mm) мм)"
            }
            return "0.00 (макс. близко)"
        }
        return String(format: "%.2f", camera.lensPosition)
    }

    // MARK: - Ползунок переключения режима фокуса (Авто / Ручной)

    private var focusModeSlider: some View {
        HStack(spacing: 0) {
            ForEach(MacroFocusMode.allCases) { mode in
                let isSelected = camera.focusMode == mode
                Button {
                    withAnimation(.spring(duration: 0.32, bounce: 0.22)) {
                        camera.setFocusMode(mode)
                    }
                } label: {
                    Text(mode.rawValue)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isSelected ? .black : .white.opacity(0.9))
                        .frame(width: 92, height: 36)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color.yellow)
                                    .matchedGeometryEffect(id: "focusSliderThumb", in: focusSliderNamespace)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: true)
        .gesture(
            DragGesture(minimumDistance: 12)
                .onEnded { value in
                    withAnimation(.spring(duration: 0.32, bounce: 0.22)) {
                        if value.translation.width > 12 {
                            camera.setFocusMode(.manual)
                        } else if value.translation.width < -12 {
                            camera.setFocusMode(.auto)
                        }
                    }
                }
        )
    }

    // MARK: - Нижняя панель (ползунок фокуса + овальная кнопка спуска с разноцветной подсветкой)

    private var bottomControls: some View {
        VStack(spacing: 18) {
            focusModeSlider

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
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                        }
                        .frame(width: 54, height: 54)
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

                // Овальная кнопка спуска затвора с мягкой разноцветной подсветкой при нажатии
                Button {
                    triggerShutter()
                } label: {
                    ZStack {
                        // Разноцветное свечение при нажатии
                        Capsule()
                            .stroke(
                                AngularGradient(
                                    colors: [.cyan, .blue, .purple, .pink, .orange, .yellow, .cyan],
                                    center: .center
                                ),
                                lineWidth: isShutterGlowing ? 8 : 0
                            )
                            .frame(width: 98, height: 64)
                            .blur(radius: 10)
                            .opacity(isShutterGlowing ? 0.95 : 0.0)

                        // Внешний контур овала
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
                            .frame(width: 96, height: 62)

                        // Внутренний овал кнопки
                        Capsule()
                            .fill(Color.white)
                            .frame(width: 80, height: 48)
                            .scaleEffect(camera.isCapturing ? 0.9 : 1.0)
                    }
                }
                .buttonStyle(.plain)
                .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: true)
                .disabled(camera.isCapturing || camera.isSwitchingLens)

                Spacer()

                Color.clear
                    .frame(width: 54, height: 54)
            }
        }
    }

    private func triggerShutter() {
        withAnimation(.easeOut(duration: 0.12)) {
            showShutterFlash = true
            isShutterGlowing = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            withAnimation(.easeIn(duration: 0.15)) {
                showShutterFlash = false
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            withAnimation(.easeOut(duration: 0.35)) {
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
                    LabeledContent("Макрорежим", value: camera.isMacroSupported ? "Поддерживается" : "Ограничен")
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