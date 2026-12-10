import Foundation

/// The user's order of tool rows (overview cards and the panel sidebar), set
/// by dragging on the overview. Stored as `ProviderID.storageKey`s; a provider
/// missing from the saved list (new account, newly installed tool) keeps its
/// default place relative to the others, after every saved one.
enum ProviderOrder {
    static func apply(_ savedKeys: [String], to providers: [ProviderID]) -> [ProviderID] {
        guard !savedKeys.isEmpty else { return providers }
        let rank = Dictionary(savedKeys.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return providers.enumerated().sorted { lhs, rhs in
            switch (rank[lhs.element.storageKey], rank[rhs.element.storageKey]) {
            case let (l?, r?): return l < r
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    /// The order after dropping `dragged` on `target`'s place: the dragged
    /// row takes the target's slot and the rows between shift by one.
    static func moving(_ dragged: ProviderID, onto target: ProviderID, in order: [ProviderID]) -> [ProviderID] {
        guard dragged != target,
              let from = order.firstIndex(of: dragged),
              let to = order.firstIndex(of: target) else { return order }
        var result = order
        result.remove(at: from)
        result.insert(dragged, at: to)
        return result
    }
}
