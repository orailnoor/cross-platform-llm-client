import Flutter
import UIKit
import CoreML
import StableDiffusion
#if canImport(FoundationModels)
import FoundationModels
#endif

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var pipeline: StableDiffusionPipeline?
  private var systemAiTask: Task<Void, Never>?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // UIScene lifecycle (required by current iOS): the engine and window come
  // from FlutterSceneDelegate, so plugins and channels are set up here
  // instead of from window.rootViewController at launch.
  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let systemAiRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "SystemAI") {
      setUpSystemAiChannel(messenger: systemAiRegistrar.messenger())
    }
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "CoreMLStableDiffusion") else { return }
    setUpCoreMLChannel(messenger: registrar.messenger())
  }

  // ── System AI: Apple Intelligence via Foundation Models ────────────────

  private func setUpSystemAiChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "com.orailnoor.privatelm/system_ai",
      binaryMessenger: messenger)

    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "availability":
        self?.systemAiAvailability(result: result)
      case "generate":
        self?.systemAiGenerate(call: call, channel: channel, result: result)
      case "cancel":
        self?.systemAiTask?.cancel()
        self?.systemAiTask = nil
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func systemAiAvailability(result: @escaping FlutterResult) {
    guard #available(iOS 26.0, *) else {
      result([
        "available": false, "downloadable": false,
        "engineName": "Apple Intelligence", "status": "unavailable",
        "reason": "Requires iPadOS/iOS 26 or later",
      ])
      return
    }
    #if canImport(FoundationModels)
      let model = SystemLanguageModel.default
      switch model.availability {
      case .available:
        result([
          "available": true, "downloadable": false,
          "engineName": "Apple Intelligence", "status": "available",
        ])
      case .unavailable(let reason):
        result([
          "available": false, "downloadable": false,
          "engineName": "Apple Intelligence", "status": "unavailable",
          "reason": String(describing: reason),
        ])
      @unknown default:
        result([
          "available": false, "downloadable": false,
          "engineName": "Apple Intelligence", "status": "unavailable",
          "reason": "Unknown availability",
        ])
      }
    #else
      result([
        "available": false, "downloadable": false,
        "engineName": "Apple Intelligence", "status": "unavailable",
        "reason": "Built without the Foundation Models SDK (Xcode 26 required)",
      ])
    #endif
  }

  private func systemAiGenerate(
    call: FlutterMethodCall,
    channel: FlutterMethodChannel,
    result: @escaping FlutterResult
  ) {
    guard let args = call.arguments as? [String: Any],
      let prompt = args["prompt"] as? String, !prompt.isEmpty
    else {
      result(FlutterError(
        code: "INVALID_ARGUMENT", message: "prompt is required", details: nil))
      return
    }
    guard #available(iOS 26.0, *) else {
      result(FlutterError(
        code: "UNAVAILABLE", message: "Requires iPadOS/iOS 26 or later",
        details: nil))
      return
    }
    #if canImport(FoundationModels)
      let model = SystemLanguageModel.default
      if case .unavailable(let reason) = model.availability {
        result(FlutterError(
          code: "UNAVAILABLE",
          message: "Apple Intelligence unavailable: \(reason)",
          details: nil))
        return
      }

      // Flatten history into the prompt: the on-device session keeps its own
      // transcript, but there is no public API to seed it from Dart turns.
      var lines: [String] = []
      if let systemPrompt = args["systemPrompt"] as? String,
        !systemPrompt.isEmpty
      {
        lines.append("System: \(systemPrompt)")
      }
      for message in args["history"] as? [[String: Any]] ?? [] {
        guard let content = message["content"] as? String, !content.isEmpty
        else { continue }
        let role = (message["role"] as? String) == "assistant" ? "Assistant" : "User"
        lines.append("\(role): \(content)")
      }
      lines.append("User: \(prompt)")
      let finalPrompt = lines.joined(separator: "\n")

      systemAiTask?.cancel()
      systemAiTask = Task { @MainActor in
        do {
          let session = LanguageModelSession()
          var previous = ""
          var full = ""
          let stream = session.streamResponse(to: finalPrompt)
          for try await snapshot in stream {
            if Task.isCancelled { break }
            let content = snapshot.content
            let delta = content.hasPrefix(previous)
              ? String(content.dropFirst(previous.count)) : content
            previous = content
            full = content
            if !delta.isEmpty {
              channel.invokeMethod("onToken", arguments: delta)
            }
          }
          result(full)
        } catch {
          if Task.isCancelled {
            result("")
          } else {
            result(FlutterError(
              code: "GENERATION_FAILED",
              message: error.localizedDescription, details: nil))
          }
        }
        self.systemAiTask = nil
      }
    #else
      result(FlutterError(
        code: "UNAVAILABLE",
        message: "Foundation Models SDK not available", details: nil))
    #endif
  }

  private func setUpCoreMLChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "coreml_stable_diffusion", binaryMessenger: messenger)
    
    channel.setMethodCallHandler { [weak self] (call, result) in
      guard let self = self else { return }
      
      switch call.method {
      case "initModel":
          guard let args = call.arguments as? [String: Any],
                let path = args["path"] as? String else {
              result(FlutterError(code: "INVALID_ARGUMENT", message: "Path is null", details: nil))
              return
          }
          
          DispatchQueue.global(qos: .userInitiated).async {
              do {
                  let resourceURL = URL(fileURLWithPath: path)
                  let config = MLModelConfiguration()
                  config.computeUnits = .cpuAndGPU
                  
                  print("[CoreML] Initializing pipeline with resources at: \(resourceURL.path)")
                  self.pipeline = try StableDiffusionPipeline(
                      resourcesAt: resourceURL,
                      controlNet: [],
                      configuration: config,
                      disableSafety: true,
                      reduceMemory: true
                  )
                  
                  print("[CoreML] Pipeline initialized. Starting loadResources() (This may take several minutes on first run to optimize for the Neural Engine...)")
                  try self.pipeline?.loadResources()
                  print("[CoreML] loadResources() completed successfully.")
                  
                  DispatchQueue.main.async {
                      result("Model loaded successfully")
                  }
              } catch {
                  DispatchQueue.main.async {
                      result(FlutterError(code: "LOAD_ERROR", message: "Failed to load CoreML model: \(error.localizedDescription)", details: nil))
                  }
              }
          }
          
      case "generateImage":
          guard let args = call.arguments as? [String: Any],
                let prompt = args["prompt"] as? String,
                let steps = args["steps"] as? Int,
                let pipeline = self.pipeline else {
              result(FlutterError(code: "INVALID_ARGUMENT", message: "Invalid arguments or model not loaded", details: nil))
              return
          }
          
          DispatchQueue.global(qos: .userInitiated).async {
              do {
                  var config = StableDiffusionPipeline.Configuration(prompt: prompt)
                  config.stepCount = steps
                  config.seed = UInt32.random(in: 0...UInt32.max)
                  config.schedulerType = .dpmSolverMultistepScheduler
                  
                  let images = try pipeline.generateImages(configuration: config) { progress in
                      DispatchQueue.main.async {
                          channel.invokeMethod("onProgress", arguments: [
                              "step": progress.step,
                              "total": progress.stepCount
                          ])
                      }
                      return true
                  }
                  
                  guard let firstImage = images.compactMap({ $0 }).first,
                        let uiImage = UIImage(cgImage: firstImage).pngData() else {
                      DispatchQueue.main.async {
                          result(FlutterError(code: "GENERATION_FAILED", message: "No image generated", details: nil))
                      }
                      return
                  }
                  
                  DispatchQueue.main.async {
                      result(FlutterStandardTypedData(bytes: uiImage))
                  }
              } catch {
                  DispatchQueue.main.async {
                      result(FlutterError(code: "GENERATION_ERROR", message: "Image generation failed: \(error.localizedDescription)", details: nil))
                  }
              }
          }
          
      case "unloadModel":
          self.pipeline?.unloadResources()
          self.pipeline = nil
          result(nil)
          
      default:
          result(FlutterMethodNotImplemented)
      }
    }
  }
}

