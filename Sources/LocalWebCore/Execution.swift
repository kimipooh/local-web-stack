import Foundation
import Darwin
import CLocalWeb

let commandEnvironment = [
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
    "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
    "LC_ALL": "C",
    "HOMEBREW_NO_AUTO_UPDATE": "1",
    "HOMEBREW_NO_ANALYTICS": "1",
    "PHP_INI_SCAN_DIR": "",
]

struct CommandResult {
    let code: Int32
    let text: String
    var ok: Bool { code == 0 }
}

func unlinkedFile() throws -> FileHandle {
    var template = Array(fs.temporaryDirectory.appending(path: "localweb.XXXXXX").path.utf8CString)
    let fd = mkstemp(&template)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    unlink(&template)
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

func command(_ url: URL, _ arguments: [String], input: String = "",
             environment: [String: String] = commandEnvironment, timeout: Double = 4,
             inputFile: URL? = nil, outputFile: URL? = nil, captureErrors: Bool = true,
             discardOutput: Bool = false, workingDirectory: URL? = nil) -> CommandResult {
    do {
        let output = try unlinkedFile()
        defer { try? output.close() }
        let stdin = try inputFile.map(FileHandle.init(forReadingFrom:)) ?? unlinkedFile()
        defer { try? stdin.close() }
        if inputFile == nil {
            try stdin.write(contentsOf: Data(input.utf8))
            try stdin.seek(toOffset: 0)
        }
        let stdout: FileHandle
        if let outputFile {
            let fd = open(outputFile.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return CommandResult(code: -1, text: "") }
            stdout = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else {
            stdout = output
        }
        defer { if outputFile != nil { try? stdout.close() } }
        let process = Process()
        process.executableURL = url
        process.currentDirectoryURL = workingDirectory
        process.arguments = arguments
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = captureErrors && !discardOutput ? output : FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            let failure = error as NSError
            return CommandResult(code: -1, text: coreText("execution.cannot-start-external-command", String(describing: failure.domain), String(describing: failure.code)))
        }
        let child = identity(process.processIdentifier)
        let deadline = ContinuousClock.now + .seconds(timeout)
        while process.isRunning && ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.02) }
        guard !process.isRunning else {
            if let child, signalOwned(child, SIGKILL) { process.waitUntilExit() }
            return CommandResult(code: -1, text: coreText("execution.external-command-timed-out"))
        }
        try output.seek(toOffset: 0)
        let data = try output.read(upToCount: 262_144) ?? Data()
        return CommandResult(code: process.terminationStatus, text: String(decoding: data, as: UTF8.self))
    } catch {
        return CommandResult(code: -1, text: "")
    }
}

func systemCommand(_ path: String, _ arguments: [String], timeout: Double = 4) -> String {
    let result = command(URL(fileURLWithPath: path), arguments, timeout: timeout)
    return result.ok ? result.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
}

func identity(_ pid: Int32) -> ProcessIdentity? {
    guard pid > 1 else { return nil }
    var start: UInt64 = 0
    var path = [CChar](repeating: 0, count: Int(LW_MAX_PROCESS_PATH))
    guard lw_identity(pid, &start, &path, UInt32(path.count)) != 0,
          let end = path.firstIndex(of: 0) else { return nil }
    let executable = String(decoding: path[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    return ProcessIdentity(pid: pid, start: start, executable: executable)
}

func readRecord(_ service: String, _ layout: Layout) -> ServiceRecord? {
    let file = layout.record(service)
    guard !entryIsMissing(file) else { return nil }
    return try? decode(ServiceRecord.self, from: file)
}

func owned(_ record: ServiceRecord?) -> ProcessIdentity? {
    guard let process = record?.process, identity(process.pid) == process else { return nil }
    return process
}

enum RecordedProcessState {
    case stopped, running, unknown
}

func checkRecordedProcess(_ process: ProcessIdentity) -> RecordedProcessState {
    switch lw_check_recorded_process(process.pid, process.start, process.executable) {
    case LW_PROCESS_STOPPED: .stopped
    case LW_PROCESS_RUNNING: .running
    default: .unknown
    }
}

func spawn(_ service: String, executable: URL, arguments: [String], layout: Layout,
           environment: [String: String], launcher: (URL, [String])? = nil, dataDirectory: FolderIdentity? = nil) throws {
    let executable = canonical(executable)
    let program = launcher?.0 ?? executable
    let prefix = launcher.map { [$0.0.path] + $0.1 } ?? []
    let output = open(layout.log(service).path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard output >= 0 else { throw LocalWebError(StoredMessage("execution.cannot-open-log")) }
    defer { close(output) }
    let argv = (prefix + [executable.path] + arguments).map { strdup($0) } + [nil]
    let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { (argv + envp).forEach { free($0) } }

    var gate: Int32 = -1
    let pid = lw_spawn(program.path, argv, envp, layout.root.path, output, &gate)
    guard pid > 1 else { throw LocalWebError(StoredMessage("execution.cannot-create-process")) }
    defer { close(gate) }
    guard let child = identity(pid) else { throw LocalWebError(StoredMessage("execution.cannot-read-process-start-time")) }
    let expected = ProcessIdentity(pid: pid, start: child.start, executable: executable.path)
    try encode(ServiceRecord(process: expected, transition: .starting, error: nil, dataDirectory: dataDirectory),
               to: layout.record(service))
    var token: UInt8 = 1
    guard write(gate, &token, 1) == 1 else { throw LocalWebError(StoredMessage("execution.cannot-start-process")) }
}

func signalOwned(_ process: ProcessIdentity, _ signal: Int32) -> Bool {
    identity(process.pid) == process && kill(process.pid, signal) == 0
}

func eventually(seconds: Double, _ body: () -> Bool) -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    repeat {
        if body() { return true }
        Thread.sleep(forTimeInterval: 0.075)
    } while ContinuousClock.now < deadline
    return false
}
