import CoreGraphics
import Foundation

/// Thin wrapper around the private SkyLight per-window capture entrypoint.
///
/// `CGSHWCaptureWindowList` pulls a snapshot directly from the WindowServer's
/// IOSurface backing store for a CGWindowID — the same path Mission Control
/// uses for its live previews. It needs no Screen Recording TCC grant, but is
/// private SPI: every macOS release may rename or remove the symbol. We
/// resolve via `dlsym` and let the caller fall back to ScreenCaptureKit when
/// `shared` is nil.
final class SkyLightCapture: @unchecked Sendable {
    static let shared: SkyLightCapture? = SkyLightCapture()

    private typealias MainConnectionIDFn = @convention(c) () -> UInt32
    private typealias CaptureWindowListFn = @convention(c) (
        _ cid: UInt32,
        _ windows: UnsafePointer<UInt32>,
        _ count: UInt32,
        _ options: UInt32
    ) -> Unmanaged<CFArray>?

    private let mainConnection: MainConnectionIDFn
    private let captureWindowList: CaptureWindowListFn
    private let cid: UInt32

    // Values from reverse-engineered NUIKit/CGSInternal headers. Pulled
    // together they give "give me the full window pixels without WindowServer
    // applying the corner-rounding clip mask."
    private static let kCGSCaptureNominalResolution: UInt32     = 0x0200
    private static let kCGSCaptureIgnoreGlobalClipShape: UInt32 = 0x0800

    private init?() {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else {
            Log.write("SkyLightCapture: dlopen failed")
            return nil
        }
        guard let mainSym = dlsym(handle, "CGSMainConnectionID"),
              let captureSym = dlsym(handle, "CGSHWCaptureWindowList") else {
            Log.write("SkyLightCapture: required symbols missing")
            return nil
        }
        self.mainConnection = unsafeBitCast(mainSym, to: MainConnectionIDFn.self)
        self.captureWindowList = unsafeBitCast(captureSym, to: CaptureWindowListFn.self)
        self.cid = self.mainConnection()
        Log.write("SkyLightCapture: ready cid=\(self.cid)")
    }

    /// One-shot capture of a single window. Returns nil if the WindowServer
    /// produces no image (e.g. window minimized, gone, or wrong CGS state).
    ///
    /// `bestResolution` asks WindowServer for the backing-store-sized image
    /// instead of forcing nominal/logical resolution. On Retina displays this
    /// can be ~2x width/height (4x pixels). Some macOS/SkyLight combinations
    /// may reject the higher-resolution option, so callers should tolerate nil
    /// and fall back to nominal capture.
    func captureImage(windowID: CGWindowID, bestResolution: Bool = false) -> CGImage? {
        let opts = Self.kCGSCaptureIgnoreGlobalClipShape |
            (bestResolution ? 0 : Self.kCGSCaptureNominalResolution)
        return captureImage(windowID: windowID, options: opts)
            ?? (bestResolution ? captureImage(windowID: windowID, options: Self.kCGSCaptureNominalResolution | Self.kCGSCaptureIgnoreGlobalClipShape) : nil)
    }

    private func captureImage(windowID: CGWindowID, options: UInt32) -> CGImage? {
        var wid: UInt32 = windowID
        guard let unmanaged = withUnsafePointer(to: &wid, { ptr in
            captureWindowList(cid, ptr, 1, options)
        }) else {
            return nil
        }
        let array = unmanaged.takeRetainedValue() as NSArray
        guard array.count > 0 else { return nil }
        let first = array[0]
        guard CFGetTypeID(first as CFTypeRef) == CGImage.typeID else { return nil }
        return (first as! CGImage)
    }
}
