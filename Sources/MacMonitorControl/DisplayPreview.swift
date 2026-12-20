import AppKit
import AVFoundation
import Combine
import CoreGraphics
import OSLog
import ScreenCaptureKit
import SwiftUI

/// Local, video-only preview of a display or application window. Closing the panel stops the stream.
@MainActor
final class DisplayPreview: NSObject, ObservableObject, NSWindowDelegate, SCStreamOutput, SCStreamDelegate {
    @Published private(set) var isStarting = false
    @Published private(set) var displayID: CGDirectDisplayID?
    @Published private(set) var isOpen = false
    @Published private(set) var isLoadingWindows = false
    @Published private(set) var windows: [WindowChoice] = []
    @Published var error: String?

    struct WindowChoice: Identifiable {
        let id: CGWindowID
        let processID: pid_t
        let name: String
    }

    private static let log = Logger(subsystem: "local.macmonitorcontrol.app", category: "DisplayPreview")
    private var stream: SCStream?
    private var panel: NSPanel?
    private var videoLayer: AVSampleBufferDisplayLayer?
    private var hasFrame = false
    private var screenChanges: AnyCancellable?

    override init() {
        super.init()
        screenChanges = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let id = self.displayID, !DisplaySystem.onlineIDs().contains(id) else { return }
                self.stop()
            }
    }

    func loadWindows() async {
        guard !isLoadingWindows else { return }
        error = nil
        windows = []
        guard requestCaptureAccess() else { return }
        isLoadingWindows = true
        defer { isLoadingWindows = false }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            windows = content.windows.compactMap { window in
                guard window.windowLayer == 0, window.isOnScreen,
                      window.frame.width > 0, window.frame.height > 0,
                      let owner = window.owningApplication,
                      owner.processID != ProcessInfo.processInfo.processIdentifier else { return nil }
                let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return WindowChoice(id: window.windowID, processID: owner.processID,
                                    name: title.isEmpty ? owner.applicationName : "\(owner.applicationName) · \(title)")
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch {
            self.error = "Couldn’t list windows for preview. \(error.localizedDescription)"
        }
    }

    func start(display id: CGDirectDisplayID, name: String) async {
        await start(displayID: id, name: name) { content in
            guard let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let filter = SCContentFilter(display: display,
                                         excludingApplications: content.applications.filter { $0.processID == ownPID },
                                         exceptingWindows: [])
            return (filter, CGSize(width: display.width, height: display.height))
        }
    }

    func start(window choice: WindowChoice) async {
        await start(displayID: nil, name: choice.name) { content in
            guard let window = content.windows.first(where: {
                $0.windowID == choice.id && $0.owningApplication?.processID == choice.processID
            }) else { return nil }
            return (SCContentFilter(desktopIndependentWindow: window), window.frame.size)
        }
    }

    private func requestCaptureAccess() -> Bool {
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            error = "Allow MacMonitorControl in System Settings → Privacy & Security → Screen Recording, then reopen the app."
            return false
        }
        return true
    }

    private func start(
        displayID id: CGDirectDisplayID?, name: String,
        source: (SCShareableContent) -> (SCContentFilter, CGSize)?
    ) async {
        guard !isStarting, stream == nil else { return }
        error = nil
        guard requestCaptureAccess() else { return }
        isStarting = true
        defer { isStarting = false }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let (filter, size) = source(content), size.width > 0, size.height > 0 else {
                error = "The selected source is no longer available for preview."
                return
            }
            let config = SCStreamConfiguration()
            let scale = min(1, 960 / Double(max(size.width, size.height)))
            config.width = max(2, Int(Double(size.width) * scale) / 2 * 2)
            config.height = max(2, Int(Double(size.height) * scale) / 2 * 2)
            config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.capturesAudio = false
            config.showsCursor = false

            let preview = NSPanel(
                contentRect: CGRect(x: 0, y: 0, width: CGFloat(config.width) / 2, height: CGFloat(config.height) / 2 + 36),
                styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                backing: .buffered, defer: false
            )
            preview.isReleasedWhenClosed = false
            preview.hidesOnDeactivate = false
            preview.level = .floating
            preview.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            preview.title = "\(name) · Picture in Picture"
            preview.contentMinSize = CGSize(width: 280, height: 180)
            preview.delegate = self
            let view = PreviewVideoView()
            view.wantsLayer = true
            preview.contentView = NSHostingView(rootView: PreviewPanelContent(
                video: view, source: CGSize(width: config.width, height: config.height)
            ))
            videoLayer = view.videoLayer

            let capture = SCStream(filter: filter, configuration: config, delegate: self)
            try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
            stream = capture
            try await capture.startCapture()
            guard stream === capture else { return }
            if let id, !DisplaySystem.onlineIDs().contains(id) {
                stop()
                error = "The selected display disconnected before the preview opened."
                return
            }

            panel = preview
            displayID = id
            isOpen = true
            preview.center()
            preview.orderFrontRegardless()
            Self.log.notice("Opened \(id == nil ? "window" : "display", privacy: .public) preview")
        } catch {
            stop()
            self.error = "Couldn’t start the display preview. \(error.localizedDescription)"
        }
    }

    func stop() {
        let capture = stream
        stream = nil
        displayID = nil
        isOpen = false
        hasFrame = false
        videoLayer = nil
        let preview = panel
        panel = nil
        preview?.delegate = nil
        preview?.close()
        if let capture { Task { try? await capture.stopCapture() } }
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil
        stop()
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.imageBuffer != nil else { return }
        MainActor.assumeIsolated {
            // ScreenCaptureKit delivers this output on the main queue configured above.
            guard self.stream === stream, let renderer = videoLayer?.sampleBufferRenderer,
                  renderer.isReadyForMoreMediaData else { return }
            renderer.enqueue(sample)
            if !hasFrame {
                hasFrame = true
                Self.log.notice("Received the first preview frame")
            }
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.stream === stream else { return }
            self.stop()
            self.error = "The display preview stopped. \(error.localizedDescription)"
        }
    }
}

private final class PreviewVideoView: NSView {
    let videoLayer = AVSampleBufferDisplayLayer()

    override func makeBackingLayer() -> CALayer {
        videoLayer.videoGravity = .resizeAspect
        videoLayer.backgroundColor = NSColor.black.cgColor
        videoLayer.preventsCapture = true
        return videoLayer
    }
}

struct PreviewTransform {
    var top = 0.0
    var bottom = 0.0
    var left = 0.0
    var right = 0.0
    var quarterTurns = 0

    func layout(source: CGSize, available: CGSize) -> (viewport: CGSize, video: CGSize, center: CGPoint) {
        let cropped = CGSize(width: source.width * (1 - left - right), height: source.height * (1 - top - bottom))
        let turned = quarterTurns.isMultiple(of: 2) ? cropped : CGSize(width: cropped.height, height: cropped.width)
        let scale = min(available.width / turned.width, available.height / turned.height)
        let viewport = CGSize(width: turned.width * scale, height: turned.height * scale)
        let offset = CGPoint(x: source.width * (left - right) / 2, y: source.height * (top - bottom) / 2)
            .applying(CGAffineTransform(rotationAngle: CGFloat(quarterTurns) * .pi / 2))
        return (viewport, CGSize(width: source.width * scale, height: source.height * scale),
                CGPoint(x: viewport.width / 2 - offset.x * scale, y: viewport.height / 2 - offset.y * scale))
    }
}

private struct PreviewPanelContent: View {
    let video: PreviewVideoView
    let source: CGSize
    @State private var transform = PreviewTransform()
    @State private var isCropping = false

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                let layout = transform.layout(source: source, available: proxy.size)
                PreviewVideoSurface(video: video)
                    .frame(width: layout.video.width, height: layout.video.height)
                    .rotationEffect(.degrees(Double(transform.quarterTurns) * 90))
                    .position(layout.center)
                    .frame(width: layout.viewport.width, height: layout.viewport.height, alignment: .topLeading)
                    .clipped()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(.black)

            if isCropping {
                VStack(spacing: 4) {
                    cropSlider("Top", value: $transform.top)
                    cropSlider("Bottom", value: $transform.bottom)
                    cropSlider("Left", value: $transform.left)
                    cropSlider("Right", value: $transform.right)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }

            HStack {
                Button(isCropping ? "Hide Crop" : "Crop") { isCropping.toggle() }
                Button("Rotate Left", systemImage: "rotate.left") {
                    transform.quarterTurns = (transform.quarterTurns + 3) % 4
                }
                .labelStyle(.iconOnly)
                .help("Rotate Left")
                Button("Rotate Right", systemImage: "rotate.right") {
                    transform.quarterTurns = (transform.quarterTurns + 1) % 4
                }
                .labelStyle(.iconOnly)
                .help("Rotate Right")
                Spacer()
                Button("Reset") { transform = PreviewTransform() }
            }
            .controlSize(.small)
            .padding(6)
        }
    }

    private func cropSlider(_ title: String, value: Binding<Double>) -> some View {
        HStack {
            Text(title).frame(width: 48, alignment: .leading)
            Slider(value: value, in: 0...0.45, step: 0.01) { Text(title) }
                .labelsHidden()
                .accessibilityValue(value.wrappedValue.formatted(.percent.precision(.fractionLength(0))))
            Text(value.wrappedValue.formatted(.percent.precision(.fractionLength(0))))
                .monospacedDigit()
                .frame(width: 38, alignment: .trailing)
        }
        .controlSize(.small)
    }
}

private struct PreviewVideoSurface: NSViewRepresentable {
    let video: PreviewVideoView

    func makeNSView(context: Context) -> PreviewVideoView { video }
    func updateNSView(_ nsView: PreviewVideoView, context: Context) {}
}
