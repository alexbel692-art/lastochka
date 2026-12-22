// Системные защиты iPhone (часть — и Mac) для Ласточки:
// • excludeFromBackup — база переписки и настройки не попадают в резервные копии iCloud/компьютера;
// • copySecret — секрет в буфер обмена только на этом устройстве (без «Универсального буфера»
//   на Mac и iPad) и с автоматическим удалением через заданное время;
// • isCaptured / событие captured — идёт запись экрана, трансляция AirPlay или повтор экрана;
// • bioState — «отпечаток» набора лиц/пальцев Face ID / Touch ID: меняется, если кто-то добавил своё лицо;
// • switcherCover — заставка поверх окна системными средствами в момент сворачивания: снимок для
//   переключателя приложений iPhone делает сразу, и заставка Flutter могла не успеть нарисоваться;
// • setBadge — число на значке Ласточки (непрочитанные чаты); 0 — убрать;
// • apnsToken — ключ устройства для уведомлений Apple (APNs): сервер Matrix шлёт через шлюз Sygnal
//   уведомление «Новое сообщение» без текста, когда Ласточка закрыта. Когда Ласточку открывают,
//   такие уведомления убираются — сообщения уже видны в приложении.
#if os(iOS)
import Flutter
import UIKit
import UserNotifications
#else
import FlutterMacOS
import AppKit
#endif
import LocalAuthentication

public class DeviceGuardPlugin: NSObject, FlutterPlugin {
  private var channel: FlutterMethodChannel?
  private var observer: NSObjectProtocol?
  #if os(iOS)
  private var coverEnabled = false
  private var cover: UIView?
  private var lifecycle: [NSObjectProtocol] = []
  private var tokenWaiters: [FlutterResult] = []
  #endif

  public static func register(with registrar: FlutterPluginRegistrar) {
    #if os(iOS)
    let messenger = registrar.messenger()
    #else
    let messenger = registrar.messenger
    #endif
    let channel = FlutterMethodChannel(name: "lastochka/device_guard", binaryMessenger: messenger)
    let instance = DeviceGuardPlugin()
    instance.channel = channel
    registrar.addMethodCallDelegate(instance, channel: channel)
    #if os(iOS)
    instance.observer = NotificationCenter.default.addObserver(
      forName: UIScreen.capturedDidChangeNotification, object: nil, queue: .main
    ) { [weak instance] _ in
      instance?.channel?.invokeMethod("captured", arguments: UIScreen.main.isCaptured)
    }
    instance.installLifecycle()
    registrar.addApplicationDelegate(instance)
    // входящие звонки (PushKit + CallKit) — сразу при запуске, в том числе запуске в фоне по звонку
    LastochkaCalls.shared.start(messenger: messenger)
    #endif
  }

  deinit {
    if let o = observer { NotificationCenter.default.removeObserver(o) }
    #if os(iOS)
    for o in lifecycle { NotificationCenter.default.removeObserver(o) }
    #endif
  }

  #if os(iOS)
  private func installLifecycle() {
    let nc = NotificationCenter.default
    lifecycle.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
      self?.showCover()
    })
    lifecycle.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      self?.showCover()
    })
    lifecycle.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      self?.hideCover()
      DeviceGuardPlugin.clearPushNotifications()
    })
  }

  // уведомления от шлюза (в них есть event_id) убираем: Ласточка открыта и сама показывает новое
  private static func clearPushNotifications() {
    let center = UNUserNotificationCenter.current()
    center.getDeliveredNotifications { list in
      let ids = list.filter { $0.request.content.userInfo["event_id"] != nil }.map { $0.request.identifier }
      if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }
  }

  /// Присланное через «Поделиться» (tool/ios/ShareExtension): переносим из общей папки в свою временную,
  /// чтобы одно и то же не предлагалось дважды. Возвращает JSON со списком файлов и текстом.
  private static func takeShared() -> [String] {
    let fm = FileManager.default
    let mine = fm.temporaryDirectory.appendingPathComponent("shared", isDirectory: true)
    // забытое с прошлых раз (Ласточку закрыли, не выбрав чат) — старше суток удаляем
    let old = Date(timeIntervalSinceNow: -24 * 3600)
    func made(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date() }
    for u in (try? fm.contentsOfDirectory(at: mine, includingPropertiesForKeys: [.creationDateKey])) ?? [] where made(u) < old {
      try? fm.removeItem(at: u)
    }
    guard let root = fm.containerURL(forSecurityApplicationGroupIdentifier: "group.app.lastochka.lastochka") else { return [] }
    let inbox = root.appendingPathComponent("shared", isDirectory: true)
    let boxes = ((try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.creationDateKey])) ?? []).sorted { made($0) < made($1) }
    try? fm.createDirectory(at: mine, withIntermediateDirectories: true)
    var out: [String] = []
    for box in boxes {
      let to = mine.appendingPathComponent(box.lastPathComponent, isDirectory: true)
      guard fm.fileExists(atPath: box.appendingPathComponent("share.json").path) else {
        if made(box) < old { try? fm.removeItem(at: box) } // не дописано: расширение прервали
        continue
      }
      guard (try? fm.moveItem(at: box, to: to)) != nil,
            let data = try? Data(contentsOf: to.appendingPathComponent("share.json")),
            var m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
      try? fm.removeItem(at: to.appendingPathComponent("share.json")) // в нём присланный текст
      // берём только файлы из этой же папки, по относительному пути
      let prefix = "/" + box.lastPathComponent + "/"
      m["files"] = ((m["files"] as? [String]) ?? []).compactMap { p -> String? in
        guard let r = p.range(of: prefix), !p.contains("/../") else { return nil }
        return to.appendingPathComponent(String(p[r.upperBound...])).path
      }
      if let j = try? JSONSerialization.data(withJSONObject: m), let s = String(data: j, encoding: .utf8) { out.append(s) }
    }
    return out
  }

  private func finishToken(_ value: String?) {
    let waiters = tokenWaiters
    tokenWaiters = []
    for r in waiters { r(value) }
  }

  public func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    // base64: шлюз Sygnal сам переводит ключ в шестнадцатеричный вид для Apple
    finishToken(deviceToken.base64EncodedString())
  }

  public func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    NSLog("[Ласточка] APNs: %@", error.localizedDescription)
    finishToken(nil)
  }

  private func keyWindow() -> UIWindow? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
    return windows.first { $0.isKeyWindow } ?? windows.first
  }

  private func showCover() {
    guard coverEnabled, cover == nil, let w = keyWindow() else { return }
    // сплошной цвет, а не размытие: сквозь размытие угадываются строки переписки
    let v = UIView(frame: w.bounds)
    v.backgroundColor = UIColor.systemBackground
    v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    w.addSubview(v)
    cover = v
  }

  private func hideCover() {
    cover?.removeFromSuperview()
    cover = nil
  }
  #endif

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "bioState":
      let ctx = LAContext()
      var err: NSError?
      guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err),
            let state = ctx.evaluatedPolicyDomainState else {
        result(nil)
        return
      }
      result(state.base64EncodedString())

    case "excludeFromBackup":
      let paths = (call.arguments as? [String]) ?? []
      var done = 0
      for path in paths where FileManager.default.fileExists(atPath: path) {
        var url = URL(fileURLWithPath: path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        // проверяем, что отметка действительно стоит
        if (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true {
          done += 1
        }
      }
      result(done)

    case "transcribe":
      guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
        result(["error": "failed"])
        return
      }
      Transcriber.run(path: path, language: (args["language"] as? String) ?? "ru-RU") { result($0) }

    #if os(iOS)
    case "copySecret":
      guard let args = call.arguments as? [String: Any], let text = args["text"] as? String else {
        result(false)
        return
      }
      let seconds = max(5.0, min(600.0, (args["seconds"] as? Double) ?? 60.0))
      UIPasteboard.general.setItems(
        [["public.utf8-plain-text": text]],
        options: [.localOnly: true, .expirationDate: Date(timeIntervalSinceNow: seconds)]
      )
      result(true)

    case "isCaptured":
      result(UIScreen.main.isCaptured)

    case "apnsToken":
      tokenWaiters.append(result)
      DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }

    case "setBadge":
      // число на значке ставит шлюз уведомлений, а убрать его, когда всё прочитано, может только само
      // приложение — иначе «1» висела бы до следующего уведомления
      let n = max(0, (call.arguments as? Int) ?? 0)
      if #available(iOS 16.0, *) {
        UNUserNotificationCenter.current().setBadgeCount(n) { _ in }
      } else {
        DispatchQueue.main.async { UIApplication.shared.applicationIconBadgeNumber = n }
      }
      result(true)

    case "takeShared":
      DispatchQueue.global(qos: .userInitiated).async {
        let list = DeviceGuardPlugin.takeShared()
        DispatchQueue.main.async { result(list) }
      }

    case "switcherCover":
      coverEnabled = (call.arguments as? Bool) ?? false
      if !coverEnabled { hideCover() }
      result(true)
    #endif

    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
