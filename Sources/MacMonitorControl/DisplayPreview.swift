import AppKit
import AVFoundation
import Combine
import CoreGraphics
import OSLog
import ScreenCaptureKit

/// Local, video-only preview of a physical display. Closing the panel stops the stream.
@MainActor
final class DisplayPreview: NSObject, ObservableObject, NSWindowDelegate, SCStreamOutput, SCStreamDelegate {
    @Published private(set) var isStarting = false
    @Published private(set) var displayID: CGDirectDisplayID?
    @Published var error: String?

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

    func start(display id: CGDirectDisplayID, name: String) async {
        guard !isStarting, stream == nil else { return }
        error = nil
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            error = "Allow MacMonitorControl in System Settings → Privacy & Security → Screen Recording, then reopen the app."
            return
        }

        isStarting = true
        defer { isStarting = false }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == id }),
                  display.width > 0, display.height > 0 else {
                error = "The selected display is no longer available for preview."
                return
            }

            let ownPID = ProcessInfo.processInfo.processIdentifier
            let filter = SCContentFilter(display: display,
                                         excludingApplications: content.applications.filter { $0.processID == ownPID },
                                         exceptingWindows: [])
            let config = SCStreamConfiguration()
            let scale = min(1, 960 / Double(max(display.width, display.height)))
            config.width = max(2, Int(Double(display.width) * scale) / 2 * 2)
            config.height = max(2, Int(Double(display.height) * scale) / 2 * 2)
            config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.capturesAudio = false
            config.showsCursor = false

            let preview = NSPanel(
                contentRect: CGRect(x: 0, y: 0, width: CGFloat(config.width) / 2, height: CGFloat(config.height) / 2),
                styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                backing: .buffered, defer: false
            )
            preview.isReleasedWhenClosed = false
            preview.hidesOnDeactivate = false
            preview.level = .floating
            preview.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            preview.title = "\(name) · Picture in Picture"
            preview.contentMinSize = CGSize(width: 160, height: 100)
            preview.delegate = self
            let view = PreviewVideoView()
            view.wantsLayer = true
            preview.contentView = view
            videoLayer = view.videoLayer

            let capture = SCStream(filter: filter, configuration: config, delegate: self)
            try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
            stream = capture
            try await capture.startCapture()
            guard stream === capture else { return }
            guard DisplaySystem.onlineIDs().contains(id) else {
                stop()
                error = "The selected display disconnected before the preview opened."
                return
            }

            panel = preview
            displayID = id
            preview.center()
            preview.orderFrontRegardless()
            Self.log.notice("Opened preview for display \(id)")
        } catch {
            stop()
            self.error = "Couldn’t start the display preview. \(error.localizedDescription)"
        }
    }

    func stop() {
        let capture = stream
        stream = nil
        displayID = nil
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
