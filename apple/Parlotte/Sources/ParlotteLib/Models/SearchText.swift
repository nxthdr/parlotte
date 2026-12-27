import Foundation

extension String {
    /// For comparing what someone typed with a name: ignores case, accents and
    /// character width.
    var foldedForSearch: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
