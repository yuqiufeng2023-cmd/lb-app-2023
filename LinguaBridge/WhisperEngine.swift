import Combine
import Foundation
import SwiftUI
import WhisperKit

// File-media speech engine choice (音视频设置). Apple remains the default;
// WhisperKit is an opt-in on-device recognizer for downloaded audio/video
// files only. It never touches the live interpretation paths.
enum MediaSpeechEngine: String, CaseIterable, Identifiable {
  case apple, whisperKit
  var id: String { rawValue }
  static let storageKey = "mediaSpeechEngineV1"
  var label: String { self == .apple ? "Apple 离线" : "WhisperKit" }
  static var current: MediaSpeechEngine {
    MediaSpeechEngine(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .apple
  }
}

// WhisperKit multilingual model tiers from argmaxinc/whisperkit-coreml
// (verified folder names): tiny/base/small are full precision, the _NNNMB
// variants are Argmax quantized builds. large-v3-v20240930 is the OpenAI
// large-v3-turbo checkpoint. Models download on user request only into
// Application Support; nothing is bundled and no audio leaves the device.
struct WhisperModelTier: Identifiable, Equatable {
  let variant: String          // WhisperKit.download variant / folder suffix
  let name: String
  let sizeText: String
  let note: String
  let minTier: Int             // 0 any, 1 A14+, 2 A15+
  var id: String { variant }
  var folderName: String { "openai_whisper-\(variant)" }
  static let all: [WhisperModelTier] = [
    .init(variant: "tiny", name: "Whisper Tiny", sizeText: "约 77 MB", note: "速度最快，准确率较低", minTier: 0),
    .init(variant: "base", name: "Whisper Base", sizeText: "约 147 MB", note: "基础识别", minTier: 0),
    .init(variant: "small_216MB", name: "Whisper Small 压缩版", sizeText: "约 216 MB", note: "均衡推荐，占用小", minTier: 1),
    .init(variant: "small", name: "Whisper Small", sizeText: "约 486 MB", note: "速度与准确率均衡", minTier: 1),
    .init(variant: "large-v3-v20240930_626MB", name: "Whisper Large V3 Turbo 压缩版", sizeText: "约 626 MB", note: "高精度、速度快（官方推荐）", minTier: 2),
    .init(variant: "large-v3-v20240930_turbo_632MB", name: "Whisper Large V3 Turbo 压缩快速版", sizeText: "约 632 MB", note: "高精度，解码更快", minTier: 2),
    .init(variant: "large-v3_947MB", name: "Whisper Large V3 压缩版", sizeText: "约 947 MB", note: "注重识别准确率", minTier: 2),
    .init(variant: "large-v3_turbo_954MB", name: "Whisper Large V3 压缩快速版", sizeText: "约 954 MB", note: "高精度，解码更快", minTier: 2),
  ]
  // Hardware gate follows Argmax config.json device_support: A12/A13 only
  // tiny/base, A14 up to small, A15+ also quantized large. Incompatible
  // tiers are not offered at all. Unknown/newer identifiers get all tiers.
  static var deviceTier: Int {
    var system = utsname(); uname(&system)
    let id = withUnsafePointer(to: &system.machine) {
      $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
    }
    func major(_ prefix: String) -> Int? {
      guard id.hasPrefix(prefix) else { return nil }
      return Int(id.dropFirst(prefix.count).split(separator: ",").first ?? "")
    }
    if let m = major("iPhone") { return m >= 14 ? 2 : (m == 13 ? 1 : 0) }
    if id.hasPrefix("iPad") {
      // M-series iPads (13,4+ / 14,3+ / 15,x / 16,x) run large; A14 iPads
      // (13,1-2, 13,18-19) up to small; older only tiny/base.
      let parts = id.dropFirst(4).split(separator: ",").compactMap { Int($0) }
      guard parts.count == 2 else { return 2 }
      if parts[0] >= 15 || (parts[0] == 14 && parts[1] >= 3) || (parts[0] == 13 && (4...17).contains(parts[1])) { return 2 }
      return parts[0] >= 13 ? 1 : 0
    }
    return 2 // simulator / future devices
  }
  static var available: [WhisperModelTier] { all.filter { $0.minTier <= deviceTier } }
}

@MainActor final class WhisperModelManager: ObservableObject {
  static let shared = WhisperModelManager()
  static let selectionKey = "whisperModelVariantV1"
  @Published private(set) var selectedVariant: String =
    UserDefaults.standard.string(forKey: WhisperModelManager.selectionKey) ?? "small_216MB"
  @Published private(set) var downloadingVariant: String?
  @Published private(set) var downloadProgress: Double?
  @Published private(set) var lastError = ""
  private var downloadTask: Task<Void, Never>?
  private var pipe: WhisperKit?
  private var pipeVariant: String?

  var selected: WhisperModelTier {
    WhisperModelTier.available.first { $0.variant == selectedVariant }
      ?? WhisperModelTier.available.first { $0.variant == "small_216MB" }
      ?? WhisperModelTier.available[0]
  }
  var downloadBase: URL {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return support.appendingPathComponent("WhisperKit", isDirectory: true)
  }
  func modelFolder(_ tier: WhisperModelTier) -> URL {
    downloadBase.appendingPathComponent("models/argmaxinc/whisperkit-coreml/\(tier.folderName)", isDirectory: true)
  }
  func isDownloaded(_ tier: WhisperModelTier) -> Bool {
    let files = (try? FileManager.default.contentsOfDirectory(atPath: modelFolder(tier).path)) ?? []
    return files.contains { $0.hasSuffix(".mlmodelc") } && files.contains("config.json")
  }
  // Selected-model state (existing call sites).
  var isDownloaded: Bool { isDownloaded(selected) }
  var isDownloading: Bool { downloadProgress != nil }
  func downloadedSizeText(_ tier: WhisperModelTier) -> String {
    guard isDownloaded(tier),
          let values = try? modelFolder(tier).resourceValues(forKeys: [.totalFileAllocatedSizeKey]),
          let size = values.totalFileAllocatedSize else { return tier.sizeText }
    return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
  }
  func select(_ tier: WhisperModelTier) {
    guard tier.variant != selectedVariant else { return }
    selectedVariant = tier.variant
    UserDefaults.standard.set(tier.variant, forKey: Self.selectionKey)
    if pipeVariant != tier.variant { pipe = nil; pipeVariant = nil }
    lastError = ""
  }
  func download(_ tier: WhisperModelTier) {
    guard downloadTask == nil, !isDownloaded(tier) else { return }
    lastError = ""
    downloadingVariant = tier.variant
    downloadProgress = 0
    let base = downloadBase
    downloadTask = Task { [weak self] in
      do {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        _ = try await WhisperKit.download(variant: tier.variant, downloadBase: base) { progress in
          let fraction = progress.fractionCompleted
          Task { @MainActor [weak self] in
            if self?.downloadingVariant == tier.variant { self?.downloadProgress = fraction }
          }
        }
        try Task.checkCancellation()
        guard let self, self.isDownloaded(tier) else {
          throw AppError(message: "\(tier.name) 下载不完整，请检查网络后重试")
        }
        self.select(tier) // freshly downloaded model becomes the active one
      } catch is CancellationError {
      } catch {
        self?.lastError = "模型下载失败：\(error.localizedDescription)。可重试，或切回 Apple 离线识别。"
      }
      self?.downloadProgress = nil
      self?.downloadingVariant = nil
      self?.downloadTask = nil
    }
  }
  func cancelDownload() {
    downloadTask?.cancel()
    downloadTask = nil
    downloadProgress = nil
    downloadingVariant = nil
  }
  func deleteModel(_ tier: WhisperModelTier) {
    if downloadingVariant == tier.variant { cancelDownload() }
    if pipeVariant == tier.variant { pipe = nil; pipeVariant = nil }
    try? FileManager.default.removeItem(at: modelFolder(tier))
    lastError = ""
    objectWillChange.send()
  }
  func requireModel() throws {
    guard isDownloaded else {
      throw AppError(message: "WhisperKit 模型（\(selected.name)）尚未下载。请在音视频设置中下载（\(selected.sizeText)），或切回 Apple 离线识别。")
    }
  }
  private func loadPipe() async throws -> WhisperKit {
    let tier = selected
    if let pipe, pipeVariant == tier.variant { return pipe }
    try requireModel()
    let folder = modelFolder(tier)
    let config = WhisperKitConfig(modelFolder: folder.path,
                                  tokenizerFolder: folder,
                                  verbose: false, download: false)
    do {
      let loaded = try await WhisperKit(config)
      pipe = loaded; pipeVariant = tier.variant
      return loaded
    } catch {
      throw AppError(message: "WhisperKit 模型加载失败：\(error.localizedDescription)。可删除模型重新下载，或切回 Apple 离线识别。")
    }
  }
  // Transcribe one bounded excerpt (the media pipeline already extracts
  // short M4A excerpts) into the same Word shape Apple recognition returns,
  // so cue building, translation and export are unchanged.
  func transcribe(url: URL, locale: String?) async throws -> (words: [MediaFileSpeech.Word], language: String?) {
    let pipe = try await loadPipe()
    let code = locale.flatMap(Self.whisperLanguageCode)
    let options = DecodingOptions(task: .transcribe, language: code,
                                  detectLanguage: code == nil,
                                  wordTimestamps: true, chunkingStrategy: .vad)
    let results: [TranscriptionResult]
    do {
      results = try await pipe.transcribe(audioPath: url.path, decodeOptions: options)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw AppError(message: "WhisperKit 识别失败：\(error.localizedDescription)。可重试，或切回 Apple 离线识别。")
    }
    try Task.checkCancellation()
    var words = [MediaFileSpeech.Word]()
    for result in results {
      for segment in result.segments {
        if segment.noSpeechProb > 0.8 { continue }
        if let timings = segment.words, !timings.isEmpty {
          for timing in timings {
            let text = timing.word.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, timing.end > timing.start else { continue }
            words.append(.init(text: text, start: Double(timing.start),
                               duration: Double(timing.end - timing.start),
                               confidence: Double(min(max(timing.probability, 0), 1))))
          }
        } else {
          let text = segment.text.trimmingCharacters(in: .whitespaces)
          guard !text.isEmpty, segment.end > segment.start else { continue }
          let confidence = min(max(exp(Double(segment.avgLogprob)), 0), 1)
          words.append(.init(text: text, start: Double(segment.start),
                             duration: Double(segment.end - segment.start),
                             confidence: confidence))
        }
      }
    }
    words.sort { $0.start < $1.start }
    return (words, results.first?.language)
  }
  static func whisperLanguageCode(_ locale: String) -> String? {
    let code = locale.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
    // Whisper language codes; every Language.all entry is covered.
    return ["zh", "it", "en", "fr", "de", "es", "pt", "ja", "ko", "ar", "ur", "ru"].contains(code) ? code : nil
  }
}

// 音视频设置: engine picker plus WhisperKit model tiers (download/delete/select).
@MainActor struct WhisperEngineSettingsSection: View {
  @AppStorage(MediaSpeechEngine.storageKey) private var engine = MediaSpeechEngine.apple
  @ObservedObject private var manager = WhisperModelManager.shared
  var body: some View {
    Picker("识别引擎", selection: $engine) {
      ForEach(MediaSpeechEngine.allCases) { Text($0.label).tag($0) }
    }
    // The tier list stays visible even while Apple 离线 is the active
    // recognizer, so a downloaded/selected Whisper tier (and its
    // 已选用 state) can always be found here.
    Text(engine == .whisperKit
           ? "当前识别：\(manager.selected.name)（\(manager.isDownloaded ? "已下载 · 已选用" : "未下载")）"
           : "当前识别：Apple 离线（\(manager.selected.name) \(manager.isDownloaded ? "已下载 · 已选用档位" : "未下载")，切换上方为 WhisperKit 后生效）")
      .font(.footnote).foregroundStyle(.secondary)
    Group {
      ForEach(WhisperModelTier.available) { tier in
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text(tier.name)
              Text("\(tier.sizeText) · \(tier.note)")
                .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            if manager.downloadingVariant == tier.variant {
              Button("取消", role: .destructive) { manager.cancelDownload() }
            } else if manager.isDownloaded(tier) {
              if manager.selected.variant == tier.variant {
                Text("已选用").font(.footnote).foregroundStyle(.green)
              } else {
                Button("选用") { manager.select(tier) }
              }
              Button("删除", role: .destructive) { manager.deleteModel(tier) }
            } else {
              Button("下载") { manager.download(tier) }
                .disabled(manager.isDownloading)
            }
          }
          if manager.downloadingVariant == tier.variant {
            ProgressView(value: manager.downloadProgress ?? 0)
            Text("正在下载 \(Int((manager.downloadProgress ?? 0) * 100))%")
              .font(.footnote).foregroundStyle(.secondary)
          } else if manager.isDownloaded(tier) {
            Text("已下载（\(manager.downloadedSizeText(tier))）")
              .font(.footnote).foregroundStyle(.secondary)
          }
        }
      }
      Text("下载后离线识别，不消耗 API 额度；本机不支持的档位不会显示。未下载所选模型时请切回 Apple 离线。")
        .font(.footnote).foregroundStyle(.secondary)
      if !manager.lastError.isEmpty {
        Text(manager.lastError).font(.footnote).foregroundStyle(.red)
      }
    }
  }
}
