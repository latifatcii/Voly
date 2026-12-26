import Foundation
import VolyModels

public extension HierarchySnapshot {
    /// Return the matches themselves, even under collapsed branches, in tree order.
    func matchingNodes(_ query: String) -> [ViewNode] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        var result: [ViewNode] = []
        func visit(_ node: ViewNode) {
            if node.className.localizedStandardContains(term)
                || node.accessibilityIdentifier?.localizedStandardContains(term) == true
                || node.label?.localizedStandardContains(term) == true {
                result.append(node)
            }
            node.childrenInline?.forEach(visit)
        }
        for scene in scenes { scene.windowsInline.forEach(visit) }
        return result
    }
}
