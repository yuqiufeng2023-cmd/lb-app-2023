import Combine
import Foundation
import SwiftUI
import MLXLLM
import MLXLMCommon
import HuggingFace
import Tokenizers


// Hand-rolled TokenizerLoader/adapter over swift-transformers, replacing
// MLXHuggingFace's macro: that macro target (MLXHuggingFaceMacros) needs
// swift-syntax 603, which Codemagic's Xcode cannot resolve (build #23).
struct LocalTokenizerLoader: TokenizerLoader {
  func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
    LocalTokenizerAdapter(try await AutoTokenizer.from(modelFolder: directory))
  }
}
struct LocalTokenizerAdapter: MLXLMCommon.Tokenizer {
  let base: any Tokenizers.Tokenizer
  init(_ base: any Tokenizers.Tokenizer) { self.base = base }
  func encode(text: String, addSpecialTokens: Bool) -> [Int] { base.encode(text: text, addSpecialTokens: addSpecialTokens) }
  func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { base.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens) }
  func convertTokenToId(_ token: String) -> Int? { base.convertTokenToId(token) }
  func convertIdToToken(_ id: Int) -> String? { base.convertIdToToken(id) }
  var bosToken: String? { base.bosToken }
  var eosToken: String? { base.eosToken }
  var unknownToken: String? { base.unknownToken }
  func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?) throws -> [Int] {
    try base.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
  }
}

// Downloadable on-device translation models (MLX 4bit/8bit, mlx-community).
// Nothing is bundled: the user downloads a tier into Application Support,
// deletes it to reclaim space, and inference runs fully on device with no
// API quota. Tiers the hardware cannot run are not offered at all.
struct LocalLLMModel: Identifiable, Equatable {
  let repoID: String
  let name: String
  let sizeText: String
  let sizeGB: Double
  let note: String
  let minRAMGB: Double
  var id: String { repoID }
  static let all: [LocalLLMModel] = [
    .init(repoID: "mlx-community/Qwen2.5-0.5B-Instruct-4bit", name: "Qwen 2.5 0.5B",
          sizeText: "约 288 MB", sizeGB: 0.29, note: "占用低，速度快", minRAMGB: 4),
    .init(repoID: "mlx-community/gemma-3-1b-it-4bit", name: "Gemma 3 1B",
          sizeText: "约 767 MB", sizeGB: 0.77, note: "占用低", minRAMGB: 4),
    .init(repoID: "mlx-community/Qwen2.5-1.5B-Instruct-4bit", name: "Qwen 2.5 1.5B",
          sizeText: "约 879 MB", sizeGB: 0.88, note: "质量更好，占用较低", minRAMGB: 6),
    .init(repoID: "mlx-community/gemma-4-e4b-it-4bit", name: "Gemma 4 E4B",
          sizeText: "约 5.1 GB", sizeGB: 5.1, note: "高质量，资源需求高", minRAMGB: 8),
    .init(repoID: "mlx-community/gemma-4-12B-it-4bit", name: "Gemma 4 12B Q4",
          sizeText: "约 8 GB", sizeGB: 8, note: "资源需求很高", minRAMGB: 12),
    .init(repoID: "mlx-community/gemma-4-12B-it-8bit", name: "Gemma 4 12B Q8",
          sizeText: "约 13 GB", sizeGB: 13, note: "资源需求很高", minRAMGB: 16),
  ]
  // Hardware gate: physical RAM must cover weights plus runtime/KV headroom,
  // and MLX needs Apple-silicon GPU (A14+/M-series; older chips excluded).
  static var physicalRAMGB: Double {
    Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
  }
  static var chipSupported: Bool {
    var system = utsname(); uname(&system)
    let id = withUnsafePointer(to: &system.machine) {
      $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
    }
    if id.hasPrefix("iPhone") {
      return (Int(id.dropFirst(6).split(separator: ",").first ?? "") ?? 99) >= 13
    }
    return true
  }
  static var available: [LocalLLMModel] {
    guard chipSupported else { return [] }
    return all.filter { physicalRAMGB + 0.5 >= $0.minRAMGB }
  }
}

@MainActor final class LocalLLMManager: ObservableObject {
  static let shared = LocalLLMManager()
  static let selectionKey = "localLLMModelRepoV1"
  // This file compiles into both the main app and the Safari extension, so
  // it cannot use RegionCaptureChannel (absent from Safari) or KeyboardCore
  // (absent from main). Candidate order/writable probe duplicate theirs:
  // project group, group.<host bundle ID>, then the 全能签 profile's
  // authorized groups -- every component resolves the same container.
  private static let cachedShared: (group: String, url: URL)? = {
    var candidates = ["group.com.linguabridge.ai.interpreter"]
    if var base = Bundle.main.bundleIdentifier, !base.isEmpty {
      for suffix in [".BroadcastOCR", ".KeyboardExtension", ".SafariExtension"] where base.hasSuffix(suffix) {
        base = String(base.dropLast(suffix.count))
      }
      candidates.append("group." + base)
    }
    candidates += (1...5).map { "group.df7cc2efaab1310e.\($0)" }
    var seen = Set<String>()
    for group in candidates where seen.insert(group).inserted {
      guard let url = FileManager.default.containerURL(
              forSecurityApplicationGroupIdentifier: group), url.isFileURL else { continue }
      // Create-then-probe, matching RegionCaptureChannel/KeyboardCore:
      // the container directory may not exist yet on first use.
      let fm = FileManager.default
      guard (try? fm.createDirectory(at: url, withIntermediateDirectories: true)) != nil else { continue }
      let probe = url.appendingPathComponent(".lb-probe-\(ProcessInfo.processInfo.processIdentifier)")
      guard (try? Data([0x4c]).write(to: probe)) != nil else { continue }
      try? fm.removeItem(at: probe)
      return (group, url)
    }
    return nil
  }()
  private static var sharedDefaults: UserDefaults? {
    cachedShared.flatMap { UserDefaults(suiteName: $0.group) }
  }
  @Published private(set) var selectedRepo: String =
    LocalLLMManager.sharedDefaults?
      .string(forKey: LocalLLMManager.selectionKey)
      ?? UserDefaults.standard.string(forKey: LocalLLMManager.selectionKey)
      ?? LocalLLMModel.all[0].repoID
  @Published private(set) var downloadingRepo: String?
  @Published private(set) var downloadProgress: Double?
  @Published private(set) var lastError = ""
  private var downloadTask: Task<Void, Never>?
  private var container: ModelContainer?
  private var containerRepo: String?

  var selected: LocalLLMModel {
    LocalLLMModel.available.first { $0.repoID == selectedRepo }
      ?? LocalLLMModel.available.first ?? LocalLLMModel.all[0]
  }
  var isDownloading: Bool { downloadProgress != nil }
  func folder(_ model: LocalLLMModel) -> URL {
    // App Group container so the Safari extension native handler can run
    // the same downloaded model; falls back to Application Support when
    // the group is unavailable (re-signing).
    let support = Self.cachedShared?.url
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return support.appendingPathComponent(
      "LocalLLM/\(model.repoID.replacingOccurrences(of: "/", with: "_"))", isDirectory: true)
  }
  func isDownloaded(_ model: LocalLLMModel) -> Bool {
    let files = (try? FileManager.default.contentsOfDirectory(atPath: folder(model).path)) ?? []
    return files.contains("config.json") && files.contains { $0.hasSuffix(".safetensors") }
      && files.contains { $0.hasPrefix("tokenizer") }
  }
  var isDownloadedSelected: Bool { isDownloaded(selected) }
  func downloadedSizeText(_ model: LocalLLMModel) -> String {
    guard isDownloaded(model),
          let values = try? folder(model).resourceValues(forKeys: [.totalFileAllocatedSizeKey]),
          let size = values.totalFileAllocatedSize else { return model.sizeText }
    return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
  }
  func select(_ model: LocalLLMModel) {
    guard model.repoID != selectedRepo else { return }
    selectedRepo = model.repoID
    UserDefaults.standard.set(model.repoID, forKey: Self.selectionKey)
    Self.sharedDefaults?
      .set(model.repoID, forKey: Self.selectionKey)
    if containerRepo != model.repoID { container = nil; containerRepo = nil }
    lastError = ""
  }
  // Download every repo file from Hugging Face into our own folder so size,
  // progress, cancel and delete are fully under app control.
  func download(_ model: LocalLLMModel) {
    guard downloadTask == nil, !isDownloaded(model) else { return }
    lastError = ""
    downloadingRepo = model.repoID
    downloadProgress = 0
    let dest = folder(model)
    downloadTask = Task { [weak self] in
      do {
        try await Self.fetchRepo(model.repoID, into: dest) { fraction in
          Task { @MainActor [weak self] in
            if self?.downloadingRepo == model.repoID { self?.downloadProgress = fraction }
          }
        }
        try Task.checkCancellation()
        guard let self, self.isDownloaded(model) else {
          throw LocalLLMError(message: "\(model.name) 下载不完整，请检查网络后重试")
        }
        self.select(model)
      } catch is CancellationError {
        try? FileManager.default.removeItem(at: dest)
      } catch {
        self?.lastError = "模型下载失败：\(error.localizedDescription)。可重试，或改用其他引擎。"
      }
      self?.downloadProgress = nil
      self?.downloadingRepo = nil
      self?.downloadTask = nil
    }
  }
  func cancelDownload() { downloadTask?.cancel() }
  func deleteModel(_ model: LocalLLMModel) {
    if downloadingRepo == model.repoID { cancelDownload() }
    if containerRepo == model.repoID { container = nil; containerRepo = nil }
    try? FileManager.default.removeItem(at: folder(model))
    lastError = ""
    objectWillChange.send()
  }
  func requireModel() throws {
    guard LocalLLMModel.available.contains(selected) else {
      throw LocalLLMError(message: "本机硬件不支持本地AI模型，请改用苹果AI或云端引擎。")
    }
    guard isDownloadedSelected else {
      throw LocalLLMError(message: "本地AI模型（\(selected.name)）尚未下载。请在音视频设置或设置中下载（\(selected.sizeText)），或改用其他引擎。")
    }
  }
  private func loadContainer() async throws -> ModelContainer {
    let model = selected
    if let container, containerRepo == model.repoID { return container }
    try requireModel()
    do {
      let loaded = try await LLMModelFactory.shared.loadContainer(
        from: folder(model), using: LocalTokenizerLoader())
      container = loaded; containerRepo = model.repoID
      return loaded
    } catch {
      throw LocalLLMError(message: "本地AI模型加载失败：\(error.localizedDescription)。可删除模型重新下载，或改用其他引擎。")
    }
  }
  // One fresh session per translation so history/KV never leaks between
  // unrelated texts; temperature 0 for stable translation output.
  func translate(_ text: String, from: String, to: String) async throws -> String {
    let container = try await loadContainer()
    let session = ChatSession(
      container,
      instructions: "You are a professional translator. Translate the user text from \(from) to \(to). Output only the translation, with no explanation, quotes or notes.",
      generateParameters: GenerateParameters(maxTokens: 1024, temperature: 0))
    let result: String
    do {
      result = try await session.respond(to: text)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw LocalLLMError(message: "本地AI翻译失败：\(error.localizedDescription)。可重试，或改用其他引擎。")
    }
    let cleaned = result.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty else {
      throw LocalLLMError(message: "本地AI没有返回翻译，请重试或改用其他引擎")
    }
    return cleaned
  }

  private struct HFFile: Decodable { let rfilename: String; let size: Int64? }
  private struct HFRepo: Decodable { let siblings: [HFFile] }
  private static func fetchRepo(_ repoID: String, into dest: URL,
                                progress: @escaping @Sendable (Double) -> Void) async throws {
    var request = URLRequest(url: URL(string: "https://huggingface.co/api/models/\(repoID)?blobs=true")!)
    request.timeoutInterval = 60
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw LocalLLMError(message: "无法获取模型文件列表（\(repoID)）")
    }
    let repo = try JSONDecoder().decode(HFRepo.self, from: data)
    let skip = [".gitattributes", "README.md"]
    let files = repo.siblings.filter { !skip.contains($0.rfilename) && !$0.rfilename.contains("/") }
    guard files.contains(where: { $0.rfilename.hasSuffix(".safetensors") }) else {
      throw LocalLLMError(message: "模型仓库缺少权重文件（\(repoID)）")
    }
    try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
    let total = max(files.reduce(Int64(0)) { $0 + ($1.size ?? 0) }, 1)
    var done: Int64 = 0
    for file in files {
      try Task.checkCancellation()
      let url = URL(string: "https://huggingface.co/\(repoID)/resolve/main/\(file.rfilename)")!
      let (tmp, fileResponse) = try await URLSession.shared.download(from: url)
      guard (fileResponse as? HTTPURLResponse)?.statusCode == 200 else {
        throw LocalLLMError(message: "下载 \(file.rfilename) 失败")
      }
      let target = dest.appendingPathComponent(file.rfilename)
      try? FileManager.default.removeItem(at: target)
      try FileManager.default.moveItem(at: tmp, to: target)
      done += file.size ?? 0
      progress(min(Double(done) / Double(total), 1))
    }
  }
}

// Model download list shared by 音视频设置 and 设置. Incompatible tiers are
// hidden; the RAM line explains the gate instead of offering a broken run.
@MainActor struct LocalLLMSettingsSection: View {
  @ObservedObject private var manager = LocalLLMManager.shared
  var body: some View {
    if LocalLLMModel.available.isEmpty {
      Text("本机硬件不支持本地AI模型。").font(.footnote).foregroundStyle(.secondary)
    } else {
      ForEach(LocalLLMModel.available) { model in
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text(model.name)
              Text("\(model.sizeText) · \(model.note)")
                .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            if manager.downloadingRepo == model.repoID {
              Button("取消", role: .destructive) { manager.cancelDownload() }
            } else if manager.isDownloaded(model) {
              if manager.selected.repoID == model.repoID {
                Text("已选用").font(.footnote).foregroundStyle(.green)
              } else {
                Button("选用") { manager.select(model) }
              }
              Button("删除", role: .destructive) { manager.deleteModel(model) }
            } else {
              Button("下载") { manager.download(model) }
                .disabled(manager.isDownloading)
            }
          }
          if manager.downloadingRepo == model.repoID {
            ProgressView(value: manager.downloadProgress ?? 0)
            Text("正在下载 \(Int((manager.downloadProgress ?? 0) * 100))%")
              .font(.footnote).foregroundStyle(.secondary)
          } else if manager.isDownloaded(model) {
            Text("已下载（\(manager.downloadedSizeText(model))）")
              .font(.footnote).foregroundStyle(.secondary)
          }
        }
      }
      Text("本机内存约 \(Int(LocalLLMModel.physicalRAMGB.rounded())) GB，只显示本机能运行的模型；下载后离线翻译，不消耗 API 额度。Gemma 模型遵循 Gemma Terms of Use。")
        .font(.footnote).foregroundStyle(.secondary)
      if !manager.lastError.isEmpty {
        Text(manager.lastError).font(.footnote).foregroundStyle(.red)
      }
    }
  }
}

struct LocalLLMError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}
