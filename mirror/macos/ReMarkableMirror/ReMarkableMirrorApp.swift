import AppKit
import SwiftUI

@main
struct ReMarkableMirrorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared
    @State private var restoreTask: Task<Void, Never>?

    var body: some Scene {
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) { }

            CommandMenu("Connection") {
                Button("Set Up Wi‑Fi…") {
                    model.finishWiFiSetup()
                }
                .disabled(!model.canFinishWiFiSetup)

                Divider()

                Button("Restore Backup…") {
                    restoreBackup()
                }
                .disabled(model.restoreBackupInProgress)

                Button("Set Up Again…") {
                    model.performRecoveryAction(.resetSetup)
                }
                .disabled(!model.recoveryActionIsEnabled(.resetSetup))
            }

            CommandGroup(replacing: .appInfo) {
                Button("About reMarkable Mirror") {
                    NSApplication.shared.orderFrontStandardAboutPanel(
                        options: [
                            .applicationName: "reMarkable Mirror",
                            .applicationVersion: ProductBuild.displayVersion,
                            .credits: NSAttributedString(
                                string: "A native companion for your reMarkable tablet.",
                                attributes: [.foregroundColor: NSColor.secondaryLabelColor]
                            )
                        ]
                    )
                }
            }

            CommandGroup(after: .help) {
                Button("Copy Connection Diagnostics") {
                    model.copyConnectionDiagnostics()
                }
            }
        }
    }

    private func restoreBackup() {
        guard !model.restoreBackupInProgress else { return }
        let model = model
        Task {
            let latestFolder = await Task.detached(priority: .userInitiated) {
                TabletBackupService.latestBackupFolder()
            }.value
            await MainActor.run {
                guard !model.restoreBackupInProgress else { return }
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.allowsMultipleSelection = false
                panel.prompt = "Restore"
                panel.message = "Choose the backup folder to restore to the tablet " +
                    "over USB\u{2011}C."
                panel.directoryURL = latestFolder

                let handleSelection: (NSApplication.ModalResponse) -> Void = { response in
                    guard response == .OK, let folder = panel.url else { return }
                    model.restoreBackupInProgress = true
                    model.showToast("Restoring backup…", severity: .informational)
                    let task = Task {
                        defer {
                            Task { @MainActor in
                                model.restoreBackupInProgress = false
                                model.requestCancelRestoreBackup = nil
                                restoreTask = nil
                            }
                        }
                        do {
                            let count = try await TabletBackupService()
                                .restoreAllDocuments(from: folder) { progress in
                                    Task { @MainActor in
                                        if progress.completed == 1 || progress.completed == progress.total || progress.completed % 10 == 0 {
                                            model.showToast(
                                                "Restoring backup (\(progress.completed)/\(progress.total))…",
                                                severity: .informational
                                            )
                                        }
                                    }
                                }
                            await MainActor.run {
                                model.showToast(
                                    "Restored \(count) document\(count == 1 ? "" : "s") to the tablet.",
                                    severity: .success
                                )
                            }
                        } catch is CancellationError {
                            await MainActor.run {
                                model.showToast("Backup restore canceled.", severity: .informational)
                            }
                        } catch {
                            await MainActor.run {
                                model.showToast(
                                    error.localizedDescription,
                                    severity: .error
                                )
                            }
                        }
                    }
                    restoreTask = task
                    model.requestCancelRestoreBackup = {
                        task.cancel()
                    }
                }

                if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                    panel.beginSheetModal(for: window, completionHandler: handleSelection)
                } else {
                    panel.begin(completionHandler: handleSelection)
                }
            }
        }
    }
}
