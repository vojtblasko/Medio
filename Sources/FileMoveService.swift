import Foundation

struct FileMoveService: @unchecked Sendable {
    private let fileManager: FileManager
    private let pathPolicy: AppFilePathPolicy?

    init(fileManager: FileManager = .default, rootURL: URL? = nil) {
        self.fileManager = fileManager
        let resolvedRoot = rootURL ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
        self.pathPolicy = resolvedRoot.map { AppFilePathPolicy(rootURL: $0, fileManager: fileManager) }
    }

    func canMove(_ path: String, toFolder destinationPath: String) -> Bool {
        if destinationPath.hasPrefix("medio://playlist/") {
            let url = URL(fileURLWithPath: path)
            return FileManager.default.fileExists(atPath: path) && (FileMetadataReader.audioExtensions.contains(url.pathExtension.lowercased()) || StemsFile.isCandidate(url))
        }
        guard !MedioShadowFolder.isFavorites(path) else { return false }
        let sourceURL = URL(fileURLWithPath: path).standardizedFileURL
        let destinationFolderURL = URL(fileURLWithPath: destinationPath, isDirectory: true).standardizedFileURL
        guard let pathPolicy,
              pathPolicy.contains(sourceURL),
              (try? pathPolicy.validatedDirectory(destinationFolderURL)) != nil else { return false }
        guard fileManager.fileExists(atPath: sourceURL.path) else { return false }
        var isDirectory = ObjCBool(false)
        fileManager.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory)
        guard sourceURL.path != destinationFolderURL.path else { return false }
        if isDirectory.boolValue, destinationFolderURL.path.hasPrefix(sourceURL.path + "/") {
            return false
        }
        return sourceURL.deletingLastPathComponent().path != destinationFolderURL.path
    }

    func canMove(_ paths: [String], toFolder destinationPath: String) -> Bool {
        paths.contains { canMove($0, toFolder: destinationPath) }
    }

    @discardableResult
    func move(paths: [String], toFolder destinationPath: String) async throws -> [URL] {
        try await moveBatch(paths: paths, toFolder: destinationPath).completed
    }

    func moveBatch(paths: [String], toFolder destinationPath: String) async throws -> FileOperationBatchResult {
        if destinationPath.hasPrefix("medio://playlist/") {
            guard await MainActor.run(body: { CollectionStore.shared.playlist(destinationPath) != nil }) else {
                throw CocoaError(.fileNoSuchFile)
            }
            let valid = paths.filter { canMove($0, toFolder: destinationPath) }
            await MainActor.run { CollectionStore.shared.add(paths: valid, to: destinationPath) }
            var result = FileOperationBatchResult()
            result.completed = valid.map { URL(fileURLWithPath: $0) }
            result.failures = paths.filter { !valid.contains($0) }.map { FileOperationFailure(source: URL(fileURLWithPath: $0), message: "Only songs can be added to a playlist.") }
            return result
        }
        let destinationFolderURL = try validDestinationFolderURL(for: destinationPath)

        var result = FileOperationBatchResult()
        for path in paths {
            let sourceURL = URL(fileURLWithPath: path).standardizedFileURL
            guard canMove(path, toFolder: destinationPath) else {
                result.failures.append(FileOperationFailure(source: sourceURL, message: "The item cannot be moved to that folder."))
                continue
            }
            do {
                if FileMetadataReader.audioExtensions.contains(sourceURL.pathExtension.lowercased()) {
                    await MainActor.run { CollectionStore.shared.add(paths: [sourceURL.path], to: destinationPath) }
                    result.completed.append(sourceURL)
                    continue
                }
                let destinationURL = try await AppFileMutationCoordinator.shared.moveItem(
                    at: sourceURL,
                    toUniqueDestinationIn: destinationFolderURL
                )
                await MainActor.run {
                    MusicCategorizationStore.shared.transfer(from: sourceURL.path, to: destinationURL.path, copying: false)
                    CollectionStore.shared.relocate(from: sourceURL.path, to: destinationURL.path)
                }
                result.completed.append(destinationURL)
            } catch {
                result.failures.append(FileOperationFailure(source: sourceURL, message: error.localizedDescription))
            }
        }
        return result
    }

    @discardableResult
    func importFiles(at sourceURLs: [URL], toFolder destinationPath: String) async throws -> [URL] {
        try await importBatch(at: sourceURLs, toFolder: destinationPath).completed
    }

    func importBatch(at sourceURLs: [URL], toFolder destinationPath: String) async throws -> FileOperationBatchResult {
        let destinationFolderURL = try validDestinationFolderURL(for: destinationPath)

        var result = FileOperationBatchResult()
        for sourceURL in sourceURLs {
            let accessed = sourceURL.startAccessingSecurityScopedResource()
            defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

            let sourceURL = sourceURL.standardizedFileURL
            guard fileManager.fileExists(atPath: sourceURL.path),
                  AppFilePathPolicy.isValidLeafName(sourceURL.lastPathComponent) else {
                result.failures.append(FileOperationFailure(source: sourceURL, message: "The item cannot be imported."))
                continue
            }
            do {
                let destinationURL = try await AppFileMutationCoordinator.shared.copyItem(
                    at: sourceURL,
                    toUniqueDestinationIn: destinationFolderURL
                )
                await MainActor.run { MusicCategorizationStore.shared.transfer(from: sourceURL.path, to: destinationURL.path, copying: true) }
                result.completed.append(destinationURL)
            } catch {
                result.failures.append(FileOperationFailure(source: sourceURL, message: error.localizedDescription))
            }
        }
        return result
    }

    private func validDestinationFolderURL(for destinationPath: String) throws -> URL {
        let destinationFolderURL = URL(fileURLWithPath: destinationPath, isDirectory: true).standardizedFileURL
        guard let pathPolicy else { throw AppFilePolicyError.documentsDirectoryUnavailable }
        return try pathPolicy.validatedDirectory(destinationFolderURL)
    }
}
