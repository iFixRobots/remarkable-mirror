import Darwin
import Foundation

enum TabletBackupError: LocalizedError, Equatable {
    case tabletUnreachable
    case tunnelFailed(reason: String)
    case unexpectedListing
    case documentFailed(name: String)
    case destinationFailed
    case backupEmpty
    case uploadRejected(name: String)

    var errorDescription: String? {
        switch self {
        case .tabletUnreachable:
            "The tablet isn’t answering over USB‑C. Turn on Settings > " +
                "Storage > USB web interface, reconnect the cable, and try again."
        case let .tunnelFailed(reason):
            "This tablet keeps its USB web interface private, so Mirror " +
                "connects through its secure SSH link — but that link " +
                "failed: \(reason) Reconnect the cable, keep the tablet " +
                "awake, and try again."
        case .unexpectedListing:
            "The tablet answered, but its document list couldn’t be read. " +
                "Toggle the USB web interface off and on, then try again."
        case let .documentFailed(name):
            "“\(name)” couldn’t be downloaded. Keep the tablet awake and " +
                "connected, then try the backup again."
        case .destinationFailed:
            "The backup folder couldn’t be created in Documents."
        case .backupEmpty:
            "That folder has no .rmdoc backup files in it."
        case let .uploadRejected(name):
            "The tablet didn’t accept “\(name)”. Keep it awake and " +
                "connected with the USB web interface on, then try again."
        }
    }
}

struct TabletBackupProgress: Sendable, Equatable {
    let completed: Int
    let total: Int
}

struct TabletBackupEntry: Equatable, Sendable {
    let id: String
    let name: String
    let isFolder: Bool
}

struct TabletBackupTransport: Sendable {
    let baseURL: URL
    let shutdown: @Sendable () async -> Void

    init(
        baseURL: URL,
        shutdown: @escaping @Sendable () async -> Void = {}
    ) {
        self.baseURL = baseURL
        self.shutdown = shutdown
    }
}

/// Downloads every document from the tablet's stock USB web interface as a
/// full-fidelity .rmdoc archive. On a stock tablet the interface answers
/// directly at 10.11.99.1 — it only needs its Settings toggle and the
/// cable, no pairing. On a Mirror-provisioned tablet the interface is
/// rebound to loopback, so the service reaches it through the same SSH
/// local forward the Files feature uses.
struct TabletBackupService: Sendable {
    typealias TransportResolver = @Sendable () async throws -> TabletBackupTransport
    typealias DataFetcher = @Sendable (URL) async throws -> (Data, URLResponse)
    typealias DataUploader = @Sendable (URLRequest, Data) async throws -> (Data, URLResponse)

    private static let directHost = "10.11.99.1"
    private static let directBase = URL(string: "http://\(directHost)")!
    private static let directProbeTimeoutMilliseconds: Int32 = 2_000
    private static let completionMarkerFileName = ".rmmirror-backup-complete"
    private static let maxSafeNameBytes = 200

    private let customTransportResolver: TransportResolver?
    private let customFetcher: DataFetcher?
    private let customUploader: DataUploader?
    private let backupRootOverride: URL?
    private let nowProvider: @Sendable () -> Date

    init(
        transportResolver: TransportResolver? = nil,
        fetcher: DataFetcher? = nil,
        uploader: DataUploader? = nil,
        backupRootOverride: URL? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.customTransportResolver = transportResolver
        self.customFetcher = fetcher
        self.customUploader = uploader
        self.backupRootOverride = backupRootOverride
        self.nowProvider = nowProvider
    }

    /// Returns the number of documents saved and the destination folder.
    func backUpAllDocuments(
        onProgress: @Sendable @escaping (TabletBackupProgress) -> Void
    ) async throws -> (count: Int, destination: URL) {
        let session = (customFetcher == nil) ? Self.makeSession() : nil
        defer { session?.finishTasksAndInvalidate() }

        let fetcher: DataFetcher = customFetcher ?? { url in
            try await session!.data(from: url)
        }

        let transport = try await resolveTransport()
        return try await withTaskCancellationHandler {
            do {
                let result = try await performBackup(
                    base: transport.baseURL,
                    fetcher: fetcher,
                    onProgress: onProgress
                )
                await transport.shutdown()
                return result
            } catch {
                await transport.shutdown()
                throw error
            }
        } onCancel: {
            Task { await transport.shutdown() }
        }
    }

    private func performBackup(
        base: URL,
        fetcher: DataFetcher,
        onProgress: @Sendable @escaping (TabletBackupProgress) -> Void
    ) async throws -> (count: Int, destination: URL) {
        try Task.checkCancellation()
        let documents = try await collectDocuments(
            base: base,
            folderID: "",
            path: [],
            fetcher: fetcher
        )
        let destination = try makeDestination()

        var usedFileNamesByFolder: [String: Set<String>] = [:]
        var completed = 0
        do {
            for document in documents {
                try Task.checkCancellation()
                let folder = document.path.reduce(destination) {
                    $0.appendingPathComponent($1, isDirectory: true)
                }
                do {
                    try FileManager.default.createDirectory(
                        at: folder,
                        withIntermediateDirectories: true
                    )
                } catch {
                    throw TabletBackupError.destinationFailed
                }

                let folderKey = folder.path
                var usedNames = usedFileNamesByFolder[folderKey] ?? []
                let uniqueBaseName = Self.uniqueName(
                    document.name,
                    usedLowercasedNames: &usedNames
                )
                usedFileNamesByFolder[folderKey] = usedNames

                let file = folder.appendingPathComponent(
                    "\(uniqueBaseName).rmdoc",
                    isDirectory: false
                )
                do {
                    let (data, response) = try await fetcher(
                        base.appending(path: "download/\(document.id)/rmdoc")
                    )
                    guard (response as? HTTPURLResponse)?.statusCode == 200,
                          !data.isEmpty else {
                        throw TabletBackupError.documentFailed(name: document.name)
                    }
                    try data.write(to: file, options: .atomic)
                } catch let error as TabletBackupError {
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw TabletBackupError.documentFailed(name: document.name)
                }
                completed += 1
                onProgress(TabletBackupProgress(
                    completed: completed,
                    total: documents.count
                ))
            }
        } catch {
            if completed == 0 {
                try? FileManager.default.removeItem(at: destination)
            }
            throw error
        }

        let markerURL = destination.appendingPathComponent(
            Self.completionMarkerFileName,
            isDirectory: false
        )
        try? Data().write(to: markerURL, options: .atomic)
        return (documents.count, destination)
    }

    private struct FoundDocument {
        let id: String
        let name: String
        let path: [String]
    }

    private func collectDocuments(
        base: URL,
        folderID: String,
        path: [String],
        fetcher: DataFetcher
    ) async throws -> [FoundDocument] {
        try Task.checkCancellation()
        let listing = try await list(base: base, folderID: folderID, fetcher: fetcher)
        var found: [FoundDocument] = []
        var usedFolderNames: Set<String> = []
        for entry in listing {
            if entry.isFolder {
                let uniqueFolderName = Self.uniqueName(
                    entry.name,
                    usedLowercasedNames: &usedFolderNames
                )
                found += try await collectDocuments(
                    base: base,
                    folderID: entry.id,
                    path: path + [uniqueFolderName],
                    fetcher: fetcher
                )
            } else {
                found.append(FoundDocument(
                    id: entry.id,
                    name: entry.name,
                    path: path
                ))
            }
        }
        return found
    }

    private func list(
        base: URL,
        folderID: String,
        fetcher: DataFetcher
    ) async throws -> [TabletBackupEntry] {
        let url = base.appending(path: "documents/\(folderID)")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetcher(url)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TabletBackupError.tabletUnreachable
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw TabletBackupError.unexpectedListing
        }
        return try Self.parseListing(data)
    }

    static func parseListing(_ data: Data) throws -> [TabletBackupEntry] {
        guard let items = try? JSONSerialization.jsonObject(with: data)
            as? [[String: Any]] else {
            throw TabletBackupError.unexpectedListing
        }
        return items.compactMap { item in
            guard let id = item["ID"] as? String,
                  let type = item["Type"] as? String else { return nil }
            let rawName = (item["VissibleName"] as? String) ??
                (item["VisibleName"] as? String) ??
                "Untitled"
            return TabletBackupEntry(
                id: id,
                name: safeName(rawName),
                isFolder: type == "CollectionType"
            )
        }
    }

    private func makeDestination() throws -> URL {
        let root = try resolvedBackupRoot()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let baseName = formatter.string(from: nowProvider())

        for suffix in 1...1_000 {
            let folderName = suffix == 1 ? baseName : "\(baseName)-\(suffix)"
            let candidate = root.appendingPathComponent(folderName, isDirectory: true)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                do {
                    try FileManager.default.createDirectory(
                        at: candidate,
                        withIntermediateDirectories: true
                    )
                    return candidate
                } catch {
                    throw TabletBackupError.destinationFailed
                }
            }
        }
        throw TabletBackupError.destinationFailed
    }

    private func resolvedBackupRoot() throws -> URL {
        if let backupRootOverride {
            return backupRootOverride
        }
        guard let documents = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            throw TabletBackupError.destinationFailed
        }
        return documents.appendingPathComponent("reMarkable Backup", isDirectory: true)
    }

    /// Uploads every .rmdoc in the folder back to the tablet through the
    /// stock USB web interface. The interface places uploads in the
    /// tablet's home; folder structure is not recreated.
    func restoreAllDocuments(
        from folder: URL,
        onProgress: @Sendable @escaping (TabletBackupProgress) -> Void
    ) async throws -> Int {
        let files = Self.rmdocFiles(under: folder)
        guard !files.isEmpty else { throw TabletBackupError.backupEmpty }

        let session = (customFetcher == nil || customUploader == nil)
            ? Self.makeSession()
            : nil
        defer { session?.finishTasksAndInvalidate() }

        let fetcher: DataFetcher = customFetcher ?? { url in
            try await session!.data(from: url)
        }
        let uploader: DataUploader = customUploader ?? { request, body in
            try await session!.upload(for: request, from: body)
        }

        let transport = try await resolveTransport()
        return try await withTaskCancellationHandler {
            do {
                _ = try await list(base: transport.baseURL, folderID: "", fetcher: fetcher)

                var completed = 0
                for file in files {
                    try Task.checkCancellation()
                    try await upload(file, base: transport.baseURL, uploader: uploader)
                    completed += 1
                    onProgress(TabletBackupProgress(
                        completed: completed,
                        total: files.count
                    ))
                }
                await transport.shutdown()
                return files.count
            } catch {
                await transport.shutdown()
                throw error
            }
        } onCancel: {
            Task { await transport.shutdown() }
        }
    }

    static func latestBackupFolder(in rootOverride: URL? = nil) -> URL? {
        let root: URL
        if let rootOverride {
            root = rootOverride
        } else if let documents = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first {
            root = documents.appendingPathComponent("reMarkable Backup", isDirectory: true)
        } else {
            return nil
        }

        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: .skipsHiddenFiles
        )) ?? []
        let candidates = folders
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }

        // Prefer completed non-empty backup folders; fall back to any non-empty backup folder.
        let nonEmpty = candidates.filter { !rmdocFiles(under: $0).isEmpty }
        if let completed = nonEmpty.first(where: {
            FileManager.default.fileExists(
                atPath: $0.appendingPathComponent(completionMarkerFileName).path
            )
        }) {
            return completed
        }
        return nonEmpty.first
    }

    static func makeUploadRequest(
        fileName: String,
        fileContents: Data,
        base: URL
    ) -> (URLRequest, Data) {
        let safeHeaderName = sanitizedMultipartFilename(fileName)
        let boundary = "rmmirror-\(UUID().uuidString)"
        var request = URLRequest(url: base.appending(path: "upload"))
        request.httpMethod = "POST"
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        var body = Data(
            (
                "--\(boundary)\r\n" +
                "Content-Disposition: form-data; name=\"file\"; " +
                "filename=\"\(safeHeaderName)\"\r\n" +
                "Content-Type: application/zip\r\n\r\n"
            ).utf8
        )
        body.append(fileContents)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return (request, body)
    }

    private func upload(
        _ file: URL,
        base: URL,
        uploader: DataUploader
    ) async throws {
        let name = file.lastPathComponent
        guard let contents = try? Data(contentsOf: file) else {
            throw TabletBackupError.uploadRejected(name: name)
        }
        let (request, body) = Self.makeUploadRequest(
            fileName: name,
            fileContents: contents,
            base: base
        )

        let response: URLResponse
        do {
            (_, response) = try await uploader(request, body)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TabletBackupError.tabletUnreachable
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode,
              (200...299).contains(status) else {
            throw TabletBackupError.uploadRejected(name: name)
        }
    }

    static func rmdocFiles(under folder: URL) -> [URL] {
        let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: .skipsHiddenFiles
        )
        var files: [URL] = []
        while let item = enumerator?.nextObject() as? URL {
            if item.pathExtension.lowercased() == "rmdoc" {
                files.append(item)
            }
        }
        return files.sorted {
            $0.path < $1.path
        }
    }

    static func safeName(_ name: String) -> String {
        let scalarFiltered = String(
            name.unicodeScalars.filter { scalar in
                scalar.value >= 0x20 && scalar.value != 0x7f
            }
        )
        var cleaned = scalarFiltered
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "Untitled"
        }
        if cleaned.utf8.count > maxSafeNameBytes {
            var truncated = ""
            var byteCount = 0
            for scalar in cleaned.unicodeScalars {
                let scalarBytes = scalar.utf8.count
                if byteCount + scalarBytes > maxSafeNameBytes {
                    break
                }
                truncated.unicodeScalars.append(scalar)
                byteCount += scalarBytes
            }
            cleaned = truncated.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty {
                return "Untitled"
            }
        }
        return cleaned
    }

    static func uniqueName(
        _ baseName: String,
        usedLowercasedNames: inout Set<String>
    ) -> String {
        let baseKey = baseName.lowercased()
        if !usedLowercasedNames.contains(baseKey) {
            usedLowercasedNames.insert(baseKey)
            return baseName
        }
        for index in 2...10_000 {
            let candidate = "\(baseName) (\(index))"
            let key = candidate.lowercased()
            if !usedLowercasedNames.contains(key) {
                usedLowercasedNames.insert(key)
                return candidate
            }
        }
        let fallback = "\(baseName) (\(UUID().uuidString.prefix(8)))"
        usedLowercasedNames.insert(fallback.lowercased())
        return fallback
    }

    static func sanitizedMultipartFilename(_ name: String) -> String {
        let stripped = String(
            name.unicodeScalars.filter { scalar in
                scalar.value >= 0x20 &&
                    scalar.value != 0x7f &&
                    scalar != "\"" &&
                    scalar != "\\"
            }
        )
        return stripped.isEmpty ? "backup.rmdoc" : stripped
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        return URLSession(configuration: configuration)
    }

    /// Picks how to reach the tablet's USB web interface. A stock tablet
    /// answers directly at 10.11.99.1:80 with no pairing. A provisioned
    /// tablet rebinds that interface to loopback, so when the pinned SSH
    /// credentials exist the service opens the same SSH local forward the
    /// Files feature uses and talks to the interface through it.
    private func resolveTransport() async throws -> TabletBackupTransport {
        if let customTransportResolver {
            return try await customTransportResolver()
        }

        let registry = OwnedProcessRegistry()
        let verifier = DirectUSBRouteVerifier(processRegistry: registry)
        let routeVerification = await verifier.verify()
        let boundInterface: String?
        if case let .verified(usbContext) = routeVerification {
            boundInterface = usbContext.interfaceName
            if await Self.directWebInterfaceAnswers(boundInterface: usbContext.interfaceName) {
                return TabletBackupTransport(baseURL: Self.directBase)
            }
        } else {
            boundInterface = nil
            if await Self.directWebInterfaceAnswers(boundInterface: nil) {
                return TabletBackupTransport(baseURL: Self.directBase)
            }
        }

        let store = DeviceProfileStore()
        guard case .ready = await store.loadPendingSSHMaterial() else {
            throw TabletBackupError.tabletUnreachable
        }
        let paths = await store.paths()
        let route: SSHRoute
        do {
            route = try SSHRoute(
                kind: .usb,
                host: DeviceProfile.requiredHostKeyAlias,
                identityURL: paths.privateKey,
                knownHostsURL: paths.knownHosts,
                boundInterface: boundInterface
            )
        } catch {
            throw TabletBackupError.tunnelFailed(
                reason: "The pinned SSH credentials couldn’t be used."
            )
        }

        let tunnel = FilesSSHTunnel(
            route: route,
            generation: GenerationID.make(),
            processRegistry: registry
        )
        do {
            let endpoint = try await tunnel.endpoint()
            return TabletBackupTransport(
                baseURL: endpoint.baseURL,
                shutdown: {
                    try? await registry.shutdown()
                }
            )
        } catch {
            try? await registry.shutdown()
            throw TabletBackupError.tunnelFailed(
                reason: Self.tunnelFailureReason(error)
            )
        }
    }

    private static func tunnelFailureReason(_ error: any Error) -> String {
        switch error as? FilesSSHTunnelError {
        case .portAllocationFailed:
            "No local port could be reserved for the tunnel."
        case .listenerUnavailable:
            "The tunnel never started listening on this Mac."
        case .ownedForwardExited:
            "The SSH connection closed before the tunnel was ready."
        case nil:
            "The tunnel could not be opened."
        }
    }

    private static func directWebInterfaceAnswers(boundInterface: String?) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: directPortIsOpen(boundInterface: boundInterface))
            }
        }
    }

    /// Non-blocking TCP connect to 10.11.99.1:80 with a short deadline.
    /// Open means the stock web interface is answering there; closed or
    /// timed out means it isn't (unplugged, toggled off, or loopback-bound
    /// on a provisioned tablet).
    private static func directPortIsOpen(boundInterface: String?) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }

        if let boundInterface {
            var interfaceIndex = if_nametoindex(boundInterface)
            guard interfaceIndex != 0,
                  setsockopt(
                      descriptor,
                      IPPROTO_IP,
                      IP_BOUND_IF,
                      &interfaceIndex,
                      socklen_t(MemoryLayout<UInt32>.size)
                  ) == 0 else {
                return false
            }
        }

        let flags = fcntl(descriptor, F_GETFL, 0)
        guard flags >= 0,
              fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            return false
        }

        var address = sockaddr_in(
            sin_len: UInt8(MemoryLayout<sockaddr_in>.size),
            sin_family: sa_family_t(AF_INET),
            sin_port: UInt16(80).bigEndian,
            sin_addr: in_addr(s_addr: inet_addr(directHost)),
            sin_zero: (0, 0, 0, 0, 0, 0, 0, 0)
        )
        let connectResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.connect(
                    descriptor,
                    socketAddress,
                    socklen_t(MemoryLayout<sockaddr_in>.size)
                )
            }
        }
        if connectResult == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        let deadline = DispatchTime.now().uptimeNanoseconds +
            UInt64(directProbeTimeoutMilliseconds) * 1_000_000
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return false }
            let remaining = Int32(
                min((deadline - now + 999_999) / 1_000_000, UInt64(Int32.max))
            )
            var descriptors = [
                pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0),
            ]
            let pollResult = descriptors.withUnsafeMutableBufferPointer { buffer in
                Darwin.poll(buffer.baseAddress, nfds_t(buffer.count), remaining)
            }
            if pollResult == 0 { return false }
            if pollResult < 0 {
                if errno == EINTR { continue }
                return false
            }
            guard descriptors[0].revents & Int16(POLLNVAL | POLLERR | POLLHUP) == 0 else {
                return false
            }
            break
        }

        var socketError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0,
              socketError == 0 else {
            return false
        }
        return true
    }
}
