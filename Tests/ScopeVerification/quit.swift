import Foundation
@testable import LocalWebCore

let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: "lws-test").resolvingSymlinksInPath()
guard CommandLine.arguments.count == 2,
      let testDirectory = ProcessInfo.processInfo.environment["LOCALWEB_SERVICE_TEST_DIR"] else { throw CreationMismatch() }
let slot = URL(fileURLWithPath: testDirectory).resolvingSymlinksInPath()
let path = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
guard slot.path.hasPrefix(root.path + "/"), path.path.hasPrefix(slot.path + "/"),
      path.path == path.resolvingSymlinksInPath().path else { throw CreationMismatch() }
let stack = LocalStack(home: path)
stack.beginDatabaseAdminTermination()
_ = try stack.shutDown(saveChanges: true)
