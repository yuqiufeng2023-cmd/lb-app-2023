import UIKit
import SwiftUI
import VisionKit
import AVFoundation

// VisionKit performs live on-device recognition. Only an explicit tap exports text;
// there are no automatic network requests or uploads of camera frames.
@MainActor struct LiveCameraScanner: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @Environment(\.openURL) private var openURL
  @EnvironmentObject private var store: Store
  let selected: (String) -> Void
  // Page engine passed in (photo page choice), not the global active one.
  let pageProvider: Provider?
  let localFirst: Bool
  var onExitHome: (() -> Void)?
  @State private var fromID: String
  @State private var toID: String
  @State private var permitted = false
  @State private var scannerLanguages: [String] = []
  @State private var failure = ""
  @State private var recognized = ""
  @State private var translated = ""
  @State private var message = ""
  @State private var operation = UUID()
  @State private var translationTask: Task<Void, Never>?
  @State private var cancelling = false
  @State private var resultContext: ScreenshotRequestContext?
  @State private var authenticated = false
  @AppStorage("translationPrompt") private var translationPrompt = ""
  @AppStorage(TranslationPreferences.sceneKey) private var translationScene = "general"
  @AppStorage(TranslationPreferences.glossaryKey) private var translationGlossary = ""
  @State private var offline = false
  // Live overlay: recognized blocks auto-translated on-device (Apple
  // offline, no key/no cost) and drawn over the original text.
  struct LiveBlock: Identifiable, Equatable { let id: UUID; let text: String; let bounds: CGRect }
  @State private var liveBlocks: [LiveBlock] = []
  @State private var liveCache: [String: String] = [:]
  @State private var livePending: Set<String> = []
  @State private var liveSeen: [String: Date] = [:]
  @State private var liveBusy = false
  @StateObject private var appleTranslator = AppleFeatureTranslator()
  init(from: Language, to: Language, provider: Provider? = nil, localFirst: Bool = false,
       onExitHome: (() -> Void)? = nil,
       selected: @escaping (String) -> Void) {
    self.selected = selected
    self.pageProvider = provider
    self.localFirst = localFirst
    self.onExitHome = onExitHome
    _fromID = State(initialValue: from.id); _toID = State(initialValue: to.id)
  }
  private var engineProvider: Provider { pageProvider ?? store.current }
  private var from: Language { Language.all.first { $0.id == fromID } ?? Language.all[0] }
  private var to: Language { Language.all.first { $0.id == toID } ?? Language.all[1] }
  private var context: ScreenshotRequestContext {
    .init(snapshot: .init(input: recognized, sourceID: fromID, targetID: toID), provider: engineProvider,
      positioned: false, cloudSettings: .init(prompt: translationPrompt, style: "", scene: translationScene,
        glossary: translationGlossary, credentialRevision: store.credentialRevision))
  }
  private var configurationIssue: String? {
    if engineProvider.appleAIUnavailable || localFirst { return nil }
    guard store.configurationWritable else { return "配置尚未恢复，请先在设置中重新读取配置。" }
    guard !engineProvider.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "请先配置翻译模型。" }
    if let issue = engineProvider.textModelIssue { return issue }
    return authenticated ? nil : "请先配置翻译引擎和密钥，或解锁设备后重试。"
  }
  var body: some View {
    NavigationStack {
      VStack(spacing: 8) {
        if !recognized.isEmpty {
          Form {
            Section("实时识别的选中区域") {
              TextEditor(text: $recognized).frame(minHeight: 100).disabled(translationTask != nil)
              Picker("原文语言", selection: $fromID) { ForEach(Language.all.filter { $0.id != toID }) { Text($0.name).tag($0.id) } }.disabled(translationTask != nil)
              Picker("译文语言", selection: $toID) { ForEach(Language.all.filter { $0.id != fromID }) { Text($0.name).tag($0.id) } }.disabled(translationTask != nil)
              Text("云端翻译仅在点击翻译时发送选中文字，可能产生 API 费用；相机画面不上传。") .font(.caption).foregroundStyle(.secondary)
              if translationTask != nil {
                ProgressView(cancelling ? "正在取消并等待请求退出…" : "翻译中…")
                Button("取消翻译") { cancel() }.disabled(cancelling)
              } else {
                if let issue = configurationIssue {
                  Text(issue).font(.caption).foregroundStyle(.orange)
                  Button("重新检查翻译配置") { refreshAuthentication() }
                }
                Button("翻译此区域 · \(engineProvider.name)") { translate() }.disabled(configurationIssue != nil || recognized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Apple 离线翻译此区域") { offline = true }
              }
            }
            if !message.isEmpty { Text(message).font(.footnote).foregroundStyle(.orange) }
            if resultContext == context && store.configurationWritable && !translated.isEmpty {
              Section("译文") {
                Text(translated).textSelection(.enabled)
                Button("复制译文") { UIPasteboard.general.string = translated }
                ShareLink(item: translated)
              }
            }
            Section {
              Button("继续扫描") { cancel(); recognized = ""; translated = ""; message = ""; refreshCamera() }
              Button("导入拍照翻译页面") { cancel(); selected(recognized); dismiss() }.disabled(translationTask != nil)
            }
          }
        } else {
          Text("实时翻译中：中文自动覆盖原文。点击文字可看详情或用云端引擎。") .font(.footnote).padding(.horizontal)
          if permitted && !scannerLanguages.isEmpty && failure.isEmpty && phase == .active {
            ZStack {
              ScannerRepresentable(languages: scannerLanguages) { text in
                recognized = text; translated = ""; message = ""
                DispatchQueue.main.async { translate() }
              } itemsChanged: { blocks in updateLiveBlocks(blocks) } failed: { failure = $0 }
                .id(scannerLanguages)
              ForEach(liveBlocks) { block in
                if let zh = liveCache[block.text] {
                  Text(zh).font(.system(size: max(11, min(22, block.bounds.height * 0.62)), weight: .semibold))
                    .foregroundStyle(.black).multilineTextAlignment(.leading)
                    .padding(.horizontal, 4).padding(.vertical, 2)
                    .frame(width: max(block.bounds.width, 60), alignment: .leading)
                    .background(Color.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 4))
                    .position(x: block.bounds.midX, y: block.bounds.midY).allowsHitTesting(false)
                }
              }
            }.allowsHitTesting(true)
          } else if !failure.isEmpty {
            ContentUnavailableView("实时相机不可用", systemImage: "camera.fill", description: Text(failure))
            if AVCaptureDevice.authorizationStatus(for: .video) == .denied,
               let url = URL(string: UIApplication.openSettingsURLString) {
              Button("前往系统设置") { openURL(url) }
            }
            Button("重新检查相机") { refreshCamera() }
            Button("返回拍照或相册") { cancel(); dismiss() }
          } else if phase != .active { Text("返回前台后继续扫描。") }
          else { ProgressView("检查相机权限…") }
        }
      }.overlay(alignment: .topLeading) {
        CameraBackExitBar(onBack: {
          if !recognized.isEmpty { cancel(); recognized = ""; translated = ""; message = ""; refreshCamera() }
          else { cancel(); dismiss() }
        }, onExit: { cancel(); if let onExitHome { onExitHome() } else { dismiss() } }).padding(12)
      }.background { AppleFeatureTranslationHost(translator: appleTranslator) }
        .navigationTitle("实时相机翻译").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { cancel(); dismiss() } } }
        .sheet(isPresented: $offline) { OfflineTranslationView(initial: recognized, fromID: fromID, toID: toID).environmentObject(store) }
        .onChange(of: context) { _, _ in invalidateTranslation() }
        .onChange(of: store.current) { _, _ in refreshAuthentication() }
        .onChange(of: store.credentialRevision) { _, _ in refreshAuthentication() }
        .onChange(of: store.configurationWritable) { _, _ in invalidateTranslation(); refreshAuthentication() }
        .onChange(of: phase) { _, value in
          if value != .active { invalidateTranslation(); permitted = false }
          if value == .active { refreshAuthentication() }
          if value == .active, recognized.isEmpty { refreshCamera() }
        }
        .onDisappear { cancel(); liveBlocks = []; appleTranslator.cancel() }
        .task {
          refreshAuthentication()
          guard DataScannerViewController.isSupported else { refreshCamera(); return }
          if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
          }
          guard !Task.isCancelled else { return }
          refreshCamera()
        }
    }
  }
  private func updateLiveBlocks(_ blocks: [LiveBlock]) {
    liveBlocks = blocks.filter { $0.text.count >= 2 }.prefix(14).map { $0 }
    let now = Date()
    for block in liveBlocks where liveCache[block.text] == nil && !livePending.contains(block.text) {
      if let seen = liveSeen[block.text] {
        // Stable for ~0.7s: translate once, cache by exact text.
        if now.timeIntervalSince(seen) >= 0.7 { enqueueLive(block.text) }
      } else {
        liveSeen[block.text] = now
        let text = block.text
        Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(750))
          if liveBlocks.contains(where: { $0.text == text }) { enqueueLive(text) }
        }
      }
    }
    if liveSeen.count > 300 { liveSeen = liveSeen.filter { liveCache[$0.key] != nil } }
  }
  private func enqueueLive(_ text: String) {
    guard liveCache[text] == nil, !livePending.contains(text), phase == .active else { return }
    livePending.insert(text)
    Task { @MainActor in
      while liveBusy { try? await Task.sleep(for: .milliseconds(120)) }
      liveBusy = true
      defer { liveBusy = false; livePending.remove(text) }
      // Direction by script within the zh/it pair; otherwise page pair.
      let cjk = text.unicodeScalars.filter { (0x4E00...0x9FFF).contains($0.value) }.count
      let src = cjk >= 2 ? "zh-CN" : (fromID.hasPrefix("zh") || fromID == "auto" ? "it-IT" : fromID)
      let dst = src == "zh-CN" ? "it-IT" : "zh-CN"
      if let out = try? await appleTranslator.translate(text, from: src, to: dst),
         !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if liveCache.count > 400 { liveCache.removeAll() }
        liveCache[text] = out
      }
    }
  }
  private func refreshCamera() {
    permitted = false; scannerLanguages = []
    guard DataScannerViewController.isSupported else { failure = "此设备不支持实时相机识别，请使用原拍照翻译。"; return }
    let status = AVCaptureDevice.authorizationStatus(for: .video)
    guard status == .authorized else {
      failure = status == .notDetermined ? "" : "请允许相机权限并确认相机可用。"; return
    }
    guard DataScannerViewController.isAvailable else { failure = "相机暂不可用，请稍后重新检查。"; return }
    let supported = CameraRecognitionLanguagePolicy.supported([fromID, toID],
      available: DataScannerViewController.supportedTextRecognitionLanguages)
    guard !supported.isEmpty else {
      failure = "实时相机不支持所选语言组合，请返回使用拍照或相册翻译。"; return
    }
    scannerLanguages = supported
    failure = ""; permitted = true
  }
  private func refreshAuthentication() {
    authenticated = localFirst || engineProvider.isAppleFoundationModels
      || (store.configurationWritable && TranslationAPI.canAuthenticate(engineProvider, key: KeyStore.availableKey(engineProvider)))
  }
  private func cancel() {
    operation = UUID()
    if translationTask != nil { cancelling = true; message = TranslationRunLease.cancellationNotice }
    translationTask?.cancel()
  }
  private func invalidateTranslation() {
    cancel(); translated = ""; resultContext = nil
  }
  private func translate() {
    guard translationTask == nil, phase == .active, !recognized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    guard fromID != toID else { message = "原文与译文语言相同，请更换译文语言。"; return }
    refreshAuthentication()
    if let issue = configurationIssue { message = issue; return }
    let captured = context, input = recognized, src = from, dst = to, provider = captured.provider
    guard let settings = captured.cloudSettings else { return }
    let key: String
    if localFirst || provider.appleAIUnavailable {
      key = ""
    } else {
      do { key = provider.isKeyless ? "" : try KeyStore.requireAvailableKey(provider) }
      catch { message = error.localizedDescription; return }
      guard provider.isKeyless || TranslationAPI.canAuthenticate(provider, key: key) else { message = "请先配置翻译引擎和密钥。"; return }
    }
    let id = UUID()
    guard TranslationRunLease.shared.begin(.camera, id: id) else { message = "上次相机翻译仍在退出，请稍后重试。"; return }
    operation = id; cancelling = false; translated = ""; resultContext = nil; message = ""
    translationTask = Task {
      defer { TranslationRunLease.shared.finish(.camera, id: id); translationTask = nil; cancelling = false }
      do {
        let output: String
        if localFirst || provider.appleAIUnavailable {
          output = try await appleTranslator.translate(input, from: src.id, to: dst.id)
        } else {
          output = try await AuthorizedCloudTranslation(provider: provider, key: key, settings: settings).translate(
            input, from: src.english, to: dst.english, isCurrent: {
              operation == id && phase == .active && store.configurationWritable && captured == context
            }, currentKey: { provider.isKeyless ? "" : KeyStore.availableKey(provider) })
        }
        guard operation == id, !Task.isCancelled, phase == .active, store.configurationWritable,
          captured == context, localFirst || provider.appleAIUnavailable || provider.isKeyless || KeyStore.matches(key, provider: provider) else { return }
        translated = output; resultContext = captured
        store.record(.init(original: input, translated: output, from: src.name, to: dst.name, model: provider.model, kind: .photo))
      } catch { if operation == id, !Task.isCancelled { message = error.localizedDescription } }
    }
  }
}
@MainActor private struct ScannerRepresentable: UIViewControllerRepresentable {
  let languages: [String]
  let selected: (String) -> Void
  let itemsChanged: ([LiveCameraScanner.LiveBlock]) -> Void
  let failed: (String) -> Void
  @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
    var parent: ScannerRepresentable
    var delivered = false
    var items: [UUID: LiveCameraScanner.LiveBlock] = [:]
    var lastPublish = Date.distantPast
    init(_ parent: ScannerRepresentable) { self.parent = parent }
    func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
      guard !delivered, case .text(let value) = item else { return }
      let text = value.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty, text.utf8.count <= 64_000 else { return }
      delivered = true; dataScanner.stopScanning(); parent.selected(text)
    }
    func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) { sync(allItems) }
    func dataScanner(_ dataScanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) { sync(allItems) }
    func dataScanner(_ dataScanner: DataScannerViewController, didRemove removedItems: [RecognizedItem], allItems: [RecognizedItem]) { sync(allItems) }
    private func sync(_ all: [RecognizedItem]) {
      guard !delivered else { return }
      var next: [UUID: LiveCameraScanner.LiveBlock] = [:]
      for item in all {
        guard case .text(let value) = item else { continue }
        let text = value.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2, text.utf8.count <= 2000 else { continue }
        let corners = [item.bounds.topLeft, item.bounds.topRight, item.bounds.bottomLeft, item.bounds.bottomRight]
        let rect = CGRect(x: corners.map(\.x).min() ?? 0, y: corners.map(\.y).min() ?? 0,
                          width: (corners.map(\.x).max() ?? 0) - (corners.map(\.x).min() ?? 0),
                          height: (corners.map(\.y).max() ?? 0) - (corners.map(\.y).min() ?? 0))
        next[item.id] = .init(id: item.id, text: text, bounds: rect)
      }
      items = next
      // Throttle overlay updates; bounds move every frame otherwise.
      guard Date().timeIntervalSince(lastPublish) >= 0.25 else { return }
      lastPublish = Date()
      parent.itemsChanged(Array(items.values).sorted { $0.bounds.minY < $1.bounds.minY })
    }
    func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
      delivered = true; dataScanner.stopScanning(); parent.failed("相机识别已中断，请关闭后重试。")
    }
  }
  func makeCoordinator() -> Coordinator { Coordinator(self) }
  func makeUIViewController(context: Context) -> DataScannerViewController {
    // The parent admits only a nonempty supported language selection.
    let controller = DataScannerViewController(recognizedDataTypes: [.text(languages: languages)], qualityLevel: .balanced,
      recognizesMultipleItems: true, isHighFrameRateTrackingEnabled: false, isPinchToZoomEnabled: true,
      isGuidanceEnabled: true, isHighlightingEnabled: true)
    controller.delegate = context.coordinator
    return controller
  }
  func updateUIViewController(_ controller: DataScannerViewController, context: Context) {
    context.coordinator.parent = self
    guard !controller.isScanning, !context.coordinator.delivered else { return }
    // Avoid synchronous state mutation during SwiftUI update.
    let coordinator = context.coordinator
    DispatchQueue.main.async { [weak controller, weak coordinator] in
      guard let controller, let coordinator, !coordinator.delivered, !controller.isScanning else { return }
      do { try controller.startScanning() }
      catch { coordinator.delivered = true; coordinator.parent.failed("无法启动实时相机识别，请使用普通拍照。") }
    }
  }
  static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
    coordinator.delivered = true; controller.stopScanning(); controller.delegate = nil
  }
}
