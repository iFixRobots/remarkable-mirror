import SwiftUI

private struct WalkthroughStep {
    let symbol: String
    let title: String
    let message: String
    var checklist: [String] = []
}

private let walkthroughSteps: [WalkthroughStep] = [
    WalkthroughStep(
        symbol: "externaldrive.badge.checkmark",
        title: "Back up your tablet first",
        message: "Turning on Developer Mode factory-resets the tablet. Back up your notebooks to this Mac before starting.",
        checklist: [
            "On the tablet: Settings > Storage > USB web interface (on).",
            "Plug in a data-capable USB\u{2011}C cable, then click Back Up Tablet.",
        ]
    ),
    WalkthroughStep(
        symbol: "hammer",
        title: "Enable Developer Mode & USB interface",
        message: "Prepare the tablet once so this Mac can verify and pair safely:",
        checklist: [
            "Settings > General > Software > Advanced > Developer Mode (on).",
            "After it restarts, sign in and reconnect Wi\u{2011}Fi.",
            "Unlock the tablet screen once so USB\u{2011}C data becomes active.",
            "Turn Settings > Storage > USB web interface back on.",
        ]
    ),
    WalkthroughStep(
        symbol: "cable.connector",
        title: "Connect USB\u{2011}C and pair",
        message: "Keep the unlocked tablet connected directly via USB\u{2011}C. You’ll need the one-time password under Settings > General > Help > About > Copyrights and Licenses.",
        checklist: [
            "If this tablet was already set up earlier, Mirror verifies it and skips reinstalling.",
        ]
    ),
]

private enum BackupPhase: Equatable {
    case idle
    case running(completed: Int, total: Int)
    case finished(count: Int, folder: String)
    case failed(String)
}

struct SetupWalkthroughCard: View {
    let model: AppModel

    @State private var stepIndex = 0
    @State private var backupPhase: BackupPhase = .idle
    @State private var backupTask: Task<Void, Never>?

    private var step: WalkthroughStep { walkthroughSteps[stepIndex] }
    private var isLastStep: Bool { stepIndex == walkthroughSteps.count - 1 }
    private var isBackupStep: Bool { stepIndex == 0 }
    private var backupIsRunning: Bool {
        if case .running = backupPhase { return true }
        return false
    }
    private var backupIsFinished: Bool {
        if case .finished = backupPhase { return true }
        return false
    }

    @ViewBuilder
    private var backupStatus: some View {
        switch backupPhase {
        case .idle:
            EmptyView()
        case let .running(completed, total):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(total > 0
                    ? "Backing up \(completed) of \(total)…"
                    : "Checking the tablet…")
                    .font(.system(size: 12))
                    .foregroundStyle(MirrorPalette.muted)
            }
        case let .finished(count, folder):
            Text("Backed up \(count) document\(count == 1 ? "" : "s") to \(folder).")
                .font(.system(size: 12))
                .foregroundStyle(MirrorPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
        case let .failed(message):
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(MirrorPalette.status(.red))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func runBackup() {
        guard backupTask == nil else { return }
        backupPhase = .running(completed: 0, total: 0)
        model.isBackupInProgress = true
        backupTask = Task {
            defer {
                Task { @MainActor in
                    backupTask = nil
                    model.isBackupInProgress = false
                }
            }
            do {
                let result = try await TabletBackupService().backUpAllDocuments { progress in
                    Task { @MainActor in
                        backupPhase = .running(
                            completed: progress.completed,
                            total: progress.total
                        )
                    }
                }
                await MainActor.run {
                    backupPhase = .finished(
                        count: result.count,
                        folder: result.destination.path
                    )
                }
            } catch is CancellationError {
                await MainActor.run {
                    backupPhase = .idle
                }
            } catch {
                await MainActor.run {
                    backupPhase = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func cancelBackup() {
        backupTask?.cancel()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: step.symbol)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(MirrorPalette.ink)
                .frame(width: 42, height: 42)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(MirrorPalette.accent.opacity(0.10))
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text("Step \(stepIndex + 1) of \(walkthroughSteps.count)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MirrorPalette.muted)

                Text(step.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(MirrorPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)

                Text(step.message)
                    .font(.system(size: 14))
                    .foregroundStyle(MirrorPalette.muted)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)

                if !step.checklist.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(
                            Array(step.checklist.enumerated()),
                            id: \.offset
                        ) { index, item in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\(index + 1).")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(MirrorPalette.ink)

                                Text(item)
                                    .font(.system(size: 13))
                                    .foregroundStyle(MirrorPalette.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            }

            if isBackupStep, backupPhase != .idle {
                backupStatus
            }

            HStack(spacing: 8) {
                if stepIndex > 0 {
                    Button("Back") {
                        stepIndex -= 1
                        model.walkthroughStepIndex = stepIndex
                    }
                    .buttonStyle(.bordered)
                    .disabled(backupIsRunning)
                    .accessibilityLabel("Previous setup step")
                }

                Spacer(minLength: 0)

                if isLastStep {
                    Button("Start Setup") {
                        model.performRecoveryAction(.setup)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MirrorPalette.accent)
                    .disabled(!model.recoveryActionIsEnabled(.setup))
                    .accessibilityLabel("Start reMarkable setup")
                } else if isBackupStep, backupIsRunning {
                    Button("Cancel Backup") { cancelBackup() }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Cancel the backup")
                } else if isBackupStep, !backupIsFinished {
                    Button("Skip Backup") {
                        stepIndex += 1
                        model.walkthroughStepIndex = stepIndex
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Skip the backup")

                    Button("Back Up Tablet") { runBackup() }
                        .buttonStyle(.borderedProminent)
                        .tint(MirrorPalette.accent)
                        .accessibilityLabel("Back up the tablet now")
                } else {
                    Button("Continue") {
                        stepIndex += 1
                        model.walkthroughStepIndex = stepIndex
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MirrorPalette.accent)
                    .accessibilityLabel("Next setup step")
                }
            }

            if !isLastStep {
                HStack(spacing: 8) {
                    Text("Developer Mode already enabled?")
                        .font(.system(size: 12))
                        .foregroundStyle(MirrorPalette.muted)

                    Button("Skip to Connect") {
                        stepIndex = walkthroughSteps.count - 1
                        model.walkthroughStepIndex = stepIndex
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(backupIsRunning)
                    .accessibilityLabel("Skip ahead to connect and pair")
                }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(MirrorPalette.paper)
                .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(MirrorPalette.border, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .onAppear {
            let clamped = min(max(model.walkthroughStepIndex, 0), walkthroughSteps.count - 1)
            stepIndex = clamped
        }
        .onDisappear {
            backupTask?.cancel()
            backupTask = nil
            model.isBackupInProgress = false
        }
    }
}
