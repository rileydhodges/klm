import Cocoa
import FlutterMacOS

final class KontaktSystemBridge {
  private static let channelName = "com.juanayala.kontaktLibraryManager/system"
  private static let helperExecutableName = "KontaktLibraryHelper"
  private static let maximumRequestSize = 2_500_000

  static func register(with controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: controller.engine.binaryMessenger
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "helperStatus":
        result(helperStatus())
      case "enableHelper":
        // The helper is bundled and invoked only for a confirmed mutation. It
        // is never installed, registered, or left running in the background.
        result(helperStatus())
      case "selectDirectories":
        selectDirectories(arguments: call.arguments, result: result)
      case "saveClassicOrder":
        saveClassicOrder(arguments: call.arguments, result: result)
      case "executeMutation":
        executeMutation(arguments: call.arguments, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func helperURL() -> URL? {
    Bundle.main.resourceURL?.appendingPathComponent(helperExecutableName)
  }

  private static func helperStatus() -> String {
    guard let helper = helperURL(),
          FileManager.default.isExecutableFile(atPath: helper.path)
    else {
      return "unavailable"
    }
    return "enabled"
  }

  private static func selectDirectories(
    arguments: Any?,
    result: @escaping FlutterResult
  ) {
    let values = arguments as? [String: Any]
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = values?["allowMultiple"] as? Bool ?? false
    panel.canCreateDirectories = false
    panel.resolvesAliases = true
    panel.prompt = "Select"
    if panel.runModal() == .OK {
      result(panel.urls.map(\.path))
    } else {
      result([String]())
    }
  }

  private static func saveClassicOrder(
    arguments: Any?,
    result: @escaping FlutterResult
  ) {
    do {
      try ClassicOrderStore.requireKontaktClosed()
      try ClassicOrderStore().save(ClassicOrderStore.parseEntries(arguments))
      result(nil)
    } catch {
      result(
        FlutterError(
          code: (error as? ClassicOrderStoreError)?.code ?? "classic_order_write_failed",
          message: error.localizedDescription,
          details: nil
        )
      )
    }
  }

  private static func executeMutation(
    arguments: Any?,
    result: @escaping FlutterResult
  ) {
    guard let helper = helperURL(),
          FileManager.default.isExecutableFile(atPath: helper.path)
    else {
      result(
        FlutterError(
          code: "helper_unavailable",
          message: "The one-time administrator helper is missing from the application bundle.",
          details: nil
        )
      )
      return
    }
    guard let request = arguments as? [String: Any],
          JSONSerialization.isValidJSONObject(request)
    else {
      result(
        FlutterError(
          code: "invalid_mutation_request",
          message: "The mutation request is invalid.",
          details: nil
        )
      )
      return
    }

    do {
      let requestData = try JSONSerialization.data(withJSONObject: request)
      guard requestData.count <= maximumRequestSize else {
        result(
          FlutterError(
            code: "mutation_request_too_large",
            message: "The mutation request is too large.",
            details: nil
          )
        )
        return
      }
      runOneShotHelper(
        helper: helper,
        requestData: requestData,
        result: result
      )
    } catch {
      result(
        FlutterError(
          code: "mutation_encoding_failed",
          message: error.localizedDescription,
          details: nil
        )
      )
    }
  }

  private static func runOneShotHelper(
    helper: URL,
    requestData: Data,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let response = try AdministratorHelper.run(
          helper: helper,
          requestData: requestData
        )
        DispatchQueue.main.async { result(response) }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: (error as? AdministratorHelperError)?.code ?? "one_shot_helper_failed",
              message: error.localizedDescription,
              details: nil
            )
          )
        }
      }
    }
  }
}
