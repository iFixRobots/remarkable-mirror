#if DEBUG
import AppKit
import Foundation

@MainActor
final class DebugMockTabletHarness {
    enum Scenario: String {
        case live
        case onboarding
        case wifi
        case files
        case authError = "auth-error"
        case localNetworkDenied = "local-network-denied"
        case unsupportedSoftware = "unsupported-software"
    }

    static func isRequested(arguments: [String] = CommandLine.arguments) -> Bool {
        arguments.contains("--mock-tablet")
    }

    static func requestedScenario(arguments: [String] = CommandLine.arguments) -> Scenario {
        for (index, argument) in arguments.enumerated() {
            if argument.hasPrefix("--mock-scenario=") {
                let raw = String(argument.dropFirst("--mock-scenario=".count))
                if let parsed = Scenario(rawValue: raw) {
                    return parsed
                }
            } else if argument == "--mock-scenario", arguments.indices.contains(index + 1) {
                if let parsed = Scenario(rawValue: arguments[index + 1]) {
                    return parsed
                }
            }
        }
        return .live
    }

    private let model: AppModel
    private let scenario: Scenario
    private var revision: UInt64 = 0
    private var sequence: UInt64 = 0
    private var activeGeneration: GenerationID?
    private var lastPointerPoint: (x: Int, y: Int)?
    private var canvas = [UInt8](repeating: 0, count: RMM1Protocol.frameByteCount)
    private var rootItems: [RemarkableLibraryItem]
    private var folderItems: [UUID: [RemarkableLibraryItem]]
    private var diagnosticsEvents: [String] = []
    private var hasAuthorized = false
    private let workFolderID = UUID()

    init(
        model: AppModel,
        scenario: Scenario = DebugMockTabletHarness.requestedScenario()
    ) {
        self.model = model
        self.scenario = scenario

        let folderID = workFolderID
        self.rootItems = [
            RemarkableLibraryItem(
                id: folderID,
                visibleName: "Work Notes",
                legacyVisibleName: nil,
                parentID: nil,
                kind: .collection,
                isBookmarked: true,
                modifiedClient: nil,
                currentPage: nil,
                fileType: nil
            ),
            RemarkableLibraryItem(
                id: UUID(),
                visibleName: "Paper Pro Move Quick Sheet",
                legacyVisibleName: nil,
                parentID: nil,
                kind: .document,
                isBookmarked: false,
                modifiedClient: nil,
                currentPage: 1,
                fileType: "notebook"
            ),
            RemarkableLibraryItem(
                id: UUID(),
                visibleName: "Architecture Checklist",
                legacyVisibleName: nil,
                parentID: nil,
                kind: .document,
                isBookmarked: false,
                modifiedClient: nil,
                currentPage: 1,
                fileType: "pdf"
            ),
        ]
        self.folderItems = [
            folderID: [
                RemarkableLibraryItem(
                    id: UUID(),
                    visibleName: "Onboarding Plan",
                    legacyVisibleName: nil,
                    parentID: folderID,
                    kind: .document,
                    isBookmarked: false,
                    modifiedClient: nil,
                    currentPage: 2,
                    fileType: "notebook"
                )
            ]
        ]

        resetPaperCanvas()
    }

    func start() {
        record("mock_started scenario=\(scenario.rawValue)")
        wireModel()

        switch scenario {
        case .live:
            activateLiveSession(route: .usb, openFiles: false)
        case .wifi:
            activateLiveSession(route: .wifi, openFiles: false)
        case .files:
            activateLiveSession(route: .usb, openFiles: true)
        case .onboarding:
            model.walkthroughStepIndex = 0
            publishApplication(.setupRequired, manualStep: .none)
        case .authError:
            hasAuthorized = false
            model.tabletAuthorizationError =
                "Mock auth rejection — enter \"mock-pass\" or check Settings > General > Help > About > Copyrights and Licenses."
            publishApplication(.awaitingTabletAuthorization, manualStep: .authorizeTablet)
        case .localNetworkDenied:
            publishApplication(.localNetworkPermissionRequired, manualStep: .retrySetup)
        case .unsupportedSoftware:
            publishApplication(.unsupportedTabletSoftware, manualStep: .none)
        }
    }

    private func wireModel() {
        model.requestCopyDetails = { [weak self, weak model] in
            guard let self, let model else { return }
            let report = ([
                "reMarkable Mirror diagnostics (DEBUG --mock-tablet)",
                "Scenario: \(scenario.rawValue)",
                "Events:",
            ] + diagnosticsEvents).joined(separator: "\n")
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(report, forType: .string)
            model.showToast("Connection diagnostics copied.", severity: .success)
        }

        model.requestResetLocalSetup = { [weak self] in
            guard let self else { return }
            hasAuthorized = false
            activeGeneration = nil
            model.detachFilesService()
            model.walkthroughStepIndex = 0
            record("mock_reset_local_setup")
            publishApplication(.setupRequired, manualStep: .none)
        }

        model.requestLocalSetup = { [weak self] in
            guard let self else { return false }
            record("mock_prepare_local_setup")
            publishApplication(.setupInProgress, manualStep: .retrySetup)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                self?.publishApplication(.awaitingTabletAuthorization, manualStep: .authorizeTablet)
            }
            return true
        }

        model.requestRetryLocalSetup = model.requestLocalSetup

        model.requestCancelLocalSetup = { [weak self] in
            guard let self else { return false }
            record("mock_cancel_local_setup")
            publishApplication(.setupRequired, manualStep: .none)
            return true
        }

        model.requestAuthorizeTablet = { [weak model] in
            model?.presentTabletAuthorizationPrompt()
        }

        model.authorizeTabletWithPassword = { [weak self] password in
            guard let self else { return false }
            record("mock_authorize_tablet")
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self else { return }
                if password == "mock-pass" || password == "test" {
                    hasAuthorized = true
                    publishApplication(.readyToConnect, manualStep: .chooseConnection)
                } else {
                    publishApplication(.awaitingTabletAuthorization, manualStep: .authorizeTablet)
                }
            }
            return true
        }

        model.reauthorizeUSBWithPassword = model.authorizeTabletWithPassword

        model.requestCheckTabletAuthorization = { [weak self] in
            guard let self else { return false }
            if hasAuthorized {
                publishApplication(.readyToConnect, manualStep: .chooseConnection)
            } else {
                publishApplication(.awaitingTabletAuthorization, manualStep: .authorizeTablet)
            }
            return true
        }

        model.requestRepairUSB = { [weak self] in
            guard let self else { return false }
            activateLiveSession(route: .usb, openFiles: false)
            return true
        }

        model.requestFinishWiFiSetup = { [weak self] in
            guard let self else { return false }
            publishApplication(.readyToConnect, manualStep: .chooseConnection)
            return true
        }

        model.requestConnect = { [weak self] target in
            guard let self else { return false }
            record("mock_connect route=\(target.route)")
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                self?.activateLiveSession(route: target.route, openFiles: self?.model.filesDesiredOpen ?? false)
            }
            return true
        }

        model.requestFilesPaneVisibilityChange = { [weak self] isOpen, _ in
            guard let self, isOpen, model.connectionState.isLive else { return }
            attachMockFilesIfLive()
        }

        model.requestTabletInput = { [weak self] hostEvent, generation in
            self?.handleInput(hostEvent, generation: generation)
        }
    }

    private func activateLiveSession(route: ConnectionRoute, openFiles: Bool) {
        let generation = GenerationID.make()
        activeGeneration = generation
        sequence = 0
        resetPaperCanvas()

        revision &+= 1
        _ = model.apply(
            ConnectionSnapshot.activation(
                revision: revision,
                generation: generation,
                evidence: .connecting,
                filesReady: false,
                manualStep: route == .usb ? .connectUSB : .connectWiFi
            )
        )

        revision &+= 1
        _ = model.apply(
            ConnectionSnapshot(
                revision: revision,
                admission: .generationEvent,
                generation: generation,
                evidence: .transportReady(route),
                frameGeneration: generation,
                inputGeneration: generation,
                filesReady: false,
                manualStep: route == .usb ? .connectUSB : .connectWiFi
            )
        )

        publishFullCanvasFrame(generation: generation)

        if openFiles {
            if !model.filesDesiredOpen {
                model.requestFilesToggle?()
            }
            attachMockFilesIfLive()
        }
    }

    private func attachMockFilesIfLive() {
        guard let generation = activeGeneration else { return }
        let service = FilesPaneService(
            listRoot: { [weak self] in
                await MainActor.run { self?.rootItems ?? [] }
            },
            listFolder: { [weak self] folderID in
                await MainActor.run { self?.folderItems[folderID] ?? [] }
            },
            importFile: { [weak self] sourceURL, folderID in
                try await Task.sleep(for: .milliseconds(150))
                let created = RemarkableLibraryItem(
                    id: UUID(),
                    visibleName: sourceURL.deletingPathExtension().lastPathComponent,
                    legacyVisibleName: nil,
                    parentID: folderID,
                    kind: .document,
                    isBookmarked: false,
                    modifiedClient: nil,
                    currentPage: 1,
                    fileType: sourceURL.pathExtension.lowercased()
                )
                await MainActor.run {
                    if let folderID {
                        self?.folderItems[folderID, default: []].append(created)
                    } else {
                        self?.rootItems.append(created)
                    }
                }
                return FilesUploadReceipt(
                    sourceFileName: sourceURL.lastPathComponent,
                    destinationFolderID: folderID,
                    item: created
                )
            },
            exportDocument: { documentID, format, destinationURL in
                let sample = Data(
                    "%PDF-1.4\n% reMarkable Mirror DEBUG mock export \(documentID.uuidString) (\(format.rawValue))\n%%EOF\n".utf8
                )
                try sample.write(to: destinationURL, options: .atomic)
                return FilesDownloadReceipt(
                    bytesWritten: Int64(sample.count),
                    suggestedFileName: destinationURL.lastPathComponent,
                    savedURL: destinationURL
                )
            },
            makeDocumentPromise: nil
        )
        revision &+= 1
        _ = model.apply(
            ConnectionSnapshot(
                revision: revision,
                admission: .generationEvent,
                generation: generation,
                evidence: .transportReady(model.connectionState == .live(.wifi) ? .wifi : .usb),
                frameGeneration: generation,
                inputGeneration: generation,
                filesReady: true,
                manualStep: model.manualStep
            )
        )
        _ = model.attachFilesService(service, generation: generation)
        Task { await model.filesPane.refresh() }
    }

    private func publishApplication(
        _ evidence: ConnectionEvidence,
        manualStep: ConnectionManualStep
    ) {
        activeGeneration = nil
        revision &+= 1
        _ = model.apply(
            ConnectionSnapshot(
                revision: revision,
                admission: .application,
                generation: nil,
                evidence: evidence,
                frameGeneration: nil,
                inputGeneration: nil,
                filesReady: false,
                manualStep: manualStep
            )
        )
    }

    private func handleInput(_ hostEvent: TabletHostInputEvent, generation: GenerationID) {
        guard generation == activeGeneration else { return }
        switch hostEvent.payload {
        case let .pointer(pointer):
            switch pointer.phase {
            case .down:
                guard let coordinate = pointer.coordinate else { return }
                let px = Int((coordinate.normalizedX * Double(RMM1Protocol.frameWidth - 1)).rounded())
                let py = Int((coordinate.normalizedY * Double(RMM1Protocol.frameHeight - 1)).rounded())
                lastPointerPoint = (px, py)
                drawBrushSegment(from: (px, py), to: (px, py), erase: pointer.kind == .eraser, generation: generation)
            case .move:
                guard let coordinate = pointer.coordinate else { return }
                let px = Int((coordinate.normalizedX * Double(RMM1Protocol.frameWidth - 1)).rounded())
                let py = Int((coordinate.normalizedY * Double(RMM1Protocol.frameHeight - 1)).rounded())
                let start = lastPointerPoint ?? (px, py)
                lastPointerPoint = (px, py)
                drawBrushSegment(from: start, to: (px, py), erase: pointer.kind == .eraser, generation: generation)
            case .up:
                lastPointerPoint = nil
            }
        case let .text(commit):
            record("mock_text_commit len=\(commit.text.count)")
        case let .key(keyEvent):
            record("mock_key code=\(keyEvent.key.macKeyCode) phase=\(keyEvent.phase)")
        case let .reset(reason):
            lastPointerPoint = nil
            record("mock_input_reset reason=\(reason)")
        }
    }

    private func resetPaperCanvas() {
        let width = RMM1Protocol.frameWidth
        let height = RMM1Protocol.frameHeight
        for y in 0..<height {
            let isHeaderRule = (y == 112 || y == 113)
            let isGridLine = y > 130 && (y % 48 == 0)
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let isVerticalRule = x == 92 && y > 114
                if isHeaderRule {
                    canvas[offset] = 56
                    canvas[offset + 1] = 42
                    canvas[offset + 2] = 36
                    canvas[offset + 3] = 255
                } else if isVerticalRule {
                    canvas[offset] = 190
                    canvas[offset + 1] = 188
                    canvas[offset + 2] = 225
                    canvas[offset + 3] = 255
                } else if isGridLine {
                    canvas[offset] = 228
                    canvas[offset + 1] = 226
                    canvas[offset + 2] = 220
                    canvas[offset + 3] = 255
                } else {
                    // #FAF9F5 in BGRA
                    canvas[offset] = 245
                    canvas[offset + 1] = 249
                    canvas[offset + 2] = 250
                    canvas[offset + 3] = 255
                }
            }
        }
    }

    private func publishFullCanvasFrame(generation: GenerationID) {
        sequence &+= 1
        let update = RMM1FrameUpdate(
            sequence: sequence,
            isFull: true,
            x: 0,
            y: 0,
            width: RMM1Protocol.frameWidth,
            height: RMM1Protocol.frameHeight,
            payload: Data(canvas)
        )
        _ = try? model.applyFrame(update, generation: generation)
    }

    private func drawBrushSegment(
        from start: (x: Int, y: Int),
        to end: (x: Int, y: Int),
        erase: Bool,
        generation: GenerationID
    ) {
        let radius = erase ? 12 : 3
        let steps = max(abs(end.x - start.x), abs(end.y - start.y), 1)
        var minX = RMM1Protocol.frameWidth
        var minY = RMM1Protocol.frameHeight
        var maxX = -1
        var maxY = -1

        for step in 0...steps {
            let t = Double(step) / Double(steps)
            let cx = Int((Double(start.x) + Double(end.x - start.x) * t).rounded())
            let cy = Int((Double(start.y) + Double(end.y - start.y) * t).rounded())
            for dy in -radius...radius {
                let y = cy + dy
                guard (0..<RMM1Protocol.frameHeight).contains(y) else { continue }
                for dx in -radius...radius where dx * dx + dy * dy <= radius * radius {
                    let x = cx + dx
                    guard (0..<RMM1Protocol.frameWidth).contains(x) else { continue }
                    let offset = (y * RMM1Protocol.frameWidth + x) * 4
                    if erase {
                        canvas[offset] = 245
                        canvas[offset + 1] = 249
                        canvas[offset + 2] = 250
                        canvas[offset + 3] = 255
                    } else {
                        canvas[offset] = 35
                        canvas[offset + 1] = 31
                        canvas[offset + 2] = 29
                        canvas[offset + 3] = 255
                    }
                    minX = min(minX, x)
                    minY = min(minY, y)
                    maxX = max(maxX, x)
                    maxY = max(maxY, y)
                }
            }
        }

        guard minX <= maxX, minY <= maxY else { return }
        let rectWidth = maxX - minX + 1
        let rectHeight = maxY - minY + 1
        var patch = Data(capacity: rectWidth * rectHeight * 4)
        for y in minY...maxY {
            let rowStart = (y * RMM1Protocol.frameWidth + minX) * 4
            let rowEnd = rowStart + rectWidth * 4
            patch.append(contentsOf: canvas[rowStart..<rowEnd])
        }

        sequence &+= 1
        let update = RMM1FrameUpdate(
            sequence: sequence,
            isFull: false,
            x: minX,
            y: minY,
            width: rectWidth,
            height: rectHeight,
            payload: patch
        )
        _ = try? model.applyFrame(update, generation: generation)
    }

    private func record(_ entry: String) {
        diagnosticsEvents.append(entry)
    }
}
#endif
