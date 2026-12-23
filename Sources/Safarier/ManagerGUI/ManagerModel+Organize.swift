import Foundation
import SafarierCore

/// Groups, pins, the order of the list, and actions on several environments.
extension ManagerModel {
    var sections: [ProfileSectionContent] { ProfileOrganizer.sections(profiles, groups: groups) }

    func group(_ id: UUID) -> ProfileGroup? { groups.first { $0.id == id } }

    func group(of profile: Profile) -> ProfileGroup? { profile.groupID.flatMap(group) }

    func members(of group: ProfileGroup) -> [Profile] { profiles.filter { $0.groupID == group.id } }

    // MARK: - Selection

    /// The selected environments that are listed right now. A shortcut must not start, stop or delete something that the user
    /// cannot see, however it came to be hidden: by hand, by a search, or because another process filed or renamed it.
    var selectedProfileIDs: Set<UUID> {
        let selected = Set(selectedItems.compactMap { item -> UUID? in if case .profile(let id) = item { return id } else { return nil } })
        return selected.isEmpty ? [] : selected.intersection(listedProfileIDs)
    }

    var isSearching: Bool { !ProfileSearch.isBlank(searchQuery) }

    /// In the order of the list.
    var listedProfileIDs: [UUID] {
        if isSearching { return searchProfiles(searchQuery).map(\.id) }
        let hidden = hiddenProfileIDs
        return sections.flatMap(\.profiles).map(\.id).filter { !hidden.contains($0) }
    }

    /// What a menu or a drag that starts at `id` is about: the whole selection if `id` is part of it.
    func targets(at id: UUID) -> Set<UUID> {
        let selected = selectedProfileIDs
        return selected.contains(id) ? selected : [id]
    }

    func select(_ ids: Set<UUID>) {
        ids.forEach(revealInSidebar)
        selectedItems = Set(ids.map(Selection.profile))
    }

    /// Environments in collapsed groups. Pinned ones are listed above the groups and stay visible.
    var hiddenProfileIDs: Set<UUID> {
        Set(sections.flatMap { content -> [UUID] in
            guard case .group(let id) = content.section, collapsedGroups.contains(id) else { return [] }
            return content.profiles.map(\.id)
        })
    }

    func revealInSidebar(_ id: UUID) {
        if isSearching {
            if listedProfileIDs.contains(id) { return }
            searchQuery = ""
        }
        guard hiddenProfileIDs.contains(id), let group = profile(id)?.groupID else { return }
        setCollapsed(false, groups: [group])
    }

    // MARK: - Changes that can be undone

    /// Runs a change of groups, pins, order or outbounds, and makes it undoable. Returns whether it worked.
    @discardableResult
    func changeMetadata(_ actionName: String, _ body: () throws -> Void) -> Bool {
        do {
            let profiles = try workspace.profiles.all()
            let groups = try workspace.profileGroups.all()
            var failure: Error?
            do { try body() } catch { failure = error }
            // Also after a failure: what was changed before it can be undone.
            let change = MetadataChange(profilesBefore: profiles, profilesAfter: try workspace.profiles.all(),
                                        groupsBefore: groups, groupsAfter: try workspace.profileGroups.all())
            if !change.isEmpty { registerUndo(of: change, nodes: try nodes(of: change.subscriptionsOfChangedOutbounds), actionName) }
            reload()
            if let failure { throw failure }
            return true
        } catch {
            report(L10n.text("「%@」失败", actionName), error)
            return false
        }
    }

    /// `nodes` as they are now: a refresh before the undo can rename them.
    private func registerUndo(of change: MetadataChange, nodes: [UUID: [SubscriptionNode]], _ actionName: String) {
        undoManager?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.revert(change, nodes: nodes, actionName) }
        }
        undoManager?.setActionName(actionName)
    }

    private func nodes(of subscriptions: Set<UUID>) throws -> [UUID: [SubscriptionNode]] {
        guard !subscriptions.isEmpty else { return [:] }
        let records = try workspace.subscriptions.all()
        return subscriptions.reduce(into: [:]) { result, id in result[id] = records.first { $0.id == id }?.nodes ?? [] }
    }

    private func revert(_ change: MetadataChange, nodes then: [UUID: [SubscriptionNode]], _ actionName: String) {
        do {
            let (current, unresolved) = change.following(from: then, to: try nodes(of: Set(then.keys)))
            try workspace.profileGroups.mutateAll(validating: false) { $0 = current.reverted($0) }
            try workspace.profiles.mutateAll(validating: false) { $0 = current.reverted($0) }
            // With the names of then, so that a later refresh is followed from the same point.
            registerUndo(of: change.inverse, nodes: then, actionName)
            let names = profiles.filter { unresolved.contains($0.id) }.map(\.name)
            if !names.isEmpty {
                message = Message(title: actionName, detail: L10n.text("这些环境的出站没有改回，因为订阅里找不到原来的节点：%@", names.joined(separator: ", ")))
            }
        } catch {
            report(L10n.text("「%@」失败", actionName), error)
        }
        reload()
    }

    // MARK: - Groups

    @discardableResult
    func createGroup(name: String, color: ProfileGroupColor, members: Set<UUID>) throws -> ProfileGroup {
        var created: Result<ProfileGroup, Error>?
        changeMetadata(L10n.text("新建组")) {
            created = Result { try workspace.createProfileGroup(name: name, color: color) }
            guard case .success(let group)? = created, !members.isEmpty else { return }
            try applyToRecords(.move(to: group.id), ids: members)
        }
        guard let created else { throw CocoaError(.fileReadUnknown) }
        return try created.get()
    }

    func updateGroup(_ group: ProfileGroup, name: String, color: ProfileGroupColor) throws {
        var failure: Error?
        changeMetadata(L10n.text("编辑组")) {
            do { try workspace.updateProfileGroup(group.id, name: name, color: color) } catch { failure = error }
        }
        if let failure { throw failure }
    }

    func deleteGroup(_ group: ProfileGroup) {
        changeMetadata(L10n.text("删除组")) { try workspace.removeProfileGroup(group.id) }
    }

    func mergeGroup(_ group: ProfileGroup, into target: ProfileGroup) {
        changeMetadata(L10n.text("合并组")) { try workspace.removeProfileGroup(group.id, movingMembersTo: target.id) }
    }

    func canMoveGroup(_ group: ProfileGroup, by offset: Int) -> Bool {
        groups.firstIndex { $0.id == group.id }.map { groups.indices.contains($0 + offset) } ?? false
    }

    func moveGroup(_ group: ProfileGroup, by offset: Int) {
        guard let index = groups.firstIndex(where: { $0.id == group.id }), groups.indices.contains(index + offset) else { return }
        dropGroup(group.id, on: .group(groups[index + offset].id))
    }

    /// A group dropped on a header takes the place of that group. The headers above and below all groups stand for both ends.
    func dropGroup(_ id: UUID, on section: ProfileSection) {
        func moved(_ groups: [ProfileGroup]) -> [ProfileGroup] {
            switch section {
            case .pinned: return ProfileOrganizer.moveGroup(id, before: groups.first?.id, in: groups)
            case .group(let target): return ProfileOrganizer.moveGroup(id, toPlaceOf: target, in: groups)
            case .ungrouped: return ProfileOrganizer.moveGroup(id, in: groups)
            }
        }
        guard moved(groups) != groups else { return }
        changeMetadata(L10n.text("移动组")) {
            try workspace.profileGroups.mutateAll(validating: false) { $0 = moved($0) }
        }
    }

    /// The selected group, or the one all selected environments are in: where a new one most likely belongs.
    var groupOfSelection: ProfileGroup? {
        if let selectedGroup { return group(selectedGroup) }
        let ids = selectedProfileIDs
        let selected = profiles.filter { ids.contains($0.id) }
        guard let group = selected.first.flatMap({ self.group(of: $0) }), selected.allSatisfy({ $0.groupID == group.id }) else { return nil }
        return group
    }

    // MARK: - Order

    func place(_ ids: Set<UUID>, in section: ProfileSection, before anchor: UUID? = nil) {
        guard ProfileOrganizer.move(ids, to: section, before: anchor, in: profiles, groups: groups) != profiles else { return }
        changeMetadata(L10n.text("移动环境")) {
            let groups = try workspace.profileGroups.all()
            try workspace.profiles.mutateAll(validating: false) {
                $0 = ProfileOrganizer.move(ids, to: section, before: anchor, in: $0, groups: groups)
            }
        }
    }

    /// Environments dropped on the list. Dragging one of several selected ones moves them all, as in the Finder.
    func drop(_ dragged: Set<UUID>, in section: ProfileSection, before anchor: UUID? = nil) {
        let selected = selectedProfileIDs
        place(dragged.isDisjoint(with: selected) ? dragged : dragged.union(selected), in: section, before: anchor)
    }

    func canStep(_ ids: Set<UUID>, by offset: Int) -> Bool {
        ProfileOrganizer.step(ids, by: offset, in: profiles, groups: groups) != nil
    }

    func step(_ ids: Set<UUID>, by offset: Int) {
        guard canStep(ids, by: offset) else { return }
        changeMetadata(L10n.text("移动环境")) {
            let groups = try workspace.profileGroups.all()
            try workspace.profiles.mutateAll(validating: false) {
                $0 = ProfileOrganizer.step(ids, by: offset, in: $0, groups: groups) ?? $0
            }
        }
    }

    // MARK: - Several environments at once

    var activity: ProfileActivity {
        ProfileActivity(
            running: running, starting: starting, queued: Set(launchQueue.pending), purging: purging,
            unsaved: Set(profiles.map(\.id).filter(hasUnsavedChanges)),
            brokenOutbound: Set(profiles.filter { profile in
                switch proxyBinding(for: profile) {
                case .missing, .missingNode: return true
                default: return false
                }
            }.map(\.id))
        )
    }

    /// What a question about deleting these environments has to say about their own bookmarks; nil if they have none.
    func bookmarksNote(deleting profiles: [Profile]) -> String? {
        let count = profiles.reduce(0) { $0 + ((try? workspace.bookmarks.tree(.profile($1.id)))?.bookmarks.count ?? 0) }
        guard count > 0 else { return nil }
        return profiles.count == 1
            ? L10n.text("这个环境自己的 %lld 个书签也会删除。要保留的话，先在「书签」窗口里把它们移到所有环境共享的书签。", count)
            : L10n.text("这些环境自己的 %lld 个书签也会删除。要保留的话，先在「书签」窗口里把它们移到所有环境共享的书签。", count)
    }

    func bulkPlan(_ action: BulkAction, for ids: Set<UUID>) -> BulkPlan {
        BulkPlan(action, selection: ids, profiles: sections.flatMap(\.profiles), activity: activity)
    }

    /// One environment is acted on directly, as before. For several, a sheet first shows what will happen.
    func request(_ action: BulkAction, for ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        guard ids.count == 1, let id = ids.first, let profile = self.profile(id) else {
            sheet = .bulk(action, ids)
            return
        }
        switch action {
        case .start: launch(profile)
        case .stop: launchQueue.pending.contains(id) ? cancelQueuedLaunches([id]) : stop(profile)
        case .duplicate: duplicate(profile)
        case .delete:
            if runState(id) == .stopped, !purging.contains(id) { confirmation = .deleteProfile(profile) }
        case .move, .pin, .unpin, .assignProxy, .assignNode: perform(action, on: ids)
        }
    }

    /// Plans again: environments may have been started or changed while the sheet was open.
    func perform(_ action: BulkAction, on ids: Set<UUID>, purgeData: Bool = false) {
        let affected = bulkPlan(action, for: ids).affected
        guard !affected.isEmpty else { return }
        switch action {
        case .start:
            enqueueLaunches(affected.map(\.id))
        case .stop:
            // Out of the queue first, or the freed memory would let the next ones start.
            cancelQueuedLaunches(Set(affected.map(\.id)))
            affected.filter { running.contains($0.id) }.forEach(stop)
        case .duplicate:
            duplicate(affected)
        case .delete:
            delete(affected, purgeData: purgeData)
        case .move, .pin, .unpin, .assignProxy, .assignNode:
            changeMetadata(actionName(action)) { try applyToRecords(action, ids: Set(affected.map(\.id))) }
        }
    }

    private func applyToRecords(_ action: BulkAction, ids: Set<UUID>) throws {
        try workspace.profiles.mutateAll(validating: false) { records in
            for index in records.indices where ids.contains(records[index].id) {
                let changed = action.applied(to: records[index])
                if changed.outbound != records[index].outbound { try changed.validate() }
                records[index] = changed
            }
        }
    }

    private func duplicate(_ originals: [Profile]) {
        var names = Set(profiles.map(\.name))
        var copies = Set<UUID>()
        var failure: (name: String, error: Error)?
        for profile in originals {
            do {
                let copy = try insertCopy(of: profile, existingNames: names)
                names.insert(copy.name)
                copies.insert(copy.id)
            } catch {
                // The next ones would most likely fail for the same reason, such as a full disk.
                failure = (profile.name, error)
                break
            }
        }
        reload()
        if !copies.isEmpty { select(copies) }
        if let failure { report(L10n.text("复制「%@」失败", failure.name), failure.error) }
    }

    private func actionName(_ action: BulkAction) -> String {
        switch action {
        case .start: return L10n.text("启动环境")
        case .stop: return L10n.text("结束运行")
        case .move(nil): return L10n.text("移出组")
        case .move: return L10n.text("移动到组")
        case .pin: return L10n.text("固定环境")
        case .unpin: return L10n.text("取消固定")
        case .assignProxy, .assignNode: return L10n.text("指定代理或节点")
        case .duplicate: return L10n.text("复制环境")
        case .delete: return L10n.text("删除环境")
        }
    }
}
