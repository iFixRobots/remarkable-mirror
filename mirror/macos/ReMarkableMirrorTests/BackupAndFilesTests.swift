import Foundation
import XCTest
@testable import ReMarkableMirror

final class BackupAndFilesTests: XCTestCase {
    func testParseListingSupportsVissibleNameAndVisibleNameAndSafeNames() throws {
        let json = """
        [
          {"ID":"1","Type":"DocumentType","VissibleName":"Legacy Spelling"},
          {"ID":"2","Type":"DocumentType","VisibleName":"Modern Spelling"},
          {"ID":"3","Type":"CollectionType","VisibleName":".."},
          {"ID":"4","Type":"DocumentType","VisibleName":"Q1/2026: Notes"}
        ]
        """
        let entries = try TabletBackupService.parseListing(Data(json.utf8))
        XCTAssertEqual(entries.count, 4)
        XCTAssertEqual(entries[0].name, "Legacy Spelling")
        XCTAssertEqual(entries[1].name, "Modern Spelling")
        XCTAssertEqual(entries[2].name, "Untitled")
        XCTAssertTrue(entries[2].isFolder)
        XCTAssertEqual(entries[3].name, "Q1-2026- Notes")
    }

    func testUniqueNameDeduplicatesCaseInsensitively() {
        var used = Set<String>()
        XCTAssertEqual(TabletBackupService.uniqueName("Notes", usedLowercasedNames: &used), "Notes")
        XCTAssertEqual(TabletBackupService.uniqueName("notes", usedLowercasedNames: &used), "notes (2)")
        XCTAssertEqual(TabletBackupService.uniqueName("NOTES", usedLowercasedNames: &used), "NOTES (3)")
    }

    func testBackupDownloadFailureCleansUpEmptyDestinationFolder() async throws {
        let backupRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "rmmirror-backup-fail-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: backupRoot) }

        let service = TabletBackupService(
            transportResolver: {
                TabletBackupTransport(baseURL: URL(string: "http://127.0.0.1:18080")!)
            },
            fetcher: { url in
                if url.path.hasSuffix("/rmdoc") {
                    let response = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
                    return (Data(), response)
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data("[{\"ID\":\"doc-1\",\"Type\":\"DocumentType\",\"VisibleName\":\"Note\"}]".utf8), response)
            },
            backupRootOverride: backupRoot
        )

        do {
            _ = try await service.backUpAllDocuments { _ in }
            XCTFail("Expected documentFailed error")
        } catch let error as TabletBackupError {
            XCTAssertEqual(error, .documentFailed(name: "Note"))
        }
        let leftover = (try? FileManager.default.contentsOfDirectory(atPath: backupRoot.path)) ?? []
        XCTAssertTrue(leftover.isEmpty)
    }

    func testFilesImportSourceAllowsSymlinkedRegularPDF() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "rmmirror-symlink-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetPDF = tempDir.appending(path: "real.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: targetPDF)
        let linkPDF = tempDir.appending(path: "alias.pdf")
        try FileManager.default.createSymbolicLink(at: linkPDF, withDestinationURL: targetPDF)

        let source = try FilesImportSource.validated(linkPDF)
        source.close()
        XCTAssertEqual(source.fileName, "alias.pdf")
        XCTAssertEqual(source.contentType, "application/pdf")
    }

    func testFilesGlobalOperationQueueAllowsCancelledWaiterToExitPromptly() async throws {
        let queue = FilesGlobalOperationQueue()
        let blockerStarted = expectation(description: "first op entered")
        let firstTask = Task {
            try await queue.enqueue {
                blockerStarted.fulfill()
                try await Task.sleep(for: .seconds(5))
            }
        }
        await fulfillment(of: [blockerStarted], timeout: 2.0)

        let secondTask = Task {
            try await queue.enqueue { 42 }
        }
        try await Task.sleep(for: .milliseconds(50))
        secondTask.cancel()

        do {
            _ = try await secondTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected prompt cancellation while first op is still sleeping.
        }
        firstTask.cancel()
        _ = try? await firstTask.value
    }
}
