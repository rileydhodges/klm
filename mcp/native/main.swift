import Foundation

// One-shot helper for the KLM MCP server. Reads a JSON request from standard
// input, performs one operation, prints a JSON response and exits.

func respond(_ response: [String: Any], exitCode: Int32 = 0) -> Never {
  let data = try! JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
  FileHandle.standardOutput.write(data)
  exit(exitCode)
}

func readBackup(_ path: String) throws -> [String: [String: Any]] {
  let data = try Data(contentsOf: URL(fileURLWithPath: path))
  guard let backup = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        backup["version"] as? Int == 1,
        let values = backup["values"] as? [String: [String: Any]]
  else {
    throw ClassicOrderStoreError(code: "invalid_backup", message: "The order backup is unreadable.")
  }
  return values
}

/// Saves the current values, runs `change`, and puts them back if it fails.
func withBackup(
  store: ClassicOrderStore,
  request: [String: Any],
  regKeys: [String],
  change: () throws -> Void
) throws {
  guard let path = request["backupPath"] as? String else {
    throw ClassicOrderStoreError(code: "invalid_request", message: "A backup path is required.")
  }
  let previous = store.snapshot(regKeys: regKeys)
  let backup: [String: Any] = [
    "version": 1,
    "createdAt": ISO8601DateFormatter().string(from: Date()),
    "reason": request["reason"] as? String ?? "",
    "values": previous,
  ]
  let data = try JSONSerialization.data(
    withJSONObject: backup, options: [.prettyPrinted, .sortedKeys])
  try data.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
  do {
    try change()
  } catch {
    do {
      try store.restore(previous)
    } catch let rollbackError {
      throw ClassicOrderStoreError(
        code: "rollback_failed",
        message: "\(error.localizedDescription) Undoing the partial change also failed: "
          + "\(rollbackError.localizedDescription) The previous order is in \(path)."
      )
    }
    throw ClassicOrderStoreError(
      code: "rolled_back",
      message: "\(error.localizedDescription) The previous order was put back."
    )
  }
}

// MARK: - Installing, relocating, removing and restoring libraries

struct LibraryRecords {
  let name: String
  let regKey: String
  let urls: [String: URL]

  func existing() throws -> [String: Data] {
    try urls.filter { FileManager.default.fileExists(atPath: $0.value.path) }
      .mapValues { try Data(contentsOf: $0) }
  }
}

struct Libraries {
  let store: ClassicOrderStore
  let locations: MutationLocations
  /// Tests write to a private folder and need no authorization.
  let needsAdministrator: Bool

  func parse(_ request: [String: Any]) throws -> [LibraryRecords] {
    guard let values = request["libraries"] as? [[String: Any]],
          !values.isEmpty, values.count <= 1_000
    else {
      throw ClassicOrderStoreError(code: "invalid_request", message: "No libraries were given.")
    }
    return try values.map { value in
      let name = value["name"] as? String ?? ""
      let regKey = value["regKey"] as? String ?? ""
      return LibraryRecords(
        name: name,
        regKey: regKey,
        urls: try MutationTransaction.recordURLs(name: name, regKey: regKey, locations: locations)
      )
    }
  }

  /// Existing files with their size and date, so a preview can go stale.
  func describe(_ libraries: [LibraryRecords]) throws -> [[String: Any]] {
    try libraries.map { library in
      let files = try library.urls.values.map(\.path).sorted()
        .filter { FileManager.default.fileExists(atPath: $0) }
        .map { path -> [String: Any] in
          let attributes = try FileManager.default.attributesOfItem(atPath: path)
          return [
            "path": path,
            "size": attributes[.size] as? Int ?? 0,
            "modified": (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
          ]
        }
      return [
        "name": library.name,
        "files": files,
        "hasUserPreferences": !store.allValues(regKey: library.regKey).isEmpty,
      ]
    }
  }

  /// Saves every record and user preference of the libraries for `restore`.
  private func backUp(
    _ libraries: [LibraryRecords],
    request: [String: Any]
  ) throws -> (url: URL, recordCounts: [Int]) {
    guard let path = request["backupPath"] as? String else {
      throw ClassicOrderStoreError(code: "invalid_request", message: "A backup path is required.")
    }
    var saved = [[String: Any]]()
    for library in libraries {
      let records = try library.existing()
      for (kind, data) in records
      where !MutationTransaction.isRestorableRecord(data, kind: kind) {
        throw ClassicOrderStoreError(
          code: "not_restorable",
          message: "A record of \(library.name) is damaged and could not be put back later. "
            + "Nothing was changed."
        )
      }
      var entry: [String: Any] = [
        "name": library.name,
        "regKey": library.regKey,
        "records": records.mapValues { $0.base64EncodedString() },
      ]
      let user = store.allValues(regKey: library.regKey)
      if !user.isEmpty {
        entry["userPreferences"] = try PropertyListSerialization.data(
          fromPropertyList: user, format: .binary, options: 0
        ).base64EncodedString()
      }
      saved.append(entry)
    }
    let backup: [String: Any] = [
      "version": 1,
      "createdAt": ISO8601DateFormatter().string(from: Date()),
      "reason": request["reason"] as? String ?? "",
      "libraries": saved,
    ]
    let url = URL(fileURLWithPath: path)
    try JSONSerialization.data(withJSONObject: backup, options: [.prettyPrinted, .sortedKeys])
      .write(to: url, options: .withoutOverwriting)
    return (url, saved.map { ($0["records"] as? [String: String])?.count ?? 0 })
  }

  /// Runs `upsert` or `relocate` for each library. Both keep unrelated values
  /// of existing records, which are backed up first.
  func register(_ request: [String: Any], operation: String) throws {
    let libraries = try parse(request)
    let operations = (request["libraries"] as? [[String: Any]] ?? []).map {
      $0.merging(["version": 1, "operation": operation]) { $1 }
    }
    let existing = try libraries.filter { !(try $0.existing()).isEmpty }
    guard !existing.isEmpty else {
      try mutate(operations)
      return
    }
    let before = try describe(existing)
    let backup = try backUp(existing, request: request)
    do {
      try mutate(operations)
    } catch {
      // Keep the backup unless every record is confirmed to be untouched.
      if let current = try? describe(existing),
         NSArray(array: current).isEqual(to: before) {
        try? FileManager.default.removeItem(at: backup.url)
      }
      throw error
    }
  }

  func remove(_ libraries: [LibraryRecords], request: [String: Any]) throws {
    let backup = try backUp(libraries, request: request)
    do {
      try mutate(libraries.map {
        ["version": 1, "operation": "remove", "name": $0.name, "regKey": $0.regKey]
      })
    } catch {
      // The helper undoes its own partial work. Keep the backup unless every
      // record is confirmed to still be there.
      let current = try? describe(libraries)
      if current?.map({ ($0["files"] as? [Any])?.count ?? 0 }) == backup.recordCounts {
        try? FileManager.default.removeItem(at: backup.url)
      }
      throw error
    }
    for library in libraries {
      try store.replaceAllValues([:], regKey: library.regKey)
    }
  }

  func restore(_ request: [String: Any]) throws {
    guard let path = request["sourcePath"] as? String,
          let backup = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: path))
          ) as? [String: Any],
          backup["version"] as? Int == 1,
          let saved = backup["libraries"] as? [[String: Any]]
    else {
      throw ClassicOrderStoreError(code: "invalid_backup", message: "The backup is unreadable.")
    }
    let libraries = try parse(["libraries": saved])
    let operations: [[String: Any]] = saved.compactMap { entry in
      guard let records = entry["records"] as? [String: String], !records.isEmpty else {
        return nil
      }
      return [
        "version": 1,
        "operation": "restore",
        "name": entry["name"] ?? "",
        "regKey": entry["regKey"] ?? "",
        "records": records,
      ]
    }
    if !operations.isEmpty { try mutate(operations) }
    for (library, entry) in zip(libraries, saved) {
      guard let encoded = entry["userPreferences"] as? String,
            let data = Data(base64Encoded: encoded),
            let values = try PropertyListSerialization.propertyList(from: data, format: nil)
              as? [String: Any]
      else { continue }
      try store.replaceAllValues(values, regKey: library.regKey)
    }
  }

  private func mutate(_ operations: [[String: Any]]) throws {
    let data = try JSONSerialization.data(
      withJSONObject: ["version": 1, "operations": operations])
    guard needsAdministrator else {
      _ = try MutationTransaction.execute(requestData: data, locations: locations)
      return
    }
    let helper = URL(fileURLWithPath: CommandLine.arguments[0])
      .deletingLastPathComponent()
      .appendingPathComponent("KontaktLibraryHelper")
    guard FileManager.default.isExecutableFile(atPath: helper.path) else {
      throw ClassicOrderStoreError(
        code: "helper_unavailable",
        message: "KontaktLibraryHelper is missing. Run mcp/build.sh again."
      )
    }
    do {
      _ = try AdministratorHelper.run(helper: helper, requestData: data)
    } catch let error as AdministratorHelperError where error.code == "authorization_cancelled" {
      throw ClassicOrderStoreError(
        code: error.code,
        message: "The administrator prompt was cancelled. Nothing was changed."
      )
    }
  }
}

do {
  var arguments = Array(CommandLine.arguments.dropFirst())
  var store = ClassicOrderStore()
  if let flag = arguments.firstIndex(of: "--domain-prefix"), arguments.indices.contains(flag + 1) {
    store.domainPrefix = arguments[flag + 1]
    arguments.removeSubrange(flag...(flag + 1))
  }
  var libraries = Libraries(store: store, locations: .system, needsAdministrator: true)
  if let flag = arguments.firstIndex(of: "--test-root"), arguments.indices.contains(flag + 1) {
    let root = URL(fileURLWithPath: arguments[flag + 1], isDirectory: true)
    libraries = Libraries(
      store: store,
      locations: MutationLocations(
        serviceCenter: root.appendingPathComponent("service", isDirectory: true),
        preferences: root.appendingPathComponent("preferences", isDirectory: true),
        installedProducts: root.appendingPathComponent("installed", isDirectory: true)
      ),
      needsAdministrator: false
    )
    arguments.removeSubrange(flag...(flag + 1))
  }
  if arguments == ["status"] {
    respond([
      "kontaktRunning": ClassicOrderStore.kontaktIsRunning(),
      "alphabeticalSort": store.alphabeticalSortNames(),
    ])
  }

  let input = FileHandle.standardInput.readDataToEndOfFile()
  guard let request = try JSONSerialization.jsonObject(with: input) as? [String: Any] else {
    throw ClassicOrderStoreError(code: "invalid_request", message: "The request is invalid.")
  }
  switch arguments {
  case ["save"]:
    let entries = try ClassicOrderStore.parseEntries(request)
    try ClassicOrderStore.requireKontaktClosed()
    try withBackup(store: store, request: request, regKeys: entries.map(\.regKey)) {
      try store.save(entries)
    }
  case ["restore"]:
    guard let source = request["sourcePath"] as? String else {
      throw ClassicOrderStoreError(code: "invalid_request", message: "A source path is required.")
    }
    let values = try readBackup(source)
    try ClassicOrderStore.requireKontaktClosed()
    try withBackup(store: store, request: request, regKeys: Array(values.keys)) {
      try store.restore(values)
    }
  case ["records"]:
    respond(["libraries": try libraries.describe(libraries.parse(request))])
  case ["install"]:
    try ClassicOrderStore.requireKontaktClosed()
    try libraries.register(request, operation: "upsert")
  case ["relocate"]:
    try ClassicOrderStore.requireKontaktClosed()
    try libraries.register(request, operation: "relocate")
  case ["remove"]:
    let targets = try libraries.parse(request)
    try ClassicOrderStore.requireKontaktClosed()
    try libraries.remove(targets, request: request)
  case ["restore-libraries"]:
    try ClassicOrderStore.requireKontaktClosed()
    try libraries.restore(request)
  default:
    throw ClassicOrderStoreError(code: "invalid_request", message: "Unknown operation.")
  }
  respond(["ok": true])
} catch let error as ClassicOrderStoreError {
  respond(["error": ["code": error.code, "message": error.message]], exitCode: 1)
} catch {
  respond(["error": ["code": "failed", "message": error.localizedDescription]], exitCode: 1)
}
