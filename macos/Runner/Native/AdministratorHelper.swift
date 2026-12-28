import CryptoKit
import Foundation

struct AdministratorHelperError: LocalizedError {
  let code: String
  let message: String

  var errorDescription: String? { message }
}

/// Runs the bundled one-shot helper once with administrator authorization.
/// Shared by the application and the command-line MCP helper. Blocks until the
/// user has answered the macOS dialog, so call it off the main thread.
enum AdministratorHelper {
  static func run(helper: URL, requestData: Data) throws -> [String: Any] {
    let fileManager = FileManager.default
    // The elevated process must be able to traverse the request directory.
    // FileManager.temporaryDirectory points into the user's protected
    // /var/folders tree, which can be denied after the authorization context
    // changes. A random 0700 directory in the system temporary root remains
    // private while being reachable by the one-shot root process.
    let temporaryDirectory = URL(
      fileURLWithPath: "/private/tmp",
      isDirectory: true
    ).appendingPathComponent(
      "kontakt-library-manager-\(UUID().uuidString)",
      isDirectory: true
    )
    let requestURL = temporaryDirectory.appendingPathComponent("request.json")

    do {
      try fileManager.createDirectory(
        at: temporaryDirectory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )
      defer { try? fileManager.removeItem(at: temporaryDirectory) }
      guard fileManager.createFile(
        atPath: requestURL.path,
        contents: requestData,
        attributes: [.posixPermissions: 0o600]
      ) else {
        throw AdministratorHelperError(
          code: "request_file_failed",
          message: "The private mutation request could not be created."
        )
      }

      let digest = SHA256.hash(data: requestData)
        .map { String(format: "%02x", $0) }
        .joined()
      let process = Process()
      let standardOutput = Pipe()
      let standardError = Pipe()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
      process.arguments = [
        "-e",
        administratorScript,
        "--",
        helper.path,
        requestURL.path,
        digest,
      ]
      process.standardOutput = standardOutput
      process.standardError = standardError

      try process.run()
      process.waitUntilExit()
      let outputData = standardOutput.fileHandleForReading.readDataToEndOfFile()
      let errorData = standardError.fileHandleForReading.readDataToEndOfFile()
      let errorMessage = String(data: errorData, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines)

      guard process.terminationStatus == 0 else {
        let wasCancelled = errorMessage?.contains("(-128)") == true
        throw AdministratorHelperError(
          code: wasCancelled ? "authorization_cancelled" : "mutation_failed",
          message: errorMessage?.isEmpty == false
            ? errorMessage!
            : "The administrator operation failed."
        )
      }
      guard let response = try JSONSerialization.jsonObject(with: outputData)
        as? [String: Any]
      else {
        throw AdministratorHelperError(
          code: "invalid_helper_response",
          message: "The administrator helper returned invalid data."
        )
      }
      return response
    } catch let error as AdministratorHelperError {
      throw error
    } catch {
      throw AdministratorHelperError(
        code: "one_shot_helper_failed",
        message: error.localizedDescription
      )
    }
  }

  private static let administratorScript = """
  on run argv
    set helperPath to item 1 of argv
    set requestPath to item 2 of argv
    set requestDigest to item 3 of argv
    set commandText to quoted form of helperPath & " --request " & quoted form of requestPath & " --sha256 " & quoted form of requestDigest
    return do shell script commandText with administrator privileges
  end run
  """
}
