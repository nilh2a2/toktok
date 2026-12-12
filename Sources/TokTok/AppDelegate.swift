import AppKit
import SwiftUI
import TokTokCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private let statusBarView = StatusBarView()
    private var popover: NSPopover!
    private let engine = TokSpeedEngine()
    private let viewModel = TokSpeedViewModel()
    private let launchAtLogin = LaunchAtLoginController()
    private var pollTask: Task<Void, Never>?
    private var eventMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        setupPopover()
        updateStatusBar(with: .empty)
        startPolling()
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTask?.cancel()
        stopEventMonitor()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = ""
            button.image = nil
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])

            statusBarView.frame = button.bounds
            statusBarView.autoresizingMask = [.width, .height]
            button.addSubview(statusBarView)
        }
    }

    private func setupPopover() {
        let rootView = PopoverView(
            viewModel: viewModel,
            launchAtLogin: launchAtLogin,
            onQuit: { NSApp.terminate(nil) }
        )

        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = .preferredContentSize

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        pop.contentViewController = hostingController
        self.popover = pop
    }

    private func startEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            self.popover.performClose(nil)
        }
    }

    private func stopEventMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        stopEventMonitor()
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
            stopEventMonitor()
        } else {
            launchAtLogin.refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            startEventMonitor()
            NSApp.activate(ignoringOtherApps: true)
            Task { await refreshOnce() }
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshOnce()
                try? await Task.sleep(for: .seconds(TokSpeedFormatting.refreshIntervalSeconds))
            }
        }
    }

    private func refreshOnce() async {
        let snapshot = await engine.tick()
        viewModel.snapshot = snapshot
        updateStatusBar(with: snapshot)
    }

    private func updateStatusBar(with snapshot: TokSpeedSnapshot) {
        guard let button = statusItem.button else { return }
        let layout = statusBarView.update(snapshot: snapshot)
        statusItem.length = layout.width
        statusBarView.frame = button.bounds
        button.toolTip = layout.tooltip
    }
}
