import Darwin
import DataModels
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import _MediaGenerationKit

@MainActor
final class BenchmarkViewModel: ObservableObject {
  @Published var modelName = "krea_2_turbo_i8x.ckpt"
  @Published var prompt = "a cinematic photo of a red fox in snow, sharp focus"
  @Published var width = 1024
  @Published var height = 1024
  @Published var steps = 8
  @Published var guidanceScale: Float = 1.0
  @Published var aneMode = DeviceCapability.currentAppleNeuralEngineMode()
  @Published var diagnosticLevel2NextRun = false
  @Published var status = "Idle"
  @Published var logs: [String] = []
  @Published var mfaLogs: [String] = []
  private var seenMfa = Set<String>()
  @Published var outputImage: UIImage?
  @Published var isRunning = false
  @Published var availableMemGB: Double = 0
  @Published var localFiles: [String] = []

  private var runTask: Task<Void, Never>?
  private var lastStage = ""
  private var stageStart: CFAbsoluteTime = 0

  init() {
    StderrCapture.shared.onLine = { [weak self] line in
      Task { @MainActor in
        guard let self else { return }
        if self.mfaLogs.count < 120 && self.seenMfa.insert(line).inserted {
          self.mfaLogs.append(line)
        }
      }
    }
  }

  var modelsDir: URL {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let dir = docs.appendingPathComponent("Models", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  func refreshInfo() {
    availableMemGB = Double(DeviceCapability.availableMemory) / 1_073_741_824.0
    aneMode = DeviceCapability.currentAppleNeuralEngineMode()
    let items = (try? FileManager.default.contentsOfDirectory(atPath: modelsDir.path)) ?? []
    localFiles = items.filter { $0.hasSuffix(".ckpt") }.sorted()
  }

  func setANEMode(_ mode: Int) {
    DeviceCapability.setAppleNeuralEngineMode(mode)
    aneMode = DeviceCapability.currentAppleNeuralEngineMode()
    setenv("DTO_ANE_MODE", "\(aneMode)", 1)
  }

  private func recordState(_ state: MediaGenerationPipeline.State, at now: CFAbsoluteTime, startTime: CFAbsoluteTime) {
    let label: String?
    switch state {
    case .encodingText:
      label = "encodingText"
    case .encodingInputs:
      label = "encodingInputs"
    case .generating(let step, let total):
      label = "step \(step)/\(total)"
    case .decoding:
      label = "decodingVAE"
    case .completed:
      label = "completed"
    default:
      label = nil
    }
    guard let label, label != lastStage else { return }
    let dt = now - stageStart
    let line = String(format: "[+%.2fs] %@ (prev %.2fs)", now - startTime, label, dt)
    logs.append(line)
    status = line
    stageStart = now
    lastStage = label
  }

  func start() {
    guard !isRunning else { return }
    isRunning = true
    logs.removeAll()
    mfaLogs.removeAll()
    seenMfa.removeAll()
    outputImage = nil
    lastStage = "init"
    stageStart = CFAbsoluteTimeGetCurrent()
    let useLevel2 = diagnosticLevel2NextRun
    setenv("CCV_METAL_LOG_LEVEL", useLevel2 ? "2" : "1", 1)
    setenv("DTO_ANE_MODE", "\(aneMode)", 1)
    StderrCapture.shared.reset()
    DeviceCapability.setAppleNeuralEngineMode(aneMode)
    MediaGenerationEnvironment.default.externalUrls = [modelsDir]

    let dirPath = modelsDir.path
    let model = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
    let promptText = prompt
    let w = width
    let h = height
    let s = steps
    let g = guidanceScale

    runTask = Task.detached(priority: .userInitiated) { [weak self] in
      let t0 = CFAbsoluteTimeGetCurrent()

      let appendLog: @Sendable (String) -> Void = { line in
        Task { @MainActor in
          self?.logs.append(line)
          self?.status = line
        }
      }

      let memGB = Double(DeviceCapability.availableMemory) / 1_073_741_824.0
      let modeVal = DeviceCapability.currentAppleNeuralEngineMode()
      appendLog(String(format: "Available RAM: %.2f GiB | ANE mode: %d | Log level: %d", memGB, modeVal, useLevel2 ? 2 : 1))

      do {
        appendLog("Ensuring model files in Documents/Models...")
        _ = try await MediaGenerationEnvironment.default.ensure(model, offline: false) { ensureState in
          switch ensureState {
          case .resolving:
            appendLog("Resolving model...")
          case .verifying(let file, let idx, let total):
            appendLog("Verifying \(file) (\(idx)/\(total))")
          case .downloading(let file, let idx, let total, let written, let expected):
            if expected > 0 && written == expected {
              appendLog("Downloaded \(file) (\(idx)/\(total))")
            } else if expected > 0 {
              let pct = Int((Double(written) / Double(expected)) * 100.0)
              Task { @MainActor in
                self?.status = "Downloading \(file) (\(idx)/\(total)): \(pct)%"
              }
            }
          }
        }

        var pipeline = try await MediaGenerationPipeline.fromPretrained(
          model, backend: .local(directory: dirPath))
        pipeline.configuration.width = w
        pipeline.configuration.height = h
        pipeline.configuration.steps = s
        pipeline.configuration.guidanceScale = g

        let genStart = CFAbsoluteTimeGetCurrent()
        await MainActor.run {
          self?.stageStart = genStart
        }

        let results = try await pipeline.generate(prompt: promptText) { state, _ in
          let now = CFAbsoluteTimeGetCurrent()
          Task { @MainActor in
            self?.recordState(state, at: now, startTime: t0)
          }
        }

        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("dto_out.png")
        try results.first?.write(to: outURL, type: .png)
        let img = UIImage(contentsOfFile: outURL.path)
        let total = CFAbsoluteTimeGetCurrent() - t0
        setenv("CCV_METAL_LOG_LEVEL", "1", 1)
        await MainActor.run {
          self?.outputImage = img
          self?.status = String(format: "Done in %.2fs", total)
          self?.logs.append(String(format: "TOTAL: %.2fs", total))
          self?.diagnosticLevel2NextRun = false
          self?.isRunning = false
          self?.refreshInfo()
        }
      } catch {
        setenv("CCV_METAL_LOG_LEVEL", "1", 1)
        await MainActor.run {
          self?.status = "Error: \(error.localizedDescription)"
          self?.logs.append("ERROR: \(error)")
          self?.diagnosticLevel2NextRun = false
          self?.isRunning = false
        }
      }
    }
  }

  func cancel() {
    runTask?.cancel()
    setenv("CCV_METAL_LOG_LEVEL", "1", 1)
    diagnosticLevel2NextRun = false
    isRunning = false
    status = "Cancelled"
  }
}

struct ContentView: View {
  @StateObject private var vm = BenchmarkViewModel()

  var body: some View {
    NavigationStack {
      Form {
        Section("Device / Entitlement Check") {
          Text(String(format: "os_proc_available_memory: %.2f GiB", vm.availableMemGB))
          Text("ANE Faster Flag: \(DeviceCapability.isMFAAppleNeuralEngineFaster ? "YES" : "NO")")
          Picker("ANE Mode", selection: Binding(
            get: { vm.aneMode },
            set: { vm.setANEMode($0) }
          )) {
            Text("Disabled (GPU)").tag(0)
            Text("ANE Only").tag(1)
            Text("Use Both (ANE+GPU)").tag(2)
          }
          Button("Refresh RAM & Documents/Models") { vm.refreshInfo() }
          if !vm.localFiles.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
              HStack {
                ForEach(vm.localFiles, id: \.self) { file in
                  Button(file) { vm.modelName = file }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
              }
            }
          }
        }

        Section("Benchmark Config") {
          TextField("Model (.ckpt or name)", text: $vm.modelName)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
          TextField("Prompt", text: $vm.prompt)
          Stepper("Width: \(vm.width)", value: $vm.width, in: 512...1536, step: 64)
          Stepper("Height: \(vm.height)", value: $vm.height, in: 512...1536, step: 64)
          Stepper("Steps: \(vm.steps)", value: $vm.steps, in: 1...50)
          HStack {
            Text("CFG / Guidance")
            Spacer()
            TextField("1.0", value: $vm.guidanceScale, format: .number)
              .keyboardType(.decimalPad)
              .multilineTextAlignment(.trailing)
              .frame(width: 70)
          }
          Toggle("Diagnostic Log Level 2 (1 Run)", isOn: $vm.diagnosticLevel2NextRun)
            .disabled(vm.isRunning)
          Button(vm.isRunning ? "Cancel" : "Run Benchmark") {
            vm.isRunning ? vm.cancel() : vm.start()
          }
          .tint(vm.isRunning ? .red : .blue)
        }

        Section("Timing Logs — \(vm.status)") {
          ForEach(vm.logs, id: \.self) { line in
            Text(line).font(.caption.monospaced())
          }
        }

        if !vm.mfaLogs.isEmpty {
          Section("ANE / MFA Diagnostics") {
            ForEach(vm.mfaLogs, id: \.self) { line in
              Text(line).font(.caption2.monospaced())
            }
          }
        }

        if let img = vm.outputImage {
          Section("Output") {
            Image(uiImage: img)
              .resizable()
              .scaledToFit()
          }
        }
      }
      .navigationTitle("DTO ANE Bench")
      .onAppear { vm.refreshInfo() }
    }
  }
}
