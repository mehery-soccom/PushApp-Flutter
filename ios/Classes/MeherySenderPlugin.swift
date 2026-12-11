import Flutter
import UIKit
import UserNotifications

/// iOS side of `mehery_sender`.
public class MeherySenderPlugin: NSObject, FlutterPlugin {
  static let channelName = "mehery_sender/ios_notifications"

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(MeherySenderPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "registerNotificationCategories":
      registerNotificationCategories(call.arguments, result: result)
    case "showCarouselPush":
      showCarouselPush(call.arguments, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Native carousel (same approach as mehery_admin AppDelegate)

  private func showCarouselPush(_ arguments: Any?, result: @escaping FlutterResult) {
    guard let args = arguments as? [String: Any],
          let images = args["images"] as? [String],
          !images.isEmpty else {
      result(
        FlutterError(
          code: "INVALID_ARGS",
          message: "images array is required",
          details: nil
        )
      )
      return
    }

    UNUserNotificationCenter.current().getNotificationSettings { settings in
      let allowed: Bool
      if #available(iOS 12.0, *) {
        allowed = settings.authorizationStatus == .authorized
          || settings.authorizationStatus == .provisional
      } else {
        allowed = settings.authorizationStatus == .authorized
      }
      guard allowed else {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "NOT_AUTHORIZED",
              message: "Notification permission not granted",
              details: nil
            )
          )
        }
        return
      }
      DispatchQueue.main.async {
        self.scheduleCarouselPush(args: args, images: images, result: result)
      }
    }
  }

  private func scheduleCarouselPush(
    args: [String: Any],
    images: [String],
    result: @escaping FlutterResult
  ) {
    let title = (args["title"] as? String) ?? ""
    let body = (args["body"] as? String) ?? ""
    let category = (args["category"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    // Default CAROUSEL — matches mehery_admin + Notification Content Extension.
    let categoryId: String
    if let category, !category.isEmpty {
      let upper = category.uppercased()
      categoryId = (upper == "CAROUSEL_CATEGORY" || upper == "MESEND_CAROUSEL") ? "CAROUSEL" : category
    } else {
      categoryId = "CAROUSEL"
    }
    var extraInfo = (args["userInfo"] as? [String: Any]) ?? [:]

    let group = DispatchGroup()
    var attachments = Array<UNNotificationAttachment?>(repeating: nil, count: images.count)

    for (index, rawUrl) in images.enumerated() {
      guard let url = URL(string: rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
      group.enter()
      downloadAttachment(from: url, index: index) { attachment in
        attachments[index] = attachment
        group.leave()
      }
    }

    group.notify(queue: .main) {
      let valid = attachments.compactMap { $0 }.sorted { $0.identifier < $1.identifier }
      guard !valid.isEmpty else {
        NSLog("MeherySender showCarouselPush: all image downloads failed for \(images)")
        result(
          FlutterError(
            code: "ATTACHMENTS_FAILED",
            message: "Could not download carousel images",
            details: nil
          )
        )
        return
      }
      NSLog("MeherySender showCarouselPush: \(valid.count) attachment(s), category=\(categoryId)")

      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      content.sound = .default
      content.categoryIdentifier = categoryId
      extraInfo["images"] = images
      extraInfo["mesend_carousel_urls"] = images
      content.userInfo = extraInfo
      content.attachments = valid

      let messageId = (args["messageId"] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let identifier = messageId.isEmpty
        ? "mesend_carousel_\(Int(Date().timeIntervalSince1970))"
        : "mesend_carousel_\(messageId)"

      let request = UNNotificationRequest(
        identifier: identifier,
        content: content,
        trigger: nil
      )

      UNUserNotificationCenter.current().add(request) { error in
        if let error = error {
          result(FlutterError(code: "SCHEDULE_ERROR", message: error.localizedDescription, details: nil))
        } else {
          result(true)
        }
      }
    }
  }

  private func downloadAttachment(
    from url: URL,
    index: Int,
    completion: @escaping (UNNotificationAttachment?) -> Void
  ) {
  // Data task + JPEG re-encode — reliable for png/webp URLs from PushApp CDN.
    URLSession.shared.dataTask(with: url) { data, _, error in
      guard let data = data, error == nil, !data.isEmpty else {
        completion(nil)
        return
      }

      let fileName = "mesend_carousel_\(index)_\(UUID().uuidString).jpg"
      let targetUrl = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(fileName)
      let fileData: Data
      if let image = UIImage(data: data), let jpeg = image.jpegData(compressionQuality: 0.9) {
        fileData = jpeg
      } else {
        fileData = data
      }

      do {
        if FileManager.default.fileExists(atPath: targetUrl.path) {
          try FileManager.default.removeItem(at: targetUrl)
        }
        try fileData.write(to: targetUrl, options: .atomic)
        let options: [AnyHashable: Any] = [
          UNNotificationAttachmentOptionsTypeHintKey: "public.jpeg",
        ]
        let attachment = try UNNotificationAttachment(
          identifier: "\(index)",
          url: targetUrl,
          options: options
        )
        completion(attachment)
      } catch {
        NSLog("MeherySender carousel attachment failed: \(error.localizedDescription)")
        completion(nil)
      }
    }.resume()
  }

  // MARK: - Categories

  private func registerNotificationCategories(
    _ arguments: Any?,
    result: @escaping FlutterResult
  ) {
    guard let rawCategories = arguments as? [[String: Any]] else {
      result(
        FlutterError(
          code: "INVALID_ARGS",
          message: "Expected a list of notification categories",
          details: nil
        )
      )
      return
    }

    let categories = rawCategories.compactMap(Self.category(from:))
    let identifiers = Set(categories.map { $0.identifier })
    let center = UNUserNotificationCenter.current()
    center.getNotificationCategories { existing in
      var merged = existing.filter { !identifiers.contains($0.identifier) }
      merged.formUnion(categories)
      center.setNotificationCategories(merged)
      DispatchQueue.main.async {
        result(categories.count)
      }
    }
  }

  private static func category(from raw: [String: Any]) -> UNNotificationCategory? {
    guard let identifier = trimmed(raw["id"]) else {
      return nil
    }
    let rawActions = raw["actions"] as? [[String: Any]] ?? []
    let actions: [UNNotificationAction] = rawActions.compactMap { rawAction in
      guard let actionId = trimmed(rawAction["id"]),
            let title = trimmed(rawAction["title"]) else {
        return nil
      }
      return UNNotificationAction(identifier: actionId, title: title, options: [.foreground])
    }
    return UNNotificationCategory(
      identifier: identifier,
      actions: actions,
      intentIdentifiers: [],
      options: [.customDismissAction]
    )
  }

  private static func trimmed(_ value: Any?) -> String? {
    guard let text = value as? String else { return nil }
    let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return result.isEmpty ? nil : result
  }
}