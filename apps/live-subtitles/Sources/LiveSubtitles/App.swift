import AppKit
import Combine
import SwiftUI

@main
struct LiveSubtitlesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var model = AppModel.shared

    var body: some Scene {
        // No window at launch: everything is reached from the menu bar, and the captions live in the overlay.
        MenuBarExtra {
            ControlView().environmentObject(model)
        } label: {
            Image(systemName: model.isRunning ? "captions.bubble.fill" : "captions.bubble")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var overlay: OverlayController?
    private var downloads: DownloadWindowController?
    private var controlWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        overlay = OverlayController(model: .shared)
        downloads = DownloadWindowController(model: .shared)
        AppModel.shared.showLaunchHint()
    }

    /// Opening the app again while it is running shows the controls in a window. The menu bar icon can be
    /// out of sight (behind the notch, or pushed out by other icons), and this is the way back in.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if controlWindow == nil {
            let content = NSHostingView(rootView: ControlView().environmentObject(AppModel.shared))
            let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Live Subtitles"
            window.isReleasedWhenClosed = false
            window.contentView = content
            window.setContentSize(content.fittingSize)
            window.center()
            controlWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        controlWindow?.makeKeyAndOrderFront(nil)
        return false
    }
}

/// Shows an ordinary window while a translation language pack has to be downloaded.
///
/// The system's download prompt is presented on the window that hosts the translation session. The overlay
/// ignores mouse events and the menu bar panel closes as soon as it loses focus, so neither can host a
/// prompt the user has to click; this window can.
@MainActor
final class DownloadWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var window: NSWindow?
    private var subscription: AnyCancellable?
    /// The app the user was in when the window took the focus; it gets the focus back afterwards.
    private var previousApp: NSRunningApplication?

    init(model: AppModel) {
        self.model = model
        super.init()
        // `@Published` emits before the new value is stored. Hopping to the next main-queue turn lets the
        // window's content read the stored value, and keeps this from re-entering the model mid-assignment.
        subscription = model.$pendingDownloads
            .map { !$0.isEmpty }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.update()
            }
    }

    private func update() {
        // The state may have changed again during the hop, so the delivered value is only a reason to look:
        // the model is the truth. Hiding on a stale `false` would close a window the next language needs.
        guard !model.pendingDownloads.isEmpty else {
            hide()
            return
        }
        guard self.window == nil else { return }

        // A fresh window, and with it fresh translation sessions, for every round of downloads.
        let content = NSHostingView(rootView: DownloadView().environmentObject(model))
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "번역 언어 팩"
        window.isReleasedWhenClosed = false
        // An app without a Dock icon is not always brought to the front; the prompt must not end up hidden.
        window.level = .floating
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.center()
        window.delegate = self
        self.window = window

        let frontmost = NSWorkspace.shared.frontmostApplication
        previousApp = frontmost == NSRunningApplication.current ? nil : frontmost
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// An app without a Dock icon stays active when its last window goes away, leaving the keyboard with
    /// nobody. Hands the focus back, unless the user has already moved on to another app themselves.
    private func restoreFocus() {
        let previous = previousApp
        previousApp = nil
        guard NSApp.isActive, let previous, !previous.isTerminated else { return }
        _ = previous.activate(options: [])
    }

    /// Takes the window away without going through `windowWillClose`, which is reserved for the user's own close.
    private func hide() {
        guard let window else { return }
        self.window = nil
        window.delegate = nil
        // Dropping the last reference ends the hosted translation sessions together with their view.
        window.orderOut(nil)
        restoreFocus()
    }

    /// The user closed the window: they don't want the download, so those languages keep their original words.
    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        window = nil
        closing.delegate = nil
        model.declineDownloads()
        restoreFocus()
    }
}

/// A transparent, click-through panel pinned to the bottom of the main screen,
/// above every other window and visible on all Spaces, including full-screen apps.
@MainActor
final class OverlayController {
    private static let widthFraction = 0.8
    /// Two boxes of up to three lines each need the room at large font sizes; the panel is transparent
    /// and click-through, so unused height costs nothing.
    private static let heightFraction = 0.6
    private static let bottomMargin: CGFloat = 24

    private let panel: NSPanel

    init(model: AppModel) {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: SubtitleView().environmentObject(model))

        layout()
        panel.orderFrontRegardless()

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.layout() }
        }
    }

    private func layout() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let area = screen.visibleFrame
        let width = area.width * Self.widthFraction
        panel.setFrame(
            NSRect(x: area.midX - width / 2, y: area.minY + Self.bottomMargin, width: width,
                height: area.height * Self.heightFraction),
            display: true
        )
    }
}
