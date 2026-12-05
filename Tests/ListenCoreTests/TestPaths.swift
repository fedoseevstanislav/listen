import Foundation
@testable import ListenCore

struct TestPaths {
    let root: URL

    init(parent: URL = .temporaryDirectory) {
        root = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    var exported: URL { root.appendingPathComponent("export", isDirectory: true) }
    var privateRoot: URL { root.appendingPathComponent("private", isDirectory: true) }

    func make() throws -> StoragePaths {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try StoragePaths(exportRoot: exported, privateRoot: privateRoot)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
