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

// MARK: - Настройки стиля интерфейса и режимов фокуса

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
    var minimumFocusDistanceMM: Int?
    var isMacroSupported: Bool = false
    var activeLensName: String = "Определение камеры..."
    var isTorchOn: Bool = false
    var isCapturing: Bool = false
    var lastCapturedImage: UIImage?
    var statusMessage: String?
    var cameraAuthorized: Bool = false

    private let sessionQueue = DispatchQueue(label: "com.macroglass.camera.session")
    private let photoOutput = AVCapturePhotoOutput()
    private var videoDevice: AVCaptureDevice?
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
        session.beginConfiguration()
        session.sessionPreset = .photo

        // Для настоящего макро (до 2 см) жестко выбираем Ultra Wide с автофокусом
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera],
            mediaType: .video,
            position: .back
        )

        let selectedDevice = discovery.devices.first(where: {
            $0.deviceType == .builtInUltraWideCamera && $0.isFocusModeSupported(.locked)
        }) ?? discovery.devices.first

        guard let device = selectedDevice else {
            session.commitConfiguration()
            DispatchQueue.main.async {
                self.statusMessage = "Камера не найдена (для теста нужен реальный iPhone)."
            }
            return
        }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) {
                session.addInput(input)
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

        // Читаем аппаратную минимальную дистанцию фокусировки (в миллиметрах)
        let minDist = device.minimumFocusDistance
        let supportsMacro = (device.deviceType == .builtInUltraWideCamera)
            && device.isFocusModeSupported(.locked)
            && (minDist > 0 && minDist <= 50)

        let lensTitle = device.deviceType == .builtInUltraWideCamera
            ? "Ultra Wide (13 мм)"
            : "Основная камера (24 мм)"

        DispatchQueue.main.async {
            self.minimumFocusDistanceMM = minDist > 0 ? minDist : nil
            self.isMacroSupported = supportsMacro
            self.activeLensName = lensTitle
        }

        // Применяем стартовый режим фокусировки
        applyFocusMode(focusMode, lensPosition: lensPosition)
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
    }

    /// Фокусировка по касанию экрана в авто-режиме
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
                    // Мягкая подсветка 35%, чтобы не пересвечивать макро-объект вблизи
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
        guard !isCapturing else { return }
        isCapturing = true

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let settings = AVCapturePhotoSettings()
            settings.photoQualityPrioritization = .quality
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    private func saveToPhotoLibrary(_ data: Data) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self?.statusMessage = "Нет разрешения на сохранение в Фото."
                }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
            } completionHandler: { success, error in
                DispatchQueue.main.async {
                    if !success, let error {
                        self?.statusMessage = "Ошибка сохранения: \(error.localizedDescription)"
                    }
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

        DispatchQueue.main.async {
            self.lastCapturedImage = image
        }
        saveToPhotoLibrary(data)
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
    @State private var showShutterFlash = false
    @Namespace private var glassNamespace

    private var uiStyle: CameraUIStyle {
        CameraUIStyle(rawValue: uiStyleRaw) ?? .liquidGlass
    }

    var body: some View {
        ZStack {
            // Живое превью камеры
            CameraPreviewView(session: camera.session) { devicePoint in
                camera.focusAt(devicePoint: devicePoint)
            }
            .ignoresSafeArea()

            // Вспышка затвора при съемке
            if showShutterFlash {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .transition(.opacity)
            }

            // Слой плавающих пузырей управления
            VStack(spacing: 16) {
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

                // Панель ручного фокуса появляется плавно (морфинг в Liquid Glass)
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
    }

    // MARK: - Верхняя панель (инфо о макро + фонарик + настройки)

    private var topBar: some View {
        AdaptiveGlassContainer(style: uiStyle, spacing: 14) {
            HStack(spacing: 10) {
                // Пузырь статуса объектива и МДФ
                HStack(spacing: 6) {
                    Image(systemName: camera.isMacroSupported ? "camera.macro" : "camera")
                        .foregroundStyle(camera.isMacroSupported ? .yellow : .white)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(camera.activeLensName)
                            .font(.caption.weight(.semibold))
                        if let mm = camera.minimumFocusDistanceMM {
                            Text("МДФ: \(mm) мм")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .adaptiveCameraGlass(style: uiStyle, in: Capsule(), interactive: false)

                Spacer()

                // Пузырь мягкой LED-подсветки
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

                // Пузырь настроек стиля интерфейса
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
                // Быстрый переход на абсолютный физический минимум (0.0)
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
            return "0.00 (макс. макро)"
        }
        return String(format: "%.2f", camera.lensPosition)
    }

    // MARK: - Нижняя панель (переключатель Авто/Ручной + кнопка спуска + миниатюра)

    private var bottomControls: some View {
        VStack(spacing: 18) {
            // Пузырьковый переключатель режима фокусировки
            AdaptiveGlassContainer(style: uiStyle, spacing: 8) {
                HStack(spacing: 6) {
                    ForEach(MacroFocusMode.allCases) { mode in
                        let isSelected = camera.focusMode == mode
                        Button {
                            withAnimation(.spring(duration: 0.35, bounce: 0.25)) {
                                camera.setFocusMode(mode)
                            }
                        } label: {
                            Text(mode.rawValue)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(isSelected ? .yellow : .white.opacity(0.85))
                                .padding(.horizontal, 18)
                                .padding(.vertical, 9)
                        }
                        .adaptiveCameraGlass(
                            style: uiStyle,
                            in: Capsule(),
                            interactive: true,
                            tint: isSelected ? .yellow.opacity(0.25) : nil
                        )
                    }
                }
            }

            // Нижний ряд: миниатюра последнего кадра + кнопка затвора
            HStack {
                // Миниатюра последнего снимка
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
                .frame(width: 52, height: 52)
                .clipShape(Circle())
                .adaptiveCameraGlass(style: uiStyle, in: Circle(), interactive: true)

                Spacer()

                // Кнопка спуска в виде стеклянного пузыря
                Button {
                    triggerShutter()
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.9), lineWidth: 3)
                            .frame(width: 76, height: 76)
                        Circle()
                            .fill(Color.white)
                            .frame(width: 62, height: 62)
                            .scaleEffect(camera.isCapturing ? 0.86 : 1.0)
                    }
                }
                .adaptiveCameraGlass(style: uiStyle, in: Circle(), interactive: true)
                .disabled(camera.isCapturing)

                Spacer()

                // Симметричный отступ под будущую кнопку серии (фокус-стекинг)
                Color.clear
                    .frame(width: 52, height: 52)
            }
        }
    }

    private func triggerShutter() {
        withAnimation(.easeOut(duration: 0.08)) {
            showShutterFlash = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            withAnimation(.easeIn(duration: 0.15)) {
                showShutterFlash = false
            }
        }
        camera.capturePhoto()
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
