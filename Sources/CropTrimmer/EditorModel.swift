import AppKit
import AVFoundation
import Combine
import CropTrimmerCore
import UniformTypeIdentifiers

@MainActor
final class EditorModel: ObservableObject {
    @Published var filenameModel = UserDefaults.standard.string(forKey: "CropTrimmer.filenameModel") ?? "google/gemini-2.5-flash-lite" {
        didSet { UserDefaults.standard.set(filenameModel, forKey: "CropTrimmer.filenameModel") }
    }
    @Published var source: MediaSource?
    @Published var settings = EditSettings() { didSet { settingsChanged(from: oldValue) } }
    @Published private(set) var loops = MovieLoops()
    /// The length new loops get; also a persisted preference, so it is remembered across launches.
    /// The transport's 5s/10s buttons still change it live, exactly as before.
    @Published var defaultLoopLength: Double = {
        let stored = UserDefaults.standard.double(forKey: EditorModel.defaultLoopLengthKey)
        return stored == 5 || stored == 10 ? stored : 5
    }() { didSet { UserDefaults.standard.set(defaultLoopLength, forKey: EditorModel.defaultLoopLengthKey) } }
    private static let defaultLoopLengthKey = "CropTrimmer.defaultLoopLength"
    /// The loop headers currently holding keyboard focus (normally at most one). A set, not a bool
    /// set directly by each header, so moving focus from one header straight to another can never
    /// race: each header only ever inserts/removes its own id, in either order, to the same result.
    @Published private var focusedLoopHeaderIDs: Set<UUID> = []
    /// True while a loop header on the timeline owns keyboard focus, so the global arrow-key
    /// playhead nudges yield to the header's own 0.1s/1s nudge.
    var loopHeaderHasKeyboardFocus: Bool { !focusedLoopHeaderIDs.isEmpty }
    func setLoopHeaderFocused(_ id: UUID, focused: Bool) {
        if focused { focusedLoopHeaderIDs.insert(id) } else { focusedLoopHeaderIDs.remove(id) }
    }
    /// Which operations show up in an exported file's name. Persisted, so it survives a launch.
    @Published var filenameOptions = FilenameOptions.load() { didSet { filenameOptions.save() } }
    enum PreferencesTab: Hashable { case general, ai, filenames, shortcuts }
    @Published var preferencesTab: PreferencesTab = .general
    /// Set by the view that hosts the Settings scene, so the model can open it (e.g. for `?`).
    var openPreferences: (() -> Void)?
    /// True while the Settings window is on screen, so the editor's global key monitor keeps its
    /// hands off keystrokes meant for a preference control.
    @Published var preferencesIsOpen = false
    var selectedLoopNumber: Int { (loops.ranges.firstIndex { $0.id == loops.selectedID } ?? 0) + 1 }
    @Published var position: Double = 0
    @Published var isPlaying = false
    /// What Play plays. It follows what was last picked on the timeline: a loop, all of them, or the
    /// filmstrip. The selected loop survives a trip through `.original`, so I and O still know whose A and B to set.
    @Published private(set) var playbackMode: PlaybackMode = .original {
        didSet {
            guard playbackMode != oldValue else { return }
            applyRate(); updateBoundaryObserver(); refreshColorPreview(for: generation)
        }
    }
    /// Whether playback starts over when it reaches the end of whatever `playbackMode` plays.
    @Published var repeats = true
    /// The edits the viewer shows: the selected loop's, or none at all for the original movie.
    var viewedSettings: EditSettings {
        guard playbackMode == .original, let source else { return settings }
        return EditSettings(source: source)
    }
    /// True for every loop the current mode plays, which is what the timeline and queue highlight.
    func isHighlighted(_ id: UUID) -> Bool {
        switch playbackMode {
        case .original: false
        case .sequence: true
        case .clip: loops.selectedID == id
        }
    }
    /// Speed belongs to the loop, so previewing and exporting agree. The original movie has none,
    /// and the same control sets a monitoring speed that nothing renders.
    @Published private(set) var monitorSpeed: Double = 1
    var speed: Double { speedIsRendered ? settings.speed : monitorSpeed }
    var speedIsRendered: Bool { playbackMode != .original && loops.selected != nil }

    func setSpeed(_ value: Double) {
        guard !isBusy, !showReview, EditSettings.speeds.contains(where: { abs($0 - value) < 0.000001 }) else { return }
        if speedIsRendered, let id = loops.selectedID, var edit = loops.ranges.first(where: { $0.id == id })?.settings {
            edit.speed = value
            keepingPlayback {
                if let reason = updateLoop(id: id, settings: edit) { status = reason }
            }
        } else {
            monitorSpeed = value
        }
        applyRate()
    }

    /// `defaultRate` is what `play()` starts at, so every resume and every A–B repeat keeps the speed.
    private func applyRate() {
        player.defaultRate = Float(speed)
        if wantsPlayback, player.timeControlStatus != .paused { player.rate = Float(speed) }
    }
    @Published var volume: Double = 1 { didSet { player.volume = Float(volume) } }
    @Published var muted = false { didSet { player.isMuted = muted } }
    @Published var cropAdjusting = false
    @Published var isBusy = false
    @Published var status = "Drop a movie to get started"
    @Published var progress: Double = 0
    @Published var plan: ExportPlan?
    @Published var estimates: [Quality: Int64] = [:]
    @Published var results: [ExportResult] = []
    @Published var showReview = false { didSet { if showReview { pause() } } }
    @Published var errorMessage: String?
    @Published private(set) var isSuggestingColor = false
    @Published var colorProviderEndpoint = UserDefaults.standard.string(forKey: "CropTrimmer.colorProviderEndpoint") ?? "" {
        didSet { UserDefaults.standard.set(colorProviderEndpoint, forKey: "CropTrimmer.colorProviderEndpoint") }
    }
    /// Size a fresh crop starts at, centred in the picture. Clamped to the source.
    @Published var defaultCropWidth = UserDefaults.standard.object(forKey: "CropTrimmer.defaultCropWidth") as? Int ?? 320 {
        didSet { UserDefaults.standard.set(defaultCropWidth, forKey: "CropTrimmer.defaultCropWidth") }
    }
    @Published var defaultCropHeight = UserDefaults.standard.object(forKey: "CropTrimmer.defaultCropHeight") as? Int ?? 240 {
        didSet { UserDefaults.standard.set(defaultCropHeight, forKey: "CropTrimmer.defaultCropHeight") }
    }
    @Published var colorProviderModel = UserDefaults.standard.string(forKey: "CropTrimmer.colorProviderModel") ?? "" {
        didSet { UserDefaults.standard.set(colorProviderModel, forKey: "CropTrimmer.colorProviderModel") }
    }
    @Published var queueInputErrors: [UUID: [String: String]] = [:]
    @Published var queuePlans: [UUID: ExportPlan] = [:]
    @Published var queuePlanErrors: [UUID: String] = [:]
    @Published var queueEstimates: [UUID: [Quality: Int64]] = [:]
    var hasInputErrors: Bool { !timeInputErrors.isEmpty || queueInputErrors.values.contains { !$0.isEmpty } }
    func hasErrors(for id: UUID) -> Bool {
        !(queueInputErrors[id] ?? [:]).isEmpty || (loops.selectedID == id && !timeInputErrors.isEmpty)
    }
    @Published var timeInputErrors: [String: String] = [:]
    @Published var timeInputRevision = UUID()
    @Published var thumbnails: [NSImage] = []
    @Published private(set) var savedLooks: [SavedLook] = []
    let player = AVPlayer()
    let engine = MediaEngine()
    let lookStore = SavedLookStore()
    /// Playable stand-ins for movies macOS cannot play itself, by the original's URL. Only the viewer
    /// and frame sampling read them; planning and exporting always use the original.
    private var previews: [URL: (identity: SourceIdentity, url: URL, duration: Double)] = [:]
    private lazy var previewDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent(EditorModel.previewPrefix + "\(ProcessInfo.processInfo.processIdentifier)-" + UUID().uuidString)
    private nonisolated static let previewPrefix = "CropTrimmer-preview-"
    private var openingTask: Task<Void, Never>?
    private var planningTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var jobTask: Task<Void, Never>?
    private var colorSuggestionTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var boundaryObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var keyMonitor: Any?
    private var scopedURL: URL?
    private var isResetting = false
    private var playbackOrigin: Double = 0
    private var looping = false
    private var wantsPlayback = false
    /// Carries "was playing" across the async gap while another movie opens.
    private var resumeAfterOpening = false
    private var playbackRevision: UInt64 = 0
    private var generation = UUID()
    private var jobID: UUID?
    private var colorPreviewTask: Task<Void, Never>?

    /// Deletes previews left behind by a crash or force quit. The folder name carries the process
    /// that made it, so one belonging to a copy of the app that is still running is left alone.
    nonisolated static func removeAbandonedPreviews(in directory: URL = FileManager.default.temporaryDirectory) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for folder in folders where folder.lastPathComponent.hasPrefix(previewPrefix) {
            let parts = folder.lastPathComponent.dropFirst(previewPrefix.count).split(separator: "-", maxSplits: 1)
            guard parts.count == 2, UUID(uuidString: String(parts[1])) != nil, let pid = pid_t(parts[0]), pid > 0,
                  kill(pid, 0) == -1, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    init() {
        Self.removeAbandonedPreviews()
        reloadLooks()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1.0 / 30, preferredTimescale: 60000), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, time.seconds.isFinite else { return }
                self.position = max(0, time.seconds - self.playbackOrigin)
                self.isPlaying = self.player.timeControlStatus == .playing
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
                self.reachedEnd()
            }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated {
                guard let self, self.source != nil, !self.showReview, !self.isBusy,
                      NSApp.keyWindow?.attachedSheet == nil,
                      !(NSApp.keyWindow is NSPanel),
                      // The Settings window is an ordinary NSWindow, so it has to be named rather
                      // than recognised by class; its controls keep their own keys.
                      !self.preferencesIsOpen,
                      !(NSApp.keyWindow?.firstResponder is NSTextView) else { return false }
                let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
                // Arrow-key playhead nudges: 1s bare, 5s with Shift, 0.2s with Option. A focused
                // loop header's own onKeyPress (0.1s/1s) takes priority over these.
                if let arrow = event.specialKey, arrow == .leftArrow || arrow == .rightArrow {
                    // A focused AppKit control (slider, radio group, popup) adjusts itself with the
                    // arrow keys; the playhead only gets them when nothing else wants them.
                    guard !self.loopHeaderHasKeyboardFocus,
                          !(NSApp.keyWindow?.firstResponder is NSControl),
                          mods.isSubset(of: [.shift, .option]) else { return false }
                    let sign: Double = arrow == .leftArrow ? -1 : 1
                    let seconds = mods.contains(.shift) ? 5.0 : (mods.contains(.option) ? 0.2 : 1.0)
                    self.jump(sign * seconds); return true
                }
                guard mods.isDisjoint(with: [.command, .control, .option]) else { return false }
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "i": self.setStart(); return true
                case "o": self.setEnd(); return true
                case "?":
                    self.preferencesTab = .shortcuts; self.openPreferences?(); return true
                case " ":
                    // A focused AppKit control (button, popup, slider, field) owns Space for activation.
                    guard !(NSApp.keyWindow?.firstResponder is NSControl) else { return false }
                    self.togglePlayback(); return true
                default: return false
                }
            }
            return handled ? nil : event
        }
    }

    func reloadLooks() {
        Task { @MainActor in
            if let values = try? await lookStore.looks() { savedLooks = values }
        }
    }

    func saveCurrentLook(named name: String? = nil) {
        let fallback = "Look \(savedLooks.count + 1)"
        let trimmed = (name ?? fallback).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let look = SavedLook(name: trimmed, color: settings.color)
        Task { @MainActor in
            do { try await lookStore.save(look); reloadLooks() }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func applyLook(_ look: SavedLook, to loopID: UUID? = nil) {
        let id = loopID ?? loops.selectedID
        guard let id, let current = loops.ranges.first(where: { $0.id == id })?.settings else { return }
        var next = current; next.color = look.color
        _ = updateLoop(id: id, settings: next)
    }

    func deleteLook(_ look: SavedLook) {
        Task { @MainActor in
            do { try await lookStore.delete(id: look.id); reloadLooks() }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func importCube() {
        guard !isBusy, !showReview else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.data]; panel.allowsMultipleSelection = false
        panel.message = "Choose a supported 3D .cube color table."
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    let lut = try ColorLUT(cubeText: String(contentsOf: url, encoding: .utf8))
                    var next = self?.settings ?? EditSettings()
                    next.color = ColorSettings(enabled: true, baseLUT: lut)
                    if let self, let id = self.loops.selectedID { _ = self.updateLoop(id: id, settings: next) }
                } catch { self?.errorMessage = error.localizedDescription }
            }
        }
    }

    /// The loop whose own Auto button is being worked on, so its card can show progress.
    @Published private(set) var autoColorLoopID: UUID?

    /// Corrects one loop's color from a frame in its middle; the selected loop when none is named.
    func suggestAutomaticColorCorrection(for id: UUID? = nil) {
        guard !isBusy, !showReview, !isSuggestingColor, let source,
              let target = id ?? loops.selectedID,
              let index = loops.ranges.firstIndex(where: { $0.id == target }) else { return }
        let loop = loops.ranges[index]
        let name = "Loop \(index + 1)"
        let requestedGeneration = generation
        let loopID = loop.id
        let sampledTime = loop.start + loop.duration / 2
        // The samplers take asset time; editor time counts from the first picture.
        let origin = playbackOrigin
        let frames = viewingURL(for: source.url)
        isSuggestingColor = true; autoColorLoopID = loopID
        status = "\(name): analyzing a representative frame…"
        colorSuggestionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isSuggestingColor = false; self.autoColorLoopID = nil; self.colorSuggestionTask = nil }
            do {
                let suggestion = try await Task.detached(priority: .userInitiated) {
                    try await AutomaticColorSuggestion.suggest(url: frames, time: sampledTime + origin)
                }.value
                try Task.checkCancellation()
                guard self.generation == requestedGeneration else { return }
                // It may have been moved in the queue meanwhile, which renumbers it.
                let name = self.loops.ranges.firstIndex { $0.id == loopID }.map { "Loop \($0 + 1)" } ?? name
                guard self.loops.ranges.first(where: { $0.id == loopID })?.settings == loop.settings else {
                    self.status = "\(name) changed while it was being analyzed; try again"
                    return
                }
                var next = loop.settings
                next.color = ColorSettings(enabled: true, baseLUT: suggestion.fit.lut)
                guard self.updateLoop(id: loopID, settings: next) == nil else { return }
                let errorLabel = String(format: "%.3f", suggestion.fit.meanError)
                self.status = "\(name): automatic correction applied · \(suggestion.sampleCount) samples · mean error \(errorLabel)"
            } catch is CancellationError {
                self.status = "Automatic correction cancelled"
            } catch {
                self.errorMessage = error.localizedDescription
                self.status = "Automatic correction unavailable"
            }
        }
    }

    func importMatchingReference() {
        guard !isBusy, !showReview, !isSuggestingColor, let source,
              let loop = loops.selected else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a corrected image of the same frame and composition."
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let requestedGeneration = self?.generation ?? UUID()
            let loopID = loop.id
            let sampledTime = loop.start + loop.duration / 2
            // The samplers take asset time; editor time counts from the first picture.
            let origin = self?.playbackOrigin ?? 0
            let frames = self?.viewingURL(for: source.url) ?? source.url
            self?.isSuggestingColor = true
            self?.status = "Fitting the matching reference frame…"
            self?.colorSuggestionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.isSuggestingColor = false; self.colorSuggestionTask = nil }
                do {
                    let suggestion = try await Task.detached(priority: .userInitiated) {
                        try await AutomaticColorSuggestion.suggest(url: frames, time: sampledTime + origin, referenceURL: url)
                    }.value
                    try Task.checkCancellation()
                    guard self.generation == requestedGeneration,
                          self.loops.selectedID == loopID,
                          self.loops.ranges.first(where: { $0.id == loopID })?.settings == loop.settings else { return }
                    var next = loop.settings
                    next.color = ColorSettings(enabled: true, baseLUT: suggestion.fit.lut)
                    guard self.updateLoop(id: loopID, settings: next) == nil else { return }
                    let errorLabel = String(format: "%.3f", suggestion.fit.meanError)
                    self.status = "Reference correction suggested · mean error \(errorLabel)"
                } catch is CancellationError {
                    self.status = "Reference correction cancelled"
                } catch {
                    self.errorMessage = error.localizedDescription
                    self.status = "Reference correction unavailable"
                }
            }
        }
    }

    nonisolated static func colorProviderAPIKey(environment: [String: String], isOpenRouter: Bool) -> String? {
        func normalized(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        return normalized(environment["CROPTRIMMER_COLOR_PROVIDER_API_KEY"])
            ?? (isOpenRouter ? normalized(environment["OPENROUTER_API_KEY"]) : nil)
    }

    func suggestWithColorProvider() {
        guard !isBusy, !showReview, !isSuggestingColor,
              let source, let loop = loops.selected,
              let endpoint = URL(string: colorProviderEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        let configuredModel = colorProviderModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if endpoint.host?.lowercased() == "openrouter.ai", configuredModel.isEmpty {
            errorMessage = "Choose an OpenRouter model in Crop Trimmer Settings."
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a reference image for the configured color model."
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let requestedGeneration = self?.generation ?? UUID()
            let loopID = loop.id
            let sampledTime = loop.start + loop.duration / 2
            // The samplers take asset time; editor time counts from the first picture.
            let origin = self?.playbackOrigin ?? 0
            let frames = self?.viewingURL(for: source.url) ?? source.url
            self?.isSuggestingColor = true
            self?.status = "Asking the color model for a reference match…"
            self?.colorSuggestionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.isSuggestingColor = false; self.colorSuggestionTask = nil }
                do {
                    let result = try await Task.detached(priority: .userInitiated) {
                        let frame = try await AutomaticColorSuggestion.framePNGData(url: frames, time: sampledTime + origin)
                        let reference = try Data(contentsOf: url, options: .mappedIfSafe)
                        guard reference.count <= 16 * 1024 * 1024 else { throw MediaError.failed("The reference image is too large for a color provider request.") }
                        let request = ColorSuggestionRequest(mode: .unrelatedReference, sourceImage: frame, referenceImage: reference, sourceID: source.id.uuidString)
                        if configuredModel.isEmpty {
                            return try await HTTPColorSuggestionProvider(endpoint: endpoint).suggest(request)
                        }
                        let environment = ProcessInfo.processInfo.environment
                        let isOpenRouter = endpoint.host?.lowercased() == "openrouter.ai"
                        let savedKey = isOpenRouter ? try OpenRouterKeyStore.read() : nil
                        let apiKey = savedKey ?? Self.colorProviderAPIKey(environment: environment, isOpenRouter: isOpenRouter)
                        guard !isOpenRouter || apiKey != nil else {
                            throw MediaError.invalid("Add your OpenRouter API key in Crop Trimmer Settings.")
                        }
                        let configuration = try OpenAICompatibleColorSuggestionProvider.Configuration(endpoint: endpoint, model: configuredModel, apiKey: apiKey)
                        return try await OpenAICompatibleColorSuggestionProvider(configuration: configuration).suggest(request)
                    }.value
                    try Task.checkCancellation()
                    guard let lut = result.lut,
                          self.generation == requestedGeneration,
                          self.loops.selectedID == loopID,
                          self.loops.ranges.first(where: { $0.id == loopID })?.settings == loop.settings else { return }
                    var next = loop.settings
                    next.color = ColorSettings(enabled: true, baseLUT: lut)
                    guard self.updateLoop(id: loopID, settings: next) == nil else { return }
                    self.status = "Reference color model suggestion applied"
                } catch is CancellationError {
                    self.status = "Reference color model request cancelled"
                } catch {
                    self.errorMessage = error.localizedDescription
                    self.status = "Reference color model unavailable"
                }
            }
        }
    }

    func openPanel() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .data]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a movie to trim or crop. The original stays untouched."
        panel.begin { [weak self] response in
            Task { @MainActor in if response == .OK, let url = panel.url { self?.open(url) } }
        }
    }

    func open(_ url: URL) { loadMovie(url) }

    @discardableResult
    func renameSource(to baseName: String) -> Bool {
        guard let source, !isBusy, !showReview else { return false }
        do {
            let renamed = try SourceRenamer.rename(sourceURL: source.url, identity: source.identity, baseName: baseName)
            guard renamed.path != source.url.path else { return true }
            let savedLoops = loops; let savedPosition = position
            if let preview = previews.removeValue(forKey: source.url) { previews[renamed] = preview }
            for index in results.indices {
                if results[index].sourceURL == source.url { results[index].sourceURL = renamed }
                if results[index].url == source.url { results[index].url = renamed }
            }
            loadMovie(renamed, preserving: (savedLoops, savedPosition, source.identity))
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func suggestFilename() async throws -> String {
        guard let source, !isBusy, !showReview else { throw MediaError.invalid("Open a movie before suggesting a name.") }
        let sourceID = source.id
        let time = min(position, max(0, source.duration - 0.1))
        let namingModel = filenameModel
        let key = try OpenRouterKeyStore.read()
            ?? Self.colorProviderAPIKey(environment: ProcessInfo.processInfo.environment, isOpenRouter: true)
        guard let key else { throw MediaError.invalid("Add your OpenRouter API key in Settings.") }
        // The crop tool picks what the model looks at; no crop means the whole frame, turned as the loop is.
        let crop = settings.cropEnabled ? settings.crop : nil
        let frame = try await AutomaticColorSuggestion.framePNGData(url: viewingURL(for: source.url), time: time + playbackOrigin, maximumSide: 512, crop: crop, rotation: settings.rotation)
        try Task.checkCancellation()
        guard self.source?.id == sourceID else { throw CancellationError() }
        let name = try await FilenameVisionProvider().suggest(framePNG: frame, model: namingModel, apiKey: key)
        try Task.checkCancellation()
        guard self.source?.id == sourceID else { throw CancellationError() }
        return name
    }

    private func loadMovie(_ url: URL, preserving snapshot: (loops: MovieLoops, position: Double, identity: SourceIdentity)? = nil) {
        guard !isBusy else { status = "Finish or cancel the current operation before opening another movie."; return }
        guard url.isFileURL else { errorMessage = "Drop a local movie file."; return }
        openingTask?.cancel(); planningTask?.cancel(); thumbnailTask?.cancel(); colorSuggestionTask?.cancel()
        let resume = wantsPlayback || resumeAfterOpening
        pause(); player.replaceCurrentItem(with: nil)
        resumeAfterOpening = resume
        generation = UUID(); let requestedGeneration = generation
        scopedURL?.stopAccessingSecurityScopedResource(); scopedURL = nil
        if url.startAccessingSecurityScopedResource() { scopedURL = url }
        isBusy = true; status = "Analyzing \(url.lastPathComponent)…"; progress = 0; errorMessage = nil
        timeInputErrors = [:]; timeInputRevision = UUID()
        queueInputErrors = [:]; queueEstimates = [:]; queuePlans = [:]; queuePlanErrors = [:]
        source = nil; loops = MovieLoops(); plan = nil; thumbnails = []; estimates = [:]; position = 0; cropAdjusting = false
        openingTask = Task {
            do {
                var inspected = try await engine.inspect(url)
                try Task.checkCancellation()
                let asset = AVURLAsset(url: try await playableURL(for: inspected, generation: requestedGeneration))
                try Task.checkCancellation()
                if let preview = previews[url] { inspected = inspected.ending(at: preview.duration) }
                let origin = try await NativeTimeline.videoOrigin(in: asset)
                try Task.checkCancellation()
                guard generation == requestedGeneration else { return }
                if let snapshot {
                    guard inspected.identity == snapshot.identity else { throw MediaError.sourceChanged }
                    for loop in snapshot.loops.ranges { try loop.settings.validate(source: inspected) }
                }
                playbackOrigin = origin
                source = inspected
                isResetting = true
                // A movie opens bare: the whole timeline plays, and + puts the first loop at the playhead.
                loops = snapshot?.loops ?? MovieLoops(sourceDuration: inspected.duration, withFirstLoop: false)
                settings = loops.selected?.settings ?? EditSettings(source: inspected)
                isResetting = false
                if loops.ranges.isEmpty { playbackMode = .original }
                player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
                seek(snapshot?.position ?? 0)
                refreshColorPreview(for: requestedGeneration)
                player.volume = Float(volume); player.isMuted = muted; applyRate()
                isBusy = false; status = "Ready · \(inspected.width) × \(inspected.height) · \(timeLabel(inspected.duration))"
                updateBoundaryObserver(); schedulePlan(); loadThumbnails(asset: asset, source: inspected)
                if resumeAfterOpening { resumeAfterOpening = false; resumePlayback() }
            } catch {
                guard generation == requestedGeneration else { return }
                isBusy = false; resumeAfterOpening = false
                discardUnneededPreviews()
                if error is CancellationError || (error as? MediaError)?.errorDescription == MediaError.cancelled.errorDescription {
                    status = snapshot == nil ? "Opening cancelled" : "Renamed to \(url.lastPathComponent) · reload cancelled"
                }
                else {
                    errorMessage = snapshot == nil ? error.localizedDescription : "The file was renamed to \(url.lastPathComponent), but could not be reloaded: \(error.localizedDescription)"
                    status = "Could not open \(url.lastPathComponent)"
                }
            }
        }
    }

    /// The file AVFoundation should read frames from when it wants the movie at `url`.
    func viewingURL(for url: URL) -> URL { previews[url]?.url ?? url }

    /// Length, size and bytes of the original itself; a preview's sides can differ by a pixel.
    func originalDetails(for url: URL) async throws -> String {
        var original = try await engine.inspect(url)
        // The same correction opening it makes, so the sheet and the editor agree on its length.
        if let preview = previews[url] { original = original.ending(at: preview.duration) }
        return "\(timeLabel(original.duration)) · \(original.width) × \(original.height) · \(byteLabel(original.identity.size))"
    }

    private func playableURL(for source: MediaSource, generation requested: UUID) async throws -> URL {
        discardUnneededPreviews(keeping: source.url)
        if let preview = previews[source.url] {
            if preview.identity == source.identity { return preview.url }
            discardPreview(for: source.url)
        }
        if await NativeTimeline.isPlayable(source.url) { return source.url }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)
        let name = source.url.lastPathComponent
        let preview = try await engine.makePreview(of: source, in: previewDirectory) { [weak self] value, message in
            Task { @MainActor in
                guard let self, self.generation == requested, self.isBusy, self.source == nil else { return }
                self.progress = value
                self.status = "\(message) · \(name)"
            }
        }
        do {
            previews[source.url] = (source.identity, preview, try await engine.inspect(preview).duration)
        } catch {
            try? FileManager.default.removeItem(at: preview)
            throw error
        }
        return preview
    }

    /// Stand-ins are full-length movies, so only the one being opened and those the Exports sheet
    /// still compares against stay on disk.
    private func discardUnneededPreviews(keeping opening: URL? = nil) {
        for url in Array(previews.keys) where url != opening && !results.contains(where: { $0.sourceURL == url }) {
            discardPreview(for: url)
        }
    }

    private func discardPreview(for url: URL) {
        guard let preview = previews.removeValue(forKey: url) else { return }
        try? FileManager.default.removeItem(at: preview.url)
    }

    private func settingsChanged(from old: EditSettings) {
        guard !isResetting, settings != old else { return }
        loops.updateSelected(settings: settings)
        var previousWithoutQuality = old; previousWithoutQuality.quality = settings.quality
        if previousWithoutQuality != settings {
            estimates = [:]
            if let id = loops.selectedID { queueEstimates[id] = nil }
        }
        if !settings.cropEnabled { cropAdjusting = false; timeInputErrors = timeInputErrors.filter { !$0.key.hasPrefix("Crop ") } }
        applyRate()
        updateBoundaryObserver()
        refreshColorPreview(for: generation)
        schedulePlan()
    }

    private func refreshColorPreview(for expectedGeneration: UUID) {
        colorPreviewTask?.cancel()
        guard let item = player.currentItem else { return }
        let asset = item.asset
        let correction = viewedSettings.color
        let capturedPosition = position
        let capturedRevision = playbackRevision
        guard !correction.isIdentity else {
            item.videoComposition = nil
            return
        }
        colorPreviewTask = Task { @MainActor [weak self] in
            do {
                let lut = try await Task.detached(priority: .userInitiated) { try ColorLUT.compile(settings: correction) }.value
                try Task.checkCancellation()
                guard let self, self.generation == expectedGeneration, self.player.currentItem === item else { return }
                item.videoComposition = ColorPlaybackRenderer.videoComposition(asset: asset, lut: lut)
                guard self.player.timeControlStatus != .playing, self.playbackRevision == capturedRevision else { return }
                await self.player.seek(to: CMTime(seconds: capturedPosition + self.playbackOrigin, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
            } catch { }
        }
    }

    private func schedulePlan(preserveStatus: Bool = false) {
        planningTask?.cancel()
        guard let source, !isBusy else { plan = nil; return }
        let snapshot = loops.ranges; let id = generation
        queuePlans = queuePlans.filter { key, value in
            value.source.id == source.id && snapshot.contains { $0.id == key && $0.settings == value.settings }
        }
        queuePlanErrors = [:]
        plan = loops.selectedID.flatMap { queuePlans[$0] }
        // A bare movie has nothing to plan, and the planning loop below would never revisit the
        // status, leaving it reading "Checking export methods…" for good.
        guard !snapshot.isEmpty else {
            if !preserveStatus { status = "Ready · add a loop with + to export part of this movie" }
            return
        }
        if !preserveStatus { status = plan?.explanation ?? "Checking export methods…" }
        planningTask = Task {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            for loop in snapshot {
                guard !Task.isCancelled, generation == id, !isBusy else { return }
                if queuePlans[loop.id] != nil { continue }
                do {
                    let proposed = try await engine.plan(source: source, settings: loop.settings)
                    try Task.checkCancellation()
                    guard generation == id, loops.ranges.contains(where: { $0.id == loop.id && $0.settings == loop.settings }) else { return }
                    queuePlans[loop.id] = proposed
                    if loops.selectedID == loop.id {
                        plan = proposed
                        if !preserveStatus { status = proposed.explanation }
                    }
                } catch is CancellationError { return }
                catch {
                    guard generation == id, !Task.isCancelled else { return }
                    queuePlanErrors[loop.id] = error.localizedDescription
                    if loops.selectedID == loop.id && !preserveStatus { status = error.localizedDescription }
                }
            }
        }
    }

    func seek(_ seconds: Double) {
        guard let source else { return }
        let seconds = max(0, min(source.duration, seconds))
        playbackRevision &+= 1
        position = seconds
        let revision = playbackRevision
        seekUnderWay = revision
        player.seek(to: CMTime(seconds: seconds + playbackOrigin, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.seekUnderWay == revision else { return }
                self.seekUnderWay = nil
            }
        }
    }
    /// The latest seek still on its way, by the revision it was made at.
    private var seekUnderWay: UInt64?
    func pause() { wantsPlayback = false; playbackRevision &+= 1; player.pause(); isPlaying = false }
    func togglePlayback() {
        guard source != nil, !isBusy, !showReview else { return }
        cropAdjusting = false; scrubResumes = nil
        if wantsPlayback { pause(); return }
        resumePlayback()
    }

    /// Playing is sticky: edits, loop changes and opening another movie keep playing if it was.
    /// Only things that need a still frame (export, review, crop, frame step, Stop) stop it.
    private func keepingPlayback(_ change: () -> Void) {
        let resume = wantsPlayback
        change()
        if resume { resumePlayback() }
    }

    private func resumePlayback() {
        guard let source, !isBusy, !showReview, !cropAdjusting else { return }
        // A sequence that has played out starts over from its first loop, not from its last.
        if playbackMode == .sequence, !canSelectNextLoop, position >= settings.end - 0.001, let first = loops.ranges.first {
            activateLoop(first.id)
        }
        if playbackMode.followsLoop && (position < settings.start || position >= settings.end - 0.001) { seek(settings.start) }
        else if position >= source.duration - 0.001 { seek(0) }
        wantsPlayback = true; player.defaultRate = Float(speed); player.play(); player.rate = Float(speed); isPlaying = true
    }
    func stop() {
        guard !isBusy, !showReview else { return }
        cropAdjusting = false; scrubResumes = nil; pause()
        if playbackMode == .sequence, let first = loops.ranges.first { activateLoop(first.id) }
        else { seek(playbackMode == .original ? 0 : settings.start) }
    }

    /// Whether the movie was playing when a scrub began, and nil when no scrub is under way.
    private var scrubResumes: Bool?

    /// The filmstrip is the original movie, so touching it selects the original.
    func scrub(to seconds: Double) {
        guard !isBusy, !showReview, source != nil else { return }
        lastLoopClick = nil
        // Scrubbing under an open crop checks its framing, so the crop and its loop stay.
        if cropAdjusting { pause(); seek(seconds); return }
        if scrubResumes == nil { scrubResumes = wantsPlayback }
        pause(); playbackMode = .original; seek(seconds)
    }

    func endScrub() {
        let resume = scrubResumes == true
        scrubResumes = nil
        if resume { resumePlayback() }
    }

    /// The original movie, from wherever the playhead is. Unlike a scrub, this finishes an open crop.
    func selectOriginal() {
        guard !isBusy, !showReview, source != nil else { return }
        cropAdjusting = false
        scrub(to: position); endScrub()
    }

    /// Every loop at once: the sequence, from the top.
    func selectAllLoops() {
        guard !isBusy, !showReview, source != nil, let first = loops.ranges.first else { return }
        keepingPlayback { pause(); playbackMode = .sequence; activateLoop(first.id) }
    }

    /// The places a loop can be clicked. A double-click is two clicks on the same one.
    enum LoopControl { case number, lane, queueTitle }
    private var lastLoopClick: (id: UUID, control: LoopControl, time: TimeInterval)?

    /// One click works on that loop alone; a second within the double-click interval selects them all.
    func clickLoop(_ id: UUID, on control: LoopControl, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if let last = lastLoopClick, last.id == id, last.control == control, time - last.time <= NSEvent.doubleClickInterval {
            lastLoopClick = nil; selectAllLoops()
        } else {
            lastLoopClick = (id, control, time); selectLoop(id)
        }
    }

    /// Editing the selected loop from the original movie goes back to that loop, so what changed is
    /// what is highlighted.
    private func returnToClip() { if playbackMode == .original, !loops.ranges.isEmpty { playbackMode = .clip } }
    func step(_ direction: Int) {
        guard !isBusy, !showReview else { return }
        cropAdjusting = false; pause()
        guard let item = player.currentItem else { return }
        if direction < 0 && !item.canStepBackward { status = "This movie does not support backward frame stepping."; return }
        if direction > 0 && !item.canStepForward { status = "This movie does not support forward frame stepping."; return }
        item.step(byCount: direction < 0 ? -1 : 1)
    }
    func jump(_ seconds: Double) { guard !isBusy, !showReview else { return }; cropAdjusting = false; keepingPlayback { pause(); seek(position + seconds) } }
    func recallStart() { keepingPlayback { pause(); seek(settings.start) } }
    func recallEnd() { pause(); seek(settings.end) }
    func setStart() {
        // With no loop yet, I marks the first one's A at the playhead, exactly as + does.
        guard !loops.ranges.isEmpty else { addLoop(); return }
        guard !isBusy, position < settings.end else { status = "Start must be before the end."; return }
        keepingPlayback { settings.start = position; returnToClip() }
    }
    func setEnd() {
        // Unlike I, O cannot open a loop on its own: B alone says where a range ends, not where
        // it starts, so there is nothing sensible to create from a single press.
        guard !loops.ranges.isEmpty else { status = "Add a loop with + first."; return }
        guard !isBusy, position > settings.start, let source else { status = "End must be after the start."; return }
        keepingPlayback { settings.end = min(position, source.duration); returnToClip() }
    }
    func resetRange() { guard !isBusy, let source, !loops.ranges.isEmpty else { return }; timeInputErrors = [:]; timeInputRevision = UUID(); settings.start = 0; settings.end = source.duration; returnToClip() }

    /// Picks one loop to work on, which is also what clip mode plays.
    func selectLoop(_ id: UUID, seekToStart: Bool = true) {
        guard !isBusy, !showReview, source != nil, loops.ranges.contains(where: { $0.id == id }) else { return }
        keepingPlayback { pause(); playbackMode = .clip; activateLoop(id, seekToStart: seekToStart) }
    }

    /// Makes a loop the current one without touching the mode, so a sequence can step through its loops.
    private func activateLoop(_ id: UUID, seekToStart: Bool = true) {
        guard !isBusy, !showReview, source != nil, loops.ranges.contains(where: { $0.id == id }) else { return }
        keepingPlayback {
            pause()
            if loops.selectedID != id {
                let cached = queueEstimates[id]
                loops.select(id)
                clearInputDrafts()
                applySelectedLoop()
                queueEstimates[id] = cached
                estimates = cached ?? [:]
            }
            if seekToStart { seek(settings.start) }
        }
    }

    @discardableResult
    func updateLoop(id: UUID, settings edit: EditSettings) -> String? {
        guard !isBusy, !showReview, let source else { return "Finish the current operation before editing." }
        do { try edit.validate(source: source) } catch { return error.localizedDescription }
        guard let old = loops.ranges.first(where: { $0.id == id })?.settings,
              loops.update(id: id, settings: edit) else { return "This loop is no longer available." }
        var comparable = old; comparable.quality = edit.quality
        if comparable != edit { queueEstimates[id] = nil }
        if loops.selectedID == id { settings = edit }
        else { schedulePlan(preserveStatus: true) }
        return nil
    }

    var canSelectPreviousLoop: Bool { selectedLoopNumber > 1 }
    var canSelectNextLoop: Bool { selectedLoopNumber < loops.ranges.count }

    func selectAdjacentLoop(_ direction: Int) {
        guard !isBusy, !showReview, source != nil,
              direction == -1 || direction == 1,
              let index = loops.ranges.firstIndex(where: { $0.id == loops.selectedID }) else { return }
        let destination = index + direction
        guard loops.ranges.indices.contains(destination) else { return }
        keepingPlayback {
            // Stepping moves through a running sequence; from the original movie it picks a loop.
            pause(); returnToClip()
            activateLoop(loops.ranges[destination].id)
        }
    }

    func addLoop() {
        guard !isBusy, !showReview, let source else { return }
        keepingPlayback {
            pause()
            guard loops.add(length: defaultLoopLength, at: position, settings: EditSettings(source: source)) else { return }
            showNewLoop()
        }
    }

    /// A new default-length loop directly under this one, starting at its B.
    func addLoop(below id: UUID) {
        guard !isBusy, !showReview, let source else { return }
        keepingPlayback {
            pause()
            guard loops.add(length: defaultLoopLength, at: position, settings: EditSettings(source: source), below: id) else { return }
            showNewLoop()
        }
    }

    func duplicateLoop(_ id: UUID) {
        guard !isBusy, !showReview, source != nil else { return }
        keepingPlayback {
            pause()
            guard loops.duplicate(id) else { return }
            showNewLoop()
        }
    }

    private func showNewLoop() {
        playbackMode = .clip
        clearInputDrafts(); applySelectedLoop(); seek(settings.start)
    }

    /// Queue order is play and export order. Selection, playhead and playback carry on untouched.
    func reorderLoop(_ id: UUID, to index: Int) {
        guard !isBusy, !showReview else { return }
        loops.reorder(id, to: index)
    }

    /// Nothing is highlighted while the original movie is, so there is nothing for "delete selected" to mean.
    var canRemoveSelectedLoop: Bool { playbackMode != .original && loops.selected != nil }

    /// Deletes any loop, not just the selected one; the trash buttons on queue cards and loop bars call this.
    /// Deleting an unselected loop leaves the selection, the playhead and playback alone.
    func removeLoop(_ id: UUID) {
        guard !isBusy, !showReview, loops.ranges.contains(where: { $0.id == id }) else { return }
        if loops.selectedID == id { removeLoop(); return }
        guard loops.remove(id) else { return }
        queueInputErrors[id] = nil; queueEstimates[id] = nil
        schedulePlan(preserveStatus: true)
    }

    func removeLoop() {
        guard !isBusy, !showReview, !loops.ranges.isEmpty else { return }
        keepingPlayback {
            pause()
            let removedID = loops.selectedID
            guard loops.removeSelected() else { return }
            if let removedID { queueInputErrors[removedID] = nil; queueEstimates[removedID] = nil }
            let selectedID = loops.selectedID
            let cached = selectedID.flatMap { queueEstimates[$0] }
            if selectedID == nil { playbackMode = .original }
            clearInputDrafts(); applySelectedLoop()
            // The original movie, the bare one after the last loop goes included, keeps its playhead.
            if playbackMode != .original { seek(settings.start) }
            if let selectedID { queueEstimates[selectedID] = cached; estimates = cached ?? [:] }
        }
    }

    func setLoopColor(_ id: UUID, to colorIndex: Int) {
        guard !isBusy, !showReview else { return }
        loops.setColor(id, to: colorIndex)
    }

    func setLoopLength(_ seconds: Double) {
        guard !isBusy, !showReview, source != nil, seconds == 5 || seconds == 10 else { return }
        keepingPlayback {
            pause(); defaultLoopLength = seconds
            loops.resizeSelected(to: seconds); returnToClip()
            clearInputDrafts(); applySelectedLoop()
        }
    }

    /// The playhead as it stood when the drag began. During a drag the playhead is seeked to the
    /// edge being dragged, so reading it live would make the loop snap to itself: every update
    /// would find a target sitting exactly where the drag just put it, and the loop would stick.
    private var dragPlayhead: Double?

    func beginLoopDrag(_ id: UUID) {
        guard !isBusy, !showReview, loops.ranges.contains(where: { $0.id == id }) else { return }
        if dragPlayhead == nil { dragPlayhead = position }
        selectLoop(id, seekToStart: false)
        clearInputDrafts()
    }

    /// The time a snap guide is drawn at while a loop is being dragged, and nil the rest of the time.
    @Published private(set) var snapGuide: Double?

    /// `tolerance` is how far a drag may sit from an edge and still stick, in seconds; the view
    /// derives it from a pixel distance, so the feel is the same at any zoom or window width.
    func moveLoop(_ id: UUID, originalStart: Double, originalEnd: Double, by delta: Double, tolerance: Double = 0) {
        guard !isBusy, !showReview, source != nil else { return }
        let targets = loops.snapTargets(excluding: id, playhead: dragPlayhead ?? position)
        let result = loops.move(id, originalStart: originalStart, originalEnd: originalEnd, by: delta, snappingTo: targets, tolerance: tolerance)
        guard result.moved else { return }
        snapGuide = result.guide
        applySelectedLoop()
        seek(settings.start) // the playhead rides on A while a loop is dragged
    }

    func endLoopDrag() { snapGuide = nil; dragPlayhead = nil }

    func dragLoopHandle(start: Bool, original: MovieLoop, by delta: Double, tolerance: Double = 0) {
        guard !isBusy, !showReview, let source, delta.isFinite,
              loops.selectedID == original.id else { return }
        let minimum = min(0.001, source.duration)
        // One edge moves, so it snaps on its own: the opposite edge is not a candidate to shift to.
        let dragged = (start ? original.start : original.end) + delta
        let targets = loops.snapTargets(excluding: original.id, playhead: dragPlayhead ?? position)
        let snapped = MovieLoops.snap(start: dragged, end: dragged, targets: targets, tolerance: tolerance)
        let delta = snapped.map { $0.start - (start ? original.start : original.end) } ?? delta
        snapGuide = snapped?.guide
        var edit = settings
        if start {
            // A trims the loop's start with B held still, and the playhead follows A.
            edit.start = max(0, min(original.start + delta, original.end - minimum))
            settings = edit
            seek(edit.start)
        } else {
            edit.end = min(source.duration, max(original.end + delta, edit.start + minimum))
            settings = edit
            // B is exclusive, so show the frame just before it: the last one the loop keeps.
            seek(max(edit.start, edit.end - minimum))
        }
    }

    /// One nudge is a complete drag: it begins and ends, so the frozen playhead is released and
    /// cannot leak into whatever the mouse drags next.
    func nudgeSelectedLoop(by seconds: Double) {
        guard let loop = loops.selected, !isBusy, !showReview else { return }
        beginLoopDrag(loop.id)
        moveLoop(loop.id, originalStart: loop.start, originalEnd: loop.end, by: seconds)
        endLoopDrag()
    }

    private func applySelectedLoop() {
        cropAdjusting = false
        estimates = [:]
        // With no loop left, the settings span the whole movie so playback covers all of it.
        if let loop = loops.selected { settings = loop.settings }
        else if let source { isResetting = true; settings = EditSettings(source: source); isResetting = false; updateBoundaryObserver(); refreshColorPreview(for: generation) }
        applyRate()
        schedulePlan()
    }

    private func clearInputDrafts() { timeInputErrors = [:]; timeInputRevision = UUID() }

    func setCropAspectRatio(_ aspect: CropAspectRatio) {
        guard !isBusy, let source else { return }
        keepingPlayback {
            pause(); clearInputDrafts()
            var edit = settings
            edit.cropAspectRatio = aspect
            if aspect != .free { edit.lastLockedCropAspectRatio = aspect }
            let picture = edit.pictureSize(of: source)
            edit.crop = CropGeometry.fitted(edit.crop, aspect: aspect, sourceWidth: picture.width, sourceHeight: picture.height)
            settings = edit
        }
    }

    func toggleCropAspectLock() {
        let locked = settings.cropAspectRatio != nil && settings.cropAspectRatio != .free
        setCropAspectRatio(locked ? .free : (settings.lastLockedCropAspectRatio ?? .original))
    }

    func beginCrop() { guard !isBusy, !loops.ranges.isEmpty else { return }; pause(); playbackMode = .clip; settings.cropEnabled = true; cropAdjusting = true }
    func doneCrop() { pause(); cropAdjusting = false }
    func resetCrop() {
        guard !isBusy, let source else { return }
        timeInputErrors = [:]; timeInputRevision = UUID()
        let picture = settings.pictureSize(of: source)
        settings.crop = CropGeometry.fitted(PixelRect(width: picture.width, height: picture.height), aspect: settings.cropAspectRatio ?? .free, sourceWidth: picture.width, sourceHeight: picture.height)
    }

    private func updateBoundaryObserver() {
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver); self.boundaryObserver = nil }
        guard source != nil, playbackMode.followsLoop, settings.end > settings.start else { return }
        boundaryObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: settings.end + playbackOrigin, preferredTimescale: 60000))], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.wantsPlayback else { return }
                self.reachedEnd()
            }
        }
    }
    /// True while every loop is queued to play, which is also when they all read as selected.
    var playsAllLoops: Bool { playbackMode == .sequence && !loops.ranges.isEmpty }

    /// Selects the sequence and starts it. The button beside the chips.
    func playAllLoops() {
        guard !isBusy, !showReview, source != nil, !loops.ranges.isEmpty else { return }
        selectAllLoops()
        if !wantsPlayback { togglePlayback() }
    }

    /// Playback ran into B, or into the end of the movie.
    private func reachedEnd() {
        // A loop that ends with the movie is reported by both observers. The first report moves the
        // playhead, so one that arrives before it has landed is about where it was.
        guard wantsPlayback, seekUnderWay == nil else { return }
        switch playbackMode {
        case .sequence where canSelectNextLoop || (repeats && loops.ranges.count > 1): advanceToNextLoop()
        case .clip, .sequence:
            if repeats { restart(from: settings.start) } else { pause(); seek(settings.end) }
        case .original:
            if repeats { restart(from: 0) } else { pause() }
        }
    }

    /// The next loop in queue order, wrapping at the end. Activating it applies its own
    /// settings — speed included — and playback carries straight on into it.
    private func advanceToNextLoop() {
        guard !looping, !isBusy, !cropAdjusting, !showReview, source != nil else { return }
        let index = loops.ranges.firstIndex { $0.id == loops.selectedID } ?? 0
        looping = true
        activateLoop(loops.ranges[(index + 1) % loops.ranges.count].id)
        looping = false
        if wantsPlayback { player.play(); player.rate = Float(speed); isPlaying = true }
    }

    private func restart(from seconds: Double) {
        guard !looping, !isBusy, !cropAdjusting, !showReview, source != nil else { return }
        looping = true
        let revision = playbackRevision; let sourceGeneration = generation
        player.seek(to: CMTime(seconds: seconds + playbackOrigin, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self else { return }
                self.looping = false
                if finished && self.wantsPlayback && self.playbackRevision == revision && self.generation == sourceGeneration && !self.isBusy && !self.showReview && !self.cropAdjusting { self.player.play(); self.player.rate = Float(self.speed); self.isPlaying = true }
            }
        }
    }

    private func loadThumbnails(asset: AVAsset, source: MediaSource) {
        thumbnailTask?.cancel()
        let origin = playbackOrigin
        thumbnailTask = Task {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 200, height: 120)
            var frames: [NSImage] = []
            for index in 0..<12 {
                guard !Task.isCancelled else { generator.cancelAllCGImageGeneration(); return }
                let time = CMTime(seconds: origin + source.duration * (Double(index) + 0.5) / 12, preferredTimescale: 60000)
                if let result = try? await generator.image(at: time) {
                    frames.append(NSImage(cgImage: result.image, size: .zero))
                }
            }
            guard self.source?.id == source.id, !Task.isCancelled else { return }
            thumbnails = frames
        }
    }

    func estimate() { if let id = loops.selectedID { estimateLoop(id) } }

    func estimateLoop(_ loopID: UUID) {
        guard !isBusy, !showReview, !hasErrors(for: loopID), let source,
              let edit = loops.ranges.first(where: { $0.id == loopID })?.settings else { return }
        pause(); planningTask?.cancel()
        let id = UUID(); jobID = id; isBusy = true; progress = 0; status = "Estimating loop sizes…"
        jobTask = Task {
            do {
                let proposed = try await engine.plan(source: source, settings: edit)
                try Task.checkCancellation()
                if proposed.method == .copy {
                    status = "Fast trim copies source quality; compression estimates are not needed."
                } else {
                    let values = try await engine.estimate(plan: proposed) { [weak self] value, message in
                        Task { @MainActor in guard self?.jobID == id else { return }; self?.progress = value; self?.status = message }
                    }
                    try Task.checkCancellation()
                    queueEstimates[loopID] = values
                    if loops.selectedID == loopID { estimates = values }
                    status = "Approximate sizes ready"
                }
            } catch { handleJobError(error) }
            finishJob(id)
            schedulePlan(preserveStatus: true)
        }
    }

    func export() { beginExport(all: false) }
    func exportLoop(_ id: UUID) { beginExport(all: false, loopID: id) }
    /// One file per loop, numbered in timeline order.
    func exportEach() { beginExport(all: true) }

    /// Every loop end to end in one clip, in timeline order. Loops that do not share a frame size
    /// are the owner's call, asked here, once, rather than settled quietly by the renderer.
    func exportAll() {
        guard let source, !isBusy, !showReview, !cropAdjusting, !hasInputErrors else { return }
        let entries = numberedEntries(all: true, target: nil)
        guard !entries.isEmpty else { return }
        // One loop has nothing to join, and joining it would re-encode what the ordinary path can
        // often copy outright, so a lone loop exports exactly as Export Each would export it —
        // including on a movie no encode may touch, which that path can still copy.
        guard entries.count > 1 else { return beginExport(all: true) }
        // Joining always encodes, so a movie no encode may touch is refused here rather than after
        // the last loop has been rendered. Export Each can still copy each loop out untouched.
        if let restriction = source.encodingRestriction, restriction != MediaEngine.oddDimensionRestriction {
            errorMessage = restriction + " Joining re-encodes, so these loops cannot be chained into one clip. Export Each still exports them separately."
            return
        }
        guard let frame = joinFrameChoice(entries.map { frameSize(of: $0.1, source: source) }) else { return }
        chooseDirectory(source: source) { [weak self] directory in
            self?.startJoinedExport(source: source, entries: entries, directory: directory, frame: frame)
        }
    }

    private func beginExport(all: Bool, loopID: UUID? = nil) {
        guard let source, !isBusy, !showReview, !cropAdjusting else { return }
        let target = loopID ?? loops.selectedID
        guard all ? !hasInputErrors : target.map({ !hasErrors(for: $0) }) == true else { return }
        let entries = numberedEntries(all: all, target: target)
        guard !entries.isEmpty else { return }
        chooseDirectory(source: source) { [weak self] directory in
            self?.startExportQueue(source: source, entries: entries, directory: directory)
        }
    }

    /// The loops to export, each with the number it shows in the queue and in its filename.
    private func numberedEntries(all: Bool, target: UUID?) -> [(Int, EditSettings)] {
        loops.ranges.enumerated().compactMap { index, loop -> (Int, EditSettings)? in
            all || loop.id == target ? (index + 1, loop.settings) : nil
        }
    }

    /// The frame one loop exports into, before any joining: its crop when it has one, otherwise
    /// the whole picture as that loop turns it.
    private func frameSize(of settings: EditSettings, source: MediaSource) -> (width: Int, height: Int) {
        settings.cropEnabled ? (width: settings.crop.width, height: settings.crop.height) : settings.pictureSize(of: source)
    }

    /// The original folder when it can be written to, otherwise wherever the owner points the panel.
    /// The edit is re-checked on the way back, because the panel is not modal and loops can move
    /// under it; the export is abandoned rather than run against a range nobody chose.
    private func chooseDirectory(source: MediaSource, then work: @escaping (URL) -> Void) {
        let directory = source.url.deletingLastPathComponent()
        if FileManager.default.isWritableFile(atPath: directory.path) { return work(directory) }
        let sourceGeneration = generation
        let snapshot = loops
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = "Export Here"; panel.message = "The original folder is not writable. Choose where to save the new movies."
        panel.begin { [weak self] response in
            Task { @MainActor in
                guard let self, response == .OK, let directory = panel.url,
                      self.generation == sourceGeneration, self.loops == snapshot else { return }
                work(directory)
            }
        }
    }

    /// Which frame a joined clip renders into, or nil when the owner cancels. Loops that already
    /// share one size leave nothing to decide, so nothing is asked.
    private func joinFrameChoice(_ sizes: [(width: Int, height: Int)]) -> JoinFrame? {
        guard let fit = MediaEngine.joinFrame(sizes, mode: .fitAll),
              let matched = MediaEngine.joinFrame(sizes, mode: .matchFirst) else { return .fitAll }
        guard let prompt = JoinFramePrompt(sizes: sizes, fit: fit, matched: matched) else { return .fitAll }
        switch Self.joinFrameAlert(prompt).runModal() {
        case .alertFirstButtonReturn: return .fitAll
        case .alertSecondButtonReturn: return .matchFirst
        default: return nil
        }
    }

    /// Built apart from running it, so the dialog the owner sees can also be rendered for review.
    static func joinFrameAlert(_ prompt: JoinFramePrompt) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = prompt.message
        alert.informativeText = prompt.detail
        alert.addButton(withTitle: prompt.fitTitle)
        alert.addButton(withTitle: prompt.matchTitle)
        alert.addButton(withTitle: prompt.cancelTitle)
        return alert
    }

    private func startExportQueue(source: MediaSource, entries: [(Int, EditSettings)], directory: URL) {
        guard !isBusy, !showReview else { return }
        pause(); planningTask?.cancel(); isBusy = true; progress = 0; status = "Preparing queue…"
        let id = UUID(); jobID = id
        jobTask = Task {
            let scoped = directory.startAccessingSecurityScopedResource()
            defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
            var completed = 0
            do {
                // Validate every entry before producing any files.
                var plans: [(Int, ExportPlan)] = []
                for (number, edit) in entries {
                    try Task.checkCancellation()
                    status = "Checking Loop \(number)…"
                    plans.append((number, try await engine.plan(source: source, settings: edit)))
                }
                for (number, plan) in plans {
                    try Task.checkCancellation()
                    let offset = completed
                    let temp = OutputPublisher.temporaryURL(in: directory, extension: plan.fileExtension)
                    defer { OutputPublisher.discard(temporaryURL: temp) }
                    var result = try await engine.export(plan: plan, to: temp) { [weak self] value, message in
                        Task { @MainActor in
                            guard self?.jobID == id else { return }
                            self?.progress = (Double(offset) + value) / Double(entries.count)
                            self?.status = "Loop \(number) · \(message)"
                        }
                    }
                    try Task.checkCancellation()
                    guard try SourceIdentity(url: source.url) == source.identity else { throw MediaError.sourceChanged }
                    let trimmed = plan.settings.start > 0.001 || plan.settings.end < source.duration - 0.001
                    let published = try OutputPublisher.publish(temporaryURL: temp, sourceURL: source.url, cropped: plan.settings.cropEnabled, trimmed: trimmed, directory: directory, extension: plan.fileExtension, loopNumber: number, speed: plan.settings.speed, rotation: plan.settings.rotation, options: filenameOptions)
                    result.url = published; results.append(result); completed += 1
                }
                progress = 1; status = "Saved \(completed) loop\(completed == 1 ? "" : "s") to \(directory.lastPathComponent)"
                showReview = true
            } catch {
                handleJobError(error)
                if completed > 0 { status += " · \(completed) completed export(s) kept" }
            }
            finishJob(id)
            schedulePlan(preserveStatus: true)
        }
    }

    /// Renders every loop, then joins the finished segments into one clip. Nothing partial is ever
    /// published: the segments are this job's own working files, and a failure anywhere leaves the
    /// folder as it was rather than a pile of numbered pieces of a clip that was never made.
    private func startJoinedExport(source: MediaSource, entries: [(Int, EditSettings)], directory: URL, frame: JoinFrame) {
        guard !isBusy, !showReview else { return }
        pause(); planningTask?.cancel(); isBusy = true; progress = 0; status = "Preparing one clip…"
        let id = UUID(); jobID = id
        jobTask = Task {
            let scoped = directory.startAccessingSecurityScopedResource()
            defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
            var temporaries: [URL] = []
            defer { for url in temporaries { OutputPublisher.discard(temporaryURL: url) } }
            do {
                var plans: [(Int, ExportPlan)] = []
                for (number, edit) in entries {
                    try Task.checkCancellation()
                    status = "Checking Loop \(number)…"
                    plans.append((number, try await engine.plan(source: source, settings: edit)))
                }
                // Rendering the loops takes the first four fifths of the bar, the join the last.
                var segments: [URL] = []
                var lengths: [Double] = []
                for (offset, entry) in plans.enumerated() {
                    try Task.checkCancellation()
                    let (number, plan) = entry
                    let temp = OutputPublisher.temporaryURL(in: directory, extension: plan.fileExtension)
                    temporaries.append(temp)
                    let rendered = try await engine.export(plan: plan, to: temp) { [weak self] value, message in
                        Task { @MainActor in
                            guard self?.jobID == id else { return }
                            self?.progress = (Double(offset) + value) / Double(plans.count) * 0.8
                            self?.status = "Loop \(number) · \(message)"
                        }
                    }
                    segments.append(temp); lengths.append(rendered.duration)
                }
                try Task.checkCancellation()
                guard let size = MediaEngine.joinFrame(plans.map { (width: $0.1.width, height: $0.1.height) }, mode: frame),
                      let settings = plans.first?.1.settings else {
                    throw MediaError.failed("The joined frame could not be worked out from these loops.")
                }
                let joined = OutputPublisher.temporaryURL(in: directory, extension: "mp4")
                temporaries.append(joined)
                let request = JoinRequest(segments: segments, width: size.width, height: size.height,
                                          quality: joinQuality(plans.map(\.1)),
                                          expectedDuration: lengths.reduce(0, +), settings: settings, source: source)
                var result = try await engine.join(request, to: joined) { [weak self] value, message in
                    Task { @MainActor in
                        guard self?.jobID == id else { return }
                        self?.progress = 0.8 + value * 0.2
                        self?.status = "Joining \(plans.count) loops · \(message)"
                    }
                }
                try Task.checkCancellation()
                guard try SourceIdentity(url: source.url) == source.identity else { throw MediaError.sourceChanged }
                // A part of the name only survives when every loop agrees on it; one clip cannot
                // claim a speed or a turn that only some of the loops inside it were given.
                let speeds = Set(plans.map(\.1.settings.speed))
                let rotations = Set(plans.map(\.1.settings.rotation))
                let published = try OutputPublisher.publish(temporaryURL: joined, sourceURL: source.url,
                                                           cropped: plans.contains { $0.1.settings.cropEnabled }, trimmed: true,
                                                           directory: directory, extension: "mp4",
                                                           speed: speeds.count == 1 ? (speeds.first ?? 1) : 1,
                                                           rotation: rotations.count == 1 ? (rotations.first ?? 0) : 0,
                                                           options: filenameOptions, joined: true)
                result.url = published; results.append(result)
                progress = 1; status = "Saved \(plans.count) loops as one clip in \(directory.lastPathComponent)"
                showReview = true
            } catch { handleJobError(error) }
            finishJob(id)
            schedulePlan(preserveStatus: true)
        }
    }

    /// The joined clip is a single encode, so it takes the best quality any of its loops asked for.
    /// A loop that was going to be copied asked for source quality, the highest there is.
    private func joinQuality(_ plans: [ExportPlan]) -> Quality {
        plans.map { $0.method == .copy ? Quality.high : $0.settings.quality }.min { $0.crf < $1.crf } ?? .balanced
    }

    private func handleJobError(_ error: Error) {
        if error is CancellationError || (error as? MediaError)?.errorDescription == MediaError.cancelled.errorDescription { status = "Cancelled · your edit is preserved" }
        else { errorMessage = error.localizedDescription; status = "Operation failed · your edit is preserved" }
    }
    private func finishJob(_ id: UUID) { guard jobID == id else { return }; jobID = nil; isBusy = false; jobTask = nil }
    func cancel() {
        status = "Cancelling…"; openingTask?.cancel(); jobTask?.cancel(); colorSuggestionTask?.cancel()
        Task { await engine.cancel() }
    }
    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    func shutdown() {
        openingTask?.cancel(); planningTask?.cancel(); thumbnailTask?.cancel(); jobTask?.cancel(); colorSuggestionTask?.cancel()
        pause()
        if let timeObserver { player.removeTimeObserver(timeObserver); self.timeObserver = nil }
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver); self.boundaryObserver = nil }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver); self.endObserver = nil }
        // Removing a monitor releases it, so a second shutdown must not find it here again.
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        scopedURL?.stopAccessingSecurityScopedResource()
        player.replaceCurrentItem(with: nil)
        previews = [:]
        try? FileManager.default.removeItem(at: previewDirectory)
    }
}
