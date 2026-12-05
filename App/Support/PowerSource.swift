import Foundation
import IOKit.ps

/// Whether the Mac runs on external power, so work done ahead of need costs no battery.
enum PowerSource {
    static var isLowPowerMode: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// On an unlimited source (a power adapter, or a UPS while mains is up; always on a Mac
    /// without a battery or UPS) and not in Low Power Mode, which can be on with the adapter too.
    /// False on a battery, including a UPS's.
    static var allowsWorkAhead: Bool {
        !isLowPowerMode && IOPSGetTimeRemainingEstimate() == kIOPSTimeRemainingUnlimited
    }

    /// Calls `handler` on the main thread when the power sources or Low Power Mode change. Battery
    /// level updates count as changes too, so the handler compares `allowsWorkAhead` itself. The
    /// calls stop when the observer goes.
    @MainActor
    final class Observer {
        /// Holds the run-loop source and callback separately so `deinit` (which is nonisolated in
        /// Swift 6.0) can keep `box` alive until `CFRunLoopSourceInvalidate` finishes on the main
        /// thread, eliminating any use-after-free on the unretained IOPS context pointer.
        private final class CallbackBox: @unchecked Sendable {
            var handler: (@MainActor () -> Void)?
            var source: CFRunLoopSource?
            init(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
            func invalidateOnMain() {
                if let source {
                    CFRunLoopSourceInvalidate(source)
                    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                    self.source = nil
                }
                handler = nil
            }
        }

        private let box: CallbackBox
        private nonisolated(unsafe) var token: NSObjectProtocol?

        init(_ handler: @escaping @MainActor () -> Void) {
            let box = CallbackBox(handler)
            self.box = box
            let context = Unmanaged.passUnretained(box).toOpaque()
            // The source is on the main run loop, so its callback runs on the main thread.
            if let source = IOPSNotificationCreateRunLoopSource({ context in
                guard let context else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { box.handler?() }
            }, context)?.takeRetainedValue() {
                CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
                box.source = source
            }
            token = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                                           object: nil, queue: .main) { [weak box] _ in
                guard let box else { return }
                MainActor.assumeIsolated { box.handler?() }
            }
        }

        deinit {
            if let token { NotificationCenter.default.removeObserver(token) }
            let box = self.box
            if Thread.isMainThread {
                box.invalidateOnMain()
            } else {
                DispatchQueue.main.async { box.invalidateOnMain() }
            }
        }
    }
}
