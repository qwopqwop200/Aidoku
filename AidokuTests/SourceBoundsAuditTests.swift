import Foundation
import Testing
import ZIPFoundation
@testable import Aidoku

struct KavitaPageCountBoundsTests {
    @Test func rejectsNegativeAndClampsHugeCounts() {
        #expect(KavitaVolume.Chapter.boundedPageCount(-1) == nil)
        #expect(KavitaVolume.Chapter.boundedPageCount(42) == 42)
        #expect(KavitaVolume.Chapter.boundedPageCount(Int.max) == KavitaVolume.Chapter.maximumPageCount)
    }
}

struct SourcePackageExtractorTests {
    private struct Fixture {
        let folder: URL
        var archiveURL: URL { folder.appendingPathComponent("source.aix") }
        var destination: URL { folder.appendingPathComponent("out", isDirectory: true) }

        init() {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        func makeArchive(_ files: [(path: String, data: Data)], symlink: (path: String, target: String)? = nil) throws {
            let archive = try Archive(url: archiveURL, accessMode: .create)
            for file in files {
                try archive.addEntry(with: file.path, type: .file, uncompressedSize: Int64(file.data.count),
                                     compressionMethod: .deflate) { position, size in
                    file.data.subdata(in: Int(position)..<Int(position) + size)
                }
            }
            if let symlink {
                let target = Data(symlink.target.utf8)
                try archive.addEntry(with: symlink.path, type: .symlink, uncompressedSize: Int64(target.count)) { position, size in
                    target.subdata(in: Int(position)..<Int(position) + size)
                }
            }
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }
    }

    @Test func extractsValidPackage() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        try fixture.makeArchive([("Payload/source.json", Data("{}".utf8)), ("./Payload/res/icon.png", Data(repeating: 7, count: 300))])
        try SourcePackageExtractor.extract(fixture.archiveURL, to: fixture.destination)
        let manifest = fixture.destination.appendingPathComponent("Payload/source.json")
        #expect(try Data(contentsOf: manifest) == Data("{}".utf8))
        #expect(try Data(contentsOf: fixture.destination.appendingPathComponent("Payload/res/icon.png")).count == 300)
    }

    /// iOS temporary folders live under `/private/var`; standardizing dropped `/private` only for paths that exist,
    /// so the second new file was taken for an escape and every real `.aix` import failed.
    @Test func extractsUnderPrivatePrefixedFolder() throws {
        let folder = URL(fileURLWithPath: "/private/tmp/aidoku-aix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archiveURL = folder.appendingPathComponent("source.aix")
        let archive = try Archive(url: archiveURL, accessMode: .create)
        for (path, data) in [("Payload/filters.json", Data("[]".utf8)), ("Payload/icon.png", Data(repeating: 1, count: 64)),
                             ("Payload/source.json", Data("{}".utf8))] {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        let destination = folder.appendingPathComponent("package", isDirectory: true)
        try SourcePackageExtractor.extract(archiveURL, to: destination)
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("Payload/source.json").path))
    }

    @Test(arguments: ["Payload/../../escape.txt", "/absolute.txt"])
    func rejectsTraversalWithoutWriting(path: String) throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        try fixture.makeArchive([("Payload/source.json", Data("{}".utf8)), (path, Data("x".utf8))])
        #expect(throws: SourcePackageExtractor.Failure.unsafePath(path)) {
            try SourcePackageExtractor.extract(fixture.archiveURL, to: fixture.destination)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.folder.appendingPathComponent("escape.txt").path))
    }

    @Test func rejectsSymlinkEntries() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        try fixture.makeArchive([("Payload/source.json", Data("{}".utf8))], symlink: ("Payload/link", "/etc"))
        #expect(throws: SourcePackageExtractor.Failure.unsupportedEntry("Payload/link")) {
            try SourcePackageExtractor.extract(fixture.archiveURL, to: fixture.destination)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.path))
    }

    @Test func enforcesPerEntrySize() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        // Highly compressible data stands in for a small zip bomb.
        try fixture.makeArchive([("Payload/source.json", Data("{}".utf8)), ("Payload/bomb.bin", Data(count: 4096))])
        var limits = SourcePackageExtractor.Limits()
        limits.maximumEntryBytes = 1024
        #expect(throws: SourcePackageExtractor.Failure.entryTooLarge("Payload/bomb.bin")) {
            try SourcePackageExtractor.extract(fixture.archiveURL, to: fixture.destination, limits: limits)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.path))
    }

    @Test func enforcesTotalSize() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        try fixture.makeArchive([("Payload/a.bin", Data(count: 600)), ("Payload/b.bin", Data(count: 600))])
        var limits = SourcePackageExtractor.Limits()
        limits.maximumEntryBytes = 1000
        limits.maximumTotalBytes = 1000
        #expect(throws: SourcePackageExtractor.Failure.totalTooLarge) {
            try SourcePackageExtractor.extract(fixture.archiveURL, to: fixture.destination, limits: limits)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.path))
        limits.maximumTotalBytes = 1200
        try SourcePackageExtractor.extract(fixture.archiveURL, to: fixture.destination, limits: limits)
    }
}
