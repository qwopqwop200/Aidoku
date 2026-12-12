import UIKit

/// The reader page menu's "Retranslate this page", only while translation is on.
@MainActor
enum ReaderTranslationRetranslate {
    static func actions(page: ReaderTranslationPage?) -> [UIAction] {
        guard ReaderTranslationSettings().automaticallyTranslate, let page else { return [] }
        let available = page.sourcePage != nil && page.imageView?.image != nil
        return [UIAction(title: NSLocalizedString("RETRANSLATE_PAGE"), image: UIImage(systemName: "arrow.triangle.2.circlepath"),
                         attributes: available ? [] : [.disabled]) { [weak page] _ in
            page?.retranslate()
        }]
    }
}
