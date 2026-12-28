import Cocoa

struct ClassicOrderStoreError: LocalizedError {
  let code: String
  let message: String

  var errorDescription: String? { message }
}

/// Reads and writes the classic Kontakt library order in the user's
/// preferences. Shared by the application and the command-line MCP helper.
struct ClassicOrderStore {
  struct Entry {
    let regKey: String
    let name: String
    let snpid: String?
    let index: Int
  }

  /// Only tests use a different prefix, to stay away from real preferences.
  var domainPrefix = "com.native-instruments."

  private static let alphabeticalSortKey = "browserLibsAZSort"
  private static let kontaktNames = ["Kontakt", "Kontakt 7", "Kontakt 8"]
  private static let libraryKeys = ["UserListIndex", "Name", "RegKey", "SNPID"]

  static func kontaktIsRunning() -> Bool {
    NSWorkspace.shared.runningApplications.contains {
      guard $0.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
        return false
      }
      let name = $0.localizedName?.lowercased() ?? ""
      let identifier = $0.bundleIdentifier?.lowercased() ?? ""
      let versionSuffix = name.hasPrefix("kontakt ")
        ? name.dropFirst("kontakt ".count)
        : Substring()
      let isVersionedKontakt = !versionSuffix.isEmpty &&
        versionSuffix.allSatisfy { $0.isNumber || $0 == "." }
      return name == "kontakt" || isVersionedKontakt ||
        identifier.contains("native-instruments.kontakt")
    }
  }

  static func requireKontaktClosed() throws {
    guard !kontaktIsRunning() else {
      throw ClassicOrderStoreError(
        code: "kontakt_running",
        message: "Close Kontakt and any DAW using Kontakt before saving the classic library order."
      )
    }
  }

  static func parseEntries(_ arguments: Any?) throws -> [Entry] {
    guard let values = arguments as? [String: Any],
          let rawEntries = values["entries"] as? [[String: Any]],
          rawEntries.count <= 10_000
    else {
      throw ClassicOrderStoreError(
        code: "invalid_classic_order",
        message: "The classic library order is invalid."
      )
    }

    var entries = [Entry]()
    var regKeys = Set<String>()
    var indexes = Set<Int>()
    for rawEntry in rawEntries {
      guard let regKey = safePreferenceComponent(rawEntry["regKey"] as? String),
            let name = safePreferenceComponent(rawEntry["name"] as? String),
            let index = rawEntry["userListIndex"] as? Int,
            index >= 1,
            index <= rawEntries.count,
            regKeys.insert(regKey.lowercased()).inserted,
            indexes.insert(index).inserted
      else {
        throw ClassicOrderStoreError(
          code: "invalid_classic_order",
          message: "The classic library order contains unsafe or duplicate values."
        )
      }
      let snpid = safePreferenceComponent(rawEntry["snpid"] as? String)
      entries.append(Entry(regKey: regKey, name: name, snpid: snpid, index: index))
    }
    return entries
  }

  func save(_ entries: [Entry]) throws {
    for entry in entries {
      guard let preferences = UserDefaults(suiteName: domainPrefix + entry.regKey) else {
        throw ClassicOrderStoreError(
          code: "classic_order_write_failed",
          message: "The preferences for \(entry.name) could not be opened."
        )
      }
      preferences.set(entry.index, forKey: "UserListIndex")
      preferences.set(entry.name, forKey: "Name")
      preferences.set(entry.regKey, forKey: "RegKey")
      if let snpid = entry.snpid {
        preferences.set(snpid, forKey: "SNPID")
      }
      guard preferences.synchronize() else {
        throw ClassicOrderStoreError(
          code: "classic_order_write_failed",
          message: "The order for \(entry.name) could not be saved."
        )
      }
      guard preferences.integer(forKey: "UserListIndex") == entry.index else {
        throw ClassicOrderStoreError(
          code: "classic_order_write_failed",
          message: "The saved order for \(entry.name) could not be verified."
        )
      }
    }

    // The classic A-Z switch overrides UserListIndex. Disable it for all
    // supported Kontakt generations so the saved custom order is visible.
    for name in Self.kontaktNames {
      let preferences = UserDefaults(suiteName: domainPrefix + name)
      preferences?.set(false, forKey: Self.alphabeticalSortKey)
      preferences?.synchronize()
    }
  }

  /// Kontakt generations whose A-Z switch currently hides the custom order.
  func alphabeticalSortNames() -> [String] {
    Self.kontaktNames.filter {
      let value = userValue(Self.alphabeticalSortKey, domain: domainPrefix + $0)
      return (value as? NSNumber)?.boolValue == true
    }
  }

  // MARK: - Snapshots

  /// Captures the values `save` may change. Keys that are not set are omitted
  /// so `restore` can remove them again.
  func snapshot(regKeys: [String]) -> [String: [String: Any]] {
    var result = [String: [String: Any]]()
    for regKey in regKeys {
      result[regKey] = values(Self.libraryKeys, domain: domainPrefix + regKey)
    }
    for name in Self.kontaktNames {
      result[name, default: [:]].merge(
        values([Self.alphabeticalSortKey], domain: domainPrefix + name)
      ) { $1 }
    }
    return result
  }

  func restore(_ snapshot: [String: [String: Any]]) throws {
    // Validate everything before the first write.
    for (component, values) in snapshot {
      guard Self.safePreferenceComponent(component) != nil,
            values.allSatisfy({ Self.isExpected($0.value, forKey: $0.key) })
      else {
        throw ClassicOrderStoreError(
          code: "invalid_backup",
          message: "The order backup contains unexpected values."
        )
      }
    }
    for (component, values) in snapshot {
      let domain = domainPrefix + component
      var keys = Self.libraryKeys
      if Self.kontaktNames.contains(component) { keys.append(Self.alphabeticalSortKey) }
      for key in keys {
        let value = values[key]
        // Leave untouched domains alone instead of creating empty files.
        if value == nil && userValue(key, domain: domain) == nil { continue }
        CFPreferencesSetValue(
          key as CFString,
          value as CFPropertyList?,
          domain as CFString,
          kCFPreferencesCurrentUser,
          kCFPreferencesAnyHost
        )
      }
      guard CFPreferencesSynchronize(
        domain as CFString,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost
      ) else {
        throw ClassicOrderStoreError(
          code: "classic_order_write_failed",
          message: "The previous order for \(component) could not be restored."
        )
      }
    }
  }

  // MARK: - Whole library preferences

  /// Every value the user's own preferences hold for a library.
  func allValues(regKey: String) -> [String: Any] {
    CFPreferencesCopyMultiple(
      nil,
      (domainPrefix + regKey) as CFString,
      kCFPreferencesCurrentUser,
      kCFPreferencesAnyHost
    ) as? [String: Any] ?? [:]
  }

  /// Replaces every value of a library. Clearing them all can leave an empty
  /// file behind, because macOS writes it back; Kontakt ignores it.
  func replaceAllValues(_ values: [String: Any], regKey: String) throws {
    guard Self.safePreferenceComponent(regKey) != nil else {
      throw ClassicOrderStoreError(code: "invalid_request", message: "The RegKey is unsafe.")
    }
    let domain = domainPrefix + regKey
    let obsolete = Set(allValues(regKey: regKey).keys).subtracting(values.keys)
    CFPreferencesSetMultiple(
      values as CFDictionary,
      Array(obsolete) as CFArray,
      domain as CFString,
      kCFPreferencesCurrentUser,
      kCFPreferencesAnyHost
    )
    guard CFPreferencesSynchronize(
      domain as CFString,
      kCFPreferencesCurrentUser,
      kCFPreferencesAnyHost
    ) else {
      throw ClassicOrderStoreError(
        code: "preferences_write_failed",
        message: "Your Kontakt preferences for \(regKey) could not be changed."
      )
    }
  }

  private static func isExpected(_ value: Any, forKey key: String) -> Bool {
    switch key {
    case "UserListIndex", alphabeticalSortKey: return value is NSNumber
    case "Name", "RegKey", "SNPID": return value is String
    default: return false
    }
  }

  private func values(_ keys: [String], domain: String) -> [String: Any] {
    var result = [String: Any]()
    for key in keys {
      if let value = userValue(key, domain: domain),
         Self.isExpected(value, forKey: key) {
        result[key] = value
      }
    }
    return result
  }

  /// Reads the user's own value only. UserDefaults would also return values
  /// from /Library/Preferences, which must not be copied into a backup.
  private func userValue(_ key: String, domain: String) -> Any? {
    CFPreferencesCopyValue(
      key as CFString,
      domain as CFString,
      kCFPreferencesCurrentUser,
      kCFPreferencesAnyHost
    )
  }

  static func safePreferenceComponent(_ value: String?) -> String? {
    guard let value,
          !value.isEmpty,
          value.utf8.count <= 255,
          value != ".",
          value != "..",
          !value.contains("/"),
          !value.contains("\\"),
          !value.contains("\n"),
          !value.contains("\r"),
          !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else {
      return nil
    }
    return value
  }
}
