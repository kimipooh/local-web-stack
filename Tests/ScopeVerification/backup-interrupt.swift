import Darwin
import Foundation
@testable import LocalWebCore

// The harness ends this synthetic process at a durable checkpoint.
let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 4, let generation = UUID(uuidString: args[2]) else { exit(2) }
let home = URL(fileURLWithPath: args[0]).standardizedFileURL
let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: "lws-test").resolvingSymlinksInPath()
let configured = ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"]
let bases = configured.map { [URL(fileURLWithPath: $0).resolvingSymlinksInPath()] }
    ?? ["dbadmin-2101", "dbadmin-0101"].map { root.appending(path: $0) }
guard home.resolvingSymlinksInPath().path == home.path, home.lastPathComponent == "a",
      bases.contains(where: { $0.path.hasPrefix(root.path + "/") && home.path.hasPrefix($0.path + "/bk-") })
else { exit(2) }
var stack = LocalStack(home: home)
stack.backupCheckpoint = { phase in
    if phase == args[3] {
        signal(SIGINT, SIG_DFL)
        FileHandle.standardOutput.write(Data((phase + "\n").utf8))
        while true { pause() }
    }
}
_ = try stack.siteBackup(action: "restore", site: args[1], generation: generation, confirmSharedFiles: true)
