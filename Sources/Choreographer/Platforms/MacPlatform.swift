//
//  Created by Cyandev on 2025/3/5.
//  Copyright (c) 2025 Cyandev. All rights reserved.
//

#if os(macOS)
import AppKit
import CoreVideo
import QuartzCore

final class MacDriver: VSyncDriver {

    struct Request {

        let displayID: CGDirectDisplayID?
    }

    struct CoreVideoError: Error {

        let code: CVReturn
    }

    /// An error that indicates no connected screen matches the requested display.
    struct ScreenUnavailableError: Error {

        let displayID: CGDirectDisplayID?
    }

    private let displayID: CGDirectDisplayID?
    private let backend: any MacDisplayLinkBackend

    required init(request: Request) throws {
        displayID = request.displayID
        if #available(macOS 14.0, *) {
            backend = ScreenDisplayLinkBackend(displayID: request.displayID)
        } else {
            backend = try CoreVideoDisplayLinkBackend(displayID: request.displayID)
        }
    }

    func isCompatible(with request: Request) -> Bool {
        return displayID == request.displayID
    }

    func attach(_ callback: @MainActor @escaping (VSyncEventContext) -> Void) throws {
        try backend.start(callback)
    }

    func detach() throws {
        backend.stop()
    }
}

/// A platform display link that delivers frame callbacks on the main thread.
@MainActor
private protocol MacDisplayLinkBackend: AnyObject {

    /// Starts delivering frames to `callback`, replacing any callback that is already attached.
    func start(_ callback: @MainActor @escaping (VSyncEventContext) -> Void) throws

    /// Stops delivering frames without blocking the calling thread.
    func stop()
}

// MARK: - CADisplayLink (macOS 14+)

/// A backend driven by the `CADisplayLink` of the screen that shows the requested display.
///
/// The display link is created from the matching `NSScreen` when the backend starts, and
/// it is recreated whenever the screen configuration changes so that the link always
/// follows the current screen object for the display.
@available(macOS 14.0, *)
private final class ScreenDisplayLinkBackend: NSObject, MacDisplayLinkBackend {

    private let displayID: CGDirectDisplayID?
    private var displayLink: CADisplayLink?
    private var callback: (@MainActor (VSyncEventContext) -> Void)?
    private var isObservingScreenParameters = false

    init(displayID: CGDirectDisplayID?) {
        self.displayID = displayID
        super.init()
    }

    func start(_ callback: @MainActor @escaping (VSyncEventContext) -> Void) throws {
        try installDisplayLink()
        self.callback = callback
        if !isObservingScreenParameters {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(screenParametersDidChange(_:)),
                name: NSApplication.didChangeScreenParametersNotification,
                object: nil
            )
            isObservingScreenParameters = true
        }
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        callback = nil
        if isObservingScreenParameters {
            NotificationCenter.default.removeObserver(
                self,
                name: NSApplication.didChangeScreenParametersNotification,
                object: nil
            )
            isObservingScreenParameters = false
        }
    }

    private func installDisplayLink() throws {
        guard let screen = NSScreen.screen(forDisplayID: displayID) else {
            throw MacDriver.ScreenUnavailableError(displayID: displayID)
        }
        // `CADisplayLink` retains its target until it is invalidated, which `stop()` always does.
        let newDisplayLink = screen.displayLink(target: self, selector: #selector(handleDisplayLinkEvent(_:)))
        newDisplayLink.add(to: .main, forMode: .common)
        displayLink?.invalidate()
        displayLink = newDisplayLink
    }

    @objc private func handleDisplayLinkEvent(_ sender: CADisplayLink) {
        guard sender === displayLink, let callback else {
            return
        }
        callback(.init(targetTimestamp: sender.targetTimestamp))
    }

    @objc private func screenParametersDidChange(_ notification: Notification) {
        guard callback != nil else {
            return
        }
        // A display that is no longer connected keeps its current link until observers move away.
        try? installDisplayLink()
    }
}

// MARK: - CVDisplayLink (macOS 13 and earlier)

/// A backend driven by `CVDisplayLink`.
///
/// `CVDisplayLinkStop` waits for the display link thread, which can stay blocked waiting
/// for a VSync that never arrives. The backend therefore never stops a link on the calling
/// thread: a stopped link is handed to a background queue, and frames it has already
/// scheduled are discarded by comparing generations.
private final class CoreVideoDisplayLinkBackend: MacDisplayLinkBackend {

    private let displayID: CGDirectDisplayID?
    private var idleDisplayLink: CVDisplayLink?
    private var activeDisplayLink: CVDisplayLink?
    private var callback: (@MainActor (VSyncEventContext) -> Void)?
    private var generation: UInt64 = 0

    init(displayID: CGDirectDisplayID?) throws {
        self.displayID = displayID
        idleDisplayLink = try Self.makeDisplayLink(displayID: displayID)
    }

    func start(_ callback: @MainActor @escaping (VSyncEventContext) -> Void) throws {
        if activeDisplayLink != nil {
            stop()
        }

        let displayLink = try idleDisplayLink ?? Self.makeDisplayLink(displayID: displayID)
        idleDisplayLink = nil
        generation &+= 1
        let currentGeneration = generation

        var result = CVDisplayLinkSetOutputHandler(displayLink) { _, _, outputTimePointer, _, _ in
            let targetTimestamp = Self.targetTimestamp(of: outputTimePointer.pointee)
            DispatchQueue.main.async {
                self.deliverFrame(targetTimestamp: targetTimestamp, generation: currentGeneration)
            }
            return kCVReturnSuccess
        }
        guard result == kCVReturnSuccess else {
            idleDisplayLink = displayLink
            throw MacDriver.CoreVideoError(code: result)
        }

        result = CVDisplayLinkStart(displayLink)
        guard result == kCVReturnSuccess else {
            idleDisplayLink = displayLink
            throw MacDriver.CoreVideoError(code: result)
        }

        activeDisplayLink = displayLink
        self.callback = callback
    }

    func stop() {
        generation &+= 1
        callback = nil
        guard let displayLink = activeDisplayLink else {
            return
        }
        activeDisplayLink = nil
        let retiredDisplayLink = RetiredDisplayLink(displayLink: displayLink)
        // A global queue is used so that one blocked stop cannot hold back later ones.
        DispatchQueue.global(qos: .utility).async {
            retiredDisplayLink.stop()
        }
    }

    private func deliverFrame(targetTimestamp: CFTimeInterval, generation frameGeneration: UInt64) {
        guard frameGeneration == generation, let callback else {
            return
        }
        callback(.init(targetTimestamp: targetTimestamp))
    }

    private static func makeDisplayLink(displayID: CGDirectDisplayID?) throws -> CVDisplayLink {
        var displayLink: CVDisplayLink?
        let result = if let displayID {
            CVDisplayLinkCreateWithCGDisplay(displayID, &displayLink)
        } else {
            CVDisplayLinkCreateWithActiveCGDisplays(&displayLink)
        }
        guard result == kCVReturnSuccess, let displayLink else {
            throw MacDriver.CoreVideoError(code: result)
        }
        return displayLink
    }

    /// Converts the output time of a display link into the `CACurrentMediaTime()` time base.
    ///
    /// The host time is shared by all displays, whereas the video time counts frames of a
    /// single display and cannot be compared across displays.
    private nonisolated static func targetTimestamp(of outputTime: CVTimeStamp) -> CFTimeInterval {
        if outputTime.flags & CVTimeStampFlags.hostTimeValid.rawValue != 0 {
            return CFTimeInterval(outputTime.hostTime) / CVGetHostClockFrequency()
        }
        return CFTimeInterval(outputTime.videoTime) / CFTimeInterval(outputTime.videoTimeScale)
    }
}

/// A display link that is being stopped away from the main thread.
///
/// `CVDisplayLink` functions are thread-safe, so the link may be stopped on any thread
/// after the main thread has released its last reference.
private struct RetiredDisplayLink: @unchecked Sendable {

    let displayLink: CVDisplayLink

    func stop() {
        CVDisplayLinkStop(displayLink)
        CVDisplayLinkSetOutputHandler(displayLink) { _, _, _, _, _ in
            return kCVReturnSuccess
        }
    }
}

// MARK: - Screens

extension NSScreen {

    fileprivate var choreographerDisplayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// Returns the screen that shows `displayID`, or the main screen when `displayID` is `nil`.
    fileprivate static func screen(forDisplayID displayID: CGDirectDisplayID?) -> NSScreen? {
        guard let displayID else {
            return NSScreen.main ?? NSScreen.screens.first
        }
        return NSScreen.screens.first { $0.choreographerDisplayID == displayID }
    }
}

public extension VSyncObserver {

    /// Creates an observer for the specified screen.
    ///
    /// On macOS 14 and later, events come from the screen's `CADisplayLink`; on earlier
    /// versions, they come from a `CVDisplayLink` for the screen's display.
    ///
    /// - Parameter screen: The screen from which VSync events are received.
    convenience init(screen: NSScreen) throws {
        guard let displayID = screen.choreographerDisplayID else {
            throw MacDriver.ScreenUnavailableError(displayID: nil)
        }
        self.init(__internal: ())

        try VSyncDriverManager.shared.addObserver(self, with: .init(displayID: displayID))
    }

    /// Creates an observer capable of being used with all active displays.
    ///
    /// On macOS 14 and later, events come from the display link of the main screen.
    convenience init() throws {
        self.init(__internal: ())

        try VSyncDriverManager.shared.addObserver(self, with: .init(displayID: nil))
    }
}
#endif
