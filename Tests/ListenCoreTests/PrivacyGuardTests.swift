import Foundation
import Testing
@testable import ListenCore

@Suite
struct PrivacyGuardTests {
    @Test
    func testCloudSTTAndLLMGuards() throws {
        for operation in ["Cloud STT", "Cloud LLM", "Cloud CLI"] {
            #expect(throws: PrivacyModeBlockedError(operation: operation)) {
                try PrivacyGuard.assertCloudAllowed(privacyMode: true, operation: operation)
            }
            #expect(throws: Never.self) {
                try PrivacyGuard.assertCloudAllowed(privacyMode: false, operation: operation)
            }
        }
    }

    @Test
    func testEqualParentAndChildRootsInBothDirections() throws {
        let temp = TestPaths()
        defer { temp.remove() }
        _ = try temp.make()
        let child = temp.privateRoot.appendingPathComponent("child")
        for (export, local) in [
            (temp.privateRoot, temp.privateRoot), (temp.root, temp.privateRoot), (child, temp.privateRoot),
            (temp.privateRoot, temp.root), (temp.privateRoot, child),
        ] {
            #expect(throws: PathOverlapError.self) {
                _ = try StoragePaths(exportRoot: export, privateRoot: local)
            }
        }
    }

    @Test
    func testSymbolicLinkOverlapWithMissingLeavesInBothDirections() throws {
        let temp = TestPaths()
        defer { temp.remove() }
        _ = try temp.make()
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: temp.privateRoot, withIntermediateDirectories: true)
        let alias = temp.root.appendingPathComponent("alias")
        try fileManager.createSymbolicLink(at: alias, withDestinationURL: temp.privateRoot)
        let deepChild = alias.appendingPathComponent("missing/deeper", isDirectory: true)
        let aliasAfterMissingParent = temp.root.appendingPathComponent("absent/../alias", isDirectory: true)
        for (export, local) in [
            (alias, temp.privateRoot), (temp.privateRoot, alias), (deepChild, temp.privateRoot),
            (temp.privateRoot, deepChild), (alias, temp.privateRoot.appendingPathComponent("missing")),
            (aliasAfterMissingParent, temp.privateRoot),
        ] {
            #expect(throws: PathOverlapError.self) {
                _ = try StoragePaths(exportRoot: export, privateRoot: local)
            }
        }
        let disjoint = try StoragePaths(exportRoot: temp.exported, privateRoot: deepChild)
        #expect(disjoint.privateRoot.path.hasSuffix("/private/missing/deeper"))
    }

    @Test
    func testDisjointRoutesAndNestedAudioSymlinkRejection() throws {
        let temp = TestPaths()
        defer { temp.remove() }
        let paths = try temp.make()
        let id = MeetingID()
        let exported = paths.meetingDirectory(id: id, privacyMode: false)
        let local = paths.meetingDirectory(id: id, privacyMode: true)
        #expect(exported.deletingLastPathComponent().lastPathComponent == "meetings")
        #expect(local.deletingLastPathComponent().lastPathComponent == "private-meetings")
        let audio = paths.audioDirectory(id: id)
        #expect(audio.pathComponents.starts(with: paths.privateRoot.pathComponents))
        #expect(!audio.pathComponents.starts(with: paths.exportRoot.pathComponents))
        try FileManager.default.createDirectory(at: paths.privateRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.exportRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: paths.privateRoot.appendingPathComponent("audio"),
                                                   withDestinationURL: paths.exportRoot)
        #expect(throws: StoragePathError.redirectedDirectory) {
            _ = try WavChunkWriter(paths: paths, id: id, track: .mic)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: paths.exportRoot.path).isEmpty)
    }
}
