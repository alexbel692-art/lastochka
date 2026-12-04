// Входящие звонки на iPhone: VoIP-уведомления (PushKit) и системный экран звонка (CallKit).
//
// Apple требует: на каждое VoIP-уведомление сразу сообщить CallKit о входящем звонке — иначе iOS
// закроет Ласточку, а после нескольких нарушений перестанет присылать такие уведомления. Поэтому
// звонок показывается здесь, без ожидания Dart: Ласточку могли только что запустить в фоне.
// Dart (lib/calls/ring.dart) потом получает зашифрованное приглашение и соединяет звонок.
//
// Канал lastochka/callkit. Из Dart: voipToken, ready, end {room, reason}.
// В Dart: incoming {room, video}, answer {room}, end {room}, mute {room, muted}, reset.
#if os(iOS)
import AVFoundation
import CallKit
import Flutter
import PushKit
import UIKit

final class LastochkaCalls: NSObject, PKPushRegistryDelegate, CXProviderDelegate {
  static let shared = LastochkaCalls()

  private struct Call {
    let room: String
    var answered = false
    var ending = false
  }

  private var channel: FlutterMethodChannel?
  private var registry: PKPushRegistry?
  private let provider: CXProvider
  private let controller = CXCallController()
  private var calls: [UUID: Call] = [:]
  private var token: String?
  private var tokenWaiters: [FlutterResult] = []
  private var dartReady = false
  private var pending: [(String, [String: Any])] = []

  private override init() {
    let cfg: CXProviderConfiguration
    if #available(iOS 14.0, *) {
      cfg = CXProviderConfiguration()
    } else {
      cfg = CXProviderConfiguration(localizedName: "Ласточка")
    }
    cfg.supportsVideo = true
    cfg.maximumCallGroups = 1
    cfg.maximumCallsPerCallGroup = 1
    cfg.supportedHandleTypes = [.generic]
    // в «Недавних» телефона звонки Ласточки не сохраняются: кто кому звонил — не для общей истории
    cfg.includesCallsInRecents = false
    provider = CXProvider(configuration: cfg)
    super.init()
    provider.setDelegate(self, queue: nil)
  }

  /// Вызывается при запуске приложения (регистрация плагинов в didFinishLaunching) — и в фоне тоже.
  func start(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "lastochka/callkit", binaryMessenger: messenger)
    ch.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
    channel = ch
    dartReady = false
    if registry == nil {
      let r = PKPushRegistry(queue: .main)
      r.delegate = self
      r.desiredPushTypes = [.voIP]
      registry = r
    }
  }

  // MARK: Dart

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "voipToken":
      if let t = token { result(t) } else { tokenWaiters.append(result) }
    case "ready":
      dartReady = true
      let list = pending
      pending = []
      for (m, a) in list { channel?.invokeMethod(m, arguments: a) }
      result(nil)
    case "end":
      endCall(room: args["room"] as? String ?? "", reason: args["reason"] as? String ?? "remote")
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func send(_ method: String, _ args: [String: Any]) {
    if dartReady, let ch = channel {
      ch.invokeMethod(method, arguments: args)
    } else {
      pending.append((method, args))
    }
  }

  private func uuid(for room: String) -> UUID? {
    calls.first { $0.value.room == room }?.key
  }

  private func endCall(room: String, reason: String) {
    guard let id = uuid(for: room), var c = calls[id] else { return }
    if c.answered && !c.ending {
      // идущий разговор завершаем через CallKit — он сам отпустит звук
      c.ending = true
      calls[id] = c
      controller.request(CXTransaction(action: CXEndCallAction(call: id))) { err in
        if err != nil {
          DispatchQueue.main.async {
            self.provider.reportCall(with: id, endedAt: nil, reason: .remoteEnded)
            self.calls[id] = nil
          }
        }
      }
      return
    }
    let r: CXCallEndedReason
    switch reason {
    case "elsewhere": r = .answeredElsewhere
    case "failed": r = .failed
    case "local": r = .declinedElsewhere
    default: r = .remoteEnded
    }
    provider.reportCall(with: id, endedAt: nil, reason: r)
    calls[id] = nil
  }

  // MARK: PushKit

  func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
    // base64: шлюз Sygnal сам переводит ключ в шестнадцатеричный вид для Apple
    let t = pushCredentials.token.base64EncodedString()
    token = t
    let waiters = tokenWaiters
    tokenWaiters = []
    for w in waiters { w(t) }
  }

  func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
    token = nil
  }

  func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                    for type: PKPushType, completion: @escaping () -> Void) {
    let d = payload.dictionaryPayload
    let room = d["room_id"] as? String ?? ""
    let caller = (d["caller"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Ласточка"
    let video = d["video"] as? Bool ?? false
    let id = UUID()
    let update = CXCallUpdate()
    update.remoteHandle = CXHandle(type: .generic, value: room.isEmpty ? caller : room)
    update.localizedCallerName = caller
    update.hasVideo = video
    update.supportsHolding = false
    update.supportsGrouping = false
    update.supportsUngrouping = false
    update.supportsDTMF = false
    // повтор уведомления о том же звонке: показать всё равно обязаны — показываем и сразу снимаем
    let duplicate = !room.isEmpty && uuid(for: room) != nil
    provider.reportNewIncomingCall(with: id, update: update) { [weak self] error in
      DispatchQueue.main.async {
        defer { completion() }
        guard let self = self, error == nil else { return }
        if duplicate {
          self.provider.reportCall(with: id, endedAt: nil, reason: .answeredElsewhere)
          return
        }
        self.calls[id] = Call(room: room)
        self.send("incoming", ["room": room, "video": video])
      }
    }
  }

  // MARK: CallKit

  func providerDidReset(_ provider: CXProvider) {
    calls.removeAll()
    send("reset", [:])
  }

  func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    guard var c = calls[action.callUUID] else {
      action.fail()
      return
    }
    c.answered = true
    calls[action.callUUID] = c
    let s = AVAudioSession.sharedInstance()
    try? s.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
    send("answer", ["room": c.room])
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    if let c = calls[action.callUUID] {
      calls[action.callUUID] = nil
      // отбой нажали на системном экране — Ласточка отклоняет или завершает звонок
      if !c.ending { send("end", ["room": c.room]) }
    }
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
    if let c = calls[action.callUUID] {
      send("mute", ["room": c.room, "muted": action.isMuted])
    }
    action.fulfill()
  }

  // Звук включает CallKit — передаём это WebRTC (иначе после ответа с экрана блокировки тишина).
  // WebRTC подключён к flutter_webrtc отдельным пакетом, поэтому обращаемся к нему по имени класса.
  func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    rtcAudio("audioSessionDidActivate:", audioSession, enabled: true)
  }

  func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
    rtcAudio("audioSessionDidDeactivate:", audioSession, enabled: false)
  }

  private func rtcAudio(_ selector: String, _ session: AVAudioSession, enabled: Bool) {
    guard let cls = NSClassFromString("RTCAudioSession") as? NSObject.Type else { return }
    let shared = NSSelectorFromString("sharedInstance")
    guard cls.responds(to: shared),
          let rtc = cls.perform(shared)?.takeUnretainedValue() as? NSObject else { return }
    let sel = NSSelectorFromString(selector)
    if rtc.responds(to: sel) { rtc.perform(sel, with: session) }
    if rtc.responds(to: NSSelectorFromString("setIsAudioEnabled:")) {
      rtc.setValue(enabled, forKey: "isAudioEnabled")
    }
  }
}
#endif
