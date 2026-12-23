import AppKit
import SwiftUI
import AgentSwitchCore

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var settingsWindow: NSWindow?

    private let viewModel = SwitcherViewModel()
    private let hotkeyManager = GlobalHotkeyManager()
    private let launchAtLoginManager = LaunchAtLoginManager()

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        setupStatusItem()
        setupPopover()
        setupHotkey()

        Task {
            await viewModel.refreshAllProvidersMetadataOnly()
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        hotkeyManager.stop()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let image = NSImage(
                systemSymbolName: "arrow.triangle.2.circlepath.circle",
                accessibilityDescription: "Agent Switch"
            )
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Agent Switch"
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    private func setupPopover() {
        let rootView = PopoverRootView(
            viewModel: viewModel,
            onOpenSettings: { [weak self] in
                self?.closePopover()
                self?.openSettingsWindow()
            },
            onQuit: {
                NSApp.terminate(nil)
            },
            onRunModalPanel: { [weak self] body in
                guard let self else {
                    body()
                    return
                }
                self.runWithPopoverPinned(body)
            }
        )

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = hosting
    }

    private func setupHotkey() {
        hotkeyManager.start { [weak self] in
            self?.togglePopover()
        }
    }

    @objc private func handleStatusBarClick(_ sender: AnyObject?) {
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }

        if event.type == .rightMouseUp || (event.modifierFlags.contains(.control) && event.type == .leftMouseUp) {
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Agent Switch", action: #selector(openPopoverFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "Refresh Quotas", action: #selector(refreshFromMenu), keyEquivalent: "r")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Agent Switch", action: #selector(quitFromMenu), keyEquivalent: "q")

        for item in menu.items {
            item.target = self
        }

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openPopoverFromMenu() {
        showPopover()
    }

    @objc private func refreshFromMenu() {
        showPopover()
        Task {
            await viewModel.refreshCurrentProvider()
        }
    }

    @objc private func openSettingsFromMenu() {
        openSettingsWindow()
    }

    @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }

    public func togglePopover() {
        if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    public func showPopover() {
        guard let button = statusItem.button else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    public func closePopover() {
        popover.performClose(nil)
    }

    /// Temporarily pins the popover so modal `NSOpenPanel` / `NSSavePanel` dialogs do not dismiss it.
    public func runWithPopoverPinned<T>(_ body: () -> T) -> T {
        let previousBehavior = popover.behavior
        popover.behavior = .applicationDefined
        defer {
            popover.behavior = previousBehavior
            NSApp.activate(ignoringOtherApps: true)
            popover.contentViewController?.view.window?.makeKey()
        }
        return body()
    }

    // NSPopoverDelegate — On-demand refresh whenever popover opens
    public func popoverWillShow(_ notification: Notification) {
        Task {
            await viewModel.refreshCurrentProvider()
        }
    }

    public func openSettingsWindow() {
        if settingsWindow == nil {
            let settingsView = SettingsView(
                viewModel: viewModel,
                hotkeyManager: hotkeyManager,
                launchAtLoginManager: launchAtLoginManager,
                onQuit: { NSApp.terminate(nil) }
            )
            let hosting = NSHostingController(rootView: settingsView)
            let window = NSWindow(contentViewController: hosting)
            window.title = "Agent Switch Settings"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }

        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
