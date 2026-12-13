import UIKit

/// The reader page menu's "Retranslate this page", only on a page this reader translates (shown, running or failed):
/// a work already in the target language, or translation turned off, offers nothing.
@MainActor
enum ReaderTranslationRetranslate {
    static func actions(page: ReaderTranslationPage?) -> [UIAction] {
        guard ReaderTranslationSettings().automaticallyTranslate, let page,
              page.isPresentingPipeline || page.hasPipelineWork || page.hasFailedPipeline else { return [] }
        let available = page.sourcePage != nil && page.imageView?.image != nil
        return [UIAction(title: NSLocalizedString("RETRANSLATE_PAGE"), image: UIImage(systemName: "arrow.triangle.2.circlepath"),
                         attributes: available ? [] : [.disabled]) { [weak page] _ in
            page?.retranslate()
        }]
    }
}
