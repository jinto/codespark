import XCTest
@testable import CodeSpark

final class SessionHelperTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func installed() throws -> URL {
        try XCTUnwrap(SessionHelper.installed(under: root), "사본을 못 만들면 모든 탭이 조용히 옛 방식으로 열린다")
    }

    func test_the_copy_runs_and_carries_what_a_shell_needs() throws {
        let executable = try installed()
        XCTAssertTrue(executable.path.hasPrefix(root.path))
        let resources = executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
        for needed in ["terminfo/78/xterm-ghostty", "ghostty/shell-integration/zsh/.zshenv", "ghostty/shell-integration/fish"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: resources.appendingPathComponent(needed).path), needed)
        }
        let process = Process()
        process.executableURL = executable
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 2, "usage")
    }

    func test_a_second_launch_uses_the_same_copy() throws {
        let first = try installed()
        let made = try FileManager.default.attributesOfItem(atPath: first.path)[.systemFileNumber] as? Int
        let second = try installed()
        XCTAssertEqual(first, second)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: second.path)[.systemFileNumber] as? Int, made)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1, "임시 파일이 남았다")
    }

    func test_a_damaged_copy_is_left_alone_and_replaced_beside_it() throws {
        // Shells may be running from it: writing over a signed executable gets them killed.
        let first = try installed()
        let resource = first.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/ghostty/shell-integration/zsh/.zshenv")
        try Data("echo not ours\n".utf8).write(to: resource)
        let second = try installed()
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(second, try installed())
    }

    func test_the_copy_is_not_quarantined() throws {
        // The app was already allowed to run; its own helper must not ask again.
        let executable = try installed()
        XCTAssertEqual(getxattr(executable.path, "com.apple.quarantine", nil, 0, 0, 0), -1)
    }

    func test_nowhere_to_write_means_no_helper() {
        XCTAssertNil(SessionHelper.installed(under: URL(fileURLWithPath: "/dev/null/nowhere")))
    }

    func test_each_store_has_its_own_sockets_and_they_fit() throws {
        let home = URL(fileURLWithPath: "/Users/someone")
        let a = try XCTUnwrap(SessionHelper.socketDirectory(forStore: "/a/store.sqlite3", home: home))
        let b = try XCTUnwrap(SessionHelper.socketDirectory(forStore: "/b/store.sqlite3", home: home))
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a, SessionHelper.socketDirectory(forStore: "/a/store.sqlite3", home: home))
        // sun_path holds 104 bytes with its NUL.
        XCTAssertLessThan((a + "/" + String(repeating: "f", count: 36)).utf8.count, 104)
        let deep = URL(fileURLWithPath: "/Users/" + String(repeating: "x", count: 60))
        XCTAssertNil(SessionHelper.socketDirectory(forStore: "/a/store.sqlite3", home: deep))
    }

    func test_shells_are_kept_unless_the_user_turned_it_off() throws {
        let suite = "SessionHelperTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let holders = try XCTUnwrap(SessionHolders(store: "/tmp/\(suite).sqlite3", defaults: defaults) { nil })

        XCTAssertTrue(holders.opensNewTabs)
        defaults.set(false, forKey: StorageKeys.keepsShellsRunning)
        XCTAssertFalse(holders.opensNewTabs)
    }
}
