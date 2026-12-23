import SwiftUI
import AppKit

final class ControlDelegate: NSObject, NSApplicationDelegate {
    @MainActor private var openWindow: OpenWindowAction?
    @MainActor private var pendingWindow = false

    @MainActor func bindWindowAction(_ action: OpenWindowAction) {
        openWindow = action
        if pendingWindow { presentControlWindow() }
    }

    @MainActor func presentControlWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.unhide(nil)
        RuntimeStore.active?.controlPresented = true
        if let window = NSApp.windows.first(where: { $0.title == "ARL" && ($0.isVisible || $0.isMiniaturized) }) {
            pendingWindow = false
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        } else if let openWindow {
            pendingWindow = false
            openWindow(id: "control")
        } else {
            pendingWindow = true
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        presentControlWindow()
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store = RuntimeStore.active else { return .terminateNow }
        Task { @MainActor in
            let stopped = await store.stopBackground()
            if stopped { ManagedLaunch.rememberQuit() }
            sender.reply(toApplicationShouldTerminate: stopped)
        }
        return .terminateLater
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        // 受管实例接收前台打开请求，即使上一次主窗口已经关闭。
        Task { @MainActor in
            guard Bundle.main.bundleURL.standardizedFileURL == ManagedLaunch.target.standardizedFileURL else { return }
            while !Task.isCancelled {
                if ManagedLaunch.consumeWindowIntent() { presentControlWindow() }
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
            }
        }
        #if ARL_CONSOLIDATED_TEST
        if CommandLine.arguments.contains("--consolidated-native-smoke") {
            NSApp.setActivationPolicy(.accessory)
            Task { @MainActor in
                do { try await ConsolidatedNativeSmoke.run(); NSApp.terminate(nil) }
                catch { FileHandle.standardError.write(Data("consolidated_synthetic_check_failed:\((error as? NotesControlFault)?.code ?? (error as? RemindersTransportFault)?.code ?? (error as? MessagesTransportFault)?.code ?? "unclassified")\n".utf8)); exit(2) }
            }
            return
        }
        #endif
        if CommandLine.arguments.contains("--background") {
            NSApp.setActivationPolicy(.accessory)
            NSApp.hide(nil)
        } else {
            NSApp.setActivationPolicy(.regular)
            // Publish the packaged artwork to the live Dock tile as well as
            // LaunchServices; an existing tile can retain its generic image.
            if let url = Bundle.main.url(forResource: "ARL", withExtension: "icns"),
               let icon = NSImage(contentsOf: url), icon.isValid {
                NSApp.applicationIconImage = icon
                NSApp.dockTile.display()
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
@main enum ARLEntry {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if ["--manage","--internal-app-state","--internal-app-quit","--internal-code-check","--internal-codex-plan","--internal-reminders-state","--internal-reminders-quit","--internal-nas-acceptance"].contains(args.first ?? "") {
            exit(InstallManagement.run(args))
        }
        if ManagedLaunch.suppressRestart(args) { exit(0) }
        if ManagedLaunch.handoffForeground() { exit(0) }
        ARLControlApp.main()
    }
}
struct ARLControlApp: App {
    @NSApplicationDelegateAdaptor(ControlDelegate.self) private var delegate
    @State private var store = RuntimeStore()
    var body: some Scene {
        WindowGroup("ARL", id: "control") {
            ControlRoot(store: store, bindWindow: delegate.bindWindowAction)
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1080, height: 780)
        .commands {
            CommandGroup(after: .newItem) {
                Button("刷新状态") { Task { await store.refresh(resetLogs: true) } }.keyboardShortcut("r")
            }
        }
        Settings {
            PreferencesView(nasRoutingEnabled: !store.demo && !store.isolated, nasChangesAllowed: !store.nativeActionsHeld)
        }
        MenuBarExtra("ARL", systemImage: store.symbol) {
            StatusMenu(store: store, bindWindow: delegate.bindWindowAction, presentWindow: delegate.presentControlWindow)
        }
    }
}

private struct ControlRoot: View {
    let store: RuntimeStore
    let bindWindow: (OpenWindowAction) -> Void
    @Environment(\.openWindow) private var openWindow

    // A launch agent can run for weeks without presenting the control window.
    // Once displayed, keep the view and its drafts alive across hide/show.
    var body: some View {
        Group {
            if store.controlPresented { ContentView(store: store) }
            else {
                Color.clear.frame(minWidth: 760, minHeight: 540)
                    .task {
                        while !Task.isCancelled {
                            await store.refresh(menuOnly: true)
                            do { try await Task.sleep(for: .seconds(15)) } catch { return }
                        }
                    }
            }
        }
        .onAppear { bindWindow(openWindow) }
    }
}
