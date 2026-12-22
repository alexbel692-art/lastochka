// «Поделиться → Ласточка»: копирует присланное в общую с Ласточкой папку (App Group) и открывает её.
// Чат выбирают уже в самой Ласточке (lib/chat/share_in.dart): у расширения нет доступа ни к переписке,
// ни к ключам, поэтому и код-пароль им не обойти.
// Файл подключает к проекту tool/ci_prepare.py.
import UIKit
import UniformTypeIdentifiers

let lastochkaGroup = "group.app.lastochka.lastochka"

@objc(ShareViewController)
final class ShareViewController: UIViewController {
  private let label = UILabel()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let close = UIButton(type: .system)
  private let lock = NSLock()
  private var files: [String] = []
  private var texts: [String] = []
  private var started = false
  private let maxFiles = 30

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    label.text = "Передаём в Ласточку…"
    label.numberOfLines = 0
    label.textAlignment = .center
    close.setTitle("Закрыть", for: .normal)
    close.isHidden = true
    close.addAction(UIAction { [weak self] _ in self?.finish() }, for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [spinner, label, close])
    stack.axis = .vertical
    stack.spacing = 16
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
      stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32),
    ])
    spinner.startAnimating()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !started else { return }
    started = true
    collect()
  }

  private func collect() {
    guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: lastochkaGroup) else {
      return fail("Не удалось передать. Откройте Ласточку и прикрепите файл в чате.")
    }
    let box = root.appendingPathComponent("shared", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
    } catch {
      return fail("Не удалось передать: нет места на iPhone?")
    }
    let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
    let providers = items.flatMap { $0.attachments ?? [] }.prefix(maxFiles)
    let group = DispatchGroup()
    for (i, p) in providers.enumerated() {
      if p.hasItemConformingToTypeIdentifier(UTType.url.identifier), !p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        group.enter()
        _ = p.loadObject(ofClass: URL.self) { [weak self] url, _ in
          if let u = url, u.scheme == "http" || u.scheme == "https" { self?.add(text: u.absoluteString) }
          group.leave()
        }
      } else if let type = fileType(p) {
        group.enter()
        p.loadFileRepresentation(forTypeIdentifier: type) { [weak self] src, _ in
          defer { group.leave() }
          guard let self, let src else { return }
          // файл системы исчезает сразу после этого вызова — копируем здесь же
          let dir = box.appendingPathComponent("\(i)", isDirectory: true)
          let name = p.suggestedName.map { n in
            let ext = src.pathExtension
            return ext.isEmpty || n.lowercased().hasSuffix("." + ext.lowercased()) ? n : "\(n).\(ext)"
          } ?? src.lastPathComponent
          let dst = dir.appendingPathComponent(String(name.replacingOccurrences(of: "/", with: "_").suffix(120)))
          do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: src, to: dst)
            self.add(file: dst.path)
          } catch {}
        }
      } else if p.canLoadObject(ofClass: NSString.self) {
        group.enter()
        _ = p.loadObject(ofClass: NSString.self) { [weak self] s, _ in
          if let s = s as? String { self?.add(text: s) }
          group.leave()
        }
      }
    }
    group.notify(queue: .main) { [weak self] in self?.save(box) }
  }

  /// Самый подходящий вид файла; nil — это просто текст.
  private func fileType(_ p: NSItemProvider) -> String? {
    for t in [UTType.movie, UTType.image] where p.hasItemConformingToTypeIdentifier(t.identifier) {
      return p.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: t) == true } ?? t.identifier
    }
    let isFile = p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    return p.registeredTypeIdentifiers.first {
      guard let t = UTType($0), t.conforms(to: .data), !t.conforms(to: .url) else { return false }
      return isFile || !t.conforms(to: .text)
    }
  }

  private func add(file: String) { lock.lock(); files.append(file); lock.unlock() }
  private func add(text: String) { lock.lock(); texts.append(text); lock.unlock() }

  private func save(_ box: URL) {
    guard !files.isEmpty || !texts.isEmpty else {
      try? FileManager.default.removeItem(at: box)
      return fail("Это не удалось прочитать.")
    }
    let text = String(texts.joined(separator: "\n").prefix(20000))
    do {
      let json = try JSONSerialization.data(withJSONObject: ["text": text, "files": files.sorted()])
      // список пишется последним: Ласточка забирает только папки, где он уже есть
      try json.write(to: box.appendingPathComponent("share.json"), options: .atomic)
    } catch {
      return fail("Не удалось передать: нет места на iPhone?")
    }
    openApp()
  }

  /// Открыть Ласточку. Не вышло — она всё равно предложит отправить, когда её откроют.
  private func openApp() {
    guard let url = URL(string: "lastochka-share://open") else { return }
    var r: UIResponder? = self
    while let cur = r {
      if let app = cur as? UIApplication {
        app.open(url, options: [:]) { [weak self] ok in
          ok ? self?.finish() : self?.fail("Готово. Откройте Ласточку, чтобы выбрать чат.")
        }
        return
      }
      r = cur.next
    }
    fail("Готово. Откройте Ласточку, чтобы выбрать чат.")
  }

  private func fail(_ text: String) {
    spinner.stopAnimating()
    label.text = text
    close.isHidden = false
  }

  private func finish() { extensionContext?.completeRequest(returningItems: nil) }
}
