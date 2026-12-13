import UIKit

/// The translation presentation of one reader image view: a pipeline page bitmap above the source image.
@MainActor
final class ReaderTranslationPage {
    static let sourceImageReady = Notification.Name("Reader.translation.sourceImageReady")
    static func sourceDidLoad(_ image: UIImage, page: Page) {
        guard page.translationSourceRect == nil || page.translationSourceRect == CGRect(x: 0, y: 0, width: 1, height: 1) else { return }
        NotificationCenter.default.post(name: sourceImageReady, object: nil)
    }
    static let imageChanged = Notification.Name("Reader.translation.imageChanged")
    static let stageChanged = Notification.Name("Reader.translation.stageChanged")
    weak var imageView: UIImageView?
    var sourcePage: Page? {
        didSet {
            if oldValue != nil, oldValue?.translationCacheKey != sourcePage?.translationCacheKey ||
                oldValue?.translationSourceRect != sourcePage?.translationSourceRect ||
                oldValue?.translationSplitSource != sourcePage?.translationSplitSource {
                reset()
            }
            diagnosticContext = sourcePage.map { ReaderTranslationDiagnostics.makeContext(pageKey: $0.translationCacheKey) }
        }
    }
    private var diagnosticContext: ReaderTranslationDiagnostics.Context?
    private var generation = UUID()
    private var cachedOverlay: ReaderTranslationCachedPageView?
    private var pipelineTask: Task<Void, Never>? {
        didSet { if pipelineTask == nil { waitingStage = nil } }
    }
    /// Where this page's own translation is while the reader waits for it (nil once presented, failed or left).
    private(set) var waitingStage: PipelinePageStage? {
        didSet { if waitingStage != oldValue { NotificationCenter.default.post(name: Self.stageChanged, object: self) } }
    }
    /// "Retranslate this page": the next run reads no cache.
    private var refreshRequested = false
    private var pipelineIdentity: String?
    private weak var pipelineSource: UIImage?
    private var pipelineFailed = false
    private(set) var isPresentingPipeline = false
    var hasPipelineWork: Bool { pipelineTask != nil }
    var hasFailedPipeline: Bool { pipelineFailed }

    /// Live pages, so a page finished by look-ahead attaches before it turns or scrolls into view.
    private static let live = NSHashTable<ReaderTranslationPage>.weakObjects()
    /// Bumped whenever a finished page becomes presentable; a view that probed the cache earlier probes again.
    static var finishedGeneration = 0

    init(imageView: UIImageView) {
        self.imageView = imageView
        Self.live.add(self)
    }

    deinit { pipelineTask?.cancel() }

    func reset() {
        generation = UUID()
        cancelPipelineWork()
        releaseOverlay()
    }

    private func releaseOverlay() {
        cachedOverlay?.removeFromSuperview()
        cachedOverlay = nil
        isPresentingPipeline = false
        if pipelineTask == nil {
            pipelineIdentity = nil
            pipelineFailed = false
        }
    }

    /// The pipeline cache key of the presented translation.
    var presentedKey: String? { isPresentingPipeline ? pipelineIdentity : nil }

    /// Only a presented pipeline page bitmap can be saved.
    var translatedImage: UIImage? { isPresentingPipeline ? cachedOverlay?.snapshotImage : nil }

    /// Called inside the loader's synchronous source + presentation commit.
    func displayLoadedImage(_ prepared: ReaderTranslationPreparedImage) {
        guard !Task.isCancelled, let source = imageView?.image, prepared.isCurrent(for: source),
              let key = prepared.pipelineCacheKey else { return }
        displayLoadedPipeline(prepared.image, key: key, source: source, settings: prepared.settings)
    }
}

// MARK: - Pipeline presentation

extension ReaderTranslationPage {
    /// Starts (or keeps) translation of the displayed image; a failure waits for `retryPipeline()`.
    func processPipeline(settings: ReaderTranslationSettings, persistsCache: Bool,
                   onPresented: @escaping @MainActor () -> Void,
                   onFailure: @escaping @MainActor (Error) -> Void) {
        guard #available(iOS 18.0, *), let imageView, let image = imageView.image, let sourcePage else { return }
        let crop = sourcePage.translationSourceRect ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let key = ReaderTranslationPipelineService.cacheKey(page: sourcePage.translationCacheKey, crop: crop, settings: settings)
        if pipelineIdentity == key, pipelineSource === image {
            if isPresentingPipeline {
                cachedOverlay?.setPresentationHidden(!settings.overlay.visible)
                // Already translated when it became visible (cache or look-ahead): no wait.
                ReaderTranslationDiagnostics.record("pipeline_visible_ready", page: sourcePage.index + 1, elapsedMilliseconds: 0, outcome: 2)
            }
            return
        }
        begin(key: key, source: image)
        // A retranslate stays requested until its run is presented: a run cancelled or left does not lose it.
        let issued = generation, refresh = refreshRequested
        let visibleStart = ProcessInfo.processInfo.systemUptime
        pipelineTask = Task { [weak self] in
            do {
                let pixels = await Task.detached(priority: .userInitiated) {
                    ReaderTranslationImagePreparation.uprightSourceImage(image).cgImage
                }.value
                try Task.checkCancellation()
                guard let pixels else { throw NativeCoreMLDetectorError.imageConversionFailed }
                // A tall page shows each band as it finishes; a partial page is never "presented" (it is redone if left).
                let output = try await ReaderTranslationPipelineService.shared.translatePage(
                    pixels, cacheKey: key, persists: persistsCache, settings: settings, priority: .foreground, refresh: refresh,
                    partial: { [weak self] partial in
                        await self?.displayPartial(partial, issued: issued, key: key, source: image, settings: settings)
                    }, stage: { [weak self] stage in
                        Task { @MainActor in self?.advance(to: stage, issued: issued) }
                    })
                try Task.checkCancellation()
                guard let self, generation == issued, pipelineIdentity == key, self.imageView?.image === image else { return }
                pipelineTask = nil
                if let timings = output.timings {
                    ReaderTranslationDiagnostics.record("pipeline_page", page: sourcePage.index + 1,
                        elapsedMilliseconds: timings.stages[TranslationPipeline.Stage.nonLLM])
                    for (stage, ms) in timings.stages {
                        ReaderTranslationDiagnostics.record("stage_" + stage, page: sourcePage.index + 1, elapsedMilliseconds: ms)
                    }
                }
                // Visible request to presented bitmap: the wait a reader actually sees (0 work = cache/look-ahead join).
                ReaderTranslationDiagnostics.record("pipeline_visible_ready", page: sourcePage.index + 1,
                    elapsedMilliseconds: (ProcessInfo.processInfo.systemUptime - visibleStart) * 1000,
                    outcome: output.timings == nil ? 1 : 0)
                if refresh { refreshRequested = false }
                displayPipeline(UIImage(cgImage: output.image, scale: image.scale, orientation: .up), source: image, settings: settings)
                onPresented()
            } catch {
                guard let self, generation == issued, pipelineIdentity == key else { return }
                pipelineTask = nil
                guard !(error is CancellationError) else {
                    pipelineIdentity = nil
                    return
                }
                pipelineFailed = true
                onFailure(error)
            }
        }
    }

    /// Stages only move forward: a tall page shows its furthest band.
    private func advance(to stage: PipelinePageStage, issued: UUID) {
        guard generation == issued, pipelineTask != nil, !isPresentingPipeline else { return }
        waitingStage = max(waitingStage ?? stage, stage)
    }

    private func displayPartial(_ partial: CGImage, issued: UUID, key: String, source: UIImage, settings: ReaderTranslationSettings) {
        guard generation == issued, pipelineIdentity == key, imageView?.image === source else { return }
        displayPipeline(UIImage(cgImage: partial, scale: source.scale, orientation: .up), source: source, settings: settings)
        isPresentingPipeline = false
    }

    /// For a page leaving the viewport: a finished presentation stays attached.
    func cancelPipelineWork() {
        guard let pipelineTask else { return }
        pipelineTask.cancel()
        self.pipelineTask = nil
        if !isPresentingPipeline, !pipelineFailed { pipelineIdentity = nil }
    }

    /// Removes the pipeline presentation and any pending pipeline work.
    func hidePipeline() {
        guard isPresentingPipeline || pipelineTask != nil || pipelineIdentity != nil else { return }
        reset()
        pipelineIdentity = nil
        pipelineFailed = false
    }

    /// Drops this page's translation and runs it again without the memory or disk cache; the coordinator
    /// starts it on the next sync.
    func retranslate() {
        guard sourcePage != nil, imageView?.image != nil else { return }
        hidePipeline()
        refreshRequested = true
        NotificationCenter.default.post(name: Self.imageChanged, object: nil)
    }

    func retryPipeline() {
        guard pipelineFailed else { return }
        pipelineFailed = false
        pipelineIdentity = nil
    }

    /// A cached pipeline bitmap attached in the loader's source commit; a later `processPipeline` is then free.
    private func displayLoadedPipeline(_ output: UIImage, key: String, source: UIImage, settings: ReaderTranslationSettings) {
        // A page waiting for its retranslate shows no cached (old) translation.
        guard !refreshRequested else { return }
        if isPresentingPipeline, pipelineIdentity == key, pipelineSource === source {
            cachedOverlay?.setPresentationHidden(!settings.overlay.visible)
            return
        }
        begin(key: key, source: source)
        displayPipeline(output, source: source, settings: settings)
    }

    /// Attaches a page finished by look-ahead to every live view showing its source.
    static func presentFinished(_ output: CGImage, key: String, settings: ReaderTranslationSettings) {
        finishedGeneration &+= 1
        for page in live.allObjects {
            // A page with its own pipeline task joins the same computation and presents it itself.
            guard page.pipelineTask == nil, !page.refreshRequested, !(page.isPresentingPipeline && page.pipelineIdentity == key),
                  let source = page.imageView?.image, let sourcePage = page.sourcePage, fits(output, source: source),
                  ReaderTranslationPipelineService.cacheKey(page: sourcePage.translationCacheKey,
                      crop: sourcePage.translationSourceRect ?? ReaderTranslationSplitGeometry.unit, settings: settings) == key
            else { continue }
            ReaderTranslationDiagnostics.record("pipeline_lookahead_attached", page: sourcePage.index + 1)
            page.displayLoadedPipeline(UIImage(cgImage: output, scale: source.scale, orientation: .up),
                                 key: key, source: source, settings: settings)
        }
    }

    /// A pipeline bitmap is the upright source: it must match the source's pixel size.
    static func fits(_ output: CGImage, source image: UIImage) -> Bool {
        let upright = [.up, .upMirrored, .down, .downMirrored].contains(image.imageOrientation)
        let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let expected = upright ? pixelSize : CGSize(width: pixelSize.height, height: pixelSize.width)
        return abs(CGFloat(output.width) - expected.width) <= 1 && abs(CGFloat(output.height) - expected.height) <= 1
    }

    private func begin(key: String, source: UIImage) {
        reset()
        pipelineIdentity = key
        pipelineSource = source
        pipelineFailed = false
    }

    private func displayPipeline(_ output: UIImage, source: UIImage, settings: ReaderTranslationSettings) {
        let identity = pipelineIdentity
        if let imageView {
            releaseOverlay()
            let canvas = ReaderTranslationCachedPageView()
            canvas.snapshotImage = output
            canvas.frame = imageView.bounds
            canvas.contentMode = imageView.contentMode
            canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            canvas.setPresentationHidden(!settings.overlay.visible)
            canvas.accessibilityIdentifier = "reader.translation.cachedOverlay"
            if imageView.bounds.width <= 0 || imageView.bounds.height <= 0 {
                ReaderTranslationDiagnostics.record("bitmap_attached_before_layout", context: diagnosticContext)
            }
            cachedOverlay = canvas
            imageView.insertSubview(canvas, at: 0)
            ReaderTranslationDiagnostics.record("visible_bitmap_attached", count: Int(imageView.bounds.width),
                                                code: Int(imageView.bounds.height), context: diagnosticContext)
        }
        pipelineIdentity = identity
        pipelineSource = source
        isPresentingPipeline = true
    }
}

@MainActor private final class ReaderTranslationCachedPageView: UIImageView {
    var snapshotImage: UIImage?

    func setPresentationHidden(_ hidden: Bool) {
        isHidden = hidden
        if image !== snapshotImage { image = snapshotImage }
    }
}
