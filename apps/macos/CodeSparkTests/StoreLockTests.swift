import XCTest
@testable import CodeSpark

/// Two apps on one store: the second marks the first one's live tabs
/// interrupted and restores them as its own. So one store has one app.
final class StoreLockTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private var store: String { directory.appendingPathComponent("store.sqlite3").path }

    func test_a_second_app_never_opens_the_store() throws {
        let first = try StoreLock(storePath: store)
        XCTAssertThrowsError(try LiveProjectCoreClient(storePath: store)) { error in
            XCTAssertEqual((error as? StoreLock.HeldByAnother)?.pid, getpid())
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store), "진 쪽이 SQLite 파일을 만들었다")
        withExtendedLifetime(first) {}
    }

    func test_a_client_holds_the_store_until_it_is_gone() throws {
        var client: LiveProjectCoreClient? = try LiveProjectCoreClient(storePath: store)
        XCTAssertThrowsError(try StoreLock(storePath: store))
        withExtendedLifetime(client) {}
        client = nil
        XCTAssertNoThrow(try StoreLock(storePath: store))
    }

    func test_a_symlinked_path_is_the_same_store() throws {
        let alias = directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        defer { try? FileManager.default.removeItem(at: alias) }
        let first = try StoreLock(storePath: store)
        XCTAssertThrowsError(try StoreLock(storePath: alias.appendingPathComponent("store.sqlite3").path))
        withExtendedLifetime(first) {}

        // The store file itself can be the link.
        let real = directory.appendingPathComponent("real.sqlite3")
        FileManager.default.createFile(atPath: real.path, contents: nil)
        let link = directory.appendingPathComponent("link.sqlite3")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let second = try StoreLock(storePath: link.path)
        XCTAssertThrowsError(try StoreLock(storePath: real.path))
        withExtendedLifetime(second) {}
    }

    func test_a_killed_app_leaves_nothing_behind() throws {
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        holder.arguments = ["-MFcntl=:flock", "-e",
                            "$|=1; open F, '>>', $ARGV[0]; flock F, LOCK_EX or die; print 'held'; sleep 60",
                            store + ".lock"]
        let output = Pipe()
        holder.standardOutput = output
        try holder.run()
        XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 4), Data("held".utf8))
        XCTAssertThrowsError(try StoreLock(storePath: store))

        kill(holder.processIdentifier, SIGKILL)
        holder.waitUntilExit()
        XCTAssertNoThrow(try StoreLock(storePath: store))
    }

    func test_shells_do_not_inherit_the_lock() throws {
        // A shell that outlives the app would keep the store locked for good.
        let lock = try StoreLock(storePath: store)
        XCTAssertEqual(fcntl(lock.descriptor, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
    }

    func test_the_test_host_does_not_open_the_developers_store() {
        XCTAssertFalse(ProjectCoreClient.storePath.contains("Application Support"), ProjectCoreClient.storePath)
    }
}
