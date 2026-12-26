import AVFoundation
import Photos
import QuartzCore
import SwiftUI
import UIKit

// Burned-in subtitle export: AI-recognized cues (original white on top,
// translation yellow below) are composited into the video itself so the
// result plays with bilingual subtitles anywhere. Style (size, top/bottom
// position, background opacity) follows 音视频设置 MediaCaptionStyle.
@MainActor final class SubtitleBurnInExporter: ObservableObject {
  @Published private(set) var running = false
  @Published private(set) var progress: Double = 0
  @Published private(set) var outputURL: URL?
  @Published private(set) var note = ""
  private var session: AVAssetExportSession?
  private var task: Task<Void, Never>?

  static let maximumCues = 20_000

  func start(sourceURL: URL, cues: [MediaSubtitleCue], style: MediaCaptionStyle) {
    guard !running else { return }
    running = true; progress = 0; note = ""; outputURL = nil
    task = Task { [weak self] in
      do {
        let url = try await Self.export(sourceURL: sourceURL, cues: cues, style: style) { value in
          Task { @MainActor [weak self] in self?.progress = value }
        } register: { session in
          Task { @MainActor [weak self] in self?.session = session }
        }
        guard let self else { return }
        outputURL = url; progress = 1; note = "烧录完成，可分享或存入相册。"
      } catch is CancellationError {
        self?.note = "已取消烧录导出。"
      } catch {
        self?.note = "烧录导出失败：\(error.localizedDescription)。请检查存储空间后重试，或先保存字幕文件。"
      }
      self?.running = false; self?.session = nil; self?.task = nil
    }
  }

  func cancel() {
    session?.cancelExport()
    task?.cancel()
  }

  func saveToPhotos() {
    guard let outputURL else { return }
    Task {
      let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
      guard status == .authorized || status == .limited else {
        note = "没有相册写入权限，请在系统设置中允许后重试，或用分享保存。"; return
      }
      do {
        try await PHPhotoLibrary.shared().performChanges {
          PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outputURL)
        }
        note = "已存入相册。"
      } catch {
        note = "存入相册失败：\(error.localizedDescription)，可用分享保存。"
      }
    }
  }

  private nonisolated static func export(sourceURL: URL, cues: [MediaSubtitleCue],
                                         style: MediaCaptionStyle,
                                         onProgress: @escaping @Sendable (Double) -> Void,
                                         register: @escaping @Sendable (AVAssetExportSession) -> Void) async throws -> URL {
    let scoped = sourceURL.startAccessingSecurityScopedResource()
    defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
    let asset = AVURLAsset(url: sourceURL)
    let duration = try await asset.load(.duration)
    guard duration.isNumeric, duration.seconds > 0 else {
      throw AppError(message: "无法读取视频时长")
    }
    guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
      throw AppError(message: "该文件没有视频轨道，无法烧录字幕")
    }
    let composition = AVMutableComposition()
    let range = CMTimeRange(start: .zero, duration: duration)
    guard let compVideo = composition.addMutableTrack(withMediaType: .video,
                                                      preferredTrackID: kCMPersistentTrackID_Invalid) else {
      throw AppError(message: "无法创建导出合成")
    }
    try compVideo.insertTimeRange(range, of: videoTrack, at: .zero)
    if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first,
       let compAudio = composition.addMutableTrack(withMediaType: .audio,
                                                   preferredTrackID: kCMPersistentTrackID_Invalid) {
      try? compAudio.insertTimeRange(range, of: audioTrack, at: .zero)
    }
    let naturalSize = try await videoTrack.load(.naturalSize)
    let transform = try await videoTrack.load(.preferredTransform)
    let transformed = CGRect(origin: .zero, size: naturalSize).applying(transform)
    let renderSize = CGSize(width: abs(transformed.width), height: abs(transformed.height))
    guard renderSize.width >= 16, renderSize.height >= 16 else {
      throw AppError(message: "视频尺寸无效")
    }
    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = range
    let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideo)
    layerInstruction.setTransform(
      transform.concatenating(CGAffineTransform(translationX: -transformed.origin.x,
                                                y: -transformed.origin.y)), at: .zero)
    instruction.layerInstructions = [layerInstruction]

    let videoComposition = AVMutableVideoComposition()
    videoComposition.renderSize = renderSize
    let fps = try await videoTrack.load(.nominalFrameRate)
    videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(min(max(fps, 24), 60)))
    videoComposition.instructions = [instruction]
    videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(
      postProcessingAsVideoLayer: makeVideoLayer(renderSize: renderSize),
      in: makeParentLayer(renderSize: renderSize, cues: cues, style: style))

    let output = FileManager.default.temporaryDirectory
      .appendingPathComponent("LinguaBridge-双语字幕-" + UUID().uuidString.prefix(8) + ".mp4")
    guard let session = AVAssetExportSession(asset: composition,
                                             presetName: AVAssetExportPresetHighestQuality),
          session.supportedFileTypes.contains(.mp4) else {
      throw AppError(message: "此设备不支持 MP4 导出")
    }
    session.videoComposition = videoComposition
    session.shouldOptimizeForNetworkUse = true
    register(session)
    let poller = Task {
      while !Task.isCancelled {
        onProgress(Double(session.progress))
        try? await Task.sleep(for: .milliseconds(300))
      }
    }
    defer { poller.cancel() }
    try await withTaskCancellationHandler {
      try await session.export(to: output, as: .mp4)
    } onCancel: {
      session.cancelExport()
    }
    if session.status == .cancelled { throw CancellationError() }
    guard session.status == .completed else {
      throw session.error ?? AppError(message: "导出未完成")
    }
    return output
  }

  private nonisolated static func makeVideoLayer(renderSize: CGSize) -> CALayer {
    let layer = CALayer()
    layer.frame = CGRect(origin: .zero, size: renderSize)
    return layer
  }

  // CoreAnimationTool layer space has its origin at the bottom-left.
  private nonisolated static func makeParentLayer(renderSize: CGSize, cues: [MediaSubtitleCue],
                                                  style: MediaCaptionStyle) -> CALayer {
    let parent = CALayer()
    parent.frame = CGRect(origin: .zero, size: renderSize)
    parent.isGeometryFlipped = false
    // Caption font scales with video height; the settings size (14...34,
    // standard 22) acts as a relative multiplier.
    let fontSize = max(12, renderSize.height * 0.042 * CGFloat(style.fontSize / 22))
    let width = renderSize.width * 0.92
    let margin = renderSize.height * 0.045
    let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
    for cue in cues {
      let lines: [(String, UIColor)] = [(cue.original, .white), (cue.translated, .yellow)]
        .filter { !$0.0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      guard !lines.isEmpty, cue.endMS > cue.startMS else { continue }
      var heights: [CGFloat] = []
      for (text, _) in lines {
        let rect = (text as NSString).boundingRect(
          with: CGSize(width: width - 24, height: renderSize.height * 0.4),
          options: [.usesLineFragmentOrigin, .usesFontLeading],
          attributes: [.font: font], context: nil)
        heights.append(ceil(rect.height))
      }
      let padding: CGFloat = 10
      let totalHeight = heights.reduce(0, +) + padding * 2 + CGFloat(lines.count - 1) * 4
      let y = style.position == .top ? renderSize.height - margin - totalHeight : margin
      let container = CALayer()
      container.frame = CGRect(x: (renderSize.width - width) / 2, y: y, width: width, height: totalHeight)
      container.backgroundColor = UIColor.black.withAlphaComponent(CGFloat(style.backgroundOpacity)).cgColor
      container.cornerRadius = 10
      container.opacity = 0
      // CATextLayer origin is top-left inside the container (flipped by
      // the tool), so stack lines from the top of the container.
      var lineY = totalHeight - padding
      for (index, (text, color)) in lines.enumerated() {
        lineY -= heights[index]
        let textLayer = CATextLayer()
        textLayer.frame = CGRect(x: 12, y: lineY, width: width - 24, height: heights[index])
        textLayer.string = text
        textLayer.font = font
        textLayer.fontSize = fontSize
        textLayer.foregroundColor = color.cgColor
        textLayer.alignmentMode = .center
        textLayer.isWrapped = true
        textLayer.contentsScale = 2
        textLayer.shadowColor = UIColor.black.cgColor
        textLayer.shadowOpacity = 0.9
        textLayer.shadowRadius = 2
        textLayer.shadowOffset = .zero
        container.addSublayer(textLayer)
        lineY -= 4
      }
      let start = Double(cue.startMS) / 1000
      let animation = CABasicAnimation(keyPath: "opacity")
      animation.fromValue = 1
      animation.toValue = 1
      animation.beginTime = start <= 0 ? AVCoreAnimationBeginTimeAtZero : start
      animation.duration = Double(cue.endMS - cue.startMS) / 1000
      animation.isRemovedOnCompletion = true
      container.add(animation, forKey: "cue")
      parent.addSublayer(container)
    }
    return parent
  }
}
