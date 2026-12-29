import CryptoKit
import Foundation

/// A server account that can keep shells: which machine, and what runs there.
struct RemoteMachine: Codable, Equatable {
    enum System: String, Codable { case linuxX86 = "linux-x86_64", linuxARM = "linux-aarch64", mac = "darwin-arm64" }
    /// A hash of the machine's own id and the account. Not the host name: that
    /// changes, and every running shell would read as gone.
    let id: String
    let system: System
}

/// The session holder on a server: finding out whether it can run there, putting
/// it there, and speaking to it. `SessionHolder/holder.c` is what runs.
///
/// Everything here is one ssh round trip with a script for the far `/bin/sh`.
/// None of them can ask for a password, except the one a tab runs (`command`).
struct RemoteHolder {
    struct Failure: Error, LocalizedError, Equatable {
        let reason: String
        /// The server didn't answer; nothing is known about the helper.
        var isUnreachable = false
        var errorDescription: String? { reason }
        static let otherMachine = Failure(reason: "Another machine answers at this address.")
    }

    struct Probe: Equatable {
        let machine: RemoteMachine
        /// systemd is set to kill what a user leaves running at logout.
        let endsShellsAtLogout: Bool
    }

    var ssh = "/usr/bin/ssh"
    /// Where the archives for Linux are.
    var archives: URL? = Bundle.main.resourceURL?.appendingPathComponent("linux")
    /// The Mac's own copy, `…/<version>/CodeSpark Sessions.app/Contents/MacOS/codespark-sessions`.
    /// A server that is a Mac gets the same bundle.
    var macHelper: () -> URL?

    private static let marker = "__CODESPARK_ANSWER__"

    // MARK: - The scripts

    /// Sets `machine`, `state` (sockets, locks, notes) and `holders` (programs, by version).
    /// Startup files run before any script here, so an answer follows a marker.
    private static let place = #"""
        machine=
        [ -s /etc/machine-id ] && machine=$(cat /etc/machine-id)
        [ -n "$machine" ] || machine=$(PATH=$PATH:/usr/sbin ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | sed -n 's/.*"IOPlatformUUID" = "\([^"]*\)".*/\1/p')
        [ -n "$machine" ] || machine=$(uname -n)
        machine=$(printf '%s %s' "$machine" "$(id -u)" | { sha256sum 2>/dev/null || shasum -a 256 2>/dev/null || cksum; } | tr -cd 0-9a-f | cut -c1-12)
        state=$HOME/.local/state/codespark/$machine
        holders=$HOME/.local/share/codespark/holder
        answer() { printf '\n__CODESPARK_ANSWER__ %s\n' "$1"; }
        any_holder() { for run in $(cd "$holders" 2>/dev/null && ls -t); do run=$holders/$run/run; works "$run" && return; done; return 1; }
        # A home shared between machines may hold a program for another CPU. Ours says 2 to nothing.
        works() { [ -x "$1" ] && { "$1" >/dev/null 2>&1; [ $? = 2 ]; }; }

        """#

    private func arguments(_ info: SSHConnectionInfo, _ script: String) -> [String] {
        ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5"]
            + (info.port.map { ["-p", "\($0)"] } ?? [])
            + ["--", destination(info), RemoteShell.posixCommand(Self.place + script)]
    }

    private func destination(_ info: SSHConnectionInfo) -> String {
        info.user.map { "\($0)@\(info.host)" } ?? info.host
    }

    /// The first word after the marker, and every line that follows it.
    private func ask(_ info: SSHConnectionInfo, _ script: String, timeout: TimeInterval, input: URL? = nil) async throws -> (String, [String]) {
        let result: Subprocess.Result
        do { result = try await Subprocess.run(ssh, arguments(info, script), timeout: timeout, input: input) } catch {
            throw Failure(reason: error.localizedDescription, isUnreachable: true)
        }
        let lines = result.out.components(separatedBy: "\n")
        guard let at = lines.firstIndex(where: { $0.hasPrefix(Self.marker + " ") }) else {
            let said = result.err.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(reason: said.isEmpty ? "The server did not answer." : said, isUnreachable: true)
        }
        return (String(lines[at].dropFirst(Self.marker.count + 1)), lines[(at + 1)...].filter { !$0.isEmpty })
    }

    // MARK: - Asking

    /// nil when shells can't be kept there: no key to log in with, no answer, or
    /// a system we have nothing for. The tab then opens the ordinary way.
    func probe(_ info: SSHConnectionInfo) async -> Probe? {
        let script = #"""
            answer probe
            uname -s; uname -m; echo "$machine"
            [ $(printf %s "$state" | wc -c) -lt 66 ] && echo fits || echo long
            loginctl show-session -p KillUserProcesses 2>/dev/null
            """#
        guard let (_, lines) = try? await ask(info, script, timeout: 5), lines.count >= 4,
              lines[3] == "fits", !lines[2].isEmpty,
              let system = RemoteMachine.System(rawValue: "\(lines[0].lowercased())-\(lines[1])")
        else { return nil }
        return Probe(machine: RemoteMachine(id: lines[2], system: system),
                     endsShellsAtLogout: lines.dropFirst(4).contains("KillUserProcesses=yes"))
    }

    // MARK: - Installing

    /// Names the folder on the server, so that a new version gets a new one and
    /// running shells keep theirs.
    private func version(for system: RemoteMachine.System) throws -> String {
        if system == .mac {
            guard let folder = macHelper().map({ bundle(of: $0).deletingLastPathComponent() }) else {
                throw Failure(reason: "The session holder is missing from the app.")
            }
            return folder.lastPathComponent
        }
        guard let data = archive(for: system).flatMap({ try? Data(contentsOf: $0) }) else {
            throw Failure(reason: "The session holder for this server is missing from the app.")
        }
        return SHA256.hash(data: data).prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    private func bundle(of executable: URL) -> URL {
        executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func archive(for system: RemoteMachine.System) -> URL? {
        archives?.appendingPathComponent("codespark-sessions-\(system.rawValue.dropFirst("linux-".count)).tar.gz")
    }

    /// Does nothing if this version is there already. It is unpacked aside, holds
    /// a shell from beginning to end, and only then gets its name.
    func install(_ info: SSHConnectionInfo, on machine: RemoteMachine) async throws {
        let version = try version(for: machine.system)
        let check = Self.same(machine) + "[ -x \"$holders/\(version)/run\" ] && answer there || answer missing\n"
        switch try await ask(info, check, timeout: 15).0 {
        case "there": return
        case "missing": break
        default: throw Failure.otherMachine
        }

        var file = archive(for: machine.system)
        var program = "codespark-sessions"
        if machine.system == .mac, let executable = macHelper() {
            let bundle = bundle(of: executable)
            let packed = FileManager.default.temporaryDirectory.appendingPathComponent("codespark-\(UUID().uuidString).tar.gz")
            let tar = try await Subprocess.run("/usr/bin/tar", [
                "--no-mac-metadata", "-czf", packed.path, "-C", bundle.deletingLastPathComponent().path, bundle.lastPathComponent,
            ], timeout: 30)
            guard tar.status == 0 else { throw Failure(reason: tar.err) }
            file = packed
            program = "\(bundle.lastPathComponent)/Contents/MacOS/\(executable.lastPathComponent)"
        }
        defer { if machine.system == .mac, let file { try? FileManager.default.removeItem(at: file) } }

        let script = Self.same(machine) + #"""
            fail() { answer "failed"; printf '%s\n' "$1"; exit; }
            umask 077
            mkdir -p "$holders" "$state" 2>/dev/null || fail 'The home folder is not writable.'
            chmod 700 "$state"
            aside=$(mktemp -d "$holders/.partial.XXXXXX") || fail 'The home folder is not writable.'
            trap 'rm -rf "$aside"' EXIT
            said=$(tar -xzf - -C "$aside" 2>&1) || fail "The helper did not arrive whole. $said"
            ln -s \#(RemoteShell.quoted(program)) "$aside/run"
            said=$("$aside/run" try "$state" 2>&1) || fail "The helper does not run there. $said"
            [ -x "$holders/\#(version)/run" ] || mv "$aside" "$holders/\#(version)" || fail 'The home folder is not writable.'
            answer installed
            """#
        let (word, lines) = try await ask(info, script, timeout: 120, input: file)
        guard word == "installed" else { throw lines.first.map { Failure(reason: $0) } ?? .otherMachine }
    }

    private static func same(_ machine: RemoteMachine) -> String {
        "[ \"$machine\" = \(RemoteShell.quoted(machine.id)) ] || { answer machine; exit; }\n"
    }

    // MARK: - A tab's shell

    /// The first command of `codespark-sessions remote`, for the local `/bin/sh`.
    /// Its options go where `"$@"` is. The far side answers in the words of `wire.h`.
    func command(for id: String, on info: SSHConnectionInfo, machine: RemoteMachine, installingTerminfo terminfo: String?) -> String {
        // `cd .`: the folder is entered below, where failing can still be told.
        var here = info
        here.remotePath = "."
        let start = """
            export TERM=xterm-ghostty SSH_TTY=$(tty)
            \(here.remoteCommand(replaying: nil, installingTerminfo: terminfo) ?? "")
            """
        let enter = info.remotePath.map { path in
            "cd \(RemoteShell.pathExpression(path)) 2>/dev/null || export CODESPARK_FAILED=\(RemoteShell.quoted("cannot open the folder \(path)"))\n"
        } ?? ""
        let version = (try? version(for: machine.system)) ?? "none"
        let script = Self.place + """
            speak() { printf '\\n__CODESPARK_REMOTE__ %s\\n' "$1"; exit; }
            [ "$machine" = \(RemoteShell.quoted(machine.id)) ] || speak machine
            run=$holders/\(version)/run
            works "$run" || any_holder || speak 'failed the helper is not installed there any more'
            (umask 077; mkdir -p "$state")
            \(enter)export CODESPARK_START=\(RemoteShell.quoted(start))
            exec "$run" open --remote "$state" \(RemoteShell.quoted(id))
            """
        var parts = [RemoteShell.quoted(ssh), "\"$@\"", "-T"]
        if let port = info.port { parts += ["-p", "\(port)"] }
        parts += ["--", RemoteShell.quoted(destination(info)), RemoteShell.quoted(RemoteShell.posixCommand(script))]
        return parts.joined(separator: " ")
    }

    // MARK: - Ending

    /// The shells that are certainly over. Empty when the server can't be reached
    /// or another machine answers: its "no such shell" says nothing about ours.
    func end(_ ids: [String], on info: SSHConnectionInfo, machine: RemoteMachine, timeout: TimeInterval = 20) async -> Set<String> {
        let script = Self.same(machine) + """
            answer ended
            set -- \(ids.map(RemoteShell.quoted).joined(separator: " "))
            if any_holder && [ -d "$state" ]; then "$run" end "$state" "$@"
            else for id; do [ -e "$state/$id.lock" ] || echo "$id"; done; fi
            """
        guard let (word, lines) = try? await ask(info, script, timeout: timeout), word == "ended" else { return [] }
        return Set(lines).intersection(ids)
    }

    /// Takes everything of ours off the server. Refuses while a shell is alive
    /// there that is not one of `ids`: it belongs to another computer.
    func remove(from info: SSHConnectionInfo, machine: RemoteMachine, ending ids: [String]) async throws {
        let script = Self.same(machine) + """
            if any_holder && [ -d "$state" ]; then
              alive=$("$run" list "$state") || { answer unsure; exit; }
              for id in $alive; do
                case " \(ids.joined(separator: " ")) " in *" $id "*) ;; *) answer foreign; exit;; esac
              done
              [ -z "$alive" ] || "$run" end "$state" $alive >/dev/null || { answer unsure; exit; }
            elif ls "$state"/*.lock >/dev/null 2>&1; then answer unsure; exit   # nobody to ask whether they live
            fi
            rm -rf "$state" || { answer unsure; exit; }
            # Another machine with this home may still run shells from these.
            ls "${state%/*}"/*/*.lock >/dev/null 2>&1 || rm -rf "$holders"
            answer removed
            """
        switch try await ask(info, script, timeout: 30).0 {
        case "removed": return
        case "foreign": throw Failure(reason: "Shells opened from another computer are still running there.")
        case "machine": throw Failure.otherMachine
        default: throw Failure(reason: "The shells there could not be ended.")
        }
    }
}
