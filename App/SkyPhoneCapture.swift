import Foundation

@MainActor enum SkyCaptureFactory {
    fileprivate(set) static var closing = 0
    #if canImport(ScreenCaptureKit) && os(iOS)
    @available(iOS 27, *)
    static var panel: SkyPanel? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard scenes.count == 1, let scene = scenes.first, scene.session.role == .windowApplication,
              scene.activationState != .unattached, UIScreen.screens.count == 1,
              scene.screen === UIScreen.main, scene.screen.mirrored == nil else { return nil }
        let direction: SkyOrientation
        switch scene.effectiveGeometry.interfaceOrientation {
        case .portrait: direction = .portrait
        case .landscapeLeft: direction = .landscapeRight
        case .landscapeRight: direction = .landscapeLeft
        default: return nil
        }
        let geometry = scene.effectiveGeometry
        let space = geometry.coordinateSpace, fixed = scene.screen.fixedCoordinateSpace
        guard !geometry.isInteractivelyResizing,
              let panel = SkyPanel(orientation:direction,native:scene.screen.nativeBounds.size,screen:scene.screen.bounds,
                                   scene:space.convert(space.bounds,to:scene.screen.coordinateSpace),
                                   pad:scene.traitCollection.userInterfaceIdiom == .pad),
              panel.matchesScene(space.bounds,fixed:fixed.bounds,convert:{ space.convert($0,to:fixed) })
        else { return nil }
        return panel
    }
    #endif
    static var available: Bool {
        #if canImport(ScreenCaptureKit) && os(iOS)
        if #available(iOS 27, *) { return SCContentSharingPicker.shared.isAvailable }
        #endif
        return false
    }

    static func make() throws -> any SkyScreenCapture {
        guard closing == 0 else { throw SkyIssue.screen }
        #if canImport(ScreenCaptureKit) && os(iOS)
        if #available(iOS 27, *), available { return SkyDisplayCapture() }
        #endif
        throw SkyIssue.unsupported
    }
}

#if canImport(ScreenCaptureKit) && os(iOS)
import UIKit
import CoreImage
import CoreMedia
import ImageIO
import os
@preconcurrency import ScreenCaptureKit

/// Uses the system display picker. A new capture instance is required after
/// any gap, picker change or stop. It never installs an audio stream output.
@available(iOS 27, *)
@MainActor private final class SkyDisplayCapture: NSObject, SkyScreenCapture, SCContentSharingPickerObserver {
    private var stream: SCStream?
    private var sink: DisplaySink?
    private var frame: ((Data,Double) -> Void)?
    private var ended: (() -> Void)?
    private var watchdog: Task<Void,Never>?
    private var active = false
    private nonisolated let invalidated = OSAllocatedUnfairLock(initialState:false)
    private nonisolated let selected = OSAllocatedUnfairLock(initialState:false)
    private var started = false
    private var receivedFrame = false
    private var forInput = false
    private let streamID = UUID()
    private var sample: SkyDisplaySample?
    private var panel: SkyPanel?
    private var discardThrough = -Double.infinity
    private(set) var failure: SkyIssue?

    func requireControlEvidence() throws {
        guard !active else { throw SkyIssue.changed }
        forInput = true
    }

    func discardSamples() {
        discardThrough = ProcessInfo.processInfo.systemUptime
        sample = nil
    }

    func checkSharing() throws {
        guard active, !invalidated.withLock({ $0 }), started, stream?.isCapturing == true,
              sink?.live == true, UIApplication.shared.isProtectedDataAvailable else { throw SkyIssue.displayExpired }
        guard let panel, panel == SkyCaptureFactory.panel else { throw SkyIssue.displayGeometry }
    }

    func controlSample() throws -> SkyDisplaySample {
        try checkSharing()
        guard forInput, sink?.valid == true, let sample else { throw SkyIssue.displayExpired }
        return sample
    }

    func awaitRender() async throws {
        // Allow the in-flight renderer to finish on a settling screen. Never
        // wait at the actual input boundary or re-date an idle image.
        for _ in 0..<25 {
            try checkSharing()
            if sink?.valid == true { return }
            try await Task.sleep(for:.milliseconds(20))
        }
        throw SkyIssue.displayExpired
    }

    func signature(of jpeg: Data) throws -> SkyDisplaySignature {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData,nil),
              let image = CGImageSourceCreateImageAtIndex(source,0,nil),
              let space = CGColorSpace(name:CGColorSpace.sRGB) else { throw SkyIssue.obscured }
        let w = SkyDisplaySignature.columns, h = SkyDisplaySignature.rows
        var rgba = [UInt8](repeating:0,count:w*h*4)
        try rgba.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data:raw.baseAddress,width:w,height:h,bitsPerComponent:8,
                                          bytesPerRow:w*4,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw SkyIssue.obscured }
            context.interpolationQuality = .high
            context.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        }
        return try SkyDisplaySignature(rgba:rgba)
    }

    func start(frame: @escaping (Data,Double) -> Void, ended: @escaping () -> Void) throws {
        let picker = SCContentSharingPicker.shared
        guard !active, picker.isAvailable, UIApplication.shared.applicationState == .active else { throw SkyIssue.screen }
        guard let panel = SkyCaptureFactory.panel else { throw SkyIssue.displayGeometry }
        self.panel = panel
        active = true
        self.frame = frame
        self.ended = ended
        var settings = SCContentSharingPickerConfiguration()
        settings.showsMicrophoneControl = false
        picker.defaultConfiguration = settings
        picker.add(self)
        picker.isActive = true
        picker.present(using:.display)
        watchdog = Task { [weak self] in
            let start = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
                guard let self, self.active else { return }
                if SkyCaptureFactory.panel != panel { self.abort(.displayGeometry); return }
                if (self.started && self.stream?.isCapturing != true) ||
                    (!self.receivedFrame && ProcessInfo.processInfo.systemUptime - start > 90) {
                    self.abort()
                    return
                }
            }
        }
    }

    private func abort(_ reason: SkyIssue? = nil) {
        failure = reason
        let notify = ended
        close()
        notify?()
    }

    func close() {
        guard active else { return }
        invalidated.withLock { $0 = true }
        active = false
        sample = nil
        panel = nil
        watchdog?.cancel()
        frame = nil
        ended = nil
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
        if let stream {
            SkyCaptureFactory.closing += 1
            Task {
                try? await stream.stopCapture()
                SkyCaptureFactory.closing -= 1
            }
        }
        stream = nil
        sink = nil
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        invalidated.withLock { $0 = true }
        Task { @MainActor in self.abort() }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        invalidated.withLock { $0 = true }
        Task { @MainActor in self.abort() }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        // A second selection can arrive without a stream while startCapture
        // is suspended. Invalidate synchronously, before any queued input.
        let first = selected.withLock { seen in
            defer { seen = true }
            return !seen
        }
        if !first || stream != nil { invalidated.withLock { $0 = true } }
        Task { @MainActor [self] in
            guard self.active else { return }
            guard !self.invalidated.withLock({ $0 }), self.stream == nil, filter.style == .display else {
                self.abort(.displayGeometry); return
            }
            let config = SCStreamConfiguration()
            config.capturesAudio = false
            let rect = filter.contentRect
            let scale = CGFloat(filter.pointPixelScale)
            guard let panel = self.panel, panel == SkyCaptureFactory.panel, rect.origin == .zero,
                  (1...4).contains(scale), let x = Int(exactly:rect.width * scale),
                  let y = Int(exactly:rect.height * scale),
                  (x == panel.width && y == panel.height) ||
                  (panel.orientation != .portrait && x == panel.height && y == panel.width)
            else { self.abort(.displayGeometry); return }
            // iOS defaults to the captured content's native resolution.
            // Keep it through metadata validation, then downsample the upright image.
            let sink = DisplaySink(panel:panel) { [weak self] data, time, issue in
                guard let self, self.active, !self.invalidated.withLock({ $0 }) else { return }
                guard let data else { self.abort(issue ?? .obscured); return }
                guard time > self.discardThrough else { return }
                guard self.started, self.stream?.isCapturing == true, self.sink?.live == true else { return }
                guard (0...1.5).contains(ProcessInfo.processInfo.systemUptime - time) else {
                    self.abort(.displayExpired); return
                }
                guard panel == SkyCaptureFactory.panel else { self.abort(.displayGeometry); return }
                if self.forInput {
                    if !self.receivedFrame && self.sink?.valid != true { return }
                    guard let signature = try? self.signature(of:data) else { self.abort(.obscured); return }
                    self.sample = SkyDisplaySample(stream:self.streamID,time:time,width:panel.width,height:panel.height,
                                                   jpeg:data,signature:signature,orientation:panel.orientation)
                }
                self.receivedFrame = true
                self.frame?(data,time)
            }
            let session = SCStream(filter:filter,configuration:config,delegate:sink)
            self.stream = session
            self.sink = sink
            do {
                try session.addStreamOutput(sink,type:.screen,sampleHandlerQueue:sink.queue)
                try await session.startCapture()
                guard self.active else { try? await session.stopCapture(); return }
                self.started = true
            } catch { self.abort() }
        }
    }
}

@available(iOS 27, *)
private final class DisplaySink: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label:"Sauger.display",qos:.userInitiated)
    private let send: @MainActor @Sendable (Data?,Double,SkyIssue?) -> Void
    private let context = CIContext(options:[.cacheIntermediates:false,.useSoftwareRenderer:true])
    private let revision = OSAllocatedUnfairLock(initialState:(received:0,rendered:0))
    private let revoked = OSAllocatedUnfairLock(initialState:false)
    private let panel: SkyPanel
    var live: Bool { !revoked.withLock { $0 } }
    var valid: Bool { live && revision.withLock { $0.received == $0.rendered } }
    // Accessed only on the serial sample queue.
    private var last = -Double.infinity
    private var orientation: Int?
    private var deferred: (CVPixelBuffer,Double,Int)?
    private var scheduled = false
    init(panel: SkyPanel,send: @escaping @MainActor @Sendable (Data?,Double,SkyIssue?) -> Void) {
        self.panel = panel
        self.send = send
    }
    private func stop(_ issue: SkyIssue = .displayExpired) {
        revoked.withLock { $0 = true }
        Task { @MainActor in send(nil,0,issue) }
    }
    func stream(_ stream: SCStream,didStopWithError error: Error) { stop() }
    private func contentRect(_ value: Any?) -> CGRect? {
        if let rect = value as? CGRect { return rect }
        guard let dictionary = value as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation:dictionary as CFDictionary)
    }
    func stream(_ stream: SCStream,didOutputSampleBuffer sample: CMSampleBuffer,of type: SCStreamOutputType) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false) as? [[SCStreamFrameInfo:Any]]
        guard let raw = attachments?.first?[.status] as? NSNumber, let status = SCFrameStatus(rawValue:raw.intValue)
        else { stop(); return }
        if status == .idle || status == .started { return }
        guard status == .complete, let buffer = sample.imageBuffer,
              let info = attachments?.first, let stamp = (info[.displayTime] as? NSNumber)?.uint64Value else {
            stop(status == .blank ? .obscured : .displayExpired)
            return
        }
        let age = CMTimeGetSeconds(CMClockMakeHostTimeFromSystemUnits(mach_absolute_time())) -
                  CMTimeGetSeconds(CMClockMakeHostTimeFromSystemUnits(stamp))
        guard (0...1.5).contains(age) else { stop(); return }
        let time = ProcessInfo.processInfo.systemUptime - age
        let x = CVPixelBufferGetWidth(buffer), y = CVPixelBufferGetHeight(buffer)
        guard let rawDirection = info[.videoOrientation] as? NSNumber,
              let direction = Int(exactly:rawDirection.doubleValue),
              orientation == nil || orientation == direction,
              panel.acceptsBuffer(width:x,height:y,exif:direction),
              (info[.contentScale] as? NSNumber)?.doubleValue == 1,
              let factor = (info[.scaleFactor] as? NSNumber)?.doubleValue, (1...4).contains(factor),
              let rect = contentRect(info[.contentRect]), rect.origin == .zero,
              abs(rect.width * factor - CGFloat(x)) < 1,
              abs(rect.height * factor - CGFloat(y)) < 1 else { stop(.displayGeometry); return }
        orientation = direction
        // iOS doesn't expose SCStreamConfiguration.minimumFrameInterval.
        // Retain at most one pending sample. A newer frame invalidates input
        // immediately, including while conversion or MainActor delivery waits.
        let serial = revision.withLock { $0.received += 1; return $0.received }
        deferred = (buffer,time,serial)
        guard !scheduled else { return }
        scheduled = true
        queue.asyncAfter(deadline:.now() + max(0,0.25 - (time - last))) { [weak self] in self?.render() }
    }
    private func render() {
        scheduled = false
        guard let (buffer,time,serial) = deferred, !revoked.withLock({ $0 }) else { return }
        deferred = nil
        last = time
        guard let orientation else { stop(.displayGeometry); return }
        var image = CIImage(cvPixelBuffer:buffer).oriented(forExifOrientation:Int32(orientation))
        guard image.extent.size == CGSize(width:panel.width,height:panel.height) else { stop(.displayGeometry); return }
        let longest = max(image.extent.width,image.extent.height)
        if longest > 1440 {
            let factor = 1440 / longest
            image = image.transformed(by:CGAffineTransform(scaleX:factor,y:factor))
        }
        let jpeg = context.jpegRepresentation(of:image,colorSpace:CGColorSpaceCreateDeviceRGB())
        Task { @MainActor in
            guard !revoked.withLock({ $0 }) else { return }
            revision.withLock { $0.rendered = serial }
            send(jpeg,time,nil)
        }
    }
}
#endif
