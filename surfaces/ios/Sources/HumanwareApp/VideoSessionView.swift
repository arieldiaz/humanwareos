#if os(iOS)
import AVFoundation
import HumanwareKit
import SwiftUI
import UIKit

/// The camera's own screens, frames 23.2 to 23.5: set up over the live
/// preview, recording, dimmed on the tripod, and Saved. Presented full
/// screen from Actions; only Cancel (before Start) and Done (after Stop) leave it.
struct VideoSessionView: View {
    let center: VideoSessionCenter
    let leave: () -> Void
    @State private var recorder: VideoRecorder
    @State private var lastTouch = Date()
    @State private var dimmed = false
    @State private var dimmer = ScreenDimmer()
    @Environment(\.scenePhase) private var scenePhase

    /// After this long without a touch the screen goes black and dim.
    static let dimAfter: TimeInterval = 20

    init(center: VideoSessionCenter, leave: @escaping () -> Void) {
        self.center = center
        self.leave = leave
        _recorder = State(initialValue: VideoRecorder(center: center))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch recorder.phase {
            case .saved, .nothingRecorded:
                VideoSavedView(center: center, record: recorder.saved, done: leave)
            default:
                camera
            }
        }
        .preferredColorScheme(recorder.phase == .saved ? nil : .dark)
        .task { await recorder.prepare() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { wake(touching: false) } }
        .onChange(of: recorder.phase) { _, phase in if phase != .recording { wake(touching: false) } }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            guard recorder.phase == .recording, !dimmed, Date().timeIntervalSince(lastTouch) >= Self.dimAfter else { return }
            dimmed = true
            dimmer.dim()
        }
        .onDisappear {
            dimmer.restore()
            recorder.close()
        }
    }

    private var camera: some View {
        ZStack {
            CameraPreview(session: recorder.engine.session, device: recorder.device).ignoresSafeArea()
            LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .center).ignoresSafeArea()
            LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom).ignoresSafeArea()
            switch recorder.phase {
            case .recording, .starting, .finishing: recording
            default: setup
            }
            if dimmed { dimmedScreen }
        }
        // Any touch counts as someone being there; the buttons still get theirs.
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in lastTouch = Date() })
        .foregroundStyle(.white)
    }

    // MARK: 23.2 Set up

    private var setup: some View {
        VStack {
            HStack {
                Button("Cancel") { leave() }.padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.4), in: Capsule())
                Spacer()
                Pill(text: roomText)
            }
            .padding(.horizontal)
            Spacer()
            VStack(spacing: 14) {
                if case .unavailable(let why) = recorder.phase {
                    Text(why).font(.callout).multilineTextAlignment(.center)
                } else {
                    if recorder.hasUltraWide {
                        HStack {
                            Text("Lens").font(.subheadline)
                            Spacer()
                            Picker("Lens", selection: Binding(get: { recorder.lens }, set: { lens in Task { await recorder.chooseLens(lens) } })) {
                                Text(".5").tag(CameraEngine.Lens.ultrawide)
                                Text("1×").tag(CameraEngine.Lens.wide)
                            }
                            .pickerStyle(.segmented).frame(width: 130)
                        }
                    }
                    HStack {
                        Text("1080p · about \(VideoRules.sizeText(VideoRules.bytesPerHour(fps: center.fps))) an hour")
                        Spacer()
                        Text("Sends on Wi-Fi")
                    }
                    .font(.footnote).foregroundStyle(.white.opacity(0.85))
                    if let notice = recorder.notice { Text(notice).font(.footnote).foregroundStyle(.orange) }
                    Button { Task { await recorder.start() } } label: {
                        Label("Start", systemImage: "record.circle").font(.title3.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(recorder.phase != .ready)
                }
            }
            .padding()
        }
    }

    private var roomText: String {
        let room = recorder.freeBytes.map { VideoRules.roomText(freeBytes: $0, fps: center.fps) } ?? "Room unknown"
        return recorder.battery.map { room + " · \($0)%" } ?? room
    }

    // MARK: 23.3 Recording

    private var recording: some View {
        VStack {
            HStack {
                TimelineView(.periodic(from: .now, by: 1)) { moment in
                    HStack(spacing: 8) {
                        Circle().fill(.red).frame(width: 9, height: 9)
                        Text(VideoRules.clockText(recorder.elapsed(at: moment.date))).monospacedDigit()
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.4), in: Capsule())
                }
                Spacer()
                Pill(text: ([VideoRules.sizeText(recorder.sizeBytes), recorder.battery.map { "\($0)%" }] as [String?]).compactMap { $0 }.joined(separator: " · "))
            }
            .padding(.horizontal)
            Spacer()
            VStack(spacing: 14) {
                if let notice = recorder.notice { Text(notice).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center) }
                HStack {
                    Text("\(recorder.settings?.fps ?? center.fps) a second")
                    Spacer()
                    Text("Screen dims in \(Int(Self.dimAfter)) s")
                }
                .font(.footnote).foregroundStyle(.white.opacity(0.85))
                Button { recorder.stop() } label: {
                    Label("Stop", systemImage: "stop.fill").font(.title3.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent).tint(.red)
                .disabled(recorder.phase == .finishing)
            }
            .padding()
        }
    }

    // MARK: 23.4 On the tripod

    private var dimmedScreen: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 8) {
                TimelineView(.periodic(from: .now, by: 1)) { moment in
                    HStack(spacing: 8) {
                        Circle().fill(.red).frame(width: 7, height: 7)
                        Text(VideoRules.clockText(recorder.elapsed(at: moment.date))).monospacedDigit().font(.title3)
                    }
                }
                Text("Recording. Tap to wake.").font(.footnote)
            }
            .foregroundStyle(.white.opacity(0.5))
        }
        .contentShape(Rectangle())
        .onTapGesture { wake(touching: true) }
        .accessibilityLabel("Recording. Tap to wake.")
    }

    /// Brightness comes back when the screen wakes, the session ends or the app leaves the screen.
    private func wake(touching: Bool) {
        if touching { lastTouch = Date() }
        dimmed = false
        dimmer.restore()
    }
}

/// A small capsule of text on the viewfinder.
private struct Pill: View {
    let text: String
    var body: some View {
        Text(text).font(.subheadline.weight(.medium)).padding(.horizontal, 14).padding(.vertical, 8)
            .background(.black.opacity(0.4), in: Capsule())
    }
}

/// Keeps the brightness the owner had, to put it back.
@MainActor
final class ScreenDimmer {
    private var saved: CGFloat?

    private var screen: UIScreen? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
    }

    func dim() {
        guard saved == nil, let screen else { return }
        saved = screen.brightness
        screen.brightness = 0.03
    }

    func restore() {
        guard let value = saved, let screen else { return }
        screen.brightness = value
        saved = nil
    }
}

// MARK: - The live picture

/// What the back camera sees, upright however the phone is held.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let device: DeviceBox?

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        if let device { view.follow(device.device) }
    }
}

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    /// The view's layer is always this kind (`layerClass`); the fallback only keeps the type honest.
    var previewLayer: AVCaptureVideoPreviewLayer { layer as? AVCaptureVideoPreviewLayer ?? AVCaptureVideoPreviewLayer() }
    private var coordinator: AVCaptureDevice.RotationCoordinator?
    private var observation: NSKeyValueObservation?
    private var followed: AVCaptureDevice?

    /// The preview turns with the phone, so the horizon stays level.
    func follow(_ device: AVCaptureDevice) {
        guard device !== followed else { return }
        followed = device
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        self.coordinator = coordinator
        apply(coordinator.videoRotationAngleForHorizonLevelPreview)
        observation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] _, change in
            guard let angle = change.newValue else { return }
            Task { @MainActor in self?.apply(angle) }
        }
    }

    private func apply(_ angle: CGFloat) {
        guard let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }
}

// MARK: - 23.5 Saved

/// After Stop: what was recorded, the label and the note. Done is optional;
/// the session sends either way, and its manifest waits only while this shows.
struct VideoSavedView: View {
    let center: VideoSessionCenter
    let record: VideoSessionRecord?
    let done: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var released = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let record {
                        if let first = record.takes.first {
                            TakeStill(url: center.store.takeURL(record.id, first.index))
                        }
                        facts(record)
                        VideoNoteFields(center: center, id: record.id, canDictate: true)
                        status
                    } else {
                        Text("Nothing was recorded, so no session was kept.").foregroundStyle(.secondary)
                    }
                }
                .padding()
            }
            .navigationTitle(record == nil ? "Nothing recorded" : "Session saved")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { finish() } } }
        }
        .background(Color(.systemBackground))
        .task { if let id = record?.id { center.hold(id) } }
        // Leaving the app releases the manifest too. Only the background counts: a permission prompt for dictation makes the app inactive.
        .onChange(of: scenePhase) { _, phase in if phase == .background { release() } }
        .onDisappear { release() }
        .interactiveDismissDisabled()
    }

    private func facts(_ record: VideoSessionRecord) -> some View {
        VStack(spacing: 0) {
            Row(title: "Recorded", value: record.startedDate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "")
            Divider()
            Row(title: "Length", value: VideoRules.durationText(record.recordedSeconds))
            Divider()
            Row(title: "Size", value: VideoRules.sizeText(record.totalBytes) + " · " + VideoRules.takesText(record.takes.count))
            if record.missedSeconds >= 5 {
                Divider()
                Row(title: "Not recorded", value: VideoRules.durationText(record.missedSeconds))
            }
        }
        .padding(.horizontal).background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var status: some View {
        Label(center.paired
              ? "Sends by itself on Wi-Fi with the private network on."
              : "This iPhone is not paired with your mini yet, so the session waits here until it is.",
              systemImage: center.paired ? "wifi" : "link.badge.plus")
            .font(.footnote).foregroundStyle(.secondary)
    }

    private func finish() {
        release()
        done()
    }

    private func release() {
        guard !released, let id = record?.id else { return }
        released = true
        center.release(id)
    }

    private struct Row: View {
        let title: String
        let value: String
        var body: some View {
            HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary) }.padding(.vertical, 11)
        }
    }
}

/// The first frame of the first take, to tell sessions apart.
private struct TakeStill: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color.secondary.opacity(0.15).overlay { Image(systemName: "video").foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity).frame(height: 190).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityHidden(true)
        .task {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 800, height: 800)
            if let result = try? await generator.image(at: .zero) { image = UIImage(cgImage: result.image) }
        }
    }
}
#endif
