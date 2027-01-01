//
//  FileDropStagingTests.swift
//  NetBirdTests
//

#if os(iOS)

import XCTest
@testable import NetBird

final class FileDropStagingTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nb-staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testSameNamedFilesAreAllStaged() throws {
        let picked = [
            try makeFile("a/photo.jpg", contents: "first"),
            try makeFile("b/photo.jpg", contents: "second"),
            try makeFile("c/Photo.JPG", contents: "third"),
        ]

        let staged = FilesViewModel.stageFiles(picked, into: outbox)

        XCTAssertEqual(staged.map(\.name), ["photo.jpg", "photo (1).jpg", "Photo (2).JPG"])
        XCTAssertEqual(try staged.map { try String(contentsOfFile: $0.path, encoding: .utf8) },
                       ["first", "second", "third"])
    }

    func testUnreadableFileDoesNotUseUpItsName() throws {
        let missing = root.appendingPathComponent("gone/photo.jpg")
        let picked = [missing, try makeFile("a/photo.jpg", contents: "first")]

        let staged = FilesViewModel.stageFiles(picked, into: outbox)

        XCTAssertEqual(staged.map(\.name), ["photo.jpg"])
    }

    func testUniqueName() {
        XCTAssertEqual(FilesViewModel.uniqueName("photo.jpg", taken: []), "photo.jpg")
        XCTAssertEqual(FilesViewModel.uniqueName("photo.jpg", taken: ["photo.jpg"]), "photo (1).jpg")
        XCTAssertEqual(FilesViewModel.uniqueName("photo.jpg", taken: ["photo.jpg", "photo (1).jpg"]), "photo (2).jpg")
        XCTAssertEqual(FilesViewModel.uniqueName("README", taken: ["readme"]), "README (1)")
        XCTAssertEqual(FilesViewModel.uniqueName(".env", taken: [".env"]), ".env (1)")
    }

    /// The sender refuses the whole transfer when one name is over 255 bytes.
    func testNumberedNameStaysWithinTheLimit() {
        let name = String(repeating: "\u{3042}", count: 83) + ".jpg"

        let numbered = FilesViewModel.uniqueName(name, taken: [name])

        XCTAssertEqual(numbered, String(repeating: "\u{3042}", count: 82) + " (1).jpg")
        XCTAssertLessThanOrEqual(numbered.utf8.count, 255)
    }

    private var outbox: URL { root.appendingPathComponent("outbox", isDirectory: true) }

    private func makeFile(_ path: String, contents: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }
}

#endif
