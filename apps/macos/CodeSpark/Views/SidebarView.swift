import AppKit
import SwiftUI

struct SidebarView: View {
    @ObservedObject var model: AppModel
    var onToggleSidebar: () -> Void
    @State private var editingProjectID: String?
    @State private var editProjectName = ""
    @State private var pendingDeleteProjectID: String?
    @State private var showDeleteConfirmation = false
    @State private var showHotkeys = false
    @State private var hotkeyMonitor: Any?
    @State private var returnKeyMonitor: Any?
    @State private var sshHost = ""
    @State private var sshUser = ""
    @State private var sshPort = ""
    @State private var sshRemotePath = ""
    @State private var changeFolderProjectID: String?
    @State private var changeFolderPath = ""
    /// Where a dragged row would land right now — nil when nothing is over the list.
    @State private var dropTarget: ProjectDropTarget?
    /// The row a dragged *tab* is over — a project id or a worktree path.
    /// Only rows on the tab's host ever set it, so lighting up is the offer.
    @State private var sessionDropRowID: String?
    @State private var autoscroller = SidebarDragAutoscroller()

    /// Whether the drag in flight carries a tab. A hover cannot read the
    /// payload — only the drop can — but the highlight must choose between
    /// the reorder line and the refile ring before then, and the drag
    /// pasteboard already knows what it holds.
    private var dragIsTab: Bool {
        NSPasteboard(name: .drag).types?.contains { $0.rawValue == "public.json" } == true
    }
    @State private var pendingRemoveWorktree: WorktreeRemoval?
    @State private var groupNaming: GroupNaming?
    @State private var groupName = ""

    /// A group name being asked for: a new group for a project, or a rename.
    private enum GroupNaming: Identifiable {
        case create(projectID: String)
        case rename(groupID: String)

        var id: String {
            switch self {
            case .create(let projectID): "create:" + projectID
            case .rename(let groupID): "rename:" + groupID
            }
        }
    }

    /// A worktree the user asked to remove, held until they confirm. Carries its
    /// project because the row may belong to one that is not selected.
    private struct WorktreeRemoval: Identifiable {
        let projectID: String
        let path: String
        let branch: String
        var id: String { path }
    }



    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The list has to know how tall its viewport is: the drop target for
            // "move to the end" is the empty space under the last row, and empty
            // space only exists once the content is stretched to fill.
            GeometryReader { proxy in
            ScrollViewReader { scroller in
            ScrollView {
                if model.projects.isEmpty {
                    VStack(spacing: 12) {
                        Spacer().frame(height: 40)
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 28))
                            .foregroundStyle(.tertiary)
                        Text("Open a project folder\nto get started")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Add Project...") {
                            sshHost = ""; sshUser = ""; sshPort = ""; sshRemotePath = ""
                            model.showNewProjectSheet = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity)
                }
                LazyVStack(alignment: .leading, spacing: 3) {
                    // One pass for the whole list, bound once per body — not a
                    // computed property read again per row per field, which is
                    // what made drawing N projects regroup every project's
                    // sessions N times over, on every `@Published` change.
                    let sections = model.sidebarSections
                    // Bound once with the groups, same rule: eligibility is per
                    // drag source (the on-screen project), not per row.
                    let sessionDropEligible = model.sessionDropEligibleProjectIDs
                    // Headers and project rows side by side at the top level:
                    // `scrollTo` resolves a project id only while its row is a
                    // top-level item — nested under a header, a digit would
                    // land on a row it can no longer bring into view.
                    ForEach(SidebarItem.items(sections)) { item in
                        switch item {
                        case .header(let group, let count):
                            groupHeader(group, projectCount: count,
                                        isFirst: group.id == sections.first?.group?.id)
                        case .project(let group):
                            projectRows(group, sessionDropEligible: sessionDropEligible)
                        case .shelf(let section):
                            ShelfSidebarHeader(count: section.shelvedCount,
                                               isOpen: section.isShelfOpen)
                                .contentShape(Rectangle())
                                .onTapGesture { model.toggleShelf(id: section.shelfID) }
                        }
                    }

                    // Past the last row there is nothing to sit in front of, so
                    // the end of the list needs a target of its own — all of the
                    // empty space under the list, not a strip you have to aim at.
                    if !model.projects.isEmpty {
                        Color.clear
                            .frame(minHeight: 24, maxHeight: .infinity)
                            .overlay(alignment: .top) {
                                DropInsertionLine(isShowing: dropTarget == .end)
                            }
                            .dropDestination(for: String.self) { droppedIDs, _ in
                                dropTarget = nil
                                guard let draggedID = droppedIDs.first else { return false }
                                model.moveProject(id: draggedID, to: .end)
                                return true
                            } isTargeted: { targeted in
                                // A dragged tab has no business past the last row;
                                // promising it a landing line would be a lie.
                                if targeted, !dragIsTab {
                                    dropTarget = .end
                                } else if dropTarget == .end {
                                    dropTarget = nil
                                }
                            }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 8)
                // Fills the viewport when the list is shorter, so the space under
                // the last row belongs to the list — and is a drop target.
                .frame(minHeight: proxy.size.height, alignment: .top)
                .background(EnclosingScrollViewReader { autoscroller.scrollView = $0 })
            }
            // A row lighting up is the one sign a drag is over the list.
            .onChange(of: dropTarget != nil || sessionDropRowID != nil) { _, dragging in
                if dragging { autoscroller.begin() }
            }
            .onAppear {
                hotkeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                    showHotkeys = event.modifierFlags.contains(.command)
                    return event
                }
                // Not a menu shortcut: a bare Return in the table would take the
                // key from every terminal and text field in the app. The monitor
                // hands it back untouched unless the sidebar is the only thing
                // that could be listening.
                returnKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    guard sidebarReturnOpensSessionChooser(
                        keyCode: event.keyCode,
                        modifiers: event.modifierFlags,
                        hasActiveSession: model.activeSessionID != nil,
                        hasSheet: NSApp.keyWindow?.attachedSheet != nil
                            || model.pendingWorkspaceRecoveryProjectID != nil,
                        hasSelectedProject: model.selection.id != nil
                    ) else { return event }
                    model.presentSessionChooser()
                    return nil
                }
            }
            .onDisappear {
                for monitor in [hotkeyMonitor, returnKeyMonitor].compactMap({ $0 }) {
                    NSEvent.removeMonitor(monitor)
                }
                hotkeyMonitor = nil
                returnKeyMonitor = nil
            }
            // A `Cmd` digit lands somewhere that may be scrolled out of view.
            // Only the digits set this — a click aims at a visible row.
            //
            // Two steps, because the landed row can be a worktree row: a nested
            // `ForEach` inside a `LazyVStack` item that has scrolled far enough
            // away was never built, and `scrollTo` on its id silently matches
            // nothing (measured). The project row is a top-level id and always
            // resolves — go there first, then refine once the group exists.
            .onChange(of: model.sidebarScrollRequest) { _, request in
                guard let request else { return }
                withAnimation { scroller.scrollTo(request.projectID) }
                guard request.rowID != request.projectID else { return }
                DispatchQueue.main.async {
                    withAnimation { scroller.scrollTo(request.rowID) }
                }
            }
            } // ScrollViewReader
            } // GeometryReader

            Divider().background(AppTheme.divider)
            HStack {
                Text("\(model.projects.count) project\(model.projects.count == 1 ? "" : "s")")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(AppTheme.sidebarBackground)
        .confirmationDialog(
            "Remove worktree \(pendingRemoveWorktree?.branch ?? "")?",
            isPresented: Binding(
                get: { pendingRemoveWorktree != nil },
                set: { if !$0 { pendingRemoveWorktree = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let removal = pendingRemoveWorktree {
                    Task {
                        // The removal reads the selected project, and the row may
                        // belong to another one — so it must not run if getting
                        // there was overtaken and some other project is selected.
                        guard await model.selectWorktree(projectID: removal.projectID,
                                                         path: removal.path) else { return }
                        await model.removeWorktree(path: removal.path)
                    }
                }
                pendingRemoveWorktree = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoveWorktree = nil }
        } message: {
            if let removal = pendingRemoveWorktree {
                Text(model.removeWorktreeMessage(path: removal.path))
            }
        }
        .confirmationDialog(
            "Delete project?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let id = pendingDeleteProjectID {
                    Task { await model.deleteProject(id: id) }
                }
                pendingDeleteProjectID = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteProjectID = nil
            }
        } message: {
            if let id = pendingDeleteProjectID,
               let proj = model.projects.first(where: { $0.id == id }) {
                Text(model.deleteProjectMessage(name: proj.name))
            }
        }
        .sheet(isPresented: .init(
            get: { editingProjectID != nil },
            set: { if !$0 { editingProjectID = nil } }
        )) {
            RenameProjectSheet(
                name: $editProjectName,
                onRename: {
                    if let id = editingProjectID, !editProjectName.isEmpty {
                        Task { await model.renameProject(id: id, newName: editProjectName) }
                    }
                    editingProjectID = nil
                },
                onCancel: { editingProjectID = nil }
            )
        }
        .sheet(item: $groupNaming) { naming in
            let isNew = if case .create = naming { true } else { false }
            RenameProjectSheet(
                name: $groupName,
                title: isNew ? "New Group" : "Rename Group",
                placeholder: "Group name",
                actionLabel: isNew ? "Create" : "Rename",
                onRename: {
                    let name = groupName.trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty {
                        switch naming {
                        case .create(let projectID): model.createGroup(named: name, with: projectID)
                        case .rename(let groupID): model.renameGroup(id: groupID, to: name)
                        }
                    }
                    groupNaming = nil
                },
                onCancel: { groupNaming = nil }
            )
        }
        .sheet(isPresented: .init(
            get: { changeFolderProjectID != nil },
            set: { if !$0 { changeFolderProjectID = nil } }
        )) {
            if let projectID = changeFolderProjectID,
               let project = model.projects.first(where: { $0.id == projectID }),
               let info = SSHConnectionInfo(uri: project.path) {
                ChangeRemoteFolderSheet(
                    host: info.displayLabel,
                    remotePath: $changeFolderPath,
                    sshInfo: info,
                    onSave: {
                        let updatedInfo = SSHConnectionInfo(
                            host: info.host,
                            user: info.user,
                            port: info.port,
                            remotePath: changeFolderPath.isEmpty ? nil : changeFolderPath
                        )
                        Task {
                            await model.updateProjectPath(id: projectID, newPath: updatedInfo.uri)
                        }
                        changeFolderProjectID = nil
                    },
                    onCancel: { changeFolderProjectID = nil }
                )
            }
        }
        .sheet(isPresented: $model.showNewProjectSheet) {
            NewProjectSheet(
                onChooseLocal: {
                    model.showNewProjectSheet = false
                    Task { await model.createProjectFromFolder() }
                },
                onCancel: { model.showNewProjectSheet = false },
                host: $sshHost,
                user: $sshUser,
                port: $sshPort,
                remotePath: $sshRemotePath,
                onCreateRemote: {
                    let info = SSHConnectionInfo(
                        host: sshHost,
                        user: sshUser.isEmpty ? nil : sshUser,
                        port: Int(sshPort),
                        remotePath: sshRemotePath.isEmpty ? nil : sshRemotePath
                    )
                    model.showNewProjectSheet = false
                    Task {
                        await model.createProject(
                            name: info.projectName,
                            path: info.uri,
                            transport: "ssh"
                        )
                    }
                }
            )
        }
    }

    /// A project row and whatever worktree rows it has open under it.
    @ViewBuilder
    private func projectRows(_ group: SidebarProjectGroup,
                             sessionDropEligible: Set<String>) -> some View {
        let project = group.project
        let groupID = model.projectGroups.groupID(of: project.id)
        VStack(alignment: .leading, spacing: 3) {
            ProjectSidebarRow(
                project: project,
                isSelected: group.isSelected,
                status: group.status,
                infoLine: group.infoLine,
                hotkeyIndex: showHotkeys ? group.hotkeyIndex : nil,
                sessionCount: group.sessionCount,
                isShelved: group.isShelved
            )
            .contentShape(Rectangle())
            .help(group.hoverPath)
            .overlay(alignment: .top) {
                DropInsertionLine(isShowing: dropTarget == .before(project.id))
            }
            .draggable(project.id)
            .dropDestination(for: ProjectRowDrop.self) { drops, _ in
                dropTarget = nil
                sessionDropRowID = nil
                switch drops.first {
                case .projectRow(let draggedID):
                    model.moveProject(id: draggedID, to: .before(project.id))
                    return true
                case .tab(let sessionID):
                    // No worktree named: the project row means main.
                    guard sessionDropEligible.contains(project.id) else { return false }
                    Task {
                        await model.dropSession(
                            sessionID: sessionID,
                            onProjectID: project.id,
                            workspacePath: nil
                        )
                    }
                    return true
                case nil:
                    return false
                }
            } isTargeted: { targeted in
                // Nothing else can clear these: the row that loses
                // the pointer is the one that reports leaving.
                if targeted {
                    if dragIsTab {
                        if sessionDropEligible.contains(project.id) {
                            sessionDropRowID = project.id
                        }
                    } else {
                        dropTarget = .before(project.id)
                    }
                } else {
                    if dropTarget == .before(project.id) { dropTarget = nil }
                    if sessionDropRowID == project.id { sessionDropRowID = nil }
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(AppTheme.accent, lineWidth: 1.5)
                    .opacity(sessionDropRowID == project.id ? 1 : 0)
                    // Invisible is not intangible — same reason
                    // as `DropInsertionLine`.
                    .allowsHitTesting(false)
            )
            .onTapGesture {
                Task { await model.selectProjectAndToggleWorktrees(id: project.id) }
            }
            .onTapGesture(count: 2) {
                Task {
                    guard await model.selectProject(id: project.id) else { return }
                    model.presentSessionChooser()
                }
            }
            .contextMenu {
                Button("Rename") {
                    editProjectName = project.name
                    editingProjectID = project.id
                }
                if AppModel.canCreateIssueWorktree(
                    path: project.path, transport: project.transport) {
                    Button("New Worktree...") {
                        Task {
                            // The sheet creates the worktree in
                            // the *selected* project, so it must
                            // not open if getting here was
                            // overtaken and another one landed.
                            guard await model.selectProject(id: project.id)
                            else { return }
                            model.showNewWorktreeSheet = true
                        }
                    }
                }
                if project.transport == "ssh" {
                    Button("Change Remote Folder...") {
                        if let info = SSHConnectionInfo(uri: project.path) {
                            changeFolderPath = info.remotePath ?? ""
                        } else {
                            changeFolderPath = ""
                        }
                        changeFolderProjectID = project.id
                    }
                }
                // Shelved rows still drag and drop like any other: moved, a
                // project stays shelved, on its new group's shelf.
                Button(group.isShelved ? "Unshelve" : "Shelve") {
                    model.toggleShelved(projectID: project.id)
                }
                Menu("Move to Group") {
                    ForEach(model.projectGroups.groups) { target in
                        Button(target.name) {
                            model.moveProject(id: project.id, to: .group(target.id))
                        }
                        .disabled(target.id == groupID)
                    }
                    if !model.projectGroups.groups.isEmpty { Divider() }
                    Button("New Group...") {
                        groupName = ""
                        groupNaming = .create(projectID: project.id)
                    }
                    if groupID != nil {
                        // The default group is the space under the list.
                        Button("Remove from Group") { model.moveProject(id: project.id, to: .end) }
                    }
                }
                Divider()
                Button("Delete", role: .destructive) {
                    pendingDeleteProjectID = project.id
                    showDeleteConfirmation = true
                }
            }

            // Drawn while the project is expanded, selected or
            // not: switching projects must not fold someone's
            // tree. Empty unless it is.
            ForEach(group.worktrees) { row in
                let workspace = row.workspace
                WorktreeSidebarRow(
                    workspace: workspace,
                    isSelected: row.isSelected,
                    status: row.status,
                    hotkeyIndex: showHotkeys ? row.hotkeyIndex : nil
                )
                .contentShape(Rectangle())
                .help(row.hoverPath)
                .dropDestination(for: SessionDragPayload.self) { payloads, _ in
                    sessionDropRowID = nil
                    guard sessionDropEligible.contains(project.id),
                          let payload = payloads.first else { return false }
                    Task {
                        await model.dropSession(
                            sessionID: payload.sessionID,
                            onProjectID: project.id,
                            workspacePath: workspace.path
                        )
                    }
                    return true
                } isTargeted: { targeted in
                    if targeted {
                        if sessionDropEligible.contains(project.id) {
                            sessionDropRowID = workspace.path
                        }
                    } else if sessionDropRowID == workspace.path {
                        sessionDropRowID = nil
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(AppTheme.accent, lineWidth: 1.5)
                        .opacity(sessionDropRowID == workspace.path ? 1 : 0)
                        .padding(.leading, 12)
                        .allowsHitTesting(false)
                )
                .onTapGesture {
                    Task {
                        await model.selectWorktree(
                            projectID: project.id,
                            path: workspace.path
                        )
                    }
                }
                .onTapGesture(count: 2) {
                    Task {
                        guard await model.selectWorktree(
                            projectID: project.id,
                            path: workspace.path
                        ) else { return }
                        model.presentSessionChooser()
                    }
                }
                .contextMenu {
                    // Main is the repository itself — removing
                    // it is not a worktree operation.
                    if !workspace.isMainWorktree {
                        Button("Remove Worktree...", role: .destructive) {
                            pendingRemoveWorktree = WorktreeRemoval(
                                projectID: project.id,
                                path: workspace.path,
                                branch: workspace.branch
                            )
                        }
                    }
                }
            }

            if group.foldedCount > 0 {
                FoldedWorktreesRow(count: group.foldedCount)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        model.revealFoldedWorktrees(projectID: project.id)
                    }
            }
        }
    }

    /// A named group's header. Clicking folds it; a project dropped on it goes in.
    private func groupHeader(_ group: ProjectGroups.Group, projectCount: Int,
                             isFirst: Bool) -> some View {
        let groups = model.projectGroups.groups
        return GroupSidebarHeader(name: group.name, isCollapsed: group.isCollapsed,
                                  projectCount: projectCount)
            .contentShape(Rectangle())
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(AppTheme.accent, lineWidth: 1.5)
                    .opacity(dropTarget == .group(group.id) ? 1 : 0)
                    .allowsHitTesting(false)
            )
            .dropDestination(for: ProjectRowDrop.self) { drops, _ in
                dropTarget = nil
                guard case .projectRow(let draggedID) = drops.first else { return false }
                model.moveProject(id: draggedID, to: .group(group.id))
                return true
            } isTargeted: { targeted in
                if targeted, !dragIsTab {
                    dropTarget = .group(group.id)
                } else if dropTarget == .group(group.id) {
                    dropTarget = nil
                }
            }
            .onTapGesture { model.toggleGroupCollapsed(id: group.id) }
            .contextMenu {
                Button("Rename Group...") {
                    groupName = group.name
                    groupNaming = .rename(groupID: group.id)
                }
                Button("Move Up") { model.moveGroup(id: group.id, by: -1) }
                    .disabled(groups.first?.id == group.id)
                Button("Move Down") { model.moveGroup(id: group.id, by: 1) }
                    .disabled(groups.last?.id == group.id)
                Divider()
                // Not destructive: its projects return to the default group.
                Button("Delete Group") { model.deleteGroup(id: group.id) }
            }
            // Space above, outside the target: a group reads as starting here.
            .padding(.top, isFirst ? 0 : 6)
    }
}

struct ProjectSidebarRow: View {
    let project: ProjectSummaryViewData
    let isSelected: Bool
    let status: ProjectStatus
    var infoLine: String? = nil
    var hotkeyIndex: Int? = nil
    /// nil while the worktree rows below carry their own counts — the total is
    /// said in one place only (`SidebarProjectGroup.sessionCount`).
    var sessionCount: Int? = nil
    /// Drawn smaller: a shelf holds what you rarely reach for.
    var isShelved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                // Every row carries its light, this one included. Hiding it while
                // the tree was open did stop the project and its main worktree
                // showing the same green twice — but it read as "this project has
                // no light", which is worse than saying one thing twice. The two
                // are not the same claim anyway: this one speaks for the whole
                // project, the rows below for one worktree each.
                Circle()
                    .fill(status.color)
                    .frame(width: 7, height: 7)

                Text(project.name)
                    .font(.system(size: isShelved ? 11 : 12, weight: .medium))
                    .foregroundStyle(isSelected ? .white : .primary)
                    .lineLimit(1)
                    .accessibilityIdentifier("projectName")

                Spacer()

                if let sessionCount {
                    Text("\(sessionCount)")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.white.opacity(0.10), in: Capsule())
                        // A digit or two that must stay readable — a long name
                        // truncates instead of shaving the badge to a sliver.
                        .fixedSize()
                }
            }

            if let info = infoLine {
                // Never faded out: what this line says changes with the tree
                // (branch when shut, "3 worktrees" when open — see
                // `SidebarPresenter.infoLine`), so there is nothing left to
                // hide, and a line hidden while its children were all folded
                // away was just an unexplained gap under the name.
                Text(info)
                    .font(.system(size: isShelved ? 9 : 10))
                    .foregroundStyle(
                        status == .needsInput
                            ? status.color
                            : (isSelected ? .white.opacity(0.6) : .white.opacity(0.4))
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, 12)
                    .accessibilityIdentifier("projectInfoLine")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isSelected ? AppTheme.accent.opacity(0.3) : Color.white.opacity(0.04))
        )
        .overlay(alignment: .trailing) {
            if let hotkeyIndex {
                Text("\u{2318}\(hotkeyIndex)")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(AppTheme.accent.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
                    .padding(.trailing, 6)
            }
        }
    }
}

/// One top-level item of the sidebar list: a named group's header, or a
/// project row. The default group contributes rows and no header.
private enum SidebarItem: Identifiable {
    case header(ProjectGroups.Group, projectCount: Int)
    case project(SidebarProjectGroup)
    /// The shelf at the bottom of a group, then its shelved rows as `.project`.
    case shelf(SidebarSection)

    /// A project's id bare — it is what `scrollTo` is asked for.
    var id: String {
        switch self {
        case .header(let group, _): "group:" + group.id
        case .project(let row): row.id
        case .shelf(let section): "shelf:" + section.shelfID
        }
    }

    static func items(_ sections: [SidebarSection]) -> [SidebarItem] {
        sections.flatMap { section in
            let shelf = section.shelvedCount > 0 && !(section.group?.isCollapsed ?? false)
                ? [SidebarItem.shelf(section)] + section.shelved.map(SidebarItem.project)
                : []
            return (section.group.map { [SidebarItem.header($0, projectCount: section.projectCount)] } ?? [])
                + section.projects.map(SidebarItem.project) + shelf
        }
    }
}

/// A named group's header: its name, and how many projects it hides while collapsed.
struct GroupSidebarHeader: View {
    let name: String
    let isCollapsed: Bool
    let projectCount: Int

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                .foregroundStyle(.white.opacity(0.4))
                .frame(width: 7)

            Text(name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
                .accessibilityIdentifier("groupName")

            Spacer()

            if isCollapsed {
                Text("\(projectCount)")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.4))
                    .fixedSize()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}

/// A group's shelf: shut by default, a count of what is on it.
struct ShelfSidebarHeader: View {
    let count: Int
    let isOpen: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "chevron.right")
                .font(.system(size: 7, weight: .semibold))
                .rotationEffect(.degrees(isOpen ? 90 : 0))
                .frame(width: 7)
            Text("Shelved")
                .font(.system(size: 10))
                .accessibilityIdentifier("shelfHeader")
            Text("\(count)")
                .font(.system(size: 10))
            Spacer()
        }
        .foregroundStyle(.white.opacity(0.35))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
    }
}

/// Where a dragged project row would land. Drawn on top of a row rather than
/// between rows, so the list never shifts under the pointer while you aim.
private struct DropInsertionLine: View {
    let isShowing: Bool

    var body: some View {
        Capsule()
            .fill(AppTheme.accent)
            .frame(height: 2)
            .padding(.horizontal, 4)
            .offset(y: -2)
            .opacity(isShowing ? 1 : 0)
            .animation(.easeOut(duration: 0.12), value: isShowing)
            .allowsHitTesting(false)
    }
}

/// The worktrees nobody is working in, kept out of the way until asked for.
/// Only ones with no tabs fold, so no `Cmd` digit is ever hidden behind this.
struct FoldedWorktreesRow: View {
    let count: Int

    var body: some View {
        HStack(spacing: 5) {
            Text("\u{22EF}")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 5)

            Text("\(count) more")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.5))
                .lineLimit(1)
                .accessibilityIdentifier("foldedWorktrees")

            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.white.opacity(0.02))
        )
        .padding(.leading, 12)
    }
}

/// A worktree nested under its project. Only drawn when the repo has more than
/// one — a lone worktree is the project row itself.
struct WorktreeSidebarRow: View {
    let workspace: WorkspaceViewData
    let isSelected: Bool
    let status: ProjectStatus
    var hotkeyIndex: Int? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Circle()
                    .fill(status.color)
                    .frame(width: 5, height: 5)

                Text(workspace.branch)
                    // 두께는 선택과 무관하게 고정 — 배경과 글자색이 선택을 말한다.
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.7))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("worktreeBranch")

                if workspace.isMainWorktree {
                    // The repository itself, said as a mark rather than a path
                    // line: the line made this the one row with a different
                    // height, and hanging the identity on the branch happening
                    // to be "main" lost it the moment the repo checked out
                    // anything else.
                    Image(systemName: "house.fill")
                        .font(.system(size: 7, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.35))
                        .accessibilityIdentifier("mainWorktreeMark")
                        .help("Main worktree — the repository itself")
                }

                Spacer()

                if !workspace.sessions.isEmpty {
                    Text("\(workspace.sessions.count)")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.white.opacity(0.10), in: Capsule())
                        // Two characters that must stay readable — a long branch name
                        // truncates instead of shaving the badge down to a sliver.
                        .fixedSize()
                        .accessibilityIdentifier("worktreeSessionCount")
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(isSelected ? AppTheme.accent.opacity(0.22) : Color.white.opacity(0.02))
        )
        .overlay(alignment: .trailing) {
            if let hotkeyIndex {
                Text("\u{2318}\(hotkeyIndex)")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(AppTheme.accent.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
                    .padding(.trailing, 6)
            }
        }
        .padding(.leading, 12)
    }
}

private struct RenameProjectSheet: View {
    @Binding var name: String
    var title = "Rename Project"
    var placeholder = "Project name"
    var actionLabel = "Rename"
    let onRename: () -> Void
    let onCancel: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 16) {
            Text(title)
                .font(.headline)
            TextField(placeholder, text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit(onRename)
            HStack {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(actionLabel, action: onRename)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 300)
        .onAppear { isFocused = true }
    }
}

/// One door for a new project, whichever machine it lives on.
///
/// There used to be two — "New Project" opened a file panel, "New SSH Project"
/// opened a form — so the first thing anyone had to decide was which menu item
/// their project was. The question is the same either way ("where is it?"), so
/// it is asked once, here, and the answer picks the rest of the path.
struct NewProjectSheet: View {
    let onChooseLocal: () -> Void
    let onCancel: () -> Void

    /// The SSH form, shown in this same sheet once that road is taken. Held by
    /// the caller so a cancelled sheet does not lose what was typed.
    @Binding var host: String
    @Binding var user: String
    @Binding var port: String
    @Binding var remotePath: String
    let onCreateRemote: () -> Void

    @State private var isRemote = false

    var body: some View {
        if isRemote {
            NewSSHProjectSheet(
                host: $host,
                user: $user,
                port: $port,
                remotePath: $remotePath,
                onCreate: onCreateRemote,
                // Back to the question rather than out of the sheet: picking the
                // wrong road should cost one click, not the whole trip.
                onCancel: { isRemote = false }
            )
        } else {
            chooser
        }
    }

    private var chooser: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Project")
                .font(.headline)

            VStack(spacing: 8) {
                choice(
                    icon: "folder",
                    title: "On this Mac",
                    subtitle: "A folder or Git repository here",
                    action: onChooseLocal
                )
                .accessibilityIdentifier("newProjectLocal")

                choice(
                    icon: "network",
                    title: "On an SSH host",
                    subtitle: "A folder on another machine you can reach over ssh",
                    action: { isRemote = true }
                )
                .accessibilityIdentifier("newProjectRemote")
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private func choice(
        icon: String,
        title: String,
        subtitle: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(0.05))
        )
    }
}

private struct ChangeRemoteFolderSheet: View {
    let host: String
    @Binding var remotePath: String
    let sshInfo: SSHConnectionInfo
    let onSave: () -> Void
    let onCancel: () -> Void
    @FocusState private var isFocused: Bool
    @State private var isBrowsing = false

    private var previewCommand: String {
        SSHConnectionInfo(
            host: sshInfo.host,
            user: sshInfo.user,
            port: sshInfo.port,
            remotePath: remotePath.isEmpty ? nil : remotePath
        ).previewCommand
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Change Remote Folder")
                .font(.headline)

            Text(host)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                Text("Remote Path")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField("/home/user/project", text: $remotePath)
                        .textFieldStyle(.roundedBorder)
                        .focused($isFocused)
                        .onSubmit(onSave)
                        .accessibilityIdentifier("changeRemoteFolderPath")
                    // Same as creating the project: the folder is over there, so
                    // the way to find it is to look. Typing stays available for a
                    // host that will not answer a non-interactive ssh.
                    Button("Browse…") { isBrowsing = true }
                        .accessibilityIdentifier("changeRemoteFolderBrowse")
                }
            }

            Text(previewCommand)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.tertiary)

            HStack {
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save", action: onSave)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { isFocused = true }
        .sheet(isPresented: $isBrowsing) {
            // Start where the project already is, so browsing opens next to the
            // folder being changed rather than at the remote home directory.
            RemoteFolderPickerSheet(
                host: sshInfo.displayLabel,
                source: SSHDirectorySource(info: sshInfo),
                startingAt: remotePath.isEmpty ? nil : remotePath,
                onChoose: { chosen in
                    remotePath = chosen
                    isBrowsing = false
                },
                onCancel: { isBrowsing = false }
            )
        }
    }
}

/// How far a drag held near the list's edge scrolls it per tick.
///
/// AppKit already autoscrolls a drag, but slowly enough that a long sidebar
/// takes seconds to cross — this runs on top of it. Pure so the feel is one
/// constant and a test, not a guess buried in a timer.
enum SidebarDragAutoscroll {
    /// How deep the hot strip at each edge is.
    static let band: CGFloat = 40
    /// Points per tick at the very edge (60 ticks a second ≈ 720pt/s).
    static let maxStep: CGFloat = 12

    /// `fromTop` is the pointer's distance below the viewport's top edge;
    /// negative is above it. Up is negative. The ramp is squared: just inside
    /// the strip barely moves, so a drag that brushes the edge on its way to a
    /// row near it does not throw the list past that row.
    static func step(fromTop y: CGFloat, height: CGFloat) -> CGFloat {
        func speed(_ depth: CGFloat) -> CGFloat {
            let t = min(1, depth / band)
            return maxStep * t * t
        }
        if y < band { return -speed(band - y) }
        let fromBottom = height - y
        if fromBottom < band { return speed(band - fromBottom) }
        return 0
    }
}

/// Scrolls the sidebar's own `NSScrollView` while a drag is held at its edge.
///
/// No edge-strip drop targets: the innermost `dropDestination` wins every
/// drag and swallows what it cannot read, so a strip would eat drops meant
/// for the rows under it. This reads the pointer instead and touches nothing
/// in the drop path. It starts when a row lights up for a drag and stops by
/// itself once the mouse button is up — the drag is over then, wherever it
/// ended.
@MainActor
final class SidebarDragAutoscroller {
    weak var scrollView: NSScrollView?
    private var timer: Timer?

    func begin() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        guard NSEvent.pressedMouseButtons & 1 != 0,
              let scrollView, let window = scrollView.window,
              let document = scrollView.documentView else {
            timer?.invalidate()
            timer = nil
            return
        }
        let point = scrollView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        // Only while the pointer is over the sidebar's column: a drag carried
        // off to the terminal is not asking the list to move.
        guard point.x >= 0, point.x <= scrollView.bounds.width else { return }
        let fromTop = scrollView.isFlipped ? point.y : scrollView.bounds.height - point.y
        let step = SidebarDragAutoscroll.step(fromTop: fromTop, height: scrollView.bounds.height)
        guard step != 0 else { return }

        let clip = scrollView.contentView
        let maxY = max(0, document.frame.height - clip.bounds.height)
        var origin = clip.bounds.origin
        origin.y = min(maxY, max(0, origin.y + (clip.isFlipped ? step : -step)))
        guard origin.y != clip.bounds.origin.y else { return }
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
    }
}

/// Hands over the `NSScrollView` SwiftUI built for the `ScrollView` it sits in.
struct EnclosingScrollViewReader: NSViewRepresentable {
    let onFind: (NSScrollView) -> Void

    func makeNSView(context: Context) -> NSView { Probe(onFind: onFind) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Probe: NSView {
        let onFind: (NSScrollView) -> Void
        init(onFind: @escaping (NSScrollView) -> Void) {
            self.onFind = onFind
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let scrollView = enclosingScrollView { onFind(scrollView) }
        }
    }
}
