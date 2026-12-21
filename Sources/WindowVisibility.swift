import Foundation
import AppKit
import CoreGraphics

/// Permissionless public window metadata. Deliberately excludes names, titles, contents,
/// screenshots, accessibility elements and any ScreenCaptureKit/automation API.
struct PublicWindowDescriptor: Equatable, Sendable {
    let ownerPID: Int32
    let layer: Int
    let width: Double
    let height: Double
    let alpha: Double
    let isOnScreen: Bool
}

struct WindowSnapshot: Equatable, Sendable {
    let appIsHidden: Bool
    let appIsActive: Bool
    /// Layer-0 opaque windows large enough to be a main application window.
    let mainWindowCount: Int
    let visibleMainWindowCount: Int
    /// Small layer-0 helper/floating windows deliberately excluded from main-window evidence.
    let ignoredSmallWindowCount: Int
    /// Public `NSWorkspace.frontmostApplication` PID comparison only, used to detect that
    /// the user deliberately moved to another app while a reveal request was settling.
    let frontmostIsCodexLink: Bool

    static let foreground = WindowSnapshot(
        appIsHidden: false, appIsActive: true, mainWindowCount: 1, visibleMainWindowCount: 1,
        ignoredSmallWindowCount: 0, frontmostIsCodexLink: false
    )
    static let backgroundVisible = WindowSnapshot(
        appIsHidden: false, appIsActive: false, mainWindowCount: 1, visibleMainWindowCount: 1,
        ignoredSmallWindowCount: 0, frontmostIsCodexLink: false
    )
    static let hidden = WindowSnapshot(
        appIsHidden: true, appIsActive: false, mainWindowCount: 1, visibleMainWindowCount: 0,
        ignoredSmallWindowCount: 0, frontmostIsCodexLink: true
    )
    static let minimized = WindowSnapshot(
        appIsHidden: false, appIsActive: false, mainWindowCount: 1, visibleMainWindowCount: 0,
        ignoredSmallWindowCount: 0, frontmostIsCodexLink: true
    )
    static let noWindow = WindowSnapshot(
        appIsHidden: false, appIsActive: true, mainWindowCount: 0, visibleMainWindowCount: 0,
        ignoredSmallWindowCount: 0, frontmostIsCodexLink: false
    )

    var visibility: WindowVisibilityState {
        if appIsHidden { return .hidden }
        if mainWindowCount == 0 { return .noWindow }
        if visibleMainWindowCount > 0 { return appIsActive ? .visibleForeground : .visibleBackground }
        return .minimizedOrOffscreen
    }
}

enum WindowVisibilityState: Equatable, Sendable {
    case visibleForeground
    case visibleBackground
    case hidden
    case minimizedOrOffscreen
    case noWindow
}

enum WindowObservationResult: Equatable, Sendable {
    case observed(WindowSnapshot)
    case notRunning
    case failure(RuntimeCheckFailure)
}

/// Pure classification rules, testable without any real window server interaction.
enum WindowMetadataClassifier {
    /// Real evidence on this Mac: ChatGPT has two layer-0 332x261 floating windows beside
    /// one 1470x862 main window. A conservative main-window floor excludes the former.
    /// If a user legitimately shrinks the main window below this floor, Codex Link stays in
    /// "cannot confirm" recovery rather than risking a false success.
    static let minimumMainWidth: Double = 480
    static let minimumMainHeight: Double = 320
    static let minimumVisibleAlpha: Double = 0.01

    static func snapshot(
        appIsHidden: Bool,
        appIsActive: Bool,
        windows: [PublicWindowDescriptor],
        ownerPID: Int32,
        frontmostPID: Int32?,
        selfPID: Int32 = getpid()
    ) -> WindowSnapshot {
        let layerZeroOpaque = windows.filter { window in
            window.ownerPID == ownerPID && window.layer == 0 && window.alpha >= minimumVisibleAlpha
        }
        let main = layerZeroOpaque.filter { window in
            window.width >= minimumMainWidth && window.height >= minimumMainHeight
        }
        let ignoredSmall = layerZeroOpaque.count - main.count
        return WindowSnapshot(
            appIsHidden: appIsHidden,
            appIsActive: appIsActive,
            mainWindowCount: main.count,
            visibleMainWindowCount: main.filter(\.isOnScreen).count,
            ignoredSmallWindowCount: ignoredSmall,
            frontmostIsCodexLink: frontmostPID == selfPID
        )
    }
}

/// Reads only owner PID, layer, bounds, alpha and on-screen flag from the public window list.
/// It never requests or extracts kCGWindowName / kCGWindowOwnerName or any pixel content.
enum CoreGraphicsWindowReader {
    static func descriptors(ownerPID: Int32) -> [PublicWindowDescriptor]? {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var result: [PublicWindowDescriptor] = []
        for entry in raw {
            guard let pidNumber = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  pidNumber.int32Value == ownerPID else { continue }
            guard let layerNumber = entry[kCGWindowLayer as String] as? NSNumber,
                  let boundsDictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary),
                  let alphaNumber = entry[kCGWindowAlpha as String] as? NSNumber else { continue }
            let onScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            result.append(PublicWindowDescriptor(
                ownerPID: ownerPID,
                layer: layerNumber.intValue,
                width: Double(bounds.width),
                height: Double(bounds.height),
                alpha: alphaNumber.doubleValue,
                isOnScreen: onScreen
            ))
        }
        return result
    }
}
