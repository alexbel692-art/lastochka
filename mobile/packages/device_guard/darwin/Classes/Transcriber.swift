// Голосовое → текст средствами Apple, ТОЛЬКО на самом устройстве (requiresOnDeviceRecognition): запись
// расшифрована из переписки, и отправлять её на серверы Apple нельзя. Нет языка на устройстве — отказ.
import Foundation
import Speech

enum Transcriber {
  private static var tasks: [UUID: SFSpeechRecognitionTask] = [:]

  /// Ответ: ["text": …] или ["error": код]. Вызывается и отвечает на главном потоке.
  static func run(path: String, language: String, done: @escaping ([String: String]) -> Void) {
    // без описания в Info.plist запрос доступа роняет приложение
    guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
      return done(["error": "unsupported"])
    }
    SFSpeechRecognizer.requestAuthorization { status in
      DispatchQueue.main.async {
        guard status == .authorized else { return done(["error": "denied"]) }
        guard let r = SFSpeechRecognizer(locale: Locale(identifier: language)), r.supportsOnDeviceRecognition else {
          return done(["error": "language"])
        }
        let req = SFSpeechURLRecognitionRequest(url: URL(fileURLWithPath: path))
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = false
        if #available(iOS 16.0, macOS 13.0, *) { req.addsPunctuation = true }
        let id = UUID()
        var finished = false
        // после паузы в речи система может вернуть несколько готовых кусков — собираем их
        func end(_ m: [String: String]) {
          guard !finished else { return }
          finished = true
          tasks[id]?.cancel()
          tasks[id] = nil
          done(m)
        }
        tasks[id] = r.recognitionTask(with: req) { [r] res, err in
          _ = r // распознаватель живёт, пока идёт работа
          let text = res?.bestTranscription.formattedString ?? ""
          let last = res?.isFinal ?? false
          let failed = err != nil
          DispatchQueue.main.async {
            if last { end(text.isEmpty ? ["error": "empty"] : ["text": text]) }
            else if failed { end(["error": (err as NSError?)?.code == 1110 ? "empty" : "failed"]) }
          }
        }
        // система иногда не отвечает вовсе — не ждём бесконечно
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) { end(["error": "failed"]) }
      }
    }
  }
}
