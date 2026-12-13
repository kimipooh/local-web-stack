import Darwin
import Foundation
import LocalWebCore

let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 2 else { exit(2) }
let home = URL(fileURLWithPath: args[0]).standardizedFileURL
let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: "lws-test").resolvingSymlinksInPath()
let configured = ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"]
let bases = configured.map { [URL(fileURLWithPath: $0).resolvingSymlinksInPath()] }
    ?? ["dbadmin-2101", "dbadmin-0101"].map { root.appending(path: $0) }
guard home.resolvingSymlinksInPath().path == home.path, home.lastPathComponent == "a",
      bases.contains(where: { $0.path.hasPrefix(root.path + "/") && home.path.hasPrefix($0.path + "/bk-") })
else { exit(2) }

let stack = LocalStack(home: home)
let site = args[1]
while let action = readLine() {
    switch action {
    case "site-start": try stack.start(site: site)
    case "site-stop": _ = try stack.stop()
    case "db-start": try stack.startDatabaseService(target: "stack")
    case "db-stop": try stack.stopDatabaseService(target: "stack")
    case "open": _ = try stack.openDatabaseAdmin()
    case "close": try stack.stopDatabaseAdmin()
    default: exit(2)
    }
    FileHandle.standardOutput.write(Data("OK\n".utf8))
}
