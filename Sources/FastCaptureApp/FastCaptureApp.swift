import SwiftUI
import AppKit
import FastCaptureCore

@main
struct FastCaptureApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = AppController()

    var body: some Scene {
        WindowGroup("FastCapture") {
            MainWindowView(controller: controller)
                .onAppear {
                    appDelegate.controller = controller
                    controller.applyWindowLevel()
                }
        }
        .commands {
            CommandMenu("Capture") {
                Button(controller.lifecycleState.isActive ? "Stop Capture" : "Start Capture") {
                    controller.toggleCapture()
                }
                .keyboardShortcut("k", modifiers: .command)

                Button(controller.isRecording ? "Stop Recording" : "Start Recording") {
                    controller.toggleRecording()
                }
                .keyboardShortcut("r", modifiers: .command)

                Divider()

                Button("Refresh Devices") {
                    controller.refreshDevices()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Divider()

                Toggle("Mute Audio Monitoring", isOn: $controller.settings.monitoringMuted)
                    .keyboardShortcut("m", modifiers: .command)

                Divider()

                Picker("Signal Mode", selection: $controller.settings.inputSignalOverride) {
                    ForEach(InputSignalOverride.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
            }

            CommandMenu("View") {
                Button(controller.isSharingWindowOpen ? "Hide Sharing Window" : "Show Sharing Window") {
                    controller.toggleSharingWindow()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])

                Button(controller.isPresentationMode ? "Exit Presentation Mode" : "Presentation Mode") {
                    controller.togglePresentationMode()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])

                Toggle("Always on Top", isOn: $controller.settings.alwaysOnTop)
                    .keyboardShortcut("t", modifiers: [.command, .shift])

                Toggle("Diagnostics Inspector", isOn: $controller.showDiagnostics)
                    .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsView(controller: controller)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var controller: AppController?
    private var didFinishCleanup = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !didFinishCleanup, let controller else {
            return .terminateNow
        }
        didFinishCleanup = true
        Task { @MainActor in
            await controller.handleTermination()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
