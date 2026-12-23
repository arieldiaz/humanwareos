#if os(iOS)
import AVFoundation
import HumanwareKit
import Observation
import UIKit

// The camera for video sessions. Everything that touches AVFoundation's
// capture classes runs on one serial queue (`CameraEngine`); the main actor
// only decides what the session does next (`VideoRecorder`). Compiled for the
// simulator and the device SDK, never run on a camera: the simulator has none.

/// Why the camera could not be used, in words the owner reads.
enum CameraFailure: Error, LocalizedError {
    case noCamera, cannotUse

    var errorDescription: String? {
        switch self {
        case .noCamera: "This iPhone has no back camera to record with."
        case .cannotUse: "The camera could not be set up for a video session."
        }
    }
}

/// A capture device carried from the camera's queue to the main actor, where
/// only its rotation is read.
struct DeviceBox: @unchecked Sendable { let device: AVCaptureDevice }

/// The capture session, its movie output and its inputs.
final class CameraEngine: NSObject, @unchecked Sendable, AVCaptureFileOutputRecordingDelegate {
    enum Lens: String, Sendable { case wide, ultrawide }

    /// What the camera did that the session must react to. Sent from any thread.
    enum Event: Sendable {
        case started(URL)
        case finished(URL, Failure?)
        case interrupted(String, background: Bool)
        case interruptionEnded
        case failed(String)
    }

    /// A take that ended with an error. Its file is often still good.
    struct Failure: Sendable {
        let text: String
        let diskFull: Bool
        let interrupted: Bool
    }

    struct Configured: Sendable {
        let settings: VideoSettings
        let device: DeviceBox
    }

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "humanware.video.camera")
    private let output = AVCaptureMovieFileOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    /// How the phone was held at Start, fixed for the whole session.
    private var angle: CGFloat?
    private var observers: [any NSObjectProtocol] = []
    /// Set once before use; called from the camera's queue and from notifications.
    var onEvent: (@Sendable (Event) -> Void)?

    override init() {
        super.init()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] note in
            let raw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue ?? 0
            let reason = AVCaptureSession.InterruptionReason(rawValue: raw)
            let text: String
            switch reason {
            case .videoDeviceNotAvailableInBackground: text = "the app left the screen"
            case .audioDeviceInUseByAnotherClient: text = "another app took the microphone"
            case .videoDeviceInUseByAnotherClient: text = "another app took the camera"
            case .videoDeviceNotAvailableWithMultipleForegroundApps: text = "the camera is not available beside another app"
            case .videoDeviceNotAvailableDueToSystemPressure: text = "the iPhone is too hot or short of power for the camera"
            default: text = "the camera was interrupted"
            }
            self?.onEvent?(.interrupted(text, background: reason == .videoDeviceNotAvailableInBackground))
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.onEvent?(.interruptionEnded)
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            // After the media services restart the session must be started again by hand.
            guard let engine = self else { return }
            if error?.code == AVError.mediaServicesWereReset.rawValue { engine.queue.async { engine.session.startRunning() } }
            engine.onEvent?(.failed(error?.localizedDescription ?? "The camera stopped."))
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    static var hasUltraWide: Bool { AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) != nil }

    private static func camera(_ lens: Lens) -> AVCaptureDevice? {
        if lens == .ultrawide, let device = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) { return device }
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    // MARK: Setting up

    /// Points the session at the chosen lens at 1920 by 1080, as near the
    /// frame rate as the camera allows, and reads back what it was set to.
    func configure(lens: Lens, fps: Int) async throws -> Configured {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try self.configureNow(lens: lens, fps: fps)) } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func configureNow(lens: Lens, fps: Int) throws -> Configured {
        guard let device = Self.camera(lens) else { throw CameraFailure.noCamera }
        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        if let old = videoInput { session.removeInput(old) }
        videoInput = nil
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { session.commitConfiguration(); throw CameraFailure.cannotUse }
        session.addInput(input)
        videoInput = input
        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else { session.commitConfiguration(); throw CameraFailure.cannotUse }
            session.addOutput(output)
        }
        // The system stops a take itself with a gigabyte left; the app also checks, and says why.
        output.minFreeDiskSpaceLimit = VideoSessionStore.stopBelowFreeBytes
        let applied = Self.choose(format: device, fps: fps)
        session.commitConfiguration()

        var codec = "unknown"
        var bitRate: Int?
        if let connection = output.connection(with: .video) {
            // Only what the output says it supports is asked for; otherwise its own defaults stay.
            let keys = output.supportedOutputSettingsKeys(for: connection)
            var wanted: [String: Any] = [:]
            if keys.contains(AVVideoCodecKey), output.availableVideoCodecTypes.contains(.hevc) { wanted[AVVideoCodecKey] = AVVideoCodecType.hevc }
            if keys.contains(AVVideoCompressionPropertiesKey), wanted[AVVideoCodecKey] != nil {
                wanted[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: VideoRules.videoBitRate(fps: applied.fps)]
            }
            if !wanted.isEmpty { output.setOutputSettings(wanted, for: connection) }
            let read = output.outputSettings(for: connection)
            codec = Self.codecName(read[AVVideoCodecKey]) ?? Self.codecName(output.availableVideoCodecTypes.first) ?? "unknown"
            bitRate = (read[AVVideoCompressionPropertiesKey] as? [String: Any])?[AVVideoAverageBitRateKey] as? Int
            connection.preferredVideoStabilizationMode = .off // on a tripod it only costs delay and heat
        }
        if !session.isRunning { session.startRunning() }
        let kind = device.deviceType == .builtInUltraWideCamera ? "ultrawide" : "wide"
        return Configured(settings: VideoSettings(width: applied.width, height: applied.height, fps: applied.fps, codec: codec,
                                                  videoBitRate: bitRate, audio: true, lens: kind),
                          device: DeviceBox(device: device))
    }

    /// The 1080p format that holds `fps` (else 30), preferring plain 8-bit video; sets it on the device.
    private static func choose(format device: AVCaptureDevice, fps: Int) -> (width: Int, height: Int, fps: Int) {
        for rate in Set([fps, 30]).sorted(by: >) where rate <= fps {
            let candidates = device.formats.filter { format in
                let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return size.width == 1920 && size.height == 1080
                    && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(rate) && Double(rate) <= $0.maxFrameRate }
            }
            let eightBit = candidates.first { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
            guard let format = eightBit ?? candidates.first, (try? device.lockForConfiguration()) != nil else { continue }
            device.activeFormat = format
            let duration = CMTime(value: 1, timescale: CMTimeScale(rate))
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
            return (1920, 1080, rate)
        }
        // No 1080p format: whatever the camera is on, reported as it is.
        let size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let rate = Int((1 / max(device.activeVideoMinFrameDuration.seconds, 0.001)).rounded())
        return (Int(size.width), Int(size.height), rate)
    }

    private static func codecName(_ value: Any?) -> String? {
        let raw = (value as? AVVideoCodecType)?.rawValue ?? (value as? String)
        switch raw {
        case "hvc1": return "hevc"
        case "avc1": return "h264"
        case let other?: return other
        case nil: return nil
        }
    }

    /// A new session: the rotation is read again at its first take.
    func beginSession() { queue.async { self.angle = nil } }

    // MARK: Taking

    /// Starts one take in `url`, with the built-in microphone.
    func startRecording(to url: URL) {
        queue.async {
            do {
                try self.addMicrophone()
                guard let connection = self.output.connection(with: .video), let device = self.videoInput?.device else {
                    throw CameraFailure.cannotUse
                }
                if self.angle == nil {
                    self.angle = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil).videoRotationAngleForHorizonLevelCapture
                }
                if let angle = self.angle, connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
                self.output.startRecording(to: url, recordingDelegate: self)
            } catch {
                self.onEvent?(.failed(error.localizedDescription))
                self.onEvent?(.finished(url, Failure(text: error.localizedDescription, diskFull: false, interrupted: false)))
            }
        }
    }

    func stopRecording() {
        queue.async { if self.output.isRecording { self.output.stopRecording() } }
    }

    /// Stops the camera and lets go of the microphone.
    func teardown() {
        queue.async {
            if self.output.isRecording { self.output.stopRecording() }
            if self.session.isRunning { self.session.stopRunning() }
            if let audio = self.audioInput {
                self.session.beginConfiguration()
                self.session.removeInput(audio)
                self.session.commitConfiguration()
                self.audioInput = nil
            }
        }
    }

    /// The microphone joins only at Start, so dictation before it has the microphone to itself.
    private func addMicrophone() throws {
        guard audioInput == nil, let microphone = AVCaptureDevice.default(for: .audio) else { return }
        let input = try AVCaptureDeviceInput(device: microphone)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { return }
        session.addInput(input)
        audioInput = input
    }

    // MARK: AVCaptureFileOutputRecordingDelegate

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        onEvent?(.started(fileURL))
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection],
                    error: (any Error)?) {
        let failure = error.map { error -> Failure in
            let error = error as NSError
            return Failure(text: error.localizedDescription, diskFull: error.code == AVError.diskFull.rawValue,
                           interrupted: error.code == AVError.sessionWasInterrupted.rawValue)
        }
        onEvent?(.finished(outputFileURL, failure))
    }
}

/// What a video session does, decided on the main actor: when a take starts
/// and why it ended. Only Stop ends the session; anything else saves the take,
/// and a new one starts by itself when the camera is available with the app in front.
@MainActor @Observable
final class VideoRecorder {
    enum Phase: Equatable {
        case preparing, ready
        /// Start was pressed; the camera has not begun the first take.
        case starting
        case recording
        case finishing
        case saved
        /// Stop with nothing recorded: no session was kept.
        case nothingRecorded
        case unavailable(String)
    }

    private(set) var phase = Phase.preparing
    /// What happened to the last take, or why recording waits.
    private(set) var notice: String?
    private(set) var settings: VideoSettings?
    private(set) var device: DeviceBox?
    private(set) var saved: VideoSessionRecord?
    /// Bytes on disk for this session so far.
    private(set) var sizeBytes: Int64 = 0
    private(set) var freeBytes: Int64?
    private(set) var battery: Int?
    /// When the current take began, for the clock; nil between takes.
    private(set) var takeStartedAt: Date?
    private(set) var recordedSeconds = 0.0
    private(set) var sessionId: String?
    var lens = CameraEngine.Lens.wide
    let hasUltraWide = CameraEngine.hasUltraWide

    @ObservationIgnored let engine = CameraEngine()
    @ObservationIgnored private let center: VideoSessionCenter
    @ObservationIgnored private var takeIndex: Int?
    @ObservationIgnored private var takeURL: URL?
    @ObservationIgnored private var askedAt = Date()
    @ObservationIgnored private var pendingEnd: VideoEndedBy?
    @ObservationIgnored private var stopAsked = false
    @ObservationIgnored private var engineInterrupted = false
    @ObservationIgnored private var interruption: (text: String, background: Bool)?
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var emptyTakes = 0
    @ObservationIgnored private var closedBytes: Int64 = 0
    @ObservationIgnored private var lastThermal = ProcessInfo.ThermalState.nominal
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var work: BackgroundWork?

    init(center: VideoSessionCenter) {
        self.center = center
        engine.onEvent = { [weak self] event in Task { @MainActor in self?.handle(event) } }
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateBattery()
    }

    // MARK: Before Start

    func prepare() async {
        updateRoom()
        guard await Self.authorize(.video) else {
            phase = .unavailable("Allow the camera for this app in Settings to record a video session.")
            return
        }
        await configure()
    }

    func chooseLens(_ lens: CameraEngine.Lens) async {
        self.lens = lens
        await configure()
    }

    private func configure() async {
        do {
            let configured = try await engine.configure(lens: lens, fps: center.fps)
            settings = configured.settings
            device = configured.device
            phase = .ready
        } catch {
            phase = .unavailable((error as? LocalizedError)?.errorDescription ?? "The camera could not start.")
        }
    }

    private static func authorize(_ media: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: media) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: media)
        default: false
        }
    }

    // MARK: A session

    /// The session's record is committed before the screen says recording.
    func start() async {
        guard phase == .ready, let planned = settings else { return }
        phase = .starting
        guard await Self.authorize(.audio) else {
            phase = .ready
            notice = "Allow the microphone for this app in Settings to record sound with the video."
            return
        }
        do {
            let record = try center.begin(settings: planned)
            sessionId = record.id
            stopAsked = false
            closing = false
            emptyTakes = 0
            closedBytes = 0
            recordedSeconds = 0
            sizeBytes = 0
            pendingEnd = nil
            notice = nil
            center.isRecording = true
            engine.beginSession()
            UIApplication.shared.isIdleTimerDisabled = true
            watch()
            Task {
                // The place never delays recording: it is added if it arrives while the session is open.
                if let place = await LocationProvider.current(timeout: .seconds(10)) { center.store.setLocation(record.id, place) }
            }
            try startTake()
        } catch {
            notice = (error as? LocalizedError)?.errorDescription ?? "Recording did not start."
            if sessionId != nil { await finishSession() } else { phase = .ready }
        }
    }

    /// Stop: the only thing that ends a session.
    func stop() {
        guard phase == .starting || phase == .recording else { return }
        stopAsked = true
        if takeIndex != nil {
            pendingEnd = .stop
            engine.stopRecording()
        } else if !closing {
            Task { await finishSession() }
        }
    }

    /// Leaves the setup screen without a session.
    func close() {
        guard sessionId == nil else { return }
        engine.teardown()
        stopWatching()
    }

    private func startTake() throws {
        guard let id = sessionId else { return }
        let (index, url) = try center.store.openTake(id)
        takeIndex = index
        takeURL = url
        pendingEnd = nil
        interruption = nil
        askedAt = Date()
        engine.startRecording(to: url)
    }

    private func handle(_ event: CameraEngine.Event) {
        switch event {
        case .started(let url):
            guard url == takeURL else { return }
            phase = .recording
            takeStartedAt = Date()
            notice = nil
            // Readable while the phone is locked after its first unlock; the folder says so too, and this makes sure of the file.
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        case .finished(let url, let failure):
            guard url == takeURL, let id = sessionId, let index = takeIndex else { return }
            let ended = reason(for: failure)
            let started = takeStartedAt ?? askedAt
            takeIndex = nil
            takeURL = nil
            takeStartedAt = nil
            closing = true
            Task { await closeTake(id: id, index: index, started: started, ended: ended, failure: failure) }
        case .interrupted(let text, let background):
            engineInterrupted = true
            interruption = (text, background)
            if takeIndex != nil { notice = "Paused: \(text). It starts again by itself." }
        case .interruptionEnded:
            engineInterrupted = false
            emptyTakes = 0
            resumeIfPossible()
        case .failed(let text):
            if takeIndex == nil { notice = text }
        }
    }

    private func reason(for failure: CameraEngine.Failure?) -> VideoEndedBy {
        if let pendingEnd { return pendingEnd }
        if UIApplication.shared.applicationState != .active || interruption?.background == true { return .background }
        if interruption != nil || failure?.interrupted == true { return .interrupted }
        if failure?.diskFull == true { return .storage }
        return failure == nil ? .interrupted : .error
    }

    /// Saves the finished take (a take that ended with an error still keeps
    /// its file when one exists), then goes on: a new take, or the end.
    private func closeTake(id: String, index: Int, started: Date, ended: VideoEndedBy, failure: CameraEngine.Failure?) async {
        let take = try? await center.store.closeTake(id, index: index, startedAt: started, endedBy: ended)
        if let take {
            emptyTakes = 0
            closedBytes += take.bytes
            recordedSeconds += take.durationSeconds
            if ended != .stop {
                center.store.addEvent(id, kind: "take-ended", detail: "\(ended.rawValue): \(failure?.text ?? interruption?.text ?? "the take ended")")
            }
        } else {
            emptyTakes += 1
        }
        sizeBytes = closedBytes
        closing = false
        work?.end()
        work = nil
        if stopAsked {
            await finishSession()
        } else {
            notice = Self.sentence(for: ended)
            resumeIfPossible()
        }
    }

    private static func sentence(for reason: VideoEndedBy) -> String {
        switch reason {
        case .background: "The app left the screen, so that take was saved. A new one starts when you are back."
        case .interrupted: "The camera was interrupted and that take was saved. A new one starts by itself."
        case .thermal: "The iPhone got too hot, so that take was saved. Recording starts again when it cools."
        case .storage: "The iPhone is almost out of room, so that take was saved. Tap Stop to save the session."
        case .error: "The camera stopped, so that take was saved. A new one starts by itself."
        case .stop, .recovered: ""
        }
    }

    /// A new take starts when the camera is available again, the app is in
    /// front, the iPhone is not too hot and there is room.
    private func resumeIfPossible() {
        guard phase == .recording || phase == .starting, takeIndex == nil, !closing, !stopAsked, sessionId != nil else { return }
        guard UIApplication.shared.applicationState == .active, !engineInterrupted else { return }
        guard ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else {
            notice = "Paused: the iPhone is hot. Recording starts again when it cools."
            return
        }
        updateRoom()
        if let free = freeBytes, free < VideoSessionStore.startNeedsFreeBytes {
            notice = "Paused: the iPhone is almost out of room. Tap Stop to save the session."
            return
        }
        guard emptyTakes < 5 else {
            notice = "The camera is not answering. Tap Stop to save the session."
            return
        }
        do { try startTake() } catch { notice = (error as? LocalizedError)?.errorDescription ?? "A new take could not start." }
    }

    private func finishSession() async {
        guard let id = sessionId else { return }
        phase = .finishing
        stopWatching()
        engine.teardown()
        sessionId = nil
        let record = await center.finish(id)
        center.isRecording = false
        UIApplication.shared.isIdleTimerDisabled = false
        saved = record
        phase = record == nil ? .nothingRecorded : .saved
    }

    // MARK: Watching the phone

    /// The take being written, plus every closed one.
    func elapsed(at date: Date) -> Double {
        recordedSeconds + (takeStartedAt.map { max(0, date.timeIntervalSince($0)) } ?? 0)
    }

    private func updateRoom() { freeBytes = center.store.freeBytes() }

    private func updateBattery() {
        let level = UIDevice.current.batteryLevel
        battery = level < 0 ? nil : Int((level * 100).rounded())
    }

    private func watch() {
        let notifications = NotificationCenter.default
        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (VideoRecorder) -> Void) {
            observers.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in if let self { action(self) } }
            })
        }
        // The camera is not available to an app that is not in front: the take is saved here, in the time iOS gives.
        observe(UIApplication.didEnterBackgroundNotification) { recorder in
            guard recorder.takeIndex != nil else { return }
            recorder.work = BackgroundWork("Save video take")
            recorder.pendingEnd = .background
            recorder.engine.stopRecording()
        }
        observe(UIApplication.didBecomeActiveNotification) { recorder in
            recorder.emptyTakes = 0
            recorder.resumeIfPossible()
        }
        observe(ProcessInfo.thermalStateDidChangeNotification) { recorder in recorder.thermalChanged() }
        observe(UIDevice.batteryLevelDidChangeNotification) { recorder in recorder.updateBattery() }
        ticker = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.tick(tick)
                tick += 1
            }
        }
    }

    private func stopWatching() {
        ticker?.cancel()
        ticker = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    private func thermalChanged() {
        let state = ProcessInfo.processInfo.thermalState
        defer { lastThermal = state }
        guard let id = sessionId else { return }
        if state.rawValue >= ProcessInfo.ThermalState.serious.rawValue, state != lastThermal {
            center.store.addEvent(id, kind: "thermal", detail: state == .critical ? "critical" : "serious")
        }
        if state == .critical, takeIndex != nil {
            pendingEnd = .thermal
            engine.stopRecording()
        }
        resumeIfPossible()
    }

    private func tick(_ count: Int) {
        guard sessionId != nil else { return }
        if let url = takeURL, let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value {
            sizeBytes = closedBytes + size
        }
        // The first take has this long to begin before the session gives up on the camera.
        if phase == .starting, Date().timeIntervalSince(askedAt) > 15, takeIndex != nil {
            notice = "The camera did not start. Tap Stop to leave."
        }
        guard count % 5 == 0 else { return }
        updateRoom()
        if let free = freeBytes, free < VideoSessionStore.stopBelowFreeBytes, takeIndex != nil, pendingEnd == nil {
            pendingEnd = .storage
            engine.stopRecording()
        }
        if takeIndex == nil { resumeIfPossible() }
    }
}
#endif
