import Foundation

public struct WorkspaceCategory: Codable, Equatable, Identifiable, Sendable {
    public enum ID: Codable, Hashable, Sendable {
        case standard
        case custom(UUID)
    }

    public static let standard = Self(id: .standard, name: String(localized: "默认"))

    public let id: ID
    public let name: String
}

public struct WorkspaceSidebarLayout: Codable, Equatable, Sendable {
    public enum Placement: Equatable, Sendable {
        case before, after

        public init?(sourceIndex: Int, targetIndex: Int) {
            guard sourceIndex != targetIndex else { return nil }
            self = sourceIndex < targetIndex ? .after : .before
        }

        public func insertionIndex(relativeTo targetIndex: Int) -> Int {
            targetIndex + (self == .after ? 1 : 0)
        }
    }

    public private(set) var order: [String] = []
    public private(set) var collapsed: Set<String> = []
    public private(set) var categories: [WorkspaceCategory] = [.standard]
    public private(set) var collapsedCategories: Set<WorkspaceCategory.ID> = []
    private var assignments: [String: WorkspaceCategory.ID] = [:]

    private enum CodingKeys: String, CodingKey {
        case order, collapsed, categories, collapsedCategories, assignments
    }

    public init() {}

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        order = try values.decode([String].self, forKey: .order)
        collapsed = try values.decode(Set<String>.self, forKey: .collapsed)
        categories = try values.decodeIfPresent([WorkspaceCategory].self, forKey: .categories) ?? [.standard]
        collapsedCategories = try values.decodeIfPresent(Set<WorkspaceCategory.ID>.self, forKey: .collapsedCategories)
            ?? []
        assignments = try values.decodeIfPresent([String: WorkspaceCategory.ID].self, forKey: .assignments) ?? [:]

        var known: Set<WorkspaceCategory.ID> = []
        categories = categories.filter { known.insert($0.id).inserted }
            .map { $0.id == .standard ? .standard : $0 }
        if !known.contains(.standard) {
            categories.insert(.standard, at: 0)
            known.insert(.standard)
        }
        assignments = assignments.filter { known.contains($0.value) && $0.value != .standard }
        collapsedCategories.formIntersection(known)
    }

    public func arranged(_ directories: [SessionCatalog.Directory]) -> [SessionCatalog.Directory] {
        var remaining = Dictionary(uniqueKeysWithValues: directories.map { ($0.id, $0) })
        let ordered = order.compactMap { remaining.removeValue(forKey: $0) }
        return ordered + directories.filter { remaining[$0.id] != nil }
    }

    public mutating func appendNewWorkspaces(_ visibleIDs: [String]) {
        guard !order.isEmpty else { return }
        var saved = Set(order)
        order.append(contentsOf: visibleIDs.filter { saved.insert($0).inserted })
    }

    public mutating func toggle(_ workspaceID: String) {
        if !collapsed.insert(workspaceID).inserted {
            collapsed.remove(workspaceID)
        }
    }

    public mutating func expand(_ workspaceID: String) {
        collapsed.remove(workspaceID)
    }

    public func categoryID(for workspaceID: String) -> WorkspaceCategory.ID {
        assignments[workspaceID] ?? .standard
    }

    public func categoryName(for workspaceID: String) -> String {
        categories.first { $0.id == categoryID(for: workspaceID) }?.name ?? WorkspaceCategory.standard.name
    }

    public func availableCategoryName(_ name: String, excluding categoryID: WorkspaceCategory.ID? = nil) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !categories.contains(where: {
                  $0.id != categoryID && $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
              }) else {
            return nil
        }
        return trimmed
    }

    public mutating func createCategory(
        named name: String, assigning workspaceID: String, in directories: [SessionCatalog.Directory]
    ) {
        guard let name = availableCategoryName(name), directories.contains(where: { $0.id == workspaceID }) else {
            return
        }
        let category = WorkspaceCategory(id: .custom(UUID()), name: name)
        categories.append(category)
        assign(workspaceID, to: category.id, in: directories)
    }

    public mutating func renameCategory(_ id: WorkspaceCategory.ID, to name: String) {
        guard id != .standard, let index = categories.firstIndex(where: { $0.id == id }),
              let name = availableCategoryName(name, excluding: id) else { return }
        categories[index] = WorkspaceCategory(id: id, name: name)
    }

    public mutating func assign(
        _ workspaceID: String, to categoryID: WorkspaceCategory.ID, in directories: [SessionCatalog.Directory]
    ) {
        guard categoryID != self.categoryID(for: workspaceID),
              categories.contains(where: { $0.id == categoryID }),
              directories.contains(where: { $0.id == workspaceID }) else { return }
        // One saved order suffices. Each category displays its own subset.
        let saved = Set(order)
        order.append(contentsOf: directories.map(\.id).filter { !saved.contains($0) })
        order.removeAll { $0 == workspaceID }
        order.append(workspaceID)
        assignments[workspaceID] = categoryID == .standard ? nil : categoryID
    }

    public mutating func toggleCategory(_ id: WorkspaceCategory.ID) {
        if !collapsedCategories.insert(id).inserted {
            collapsedCategories.remove(id)
        }
    }

    public mutating func expandCategory(containing workspaceID: String) {
        collapsedCategories.remove(categoryID(for: workspaceID))
    }

    public mutating func moveCategory(
        _ source: WorkspaceCategory.ID, to target: WorkspaceCategory.ID, placement: Placement
    ) {
        guard let (from, destination) = categoryMove(source, to: target, placement: placement) else { return }
        let category = categories.remove(at: from)
        categories.insert(category, at: destination)
    }

    public func canMoveCategory(_ source: WorkspaceCategory.ID, to target: WorkspaceCategory.ID, placement: Placement) -> Bool {
        categoryMove(source, to: target, placement: placement) != nil
    }

    private func categoryMove(
        _ source: WorkspaceCategory.ID, to target: WorkspaceCategory.ID, placement: Placement
    ) -> (from: Int, destination: Int)? {
        guard source != target, let from = categories.firstIndex(where: { $0.id == source }),
              let to = categories.firstIndex(where: { $0.id == target }) else { return nil }
        let boundary = placement.insertionIndex(relativeTo: to)
        guard boundary != from, boundary != from + 1 else { return nil }
        return (from, boundary > from ? boundary - 1 : boundary)
    }

    public mutating func move(
        _ source: String,
        to target: String,
        placement requestedPlacement: Placement? = nil,
        in directories: [SessionCatalog.Directory]
    ) {
        let category = categoryID(for: source)
        guard categoryID(for: target) == category else { return }
        let displayed = arranged(directories).map(\.id)
        let siblings = displayed.filter { categoryID(for: $0) == category }
        guard let from = siblings.firstIndex(of: source), let to = siblings.firstIndex(of: target),
              from != to, let placement = requestedPlacement ?? Placement(sourceIndex: from, targetIndex: to) else {
            return
        }
        let boundary = placement.insertionIndex(relativeTo: to)
        guard boundary != from, boundary != from + 1 else { return }

        let saved = Set(order)
        var reordered = order + displayed.filter { !saved.contains($0) }
        reordered.removeAll { $0 == source }
        guard let targetIndex = reordered.firstIndex(of: target) else { return }
        reordered.insert(source, at: placement.insertionIndex(relativeTo: targetIndex))
        order = reordered
    }
}
