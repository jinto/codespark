import XCTest
@testable import CodeSpark

/// The scripts through real login shells: a stand-in for ssh hands the remote word
/// to `$SHELL -c`, as sshd does, with a home of its own. This Mac plays the server,
/// so what gets installed and run is the real session holder.
final class RemoteHolderTests: XCTestCase {
    private var home: URL!
    private var holder: RemoteHolder!
    private let info = SSHConnectionInfo(host: "box", user: "me", port: 2222)
    private let shells = ["/bin/zsh", "/bin/bash", "/bin/csh"] + ["/opt/homebrew/bin/fish"].filter(FileManager.default.isExecutableFile)

    override func setUpWithError() throws {
        // Short: a socket's path has 104 bytes, and the real temporary folder uses half.
        home = URL(fileURLWithPath: "/tmp/csrh-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/CodeSpark Sessions.app/Contents/MacOS/codespark-sessions")
        holder = RemoteHolder(ssh: home.appendingPathComponent("ssh").path, macHelper: { helper })
        try log(into: "/bin/zsh")
    }

    override func tearDown() async throws {
        _ = try? sh("for r in \(home.path)/.local/share/codespark/holder/*/run; do for s in \(home.path)/.local/state/codespark/*; do \"$r\" end \"$s\" $(\"$r\" list \"$s\"); done; done")
        try? FileManager.default.removeItem(at: home)
    }

    private func log(into shell: String, before: String = "") throws {
        let stub = """
            #!/bin/sh
            echo "$*" >> \(home.path)/asked
            while [ "$1" != -- ]; do shift; done
            shift 2
            \(before)
            exec env -i HOME=\(home.path) PATH=/usr/bin:/bin SHELL=\(shell) \(shell) -c "$*"
            """
        try stub.write(toFile: holder.ssh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: holder.ssh)
    }

    @discardableResult
    private func sh(_ command: String, input: Data? = nil, then later: Data? = nil, hangingUpAfter seconds: Double = 10) throws -> String {
        let process = Process(), output = Pipe(), source = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardOutput = output
        process.standardError = output
        process.standardInput = source
        try process.run()
        if let input { source.fileHandleForWriting.write(input) }
        if let later { DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { source.fileHandleForWriting.write(later) } }
        // The far side takes the end of its input for the end of the link.
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { try? source.fileHandleForWriting.close() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func probed() async throws -> RemoteMachine {
        let probe = await holder.probe(info)
        return try XCTUnwrap(probe).machine
    }

    /// Opens a shell the way a tab does and returns what it said until it was over.
    private func open(_ id: String, _ machine: RemoteMachine, at path: String? = nil, typing: String, seconds: Double = 10) throws -> String {
        var info = info
        info.remotePath = path
        let command = holder.command(for: id, on: info, machine: machine, installingTerminfo: nil)
        var hello: [UInt8] = [1, UInt8(ascii: "n"), 0, 24, 0, 80] + Array(repeating: 7, count: 16)
        hello = [UInt8(ascii: "H"), 0, 0, 0, UInt8(hello.count)] + hello
        func input(_ text: String) -> [UInt8] { [UInt8(ascii: "i"), 0, 0, 0, UInt8(text.utf8.count)] + Array(text.utf8) }
        // fish asks the terminal what it is, twice, and waits ten seconds for each answer.
        let isFish = try String(contentsOfFile: holder.ssh, encoding: .utf8).contains("bin/fish")
        hello += input(isFish ? "\u{1B}[?62;22c" : typing)
        return try sh("/bin/sh -c \(RemoteShell.quoted(command)) ssh -o BatchMode=yes", input: Data(hello), then: isFish ? Data(input("\u{1B}[1;1R\u{1B}[?62;22c" + typing)) : nil, hangingUpAfter: seconds)
    }

    func test_a_server_is_recognised_through_any_login_shell() async throws {
        var seen: Set<String> = []
        for shell in shells {
            try log(into: shell, before: "echo 'Welcome to prod!'")
            let machine = try await probed()
            XCTAssertEqual(machine.system, .mac, shell)
            XCTAssertEqual(machine.id.count, 12, shell)
            seen.insert(machine.id)
        }
        XCTAssertEqual(seen.count, 1, "one machine, one name")
        let asked = try String(contentsOf: home.appendingPathComponent("asked"), encoding: .utf8)
        XCTAssertTrue(asked.contains("BatchMode=yes") && asked.contains("-p 2222 -- me@box"), asked)
    }

    func test_a_server_that_cannot_keep_shells_is_not_offered() async throws {
        try log(into: "/bin/zsh", before: "echo 'Permission denied (publickey).' >&2; exit 255")
        let refused = await holder.probe(info)
        XCTAssertNil(refused)
        try log(into: "/bin/zsh", before: "sleep 30")
        let start = Date()
        let silent = await holder.probe(info)
        XCTAssertNil(silent)
        XCTAssertLessThan(Date().timeIntervalSince(start), 8)
        let deep = home.appendingPathComponent(String(repeating: "x", count: 50)).path
        try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        try log(into: "/bin/zsh", before: "exec env -i HOME=\(deep) PATH=/usr/bin:/bin /bin/sh -c \"$*\"")
        let long = await holder.probe(info)
        XCTAssertNil(long, "a socket cannot be bound there")
    }

    func test_installing_opening_and_ending_through_any_login_shell() async throws {
        for (index, shell) in shells.enumerated() {
            try log(into: shell, before: "echo 'Welcome to prod!'")
            let machine = try await probed()
            try await holder.install(info, on: machine)
            let folder = home.appendingPathComponent("it's a!b \(index)").path
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let said = try open("tab\(index)", machine, at: folder, typing: "pwd; echo \"[$TERM][$TERM_PROGRAM]\"; tty; echo \"$SSH_TTY\"; exit\n")
            XCTAssertTrue(said.contains("__CODESPARK_REMOTE__ ready"), "\(shell): \(said)")
            XCTAssertTrue(said.contains(folder), "\(shell): \(said)")
            XCTAssertTrue(said.contains("[xterm-ghostty][ghostty]"), "\(shell): \(said)")
            XCTAssertGreaterThanOrEqual(said.components(separatedBy: "/dev/ttys").count, 3, "\(shell): \(said)")

            _ = try open("long\(index)", machine, typing: "sleep 60\n", seconds: 2)
            let ended = await holder.end(["long\(index)", "never"], on: info, machine: machine)
            XCTAssertEqual(ended, ["long\(index)", "never"], shell)
        }
        let versions = try FileManager.default.contentsOfDirectory(atPath: home.path + "/.local/share/codespark/holder")
        XCTAssertEqual(versions.count, 1, "installed once, nothing left aside: \(versions)")
    }

    func test_a_folder_that_is_gone_is_said_and_starts_nothing() async throws {
        let machine = try await probed()
        try await holder.install(info, on: machine)
        let said = try open("tab", machine, at: "/no/such", typing: "")
        XCTAssertTrue(said.contains("cannot open the folder /no/such"), said)
        XCTAssertFalse(try sh("ls \(home.path)/.local/state/codespark/*").contains("lock"))
    }

    func test_another_machine_gets_nothing_done() async throws {
        let machine = try await probed()
        let other = RemoteMachine(id: "000000000000", system: machine.system)
        do { try await holder.install(info, on: other); XCTFail("installed") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path + "/.local"))
        XCTAssertTrue(try open("tab", other, typing: "").contains("__CODESPARK_REMOTE__ machine"))
        let ended = await holder.end(["tab"], on: info, machine: other)
        XCTAssertEqual(ended, [], "a stranger's 'no such shell' is not an end")
    }

    func test_an_unreachable_server_ends_nothing() async throws {
        let machine = try await probed()
        try log(into: "/bin/zsh", before: "exit 255")
        let ended = await holder.end(["tab"], on: info, machine: machine)
        XCTAssertEqual(ended, [])
    }

    func test_half_an_archive_is_not_installed() async throws {
        let machine = try await probed()
        try log(into: "/bin/zsh", before: "case \"$(wc -l < \(home.path)/asked | tr -d ' ')\" in 3) head -c 200000 > \(home.path)/half; exec < \(home.path)/half;; esac")
        do { try await holder.install(info, on: machine); XCTFail("installed") } catch {
            XCTAssertTrue(error.localizedDescription.contains("did not arrive whole"), error.localizedDescription)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path + "/.local/share/codespark/holder"), [])
        XCTAssertTrue(try open("tab", machine, typing: "").contains("__CODESPARK_REMOTE__ failed"))
    }

    /// The wrong program for the machine stands in for a home that can't run any.
    func test_a_helper_that_cannot_run_is_not_installed() async throws {
        let machine = try await probed()
        do { try await holder.install(info, on: RemoteMachine(id: machine.id, system: .linuxX86)); XCTFail("installed") } catch {
            XCTAssertTrue(error.localizedDescription.contains("does not run there"), error.localizedDescription)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path + "/.local/share/codespark/holder"), [])
    }

    func test_two_installs_at_once_leave_one_that_works() async throws {
        let machine = try await probed()
        async let one: Void = holder.install(info, on: machine)
        async let two: Void = holder.install(info, on: machine)
        _ = try await (one, two)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path + "/.local/share/codespark/holder").count, 1)
        XCTAssertTrue(try open("tab", machine, typing: "echo works-$((1+1)); exit\n").contains("works-2"))
    }

    func test_removing_refuses_while_another_computers_shell_is_alive() async throws {
        let machine = try await probed()
        try await holder.install(info, on: machine)
        for id in ["mine", "theirs"] { _ = try open(id, machine, typing: "sleep 60\n", seconds: 2) }
        do { try await holder.remove(from: info, machine: machine, ending: ["mine"]); XCTFail("removed") } catch {
            XCTAssertTrue(error.localizedDescription.contains("another computer"), error.localizedDescription)
        }
        XCTAssertTrue(try sh("ls \(home.path)/.local/state/codespark/*").contains("mine.lock"), "refusing ended it anyway")
        try await holder.remove(from: info, machine: machine, ending: ["mine", "theirs"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path + "/.local/share/codespark/holder"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path + "/.local/state/codespark/" + machine.id))
    }

    func test_removing_refuses_when_nothing_can_tell_whether_shells_live() async throws {
        let machine = try await probed()
        try await holder.install(info, on: machine)
        _ = try open("theirs", machine, typing: "sleep 60\n", seconds: 1)
        let helpers = home.path + "/.local/share/codespark"
        try sh("mv \(helpers)/holder \(helpers)/away")
        do { try await holder.remove(from: info, machine: machine, ending: []); XCTFail("removed") } catch {}
        XCTAssertTrue(try sh("ls \(home.path)/.local/state/codespark/*").contains("theirs.lock"))
        try sh("mv \(helpers)/away \(helpers)/holder")
    }

    /// The bundle the Mac's own tabs use sits in a folder named by its signature;
    /// here it is the app's, whose folder has a plain name.
    func test_the_command_leaves_room_for_options_before_the_host() async throws {
        let command = holder.command(for: "id", on: info, machine: RemoteMachine(id: "x", system: .linuxX86), installingTerminfo: "QUJD")
        XCTAssertTrue(command.contains(" \"$@\" -T -p 2222 -- 'me@box' "), command)
        XCTAssertTrue(command.revealingRemoteScripts.contains("exec \"$run\" open --remote \"$state\" 'id'"))
        XCTAssertFalse(command.contains("QUJD"), "scripts cross as base64")
    }
}
