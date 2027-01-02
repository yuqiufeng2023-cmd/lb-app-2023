import ReplayKit
import Vision
import CoreImage
import CoreGraphics
import ImageIO
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation

// ReplayKit documents serial callbacks. Enforce state ownership defensively;
// synchronous throttled OCR never queues or retains a sample past its callback.
final class SampleHandler: RPBroadcastSampleHandler {
  private let callbacks = RegionBroadcastCallbackGate()
  private var pendingFailure: String?
  private var mailboxContention = RegionMailboxContentionBudget()
  private var pendingPausedPublication = RegionPausedPublicationRetry()
  private var started = false
  private var channel: RegionCaptureChannel?
  private var session: RegionCaptureConfig?
  private var contentGate = RegionContentGate()
  private var frameGate = RegionCaptureFrameGate()
  // P2-E: bounded queue of frame metadata between video callbacks and OCR.
  // Frames arriving during the throttle window wait here (capacity 2);
  // overflow drops the oldest so subtitles never lag behind the picture.
  private var frameQueue = RegionFrameGate<RegionFrameMeta>(capacity: 2)
  private var frameSequence: UInt64 = 0
  private var languagePlan: RegionOCRLanguagePlan?
  private var imageContext: CIContext?
  private var stability = RegionFrameStability()
  private var fixtureGate = RegionFixtureGate()
  private var pauseState = RegionBroadcastPauseState()
  private var ended = false
  private var authorization: RegionBroadcastAuthorizationLease?
  // Diagnostic heartbeat targets: every usable candidate container, so the
  // host can read our stage even if it resolved a different group than us.
  private var heartbeatCandidates: [(group: String, url: URL)] = []
  private var selectedGroup: String?
  private var sawFirstFrame = false
  private var lastPublishHeartbeat: TimeInterval = 0
  private func heartbeat(_ stage: String, detail: String = "", everywhere: Bool = true) {
    let value = RegionBroadcastHeartbeat(time: Date().timeIntervalSince1970, stage: stage,
      bundleID: Bundle.main.bundleIdentifier, selectedGroup: selectedGroup,
      configID: session?.id, detail: detail)
    if everywhere {
      RegionCaptureChannel.writeHeartbeat(value, to: heartbeatCandidates)
    } else {
      channel?.writeHeartbeat(value)
    }
  }
  override func broadcastStarted(withSetupInfo setupInfo: [String : NSObject]?) {
    let failure = callbacks.lifecycle { () -> String? in
      startSession(); return takeFailure()
    }
    notifyFailure(failure)
  }
  private func startSession() {
    guard !started, !ended else { return }
    started = true
    // First action: heartbeat into every usable candidate container, then
    // prefer the container holding the host-armed config over first
    // writable, so a group-resolution divergence cannot strand us.
    let configured = Bundle.main.object(forInfoDictionaryKey: "RegionCaptureGroup") as? String
    let resolved = RegionCaptureChannel.resolvedForBroadcast(configured: configured,
      now: Date().timeIntervalSince1970, lookup: {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
      })
    heartbeatCandidates = resolved.candidates
    selectedGroup = resolved.selected?.group
    heartbeat("扩展已启动")
    guard let folder = resolved.selected?.url else {
      finish("共享容器不可用，请检查 App Group 签名"); return
    }
    let channel = RegionCaptureChannel(directory: folder)
    guard let config = channel.config() else {
      heartbeat("无已准备配置"); finish("请先在区域翻译中准备识别框，再开始系统广播"); return
    }
    guard config.canStart(at: Date().timeIntervalSince1970) else {
      heartbeat("配置已过期"); finish("准备已超过两分钟，请停止系统广播并重新准备"); return
    }
    switch channel.claimResult(config, now: Date().timeIntervalSince1970, lockWait: 0.5) {
    case .claimed: break
    case .alreadyClaimed: heartbeat("会话已被领取"); finish("采集会话已被领取，请停止系统广播并重新准备"); return
    case .invalid: heartbeat("会话已失效"); finish("采集会话已失效，请停止系统广播并重新准备"); return
    case .timedOut: heartbeat("通道被占用"); finish("共享字幕通道暂时被占用，请停止系统广播后重试"); return
    case .failed: heartbeat("领取失败"); finish("共享字幕通道领取失败，请检查共享容器并重新准备"); return
    }
    self.channel = channel; session = config
    guard let authorization = RegionBroadcastAuthorizationLease(config: config,
      wall: Date().timeIntervalSince1970, uptime: ProcessInfo.processInfo.systemUptime) else {
      heartbeat("授权已到期"); finish("采集授权已到期，请重新准备系统广播"); return
    }
    self.authorization = authorization
    resetObservations(); frameGate.reset(); frameQueue.reset(); frameSequence = 0; mailboxContention.reset(); pendingPausedPublication.clear()
    pauseState = RegionBroadcastPauseState(); ended = false
    // Probe at most once per level, outside the per-frame path. Diagnostic
    // frame-only and automatic sessions make no Vision capability queries.
    languagePlan = RegionOCRLanguagePlan.resolve(for: config) { level in
      let probe = VNRecognizeTextRequest()
      probe.recognitionLevel = level == .fast ? .fast : .accurate
      probe.usesLanguageCorrection = true
      return try? probe.supportedRecognitionLanguages()
    }
    if config.performsOCR && languagePlan == nil {
      heartbeat("识别语言不支持")
      finish("本机文字识别不支持所选原文语言，请重新准备并选择其他语言或自动识别")
      return
    }
    sawFirstFrame = false; lastPublishHeartbeat = 0
    publish(.running, lockWait: 0.5)
    syncBroadcastStatus(.running, lockWait: 0.5)
    if !ended { heartbeat("广播运行中，等待首帧") }
  }
  // P2-E: mirror ReplayKit lifecycle into the App Group broadcast-status
  // mailbox so the host can sync its UI on its next poll. Best effort only:
  // the snapshot mailbox remains the frame-evidence authority, and a failed
  // status write must never terminate an otherwise healthy broadcast.
  private func syncBroadcastStatus(_ state: RegionBroadcastState, lockWait: TimeInterval = 0.1) {
    guard let channel, let session else { return }
    _ = try? channel.publishBroadcastStatus(
      .init(sessionID: session.id, state: state, time: Date().timeIntervalSince1970, segmentID: pauseState.segmentID),
      for: session, lockWait: lockWait)
  }
  private func resetObservations() {
    stability.reset()
    fixtureGate.reset()
    contentGate.reset()
  }
  private func endSession() {
    ended = true
    mailboxContention.reset(); pendingPausedPublication.clear()
    resetObservations()
    frameGate.reset(); frameQueue.clear()
    session = nil; channel = nil; languagePlan = nil; authorization = nil
    imageContext?.clearCaches(); imageContext = nil
  }
  override func broadcastPaused() {
    let failure = callbacks.lifecycle { () -> String? in
      if validateSession(), pauseState.transition(to: true) {
        resetObservations(); frameQueue.clear(); publish(.paused, lockWait: 0.5)
        syncBroadcastStatus(.paused, lockWait: 0.5)
        // ReplayKit may deliver no more frames after pause. Make one more
        // bounded attempt before returning; never depend solely on callbacks.
        if !ended && pendingPausedPublication.pending { publish(.paused, lockWait: 0.5) }
        if !ended { syncBroadcastStatus(.paused, lockWait: 0.5) }
      }
      return takeFailure()
    }
    notifyFailure(failure)
  }
  override func broadcastResumed() {
    let failure = callbacks.lifecycle { () -> String? in
      if validateSession(), pauseState.transition(to: false) {
        resetObservations(); frameGate.reset(); frameQueue.clear(); pendingPausedPublication.clear(); publish(.running, lockWait: 0.5)
        syncBroadcastStatus(.running, lockWait: 0.5)
      }
      return takeFailure()
    }
    notifyFailure(failure)
  }
  override func broadcastFinished() {
    callbacks.lifecycle { _ = terminateSession() }
    // Normal system termination must not call finishBroadcastWithError again.
  }
  override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
    guard sampleBufferType == .video else { return }
    let failure = callbacks.frame { () -> String? in
      processVideo(sampleBuffer); return takeFailure()
    }
    if let failure { notifyFailure(failure) }
  }
  private func processVideo(_ sampleBuffer: CMSampleBuffer) {
    guard callbacks.frameIsCurrent, started, !ended else { return }
    let now = ProcessInfo.processInfo.systemUptime
    // Only actual unpaused video callbacks renew the producer lease.
    // Throttled frames count; OCR completion and polling never renew it.
    guard authorization?.validate(wall: Date().timeIntervalSince1970, uptime: now,
      video: !pauseState.paused) == true else {
      finish("采集长时间无视频回调或时钟异常，请重新准备系统广播"); return
    }
    if !sawFirstFrame {
      sawFirstFrame = true
      heartbeat("已收到首帧")
    }
    if pauseState.paused && pendingPausedPublication.pending {
      guard validateSession() else { return }
      // At most two retry attempts per second; frame lock wait stays short.
      if pendingPausedPublication.isDue(at: now) { publish(.paused); syncBroadcastStatus(.paused) }
      return
    }
    let pts = pauseState.paused ? Double.nan : CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    // P2-E: every unpaused video callback offers its frame metadata to the
    // bounded gate before throttling. Throttled frames stay queued (oldest
    // dropped past capacity 2); only the newest queued frame may proceed
    // to OCR, so a busy throttle window can never build subtitle lag.
    var offeredFrame: RegionFrameMeta?
    if !pauseState.paused {
      frameSequence &+= 1
      let meta = RegionFrameMeta(sequence: frameSequence, timestamp: Date().timeIntervalSince1970, pts: pts)
      _ = frameQueue.offer(meta)
      offeredFrame = meta
    }
    let admission = frameGate.admit(at: now, pts: pts, paused: pauseState.paused,
      minimumInterval: languagePlan?.minimumInterval ?? RegionCaptureWorkGate.interval,
      confirmationPending: stability.awaitingConfirmation)
    guard admission != .skip, validateSession(), !pauseState.paused, let session else { return }
    guard admission != .validateOnly else { _ = frameQueue.nextNewest(); return }
    let frameTime = Date().timeIntervalSince1970
    guard admission == .process else { _ = frameQueue.nextNewest(); publish(.unavailable); return }
    guard frameQueue.nextNewest()?.sequence == offeredFrame?.sequence else { return }
    // Frame-only probe never accesses image pixels or Vision.
    // The separate opt-in OCR probe uses the normal bounded OCR path.
    if !session.performsOCR {
      publish(.running, frameTime: frameTime, diagnosticFrame: true); return
    }
    guard let languagePlan else { publish(.unavailable); return }
    defer { frameGate.finish(at: ProcessInfo.processInfo.systemUptime) }
    autoreleasepool {
      guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer),
        RegionBroadcastRasterBudget.allows(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
          dataSize: CVPixelBufferGetDataSize(buffer)),
        let raw = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
        let code = RegionBroadcastRasterBudget.orientationCode(raw.doubleValue),
        let orientation = CGImagePropertyOrientation(rawValue: code) else { publish(.unavailable); return }
      let image = CIImage(cvPixelBuffer: buffer).oriented(orientation)
      let extent = image.extent
      // Crop BEFORE Vision; reject nonfinite/invalid image geometry first.
      guard let rect = RegionCaptureGeometry.crop(config: session, extent: extent) else { publish(.wrongOrientation); return }
      // Both the pre-Vision comparison and the post-Vision seed are lazy.
      // Share even a failed lock attempt, and never retain the pixel buffer.
      var attempted = false
      var cachedSignature: RegionContentGate.Signature?
      func readSignature() -> RegionContentGate.Signature? {
        if !attempted {
          attempted = true
          cachedSignature = Self.signature(buffer, orientation: orientation, extent: extent, crop: rect)
        }
        return cachedSignature
      }
      let sample = RegionContentGate.Sample(run: RegionCaptureRun(sessionID: session.id, segmentID: pauseState.segmentID),
        time: frameTime, uptime: now, pts: pts)
      if let digest = contentGate.consume(sample, signature: readSignature()) {
        guard validateSession(), let channel else { return }
        let tick = ProcessInfo.processInfo.systemUptime
        guard tick >= now, tick - now <= 0.75 else { publish(.unavailable); return }
        // A foreground/PiP renderer may have displayed this text since the
        // real observation. Do not let a skip bypass the echo check.
        if channel.feedbackMatches(digest: digest, for: session, uptime: tick) {
          publish(.overlayDetected)
        } else {
          _ = validateSession()
        }
        // Never refresh the mailbox, frame evidence or translation on a skip.
        return
      }
      func recordStableFrame(_ match: TimeInterval, _ feedback: String?) {
        guard RegionContentGate.enabled(session, plan: languagePlan), let feedback else { return }
        contentGate.record(sample, signature: readSignature(), matchingTime: match, feedbackDigest: feedback)
      }
      let crop = image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
      let scale = min(1, 1280 / max(rect.width, rect.height))
      let reduced = scale == 1 ? crop : crop.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
      // Vision's default minimumTextHeight is 1/32 of the image height.
      // Chat text in a tall region (100% x 62%) is ~3% of the crop
      // height, so the default silently discarded every line and the
      // PiP read "识别无文字" for thousands of frames. Admit small text.
      func makeRequest(accurateRetry: Bool) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.usesLanguageCorrection = true
        request.minimumTextHeight = 0.01
        switch languagePlan {
        case .automatic:
          request.recognitionLevel = accurateRetry ? .accurate : .fast
          request.automaticallyDetectsLanguage = true
        case .fast(let code):
          request.recognitionLevel = accurateRetry ? .accurate : .fast
          request.recognitionLanguages = [code]
        case .accurate(let code):
          request.recognitionLevel = .accurate
          request.recognitionLanguages = [code]
        case .bilingual(let level, let source, let target):
          request.recognitionLevel = (accurateRetry || level == .accurate) ? .accurate : .fast
          request.automaticallyDetectsLanguage = false
          request.recognitionLanguages = [source, target]
        }
        return request
      }
      let planIsAccurate: Bool
      switch languagePlan {
      case .accurate, .bilingual(.accurate, source: _, target: _): planIsAccurate = true
      default: planIsAccurate = false
      }
      var request = makeRequest(accurateRetry: false)
      do {
        if imageContext == nil { imageContext = CIContext(options: [.cacheIntermediates: false]) }
        guard let imageContext else { publish(.unavailable); return }
        let handler = VNImageRequestHandler(ciImage: reduced, orientation: .up, options: [.ciContext: imageContext])
        try handler.perform([request])
        // Fast recognition misses small chat text even below the height
        // gate. One accurate retry on the same frame, only when fast
        // saw nothing, before declaring the frame textless.
        if (request.results ?? []).isEmpty, !planIsAccurate,
           ProcessInfo.processInfo.systemUptime - now <= 2 {
          let retry = makeRequest(accurateRetry: true)
          try handler.perform([retry])
          request = retry
        }
        guard validateSession() else { return }
        // Drop stale results before candidate extraction and feedback hashing.
        guard ProcessInfo.processInfo.systemUptime - now <= 4 else { publish(.unavailable); return }
        if session.isAppleDynamicDiagnostic {
          guard ProcessInfo.processInfo.systemUptime - now <= 4 else { publish(.unavailable); return }
          let observationCount = request.results?.count ?? 0
          let raw = Self.dynamicText(request)
          var feedbackDigest: String?
          let classification = RegionDynamicOCRClassification.classify(raw) { value in
            guard let channel, let digest = RegionFeedbackLease.nativeDigest(sessionID: session.id, text: value) else { return false }
            feedbackDigest = digest
            return channel.feedbackMatches(digest: digest, for: session, uptime: ProcessInfo.processInfo.systemUptime)
          }
          let text: String
          switch classification {
          case .overlay: publish(.overlayDetected); return
          case .unavailable:
            stability.reset(); publish(.running, frameTime: frameTime, diagnosticFrame: true, diagnosticOCRCompleted: true, ocrObservationCount: observationCount); return
          case .source(let value): text = value
          }
          let match = stability.observe(text: text, time: frameTime, pts: pts)
          // Do not publish first observations or reset stability on an empty
          // diagnostic heartbeat; only the second distinct stable frame leaves.
          if let match {
            recordStableFrame(match, feedbackDigest)
            guard ProcessInfo.processInfo.systemUptime - now <= 4 else { publish(.unavailable); return }
            publish(.running, text: text, frameTime: frameTime, previousMatchingTime: match, diagnosticFrame: true, diagnosticOCRCompleted: true, ocrObservationCount: observationCount)
          } else {
            publish(.running, frameTime: frameTime, diagnosticFrame: true, diagnosticOCRCompleted: true, preserveStability: true, ocrObservationCount: observationCount)
          }
          return
        }
        if session.isFixtureDiagnostic {
          guard ProcessInfo.processInfo.systemUptime - now <= 4 else { publish(.unavailable); return }
          let text = Self.diagnosticText(request)
          // Only an enum identifier can cross this diagnostic boundary.
          let cue = fixtureGate.observe(text, time: frameTime, pts: pts)
          publish(.running, frameTime: frameTime, diagnosticFrame: true, diagnosticOCRCompleted: true, fixtureCue: cue)
          return
        }
        if session.isOCRDiagnostic {
          // Do not extract, retain or publish recognized text in this mode.
          guard ProcessInfo.processInfo.systemUptime - now <= 4 else { publish(.unavailable); return }
          publish(.running, frameTime: frameTime, diagnosticFrame: true, diagnosticOCRCompleted: true)
          return
        }
        let observations = (request.results ?? []).sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }
        guard let raw = RegionOCRTextCollector.collect(count: observations.count, requireComplete: false,
          candidate: { observations[$0].topCandidates(1).first?.string }) else { publish(.unavailable); return }
        if RegionOverlayGuard.containsMarker(raw) { publish(.overlayDetected); return }
        let text = RegionOCRTypography.canonical(raw)
        // Reject an over-budget normalized identity before publishing text.
        if !raw.isEmpty && RegionFrameStability.normalized(text).isEmpty {
          stability.reset(); publish(.running, frameTime: frameTime); return
        }
        let feedbackDigest = RegionFeedbackLease.nativeDigest(sessionID: session.id, text: text)
        if let channel, let digest = feedbackDigest,
           channel.feedbackMatches(digest: digest, for: session, uptime: ProcessInfo.processInfo.systemUptime) {
          publish(.overlayDetected); return
        }
        // Timestamp acquisition, not completion: slow OCR may not make an
        // old frame appear fresh. Drop excessive processing delays.
        guard ProcessInfo.processInfo.systemUptime - now <= 4 else { publish(.unavailable); return }
        let match = stability.observe(text: text, time: frameTime, pts: pts)
        if let match {
          recordStableFrame(match, feedbackDigest)
          guard ProcessInfo.processInfo.systemUptime - now <= 4 else { publish(.unavailable); return }
        }
        publish(.running, text: text, frameTime: frameTime, previousMatchingTime: match)
      } catch { publish(.unavailable) }
    }
  }
  // Fixture mode rejects incomplete or over-limit results. Avoid
  // extracting up to 40 candidates when rejection is already certain.
  private static func diagnosticText(_ request: VNRecognizeTextRequest) -> String {
    guard let rawObservations = request.results else { return "" }
    let observations = rawObservations.sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }
    return RegionOCRTextCollector.collect(count: observations.count, requireComplete: true,
      candidate: { observations[$0].topCandidates(1).first?.string }) ?? ""
  }
  // Dynamic subtitles: a dense chat screen exceeds 40 observations, and
  // rejecting the whole frame read as "识别无文字" forever. Keep the
  // newest (bottom-most) lines within budget instead.
  private static func dynamicText(_ request: VNRecognizeTextRequest) -> String {
    guard let rawObservations = request.results else { return "" }
    let observations = rawObservations.sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }
    return RegionOCRTextCollector.collectLatest(count: observations.count,
      candidate: { observations[$0].topCandidates(1).first?.string })
  }
  // Only called synchronously inside the ReplayKit autorelease pool. Hash
  // active rows in place and unlock before Vision or mailbox I/O. Unsupported
  // layout, oversize region or lock failure always falls back to real OCR.
  private static func signature(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                                extent: CGRect, crop: CGRect) -> RegionContentGate.Signature? {
    guard let window = RegionPixelWindow(width: CVPixelBufferGetWidth(buffer),
      height: CVPixelBufferGetHeight(buffer), orientation: orientation.rawValue,
      extent: extent, crop: crop) else { return nil }
    let format = CVPixelBufferGetPixelFormatType(buffer)
    switch format {
    case kCVPixelFormatType_32BGRA:
      guard !CVPixelBufferIsPlanar(buffer), window.bgra.byteCount <= RegionPixelWindow.byteLimit else { return nil }
    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
      guard CVPixelBufferIsPlanar(buffer), CVPixelBufferGetPlaneCount(buffer) == 2,
        window.luma.byteCount + window.chroma.byteCount <= RegionPixelWindow.byteLimit else { return nil }
    default: return nil
    }
    guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
    var hasher = SHA256()
    func update(_ bytes: UnsafeRawBufferPointer) { hasher.update(bufferPointer: bytes) }
    func visit(_ plane: RegionPixelWindow.Plane, _ index: Int) -> Bool {
      plane.visit(base: CVPixelBufferGetBaseAddressOfPlane(buffer, index),
        stride: CVPixelBufferGetBytesPerRowOfPlane(buffer, index),
        width: CVPixelBufferGetWidthOfPlane(buffer, index),
        height: CVPixelBufferGetHeightOfPlane(buffer, index), update: update)
    }
    let complete: Bool
    if format == kCVPixelFormatType_32BGRA {
      complete = window.bgra.visit(base: CVPixelBufferGetBaseAddress(buffer),
        stride: CVPixelBufferGetBytesPerRow(buffer), width: window.width, height: window.height, update: update)
    } else {
      complete = visit(window.luma, 0) && visit(window.chroma, 1)
    }
    let unlocked = CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
    guard unlocked == kCVReturnSuccess, complete else { return nil }
    return .init(window: window, format: format, digest: Data(hasher.finalize()))
  }
  private func validateSession() -> Bool {
    guard callbacks.frameIsCurrent, !ended, let channel, let session else { return false }
    guard channel.config() == session else { finish("区域识别已停止或配置发生变化"); return false }
    guard authorization?.validate(wall: Date().timeIntervalSince1970,
      uptime: ProcessInfo.processInfo.systemUptime) == true else {
      finish("采集授权已到期或时钟异常，请重新准备系统广播"); return false
    }
    return true
  }
  private func publish(_ state: RegionCaptureSnapshot.State, text: String = "", frameTime: TimeInterval? = nil, previousMatchingTime: TimeInterval? = nil, diagnosticFrame: Bool? = nil, diagnosticOCRCompleted: Bool? = nil, fixtureCue: RegionFixtureCue? = nil, preserveStability: Bool = false, ocrObservationCount: Int? = nil, lockWait: TimeInterval = 0.1) {
    guard validateSession(), let channel, let session else { return }
    if state != .running || (text.isEmpty && !preserveStability) { stability.reset(); contentGate.reset() }
    if state != .running || diagnosticOCRCompleted != true { fixtureGate.reset() }
    do {
      guard try channel.publishResult(.init(id: session.id, time: frameTime ?? Date().timeIntervalSince1970, state: state, text: text, previousMatchingTime: previousMatchingTime, diagnosticFrame: diagnosticFrame, segmentID: pauseState.segmentID, cueID: text.isEmpty ? nil : stability.cueID, diagnosticOCRCompleted: diagnosticOCRCompleted, fixtureCue: fixtureCue, frameSequence: frameSequence, ocrObservationCount: ocrObservationCount), lockWait: lockWait) else {
        resetObservations()
        finish("共享字幕通道未接受本次快照，采集已停止，请重新准备")
        return
      }
      mailboxContention.reset(); pendingPausedPublication.clear()
      // Throttled proof that frames are reaching the mailbox, so the host
      // can tell publish-side from read-side failure. Selected container
      // only; the start/failure heartbeats already cover every candidate.
      let tick = ProcessInfo.processInfo.systemUptime
      if state == .running, tick - lastPublishHeartbeat >= 2 {
        lastPublishHeartbeat = tick
        heartbeat("帧已发布\(frameSequence)", everywhere: false)
      }
    } catch RegionMailboxLockError.timedOut {
      // Do not advance cached OCR observations for an unpublished frame.
      // Drop it and retry with fresh evidence; a long stall still terminates.
      resetObservations()
      if state == .paused { pendingPausedPublication.deferRetry(at: ProcessInfo.processInfo.systemUptime) }
      else { pendingPausedPublication.clear() }
      if mailboxContention.shouldStop(at: ProcessInfo.processInfo.systemUptime) {
        finish("共享字幕通道长时间被占用，请重新准备系统广播")
      }
    } catch { if !ended { finish("共享字幕通道写入失败") } }
  }
  private func finish(_ message: String) {
    guard callbacks.frameIsCurrent, !ended else { return }
    // Record why before teardown: finishBroadcastWithError's alert is easy
    // to miss, and the host diagnostic can then show the exact reason.
    heartbeat("已停止", detail: message)
    let terminalPublished = terminateSession()
    pendingFailure = terminalPublished ? message : message + "；终态未能同步，宿主将按帧新鲜度停止显示"
  }
  // Mark terminal before touching the mailbox. No recursive publish, and
  // no framework call while on the serial executor (it may reenter us).
  private func terminateSession() -> Bool {
    guard !ended else { return true }
    let priorChannel = channel, priorSession = session, segment = pauseState.segmentID
    endSession()
    guard let priorChannel, let priorSession, priorChannel.config() == priorSession else { return true }
    var terminalPublished = false
    do {
      try priorChannel.publishTerminal(for: priorSession, time: Date().timeIntervalSince1970, segmentID: segment, lockWait: 1.0)
      terminalPublished = true
    } catch { terminalPublished = false }
    // P2-E: record the finished broadcast state even if the terminal frame
    // snapshot could not be written, so the host can still sync its UI.
    _ = try? priorChannel.publishBroadcastStatus(
      .init(sessionID: priorSession.id, state: .finished, time: Date().timeIntervalSince1970, segmentID: segment),
      for: priorSession, lockWait: 1.0)
    return terminalPublished
  }
  private func takeFailure() -> String? {
    defer { pendingFailure = nil }; return pendingFailure
  }
  private func notifyFailure(_ message: String?) {
    guard let message else { return }
    finishBroadcastWithError(NSError(domain: "LinguaBridge.RegionCapture", code: 1, userInfo: [NSLocalizedDescriptionKey: message]))
  }
}
