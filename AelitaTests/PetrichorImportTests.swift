import Foundation
import GRDB
import Testing
@testable import Aelita

extension SharedState {
    @Suite struct PetrichorImportTests {
        private let directory: URL

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("petrichor-import-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        private func makeDatabase(_ name: String, sql: [String]) throws -> URL {
            let url = directory.appendingPathComponent(name)
            let queue = try DatabaseQueue(path: url.path)
            try queue.write { db in
                for statement in sql { try db.execute(sql: statement) }
            }
            try queue.close()
            return url
        }

        @Test func rejectsADatabaseThatIsNotALibrary() throws {
            let source = try makeDatabase("petrichor.db", sql: ["CREATE TABLE other (id INTEGER)"])
            #expect(throws: PetrichorImport.Failure.self) {
                try PetrichorImport.stage(from: source, into: directory)
            }
        }

        @Test func rejectsANewerLibrary() throws {
            let source = try makeDatabase("petrichor.db", sql: [
                "CREATE TABLE tracks (id INTEGER)",
                "CREATE TABLE folders (id INTEGER)",
                "CREATE TABLE grdb_migrations (identifier TEXT)",
                "INSERT INTO grdb_migrations VALUES ('v99_unknown')"
            ])
            #expect(throws: PetrichorImport.Failure.self) {
                try PetrichorImport.stage(from: source, into: directory)
            }
        }

        @Test func replacesTheLibraryAndKeepsABackup() throws {
            let library = try makeDatabase("aelita.db", sql: ["CREATE TABLE old (id INTEGER)"])
            _ = try makeDatabase(PetrichorImport.pendingFilename, sql: ["CREATE TABLE new (id INTEGER)"])

            #expect(try PetrichorImport.applyPending(to: library, appDirectory: directory))

            let current = try DatabaseQueue(path: library.path)
            #expect(try current.read { try $0.tableExists("new") })
            let backup = directory.appendingPathComponent(PetrichorImport.backupFilename)
            let previous = try DatabaseQueue(path: backup.path)
            #expect(try previous.read { try $0.tableExists("old") })
            #expect(try !PetrichorImport.applyPending(to: library, appDirectory: directory))
        }
    }
}
