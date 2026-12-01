import Darwin
import SwiftUI

final class StderrCapture: @unchecked Sendable {
  static let shared = StderrCapture()
  private let pipe = Pipe()
  private var started = false
  private let lock = NSLock()
  private var buffer = ""
  private var seen = Set<String>()
  var onLine: (@Sendable (String) -> Void)?

  func start() {
    lock.lock()
    defer { lock.unlock() }
    guard !started else { return }
    started = true
    setenv("CCV_METAL_LOG_LEVEL", "1", 1)
    dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
    pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
      let data = handle.availableData
      guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8), let self else { return }
      self.lock.lock()
      self.buffer += chunk
      let parts = self.buffer.components(separatedBy: "\n")
      self.buffer = parts.last ?? ""
      var fresh: [String] = []
      for line in parts.dropLast() where !line.isEmpty {
        if self.seen.count < 200 && self.seen.insert(line).inserted {
          fresh.append(line)
        }
      }
      let callback = self.onLine
      self.lock.unlock()
      for line in fresh {
        callback?(line)
      }
    }
  }

  func reset() {
    lock.lock()
    seen.removeAll()
    lock.unlock()
  }
}

@main
struct DTOApp: App {
  init() {
    StderrCapture.shared.start()
  }

  var body: some Scene {
    WindowGroup {
      ContentView()
    }
  }
}
