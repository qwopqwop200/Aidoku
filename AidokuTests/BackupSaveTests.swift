import Foundation
import Testing
@testable import Aidoku

@Suite struct BackupSaveTests {
    @Test func saveAndRename() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let backup = Backup(date: .now, name: "original")
        #expect(await BackupManager.shared.save(backup: backup, url: url))
        #expect(Backup.load(from: url)?.name == "original")
        let renamed = await BackupManager.shared.renameBackup(url: url, name: "renamed")
        #expect(renamed)
        #expect(Backup.load(from: url)?.name == "renamed")
    }

    @Test func writeToMissingDirectoryFails() async {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("backup.aib")
        #expect(await BackupManager.shared.save(backup: Backup(date: .now), url: url) == false)
    }
}
