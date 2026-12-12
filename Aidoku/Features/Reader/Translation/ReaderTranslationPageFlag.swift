import UIKit

/// The reader page menu's translation actions: "Retranslate this page" and "Flag this page". Flag saves what the
/// reader shows for a page that looks wrong (source image, translated image, a JSON report with the stored
/// translation, model and versions) to Documents/FlaggedPages/<time>-p<page>, to be pulled off the device.
@MainActor
enum ReaderTranslationPageFlag {
    static let directoryName = "FlaggedPages"

    struct Region: Encodable, Equatable {
        let band: Int
        let id: Int
        let source: String
        let translation: String?
        let role: PipelineRole
    }

    struct Report: Encodable {
        let flaggedAt: String
        let appVersion: String?
        let sourceId: String
        let chapterId: String
        let page: Int
        let pageKey: String
        let cacheKey: String?
        let imageWidth: Int
        let imageHeight: Int
        let provider: String
        let model: String
        let sourceLanguage: String
        let targetLanguage: String
        let pipelineVersion: String
        let renderVersion: String
        let regions: [Region]
    }

    /// Both actions, only while translation is on.
    static func actions(page: ReaderTranslationPage?, presenter: UIViewController) -> [UIAction] {
        guard ReaderTranslationSettings().automaticallyTranslate, let page else { return [] }
        let available = page.sourcePage != nil && page.imageView?.image != nil
        let retranslate = UIAction(title: NSLocalizedString("RETRANSLATE_PAGE"), image: UIImage(systemName: "arrow.triangle.2.circlepath"),
                                   attributes: available ? [] : [.disabled]) { [weak page] _ in
            page?.retranslate()
        }
        let flag = UIAction(title: NSLocalizedString("FLAG_PAGE"), image: UIImage(systemName: "flag"),
                            attributes: available ? [] : [.disabled]) { [weak page, weak presenter] _ in
            guard let page, let presenter else { return }
            Task { @MainActor in
                let message: String
                do {
                    message = String(format: NSLocalizedString("FLAG_PAGE_SAVED"), try await flag(page).lastPathComponent)
                } catch {
                    message = error.localizedDescription
                }
                let alert = UIAlertController(title: NSLocalizedString("FLAG_PAGE"), message: message, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: NSLocalizedString("OK"), style: .default))
                presenter.present(alert, animated: true)
            }
        }
        return [retranslate, flag]
    }

    private static func flag(_ page: ReaderTranslationPage) async throws -> URL {
        guard let sourcePage = page.sourcePage, let image = page.imageView?.image else {
            throw ReaderTranslationImageExporter.ExportError.unavailable
        }
        // Freeze what is shown before any await.
        let translated = page.translatedImage, key = page.presentedKey
        let settings = ReaderTranslationSettings()
        var regions: [Region] = []
        if #available(iOS 18.0, *), let key {
            let upright = await Task.detached { ReaderTranslationImagePreparation.uprightSourceImage(image).cgImage }.value
            if let upright {
                let bands = await ReaderTranslationPipelineService.shared.storedTranslation(cacheKey: key, source: upright)
                regions = bands.enumerated().flatMap { band, rows in
                    rows.map { Region(band: band, id: $0.id, source: $0.sourceText, translation: $0.translation, role: $0.role) }
                }
            }
        }
        let config = settings.configuration
        let now = Date()
        let report = Report(
            flaggedAt: ISO8601DateFormatter().string(from: now),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
            sourceId: sourcePage.sourceId, chapterId: sourcePage.chapterId, page: sourcePage.index + 1,
            pageKey: sourcePage.translationCacheKey, cacheKey: key,
            imageWidth: Int(image.size.width * image.scale), imageHeight: Int(image.size.height * image.scale),
            provider: config.provider.rawValue, model: config.model,
            sourceLanguage: settings.sourceLanguage, targetLanguage: settings.targetLanguage,
            pipelineVersion: pipelineVersion.pipeline, renderVersion: pipelineVersion.render, regions: regions)
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(directoryName, isDirectory: true)
        return try save(source: image, translated: translated, report: report, under: root, at: now)
    }

    private static var pipelineVersion: (pipeline: String, render: String) {
        guard #available(iOS 18.0, *) else { return ("", "") }
        return (ReaderTranslationPipelineService.version, ReaderTranslationPipelineService.renderVersion)
    }

    /// Writes source.png, translated.jpg (when shown) and report.json into a new folder under `root`.
    nonisolated static func save(source: UIImage, translated: UIImage?, report: Report, under root: URL, at date: Date) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let folder = root.appendingPathComponent("\(formatter.string(from: date))-p\(report.page)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let png = source.pngData() else { throw ReaderTranslationImageExporter.ExportError.renderFailed }
        try png.write(to: folder.appendingPathComponent("source.png"))
        if let data = translated?.jpegData(compressionQuality: 0.9) {
            try data.write(to: folder.appendingPathComponent("translated.jpg"))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(report).write(to: folder.appendingPathComponent("report.json"))
        return folder
    }
}
