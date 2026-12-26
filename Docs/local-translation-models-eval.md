# 本地翻译模型评估（Qwen2.5 0.5B/1.5B、Gemma 3 1B）

日期：2026-12-27。结论：**不在 0.9.12 批次集成，只交评估。** 0.9.12 已含
WhisperKit（尚未云端编译验证）；再叠第二个重型推理依赖，任一编译失败都会
拖垮整批 bug 修复包。建议 0.9.12 云端编译+真机验证通过后，单独一个版本做。

## 路线对比

| | MLX Swift（mlx-swift-lm） | llama.cpp（官方 XCFramework） |
|---|---|---|
| 许可证 | mlx-swift / mlx-swift-lm 均 MIT；swift-transformers、swift-huggingface 为 Apache-2.0 | MIT |
| 模型格式 | MLX 4bit safetensors，尺寸与用户所列一致（Qwen2.5-0.5B ≈288MB、1.5B ≈839–885MB、gemma-3-1b-it-4bit ≈767MB，mlx-community 仓库） | GGUF Q4_K_M 更大（Qwen2.5-1.5B ≈1.0–1.1GB） |
| 接口 | Swift 高层 API（ModelContainer/ChatSession），但 3.x 刚做破坏性变更（hub→from、HubApi→HubClient），须锁死精确版本；需同时引入 mlx-swift-lm + swift-huggingface + swift-transformers 三个包及宏 | C API，需自写约 300–500 行 Swift 胶水（tokenize/sampler/两种 chat template）；源码包带 unsafeFlags 不能作依赖，只能用官方预编译 XCFramework binaryTarget（本地 wrapper 包） |
| 模拟器 | 可编译（Metal 推理仅真机） | **官方 XCFramework 无 iOS Simulator 切片**；本仓库 `Scripts/build-ios.sh` 要求模拟器构建成功才出 IPA，直接集成必然构建失败，除非自建 XCFramework 或削弱构建门禁（不建议） |
| 包体积 | MLX 运行时+Metal shader 预计 IPA 增加数十 MB（未实测），Codemagic 构建时间显著增加 | XCFramework 静态库预计 +5–15MB（未实测），但每次 CI 下载大 zip |
| 全能签 | 静态链接主 App，无新扩展/entitlement，重签风险低；但 increased-memory-limit entitlement 重签后大概率不保留 | 同左 |

## 模型许可证（重要）

- Qwen2.5-0.5B/1.5B-Instruct：**Apache-2.0**，可自由集成与再分发，保留声明即可。
- Gemma 3 1B：**Gemma Terms of Use**，非 OSI 开源许可，带禁止用途政策与
  条款传递义务，分发须附条款与 Google 要求的 notice。按本项目借鉴规则
  （宽松许可优先），建议首版只上 Qwen 两档，Gemma 待用户明确接受条款再加。

## 内存 / 速度 / 质量（未真机实测，均为量级估计）

- 内存：1.5B 4bit 权重 ≈0.85GB，运行时+KV cache 后峰值约 1.1–1.9GB。
  无 increased-memory entitlement 时有 jetsam 被杀风险，须真机长视频压测；
  与 WhisperKit 同时驻留时风险叠加，须串行加载/卸载。
- 速度：旗舰机 1.5B 4bit 约数十 tok/s 量级；单句字幕约 1–3 秒，
  整片数百条字幕串行翻译明显慢于 Apple 离线翻译，须做批量提示与进度/取消。
- 质量：0.5B/1.5B 中意互译大概率弱于现有 Apple 离线与云端引擎，
  且有格式漂移/幻觉风险，须约束提示词+输出清洗+失败回退 Apple 离线。
  本 App 已有 Apple 离线翻译与苹果 AI（Foundation Models）两个端侧引擎，
  本地大模型的增量价值主要是离线上下文润色，不是替代。

## 建议实施顺序（下一版本，单独批次）

1. 先让 0.9.12（含 WhisperKit）云端编译绿、真机装机验证。
2. MLX 路线，锁精确版本；只加 Qwen2.5-0.5B 与 1.5B 两档（Apache-2.0），
   Gemma 3 1B 待条款确认。
3. 模型管理复用 WhisperKit 下载管理器模式：应用内下载/进度/取消/删除，
   存 Application Support，不进 IPA；Hugging Face 多文件下载须校验完整性。
4. 引擎接入走现有 Provider 模式（仿 appleFoundationModels 的 keyless
   on-device 路由），音视频与翻译页可选；与 Whisper 串行驻留防 jetsam。
5. 验收：Codemagic 编译、IPA 体积实测、全能签重签后下载与推理、
   10 分钟意语视频字幕翻译速度/发热/内存、与 Apple 离线质量对比。

## 本次未做

未改任何代码、未加依赖、未改版本号（仍 0.9.12/111）。
