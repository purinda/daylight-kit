import Foundation
import Testing
@testable import DaylightSharing

struct ShareFilesTests {
    private let files = FileManager.default

    private func withFolder(_ body: (URL) throws -> Void) throws {
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        try body(folder)
    }

    @Test func cancelsBeforeTheDocumentProviderIsAskedToOpenAFile() {
        let request = ShareOpenRequest()
        request.cancel()
        #expect(throws: CancellationError.self) { try request.open(files.temporaryDirectory) }
    }

    @Test func sendsOnlyRegularFilesAndStopsOnChange() throws {
        try withFolder { folder in
            let selected = folder.appending(path: "Paper.pdf")
            let alias = folder.appending(path: "Alias")
            let bytes = Data(repeating: 1, count: 65_545)
            try bytes.write(to: selected)
            try files.createSymbolicLink(at: alias, withDestinationURL: selected)
            #expect(throws: ShareFileError.self) { try ShareSource(folder) }
            #expect(throws: ShareFileError.self) { try ShareSource(alias) }

            let file = try ShareSource(selected)
            #expect(file.size == 65_545)
            #expect(try file.read(at: 0) == bytes.prefix(65_536))
            #expect(try file.read(at: 65_536) == bytes.suffix(9))
            #expect(try file.read(at: 65_545).isEmpty)
            try Data([7]).write(to: selected)
            #expect(throws: ShareFileError.self) { try file.read(at: 0) }
        }
    }

    @Test func savesAtomicallyAndNeverReplacesAName() throws {
        try withFolder { folder in
            let name = "Résumé with spaces.pdf"
            let staged = try ShareDestination(folder: folder, name: name, size: 4)
            try staged.write(Data([1, 2, 3, 4]), at: 0)
            let ready = try staged.flush()
            #expect(try files.contentsOfDirectory(atPath: folder.path).isEmpty)
            let existing = folder.appending(path: name)
            try Data([9]).write(to: existing)
            let alias = folder.appending(path: "Résumé with spaces (2).pdf")
            try files.createSymbolicLink(at: alias, withDestinationURL: existing)
            let published = try ready.publish()
            #expect(published.lastPathComponent == "Résumé with spaces (3).pdf")
            #expect(try Data(contentsOf: existing) == Data([9]))
            #expect(try Data(contentsOf: alias) == Data([9]))
            #expect(try Data(contentsOf: published) == Data([1, 2, 3, 4]))
        }
    }

    @Test func onlyCompleteFilesCanBeFlushed() throws {
        try withFolder { folder in
            let partial = try ShareDestination(folder: folder, name: "Partial", size: 4)
            try partial.write(Data([1]), at: 0)
            #expect(throws: ShareFileError.self) { try partial.write(Data([5]), at: 4) }
            #expect(throws: ShareFileError.self) { try partial.flush() }
            let empty = try ShareDestination(folder: folder, name: "Empty", size: 0)
            #expect(try Data(contentsOf: empty.flush().publish()).isEmpty)
            #expect(try files.contentsOfDirectory(atPath: folder.path) == ["Empty"])
        }
    }

    @Test func unsafeNamesAndReplacedFoldersAreNeverFollowed() throws {
        try withFolder { folder in
            for name in ["..", "../unsafe", ".hidden", "a:b"] {
                #expect(throws: ShareFileError.self) { try ShareDestination(folder: folder, name: name, size: 0) }
            }
            let received = folder.appending(path: "Received", directoryHint: .isDirectory)
            let staged = try ShareDestination(folder: received, name: "Safe", size: 0)
            let ready = try staged.flush()
            let moved = folder.appending(path: "Moved")
            try files.moveItem(at: received, to: moved)
            try files.createSymbolicLink(at: received, withDestinationURL: moved)
            #expect(throws: ShareFileError.self) { try ready.publish() }
            #expect(throws: (any Error).self) { try ShareDestination(folder: received, name: "Other", size: 0) }
            #expect(try files.contentsOfDirectory(atPath: moved.path).isEmpty)
        }
    }
}
