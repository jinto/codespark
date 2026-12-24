const std = @import("std");
const models = @import("models.zig");

const sqlite = @import("sqlite3_c");

pub const StoreError = std.mem.Allocator.Error || error{
    Database,
    InvalidData,
};

pub const Store = struct {
    db: *sqlite.sqlite3,

    pub fn open(path: []const u8) StoreError!Store {
        const path_z = try std.heap.c_allocator.dupeSentinel(u8, path, 0);
        defer std.heap.c_allocator.free(path_z);

        var db: ?*sqlite.sqlite3 = null;
        // sqlite hands back a handle even when the open fails, and it is the
        // caller's to close.
        if (sqlite.sqlite3_open(path_z.ptr, &db) != sqlite.SQLITE_OK) {
            _ = sqlite.sqlite3_close(db);
            return error.Database;
        }

        var store = Store{ .db = db.? };
        // Exactly one errdefer. There used to be a second one closing `db`
        // directly, and errdefers unwind in reverse — so every failure below
        // closed the same handle twice.
        errdefer store.deinit();

        try store.execScript("pragma foreign_keys = on;");
        try store.migrate();
        return store;
    }

    pub fn deinit(self: *Store) void {
        _ = sqlite.sqlite3_close(self.db);
    }

    pub fn createProject(
        self: *Store,
        allocator: std.mem.Allocator,
        name: []const u8,
        path: []const u8,
        transport: models.SessionTransport,
    ) StoreError![]u8 {
        const updated_at = now();
        var stmt = try Statement.init(
            self.db,
            "insert into projects (id, name, path, transport, note_body, updated_at, last_opened_at)\n" ++
                " values (lower(hex(randomblob(16))), ?1, ?2, ?3, '', ?4, ?4)",
        );
        defer stmt.deinit();
        try stmt.bindText(1, name);
        try stmt.bindText(2, path);
        try stmt.bindText(3, transport.asSql());
        try stmt.bindInt64(4, updated_at);
        try stmt.expectDone();

        var select_stmt = try Statement.init(
            self.db,
            "select id from projects where rowid = last_insert_rowid()",
        );
        defer select_stmt.deinit();
        const has_row = try select_stmt.step();
        if (!has_row) return error.Database;
        const project_id = try select_stmt.columnOwnedText(allocator, 0);
        errdefer allocator.free(project_id);
        self.recordTimelineEvent(project_id, null, .project_created) catch |err| {
            std.log.warn("timeline event failed: {}", .{err});
        };
        return project_id;
    }

    pub fn listProjectSummaries(self: *Store, allocator: std.mem.Allocator) StoreError![]models.ProjectSummary {
        var stmt = try Statement.init(
            self.db,
            "select\n" ++
                "    w.id,\n" ++
                "    w.name,\n" ++
                "    w.path,\n" ++
                "    w.transport,\n" ++
                "    w.updated_at,\n" ++
                "    coalesce(sum(case when s.state = 'live' then 1 else 0 end), 0),\n" ++
                "    coalesce(sum(case when s.state in ('closed','exited','lost','crashed') then 1 else 0 end), 0),\n" ++
                "    coalesce(max(case when s.state = 'interrupted' then 1 else 0 end), 0)\n" ++
                " from projects w\n" ++
                " left join sessions s on s.project_id = w.id\n" ++
                " group by w.id, w.name, w.path, w.transport, w.updated_at\n" ++
                " order by w.updated_at desc, w.rowid desc",
        );
        defer stmt.deinit();

        var items: std.ArrayList(models.ProjectSummary) = .empty;
        defer items.deinit(allocator);

        while (try stmt.step()) {
            const project_id = try stmt.columnOwnedText(allocator, 0);
            errdefer allocator.free(project_id);
            const name = try stmt.columnOwnedText(allocator, 1);
            errdefer allocator.free(name);
            const path = try stmt.columnOwnedText(allocator, 2);
            errdefer allocator.free(path);
            const transport = try models.SessionTransport.fromSql(try stmt.columnTextSlice(3));
            const live_session_details = try self.sessionsForProject(allocator, project_id, .live);
            errdefer {
                for (live_session_details) |*session| session.deinit(allocator);
                allocator.free(live_session_details);
            }

            try items.append(allocator, .{
                .id = project_id,
                .name = name,
                .path = path,
                .transport = transport,
                .updated_at = stmt.columnInt64(4),
                .live_sessions = stmt.columnInt64(5),
                .live_session_details = live_session_details,
                .recently_closed_sessions = stmt.columnInt64(6),
                .has_interrupted_sessions = stmt.columnInt64(7) != 0,
            });
        }

        return items.toOwnedSlice(allocator);
    }

    pub fn renameProject(self: *Store, project_id: []const u8, new_name: []const u8) StoreError!void {
        const updated_at = now();
        var stmt = try Statement.init(
            self.db,
            "update projects\n" ++
                " set name = ?2, updated_at = ?3\n" ++
                " where id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindText(1, project_id);
        try stmt.bindText(2, new_name);
        try stmt.bindInt64(3, updated_at);
        try stmt.expectDone();
    }

    pub fn updateProjectPath(self: *Store, project_id: []const u8, new_path: []const u8) StoreError!void {
        const updated_at = now();
        var stmt = try Statement.init(
            self.db,
            "update projects\n" ++
                " set path = ?2, updated_at = ?3\n" ++
                " where id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindText(1, project_id);
        try stmt.bindText(2, new_path);
        try stmt.bindInt64(3, updated_at);
        try stmt.expectDone();
    }

    pub fn deleteProject(self: *Store, project_id: []const u8) StoreError!void {
        var stmt = try Statement.init(
            self.db,
            "delete from projects where id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindText(1, project_id);
        try stmt.expectDone();
    }

    pub fn updateSessionTitle(self: *Store, session_id: []const u8, new_title: []const u8) StoreError!void {
        var stmt = try Statement.init(
            self.db,
            "update sessions set title = ?2, updated_at = ?3 where id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindText(1, session_id);
        try stmt.bindText(2, new_title);
        try stmt.bindInt64(3, now());
        try stmt.expectDone();
    }

    /// Refiles a tab under another workspace — possibly another project's.
    /// `project_id` must move with `workspace_path`: restore reads rows by
    /// project, so a stale project id sends the tab back to its old home.
    pub fn updateSessionWorkspace(self: *Store, session_id: []const u8, project_id: []const u8, workspace_path: []const u8) StoreError!void {
        var stmt = try Statement.init(
            self.db,
            "update sessions\n" ++
                " set project_id = ?2, workspace_path = ?3, updated_at = ?4\n" ++
                " where id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindText(1, session_id);
        try stmt.bindText(2, project_id);
        try stmt.bindText(3, workspace_path);
        try stmt.bindInt64(4, now());
        try stmt.expectDone();
    }

    pub fn startSession(self: *Store, allocator: std.mem.Allocator, input: models.NewSession) StoreError![]u8 {
        const updated_at = now();
        var stmt = try Statement.init(
            self.db,
            "insert into sessions (\n" ++
                "    id, project_id, transport, target_label, title, shell,\n" ++
                "    initial_cwd, last_cwd, state, close_reason, exit_status,\n" ++
                "    updated_at, created_at, workspace_path\n" ++
                " )\n" ++
                " values (\n" ++
                "    lower(hex(randomblob(16))), ?1, ?2, ?3, ?4, ?5,\n" ++
                "    ?6, ?6, ?7, null, null,\n" ++
                "    ?8, ?8, ?9\n" ++
                " )",
        );
        defer stmt.deinit();
        try stmt.bindText(1, input.project_id);
        try stmt.bindText(2, input.transport.asSql());
        try stmt.bindText(3, input.target_label);
        try stmt.bindText(4, input.title);
        try stmt.bindText(5, input.shell);
        try stmt.bindOptionalText(6, input.initial_cwd);
        try stmt.bindText(7, models.SessionState.live.asSql());
        try stmt.bindInt64(8, updated_at);
        try stmt.bindText(9, input.workspace_path);
        try stmt.expectDone();

        var select_stmt = try Statement.init(
            self.db,
            "select id from sessions where rowid = last_insert_rowid()",
        );
        defer select_stmt.deinit();
        if (!try select_stmt.step()) return error.Database;
        const session_id = try select_stmt.columnOwnedText(allocator, 0);
        errdefer allocator.free(session_id);

        try self.touchProject(input.project_id);
        self.recordTimelineEvent(input.project_id, session_id, .session_started) catch |err| {
            std.log.warn("timeline event failed: {}", .{err});
        };
        return session_id;
    }

    pub fn recordSnapshot(self: *Store, input: models.NewSnapshot) StoreError!void {
        const created_at = now();
        const payload = try encodeTerminalGridLines(input.grid);
        defer std.heap.c_allocator.free(payload);

        var stmt = try Statement.init(
            self.db,
            "insert into snapshots (\n" ++
                "    id, session_id, kind, cwd, cols, rows, line_count, payload, created_at\n" ++
                " )\n" ++
                " values (\n" ++
                "    lower(hex(randomblob(16))), ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8\n" ++
                " )",
        );
        defer stmt.deinit();
        try stmt.bindText(1, input.session_id);
        try stmt.bindText(2, input.kind.asSql());
        try stmt.bindOptionalText(3, input.cwd);
        try stmt.bindInt64(4, input.grid.cols);
        try stmt.bindInt64(5, input.grid.rows);
        try stmt.bindInt64(6, @intCast(input.grid.lines.len));
        try stmt.bindBlob(7, payload);
        try stmt.bindInt64(8, created_at);
        try stmt.expectDone();

        try self.touchProjectBySession(input.session_id);
        if (input.kind == .final) {
            if (self.projectIdForSession(std.heap.c_allocator, input.session_id)) |project_id| {
                defer std.heap.c_allocator.free(project_id);
                self.recordTimelineEvent(project_id, input.session_id, .snapshot_finalized) catch |err| {
                    std.log.warn("timeline event failed: {}", .{err});
                };
            } else |_| {}
        }
    }

    /// Most recent screen recorded for a session, used to show what a restored
    /// tab was displaying before the app went away. Null when none was ever taken.
    pub fn latestSnapshot(
        self: *Store,
        allocator: std.mem.Allocator,
        session_id: []const u8,
    ) StoreError!?models.TerminalGrid {
        var stmt = try Statement.init(
            self.db,
            "select cols, rows, payload\n" ++
                " from snapshots\n" ++
                " where session_id = ?1\n" ++
                " order by created_at desc, rowid desc\n" ++
                " limit 1",
        );
        defer stmt.deinit();
        try stmt.bindText(1, session_id);
        if (!try stmt.step()) return null;

        const cols = stmt.columnInt64(0);
        const rows = stmt.columnInt64(1);
        const payload = try stmt.columnBlobOwned(allocator, 2);
        defer allocator.free(payload);

        var lines: std.ArrayList([]u8) = .empty;
        errdefer {
            for (lines.items) |line| allocator.free(line);
            lines.deinit(allocator);
        }

        if (payload.len > 0) {
            var it = std.mem.splitScalar(u8, payload, '\n');
            while (it.next()) |line| {
                try lines.append(allocator, try allocator.dupe(u8, line));
            }
        }

        return .{
            .cols = if (cols < 0 or cols > std.math.maxInt(u16)) 0 else @intCast(cols),
            .rows = if (rows < 0 or rows > std.math.maxInt(u16)) 0 else @intCast(rows),
            .lines = try lines.toOwnedSlice(allocator),
        };
    }

    pub fn recordTimelineEvent(
        self: *Store,
        project_id: []const u8,
        session_id: ?[]const u8,
        event_type: models.TimelineEventKind,
    ) StoreError!void {
        var stmt = try Statement.init(
            self.db,
            "insert into timeline_events (id, project_id, session_id, event_type, created_at)\n" ++
                " values (lower(hex(randomblob(16))), ?1, ?2, ?3, ?4)",
        );
        defer stmt.deinit();
        try stmt.bindText(1, project_id);
        try stmt.bindOptionalText(2, session_id);
        try stmt.bindText(3, event_type.asText());
        try stmt.bindInt64(4, now());
        try stmt.expectDone();
    }

    /// Records where a live shell currently is. Driven by the terminal's OSC 7
    /// reports, so it fires often — closed sessions are silently ignored rather
    /// than treated as errors.
    pub fn updateSessionCwd(self: *Store, session_id: []const u8, cwd: []const u8) StoreError!void {
        var stmt = try Statement.init(
            self.db,
            "update sessions\n" ++
                " set last_cwd = ?2\n" ++
                " where id = ?1 and state = ?3",
        );
        defer stmt.deinit();
        try stmt.bindText(1, session_id);
        try stmt.bindText(2, cwd);
        try stmt.bindText(3, models.SessionState.live.asSql());
        try stmt.expectDone();
    }

    /// Retires an interrupted row once its tab has been handed to a fresh session.
    /// Without this the row is restored again on every launch, and since each
    /// launch also reconciles the replacement into `interrupted`, tab counts double.
    pub fn consumeInterruptedSession(self: *Store, session_id: []const u8) StoreError!void {
        var stmt = try Statement.init(
            self.db,
            "update sessions\n" ++
                " set state = ?2, close_reason = ?3, updated_at = ?4\n" ++
                " where id = ?1 and state = ?5",
        );
        defer stmt.deinit();
        try stmt.bindText(1, session_id);
        try stmt.bindText(2, models.SessionState.closed.asSql());
        try stmt.bindText(3, models.CloseReason.host_quit.asSql());
        try stmt.bindInt64(4, now());
        try stmt.bindText(5, models.SessionState.interrupted.asSql());
        try stmt.expectDone();
    }

    /// Retires the generations *behind* the newest one, not everything.
    ///
    /// `reconcileInterruptedSessions` marks a whole run's tabs in one statement
    /// with one `now()`, so an interrupted row's `updated_at` identifies the run
    /// it belongs to exactly — nothing else writes to a row in that state.
    ///
    /// This used to close every interrupted row on the way in. Restore is slow
    /// by design and takes rows out of that state one at a time, so a crash
    /// halfway through left the remainder interrupted — and the next launch
    /// deleted precisely the tabs that had not come back yet.
    ///
    /// The cost of keeping them is one extra launch: a project you abandon and
    /// never reopen offers its tabs once more before being retired. The pileup
    /// this guards against is still bounded — two generations, not the store's
    /// whole history — and that is a far smaller price than losing a tab.
    fn retireStaleInterruptedSessions(self: *Store) StoreError!void {
        var stmt = try Statement.init(
            self.db,
            "update sessions\n" ++
                " set state = ?1, close_reason = ?2, updated_at = ?3\n" ++
                " where state = ?4\n" ++
                "   and updated_at < (select max(updated_at) from sessions where state = ?4)",
        );
        defer stmt.deinit();
        try stmt.bindText(1, models.SessionState.closed.asSql());
        try stmt.bindText(2, models.CloseReason.host_quit.asSql());
        try stmt.bindInt64(3, now());
        try stmt.bindText(4, models.SessionState.interrupted.asSql());
        try stmt.expectDone();
    }

    pub fn closeSession(
        self: *Store,
        session_id: []const u8,
        reason: models.CloseReason,
        last_cwd: ?[]const u8,
    ) StoreError!void {
        const updated_at = now();
        var stmt = try Statement.init(
            self.db,
            "update sessions\n" ++
                " set state = ?2,\n" ++
                "     close_reason = ?3,\n" ++
                "     last_cwd = coalesce(?4, last_cwd),\n" ++
                "     updated_at = ?5\n" ++
                " where id = ?1 and state = ?6",
        );
        defer stmt.deinit();
        try stmt.bindText(1, session_id);
        try stmt.bindText(2, models.SessionState.closed.asSql());
        try stmt.bindText(3, reason.asSql());
        try stmt.bindOptionalText(4, last_cwd);
        try stmt.bindInt64(5, updated_at);
        try stmt.bindText(6, models.SessionState.live.asSql());
        try stmt.expectDone();

        if (sqlite.sqlite3_changes(self.db) == 0) {
            if (try self.sessionExists(session_id)) return;
            return error.Database;
        }

        try self.touchProjectBySession(session_id);
        if (self.projectIdForSession(std.heap.c_allocator, session_id)) |project_id| {
            defer std.heap.c_allocator.free(project_id);
            self.recordTimelineEvent(project_id, session_id, .session_closed) catch |err| {
                std.log.warn("timeline event failed: {}", .{err});
            };
        } else |_| {}
    }

    /// `running` names the sessions whose shells outlived the app. Their rows stay
    /// `live`: nothing interrupted them, and the app attaches to them again.
    pub fn reconcileInterruptedSessions(self: *Store, running: []const []const u8) StoreError!void {
        // Anything still `interrupted` on the way in belongs to an older run that
        // was never restored. Retiring it first means what remains after this call
        // is exactly the previous run's tabs — otherwise every tab ever abandoned
        // piles back onto the screen at launch.
        // All of it or none: a crash halfway would leave this run's tabs with two
        // stamps, and the next launch retires the older half as abandoned.
        try self.execScript("begin immediate");
        errdefer self.execScript("rollback") catch {};
        try self.retireStaleInterruptedSessions();

        const InterruptedSession = struct {
            id: []u8,
            project_id: []u8,
        };

        var select_stmt = try Statement.init(
            self.db,
            "select id, project_id\n" ++
                " from sessions\n" ++
                " where state = ?1",
        );
        defer select_stmt.deinit();
        try select_stmt.bindText(1, models.SessionState.live.asSql());

        var sessions: std.ArrayList(InterruptedSession) = .empty;
        defer {
            for (sessions.items) |item| {
                std.heap.c_allocator.free(item.id);
                std.heap.c_allocator.free(item.project_id);
            }
            sessions.deinit(std.heap.c_allocator);
        }

        rows: while (try select_stmt.step()) {
            const session_id = try select_stmt.columnOwnedText(std.heap.c_allocator, 0);
            errdefer std.heap.c_allocator.free(session_id);
            for (running) |id| if (std.mem.eql(u8, id, session_id)) {
                std.heap.c_allocator.free(session_id);
                continue :rows;
            };
            const project_id = try select_stmt.columnOwnedText(std.heap.c_allocator, 1);
            errdefer std.heap.c_allocator.free(project_id);

            try sessions.append(std.heap.c_allocator, .{
                .id = session_id,
                .project_id = project_id,
            });
        }

        // One stamp for the whole run: it is the generation number
        // `retireStaleInterruptedSessions` goes by.
        const stamp = now();
        for (sessions.items) |item| {
            var update_stmt = try Statement.init(
                self.db,
                "update sessions\n" ++
                    " set state = ?1,\n" ++
                    "     close_reason = ?2,\n" ++
                    "     updated_at = ?3\n" ++
                    " where id = ?4",
            );
            defer update_stmt.deinit();
            try update_stmt.bindText(1, models.SessionState.interrupted.asSql());
            try update_stmt.bindText(2, models.CloseReason.app_crashed.asSql());
            try update_stmt.bindInt64(3, stamp);
            try update_stmt.bindText(4, item.id);
            try update_stmt.expectDone();

            try self.touchProjectBySession(item.id);
            self.recordTimelineEvent(item.project_id, item.id, .session_interrupted) catch |err| {
                std.log.warn("timeline event failed: {}", .{err});
            };
        }
        try self.execScript("commit");
    }

    pub fn projectDetail(self: *Store, allocator: std.mem.Allocator, project_id: []const u8) StoreError!models.ProjectDetail {
        var stmt = try Statement.init(
            self.db,
            "select id, name, path, transport\n" ++
                " from projects\n" ++
                " where id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindText(1, project_id);
        if (!try stmt.step()) return error.Database;

        const id = try stmt.columnOwnedText(allocator, 0);
        errdefer allocator.free(id);
        const name = try stmt.columnOwnedText(allocator, 1);
        errdefer allocator.free(name);
        const path = try stmt.columnOwnedText(allocator, 2);
        errdefer allocator.free(path);
        const transport = try models.SessionTransport.fromSql(try stmt.columnTextSlice(3));
        const live_sessions = try self.sessionsForProject(allocator, project_id, .live);
        errdefer {
            for (live_sessions) |*session| session.deinit(allocator);
            allocator.free(live_sessions);
        }
        const interrupted_sessions = try self.sessionsForProject(allocator, project_id, .interrupted);

        return .{
            .id = id,
            .name = name,
            .path = path,
            .transport = transport,
            .live_sessions = live_sessions,
            .interrupted_sessions = interrupted_sessions,
        };
    }

    fn migrate(self: *Store) StoreError!void {
        // Bootstrap the version table (always safe to run)
        try self.execScript(
            "create table if not exists schema_version (version integer not null)",
        );

        const version = try self.schemaVersion();

        // Each step commits with the version that describes it, or not at all.
        // These used to be two independent writes, and `setSchemaVersion` was
        // itself a delete followed by an insert — two windows in which the
        // schema was ahead of the number recording it. Landing in one of them
        // was unrecoverable: the replay hit `alter table add column` on a
        // column that already existed, `Store.open` failed for good, and the
        // app answered every launch with an alert telling the user to delete
        // their database.
        if (version < 1) try self.runMigration(1, migrateV1);
        if (version < 2) try self.runMigration(2, migrateV2);
        if (version < 3) try self.runMigration(3, migrateV3);
    }

    fn runMigration(self: *Store, version: u32, step: *const fn (*Store) StoreError!void) StoreError!void {
        try self.execScript("begin immediate");
        errdefer self.execScript("rollback") catch {};
        try step(self);
        try self.setSchemaVersion(version);
        try self.execScript("commit");
    }

    fn schemaVersion(self: *Store) StoreError!u32 {
        var stmt = try Statement.init(self.db, "select version from schema_version limit 1");
        defer stmt.deinit();
        if (!try stmt.step()) return 0;
        const v = stmt.columnInt64(0);
        if (v < 0 or v > std.math.maxInt(u32)) return error.InvalidData;
        return @intCast(v);
    }

    /// One statement, not a delete followed by an insert: the gap between those
    /// two left a database with no version row at all, which reads as 0 and
    /// replays every migration from the beginning.
    fn setSchemaVersion(self: *Store, version: u32) StoreError!void {
        try self.execScript("delete from schema_version");
        var stmt = try Statement.init(self.db, "insert into schema_version (version) values (?1)");
        defer stmt.deinit();
        try stmt.bindInt64(1, @intCast(version));
        try stmt.expectDone();
    }

    fn migrateV1(self: *Store) StoreError!void {
        try self.execScript(
            "create table if not exists projects (\n" ++
                "    id text primary key not null,\n" ++
                "    name text not null,\n" ++
                "    note_body text not null,\n" ++
                "    updated_at integer not null,\n" ++
                "    last_opened_at integer not null\n" ++
                ");\n" ++
                "\n" ++
                "create table if not exists sessions (\n" ++
                "    id text primary key not null,\n" ++
                "    project_id text not null references projects(id) on delete cascade,\n" ++
                "    transport text not null,\n" ++
                "    target_label text not null,\n" ++
                "    title text not null,\n" ++
                "    shell text not null,\n" ++
                "    initial_cwd text,\n" ++
                "    last_cwd text,\n" ++
                "    state text not null,\n" ++
                "    close_reason text,\n" ++
                "    exit_status integer,\n" ++
                "    updated_at integer not null,\n" ++
                "    created_at integer not null\n" ++
                ");\n" ++
                "\n" ++
                "create table if not exists snapshots (\n" ++
                "    id text primary key not null,\n" ++
                "    session_id text not null references sessions(id) on delete cascade,\n" ++
                "    kind text not null,\n" ++
                "    cwd text,\n" ++
                "    cols integer not null,\n" ++
                "    rows integer not null,\n" ++
                "    line_count integer not null,\n" ++
                "    payload blob not null,\n" ++
                "    created_at integer not null\n" ++
                ");\n" ++
                "\n" ++
                "create index if not exists idx_sessions_project_id on sessions(project_id);\n" ++
                "create index if not exists idx_sessions_state on sessions(state);\n" ++
                "create index if not exists idx_snapshots_session_id on snapshots(session_id);\n" ++
                "\n" ++
                "create table if not exists timeline_events (\n" ++
                "    id text primary key not null,\n" ++
                "    project_id text not null references projects(id) on delete cascade,\n" ++
                "    session_id text,\n" ++
                "    event_type text not null,\n" ++
                "    created_at integer not null\n" ++
                ");\n" ++
                "create index if not exists idx_timeline_project_id on timeline_events(project_id);\n" ++
                "create index if not exists idx_timeline_created_at on timeline_events(created_at);",
        );
    }

    /// `alter table add column` is not idempotent, and a database that predates
    /// the transaction above can still be sitting mid-migration. Adding only
    /// what is missing lets those recover instead of failing forever.
    fn migrateV2(self: *Store) StoreError!void {
        try self.addColumnIfMissing("projects", "path", "text not null default ''");
        try self.addColumnIfMissing("projects", "transport", "text not null default 'local'");
    }

    fn addColumnIfMissing(
        self: *Store,
        table: []const u8,
        column: []const u8,
        definition: []const u8,
    ) StoreError!void {
        if (try self.hasColumn(table, column)) return;
        const sql = try std.fmt.allocPrint(
            std.heap.c_allocator,
            "alter table {s} add column {s} {s}",
            .{ table, column, definition },
        );
        defer std.heap.c_allocator.free(sql);
        try self.execScript(sql);
    }

    /// The only SQL in this file built from a string rather than written out in
    /// full. Both callers pass compile-time literals — `pragma table_info` takes
    /// no bound parameters, so a table name cannot be one.
    fn hasColumn(self: *Store, table: []const u8, column: []const u8) StoreError!bool {
        const sql = try std.fmt.allocPrint(
            std.heap.c_allocator,
            "pragma table_info({s})",
            .{table},
        );
        defer std.heap.c_allocator.free(sql);

        var stmt = try Statement.init(self.db, sql);
        defer stmt.deinit();
        while (try stmt.step()) {
            const name = try stmt.columnTextSlice(1);
            if (std.mem.eql(u8, name, column)) return true;
        }
        return false;
    }

    fn migrateV3(self: *Store) StoreError!void {
        try self.addColumnIfMissing("sessions", "workspace_path", "text not null default ''");
    }

    fn sessionsForProject(
        self: *Store,
        allocator: std.mem.Allocator,
        project_id: []const u8,
        state: models.SessionState,
    ) StoreError![]models.SessionSummary {
        // Opening order, not recency: this list *is* the tab bar, left to right,
        // and restore replays it the same way. Sorting by `updated_at` would let
        // a rename or a `cd` slide a tab across the bar, and every new tab —
        // appended on the right while the app runs — would jump to the far left
        // the next time the project is read back.
        var stmt = try Statement.init(
            self.db,
            "select id, title, transport, target_label, last_cwd, close_reason, workspace_path\n" ++
                " from sessions\n" ++
                " where project_id = ?1 and state = ?2\n" ++
                " order by created_at asc, rowid asc",
        );
        defer stmt.deinit();
        try stmt.bindText(1, project_id);
        try stmt.bindText(2, state.asSql());

        var items: std.ArrayList(models.SessionSummary) = .empty;
        defer items.deinit(allocator);

        while (try stmt.step()) {
            const transport = try models.SessionTransport.fromSql(try stmt.columnTextSlice(2));
            const close_reason = if (try stmt.columnOptionalTextSlice(5)) |value|
                try models.CloseReason.fromSql(value)
            else
                models.CloseReason.user_closed;

            try items.append(allocator, .{
                .id = try stmt.columnOwnedText(allocator, 0),
                .title = try stmt.columnOwnedText(allocator, 1),
                .transport = transport,
                .target_label = try stmt.columnOwnedText(allocator, 3),
                .last_cwd = try stmt.columnOptionalOwnedText(allocator, 4),
                .workspace_path = try stmt.columnOwnedText(allocator, 6),
                .close_reason = close_reason,
            });
        }

        return items.toOwnedSlice(allocator);
    }

    fn touchProject(self: *Store, project_id: []const u8) StoreError!void {
        var stmt = try Statement.init(
            self.db,
            "update projects\n" ++
                " set updated_at = ?2\n" ++
                " where id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindText(1, project_id);
        try stmt.bindInt64(2, now());
        try stmt.expectDone();
    }

    fn touchProjectBySession(self: *Store, session_id: []const u8) StoreError!void {
        var stmt = try Statement.init(
            self.db,
            "update projects set updated_at = ?2\n" ++
                " where id = (select project_id from sessions where id = ?1)",
        );
        defer stmt.deinit();
        try stmt.bindText(1, session_id);
        try stmt.bindInt64(2, now());
        try stmt.expectDone();
    }

    fn projectIdForSession(self: *Store, allocator: std.mem.Allocator, session_id: []const u8) StoreError![]u8 {
        var stmt = try Statement.init(
            self.db,
            "select project_id from sessions where id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindText(1, session_id);
        if (!try stmt.step()) return error.Database;
        return stmt.columnOwnedText(allocator, 0);
    }

    fn sessionExists(self: *Store, session_id: []const u8) StoreError!bool {
        var stmt = try Statement.init(
            self.db,
            "select 1 from sessions where id = ?1",
        );
        defer stmt.deinit();
        try stmt.bindText(1, session_id);
        return stmt.step();
    }

    /// Test-only. Production code has no business running arbitrary SQL: every
    /// real statement in this file is a compile-time literal with bound
    /// parameters, and `c_api.zig` exports no way to reach this. It exists so
    /// the migration tests can build the half-migrated databases that a crash
    /// leaves behind, which is otherwise unreachable from outside.
    pub fn execForTesting(self: *Store, sql: []const u8) StoreError!void {
        return self.execScript(sql);
    }

    fn execScript(self: *Store, sql: []const u8) StoreError!void {
        const sql_z = try std.heap.c_allocator.dupeSentinel(u8, sql, 0);
        defer std.heap.c_allocator.free(sql_z);

        var err_msg: [*c]u8 = null;
        defer if (err_msg) |msg| sqlite.sqlite3_free(msg);

        const code = sqlite.sqlite3_exec(self.db, sql_z.ptr, null, null, &err_msg);
        if (code != sqlite.SQLITE_OK) {
            // `sqlite3_exec` writes the more specific message here — which
            // statement of a multi-statement script failed, and why — and it was
            // being freed unread.
            if (err_msg) |msg| std.log.err("sqlite exec: {s}", .{std.mem.span(msg)});
        }
        try checkSqlite(code, self.db);
    }
};

const Statement = struct {
    db: *sqlite.sqlite3,
    stmt: *sqlite.sqlite3_stmt,

    fn init(db: *sqlite.sqlite3, sql: []const u8) StoreError!Statement {
        const sql_z = try std.heap.c_allocator.dupeSentinel(u8, sql, 0);
        defer std.heap.c_allocator.free(sql_z);

        var stmt: ?*sqlite.sqlite3_stmt = null;
        try checkSqlite(sqlite.sqlite3_prepare_v2(db, sql_z.ptr, -1, &stmt, null), db);
        return .{ .db = db, .stmt = stmt.? };
    }

    fn deinit(self: *Statement) void {
        _ = sqlite.sqlite3_finalize(self.stmt);
    }

    fn bindText(self: *Statement, index: c_int, value: []const u8) StoreError!void {
        const empty = "";
        try checkSqlite(
            sqlite.sqlite3_bind_text(
                self.stmt,
                index,
                if (value.len == 0) @ptrCast(empty) else @ptrCast(value.ptr),
                @intCast(value.len),
                null,
            ),
            self.db,
        );
    }

    fn bindOptionalText(self: *Statement, index: c_int, value: ?[]const u8) StoreError!void {
        if (value) |text| {
            try self.bindText(index, text);
        } else {
            try checkSqlite(sqlite.sqlite3_bind_null(self.stmt, index), self.db);
        }
    }

    fn bindInt64(self: *Statement, index: c_int, value: i64) StoreError!void {
        try checkSqlite(sqlite.sqlite3_bind_int64(self.stmt, index, value), self.db);
    }

    fn bindBlob(self: *Statement, index: c_int, value: []const u8) StoreError!void {
        try checkSqlite(
            sqlite.sqlite3_bind_blob(
                self.stmt,
                index,
                if (value.len == 0) null else value.ptr,
                @intCast(value.len),
                null,
            ),
            self.db,
        );
    }

    fn step(self: *Statement) StoreError!bool {
        return switch (sqlite.sqlite3_step(self.stmt)) {
            sqlite.SQLITE_ROW => true,
            sqlite.SQLITE_DONE => false,
            else => error.Database,
        };
    }

    fn expectDone(self: *Statement) StoreError!void {
        if (try self.step()) return error.Database;
    }

    fn columnInt64(self: *Statement, index: c_int) i64 {
        return sqlite.sqlite3_column_int64(self.stmt, index);
    }

    fn columnOwnedText(self: *Statement, allocator: std.mem.Allocator, index: c_int) StoreError![]u8 {
        return allocator.dupe(u8, try self.columnTextSlice(index));
    }

    fn columnOptionalOwnedText(self: *Statement, allocator: std.mem.Allocator, index: c_int) StoreError!?[]u8 {
        if (try self.columnOptionalTextSlice(index)) |value| {
            return @as(?[]u8, try allocator.dupe(u8, value));
        }
        return null;
    }

    fn columnTextSlice(self: *Statement, index: c_int) StoreError![]const u8 {
        if (sqlite.sqlite3_column_type(self.stmt, index) == sqlite.SQLITE_NULL) return error.InvalidData;
        const text = sqlite.sqlite3_column_text(self.stmt, index) orelse return error.InvalidData;
        return std.mem.span(text);
    }

    fn columnOptionalTextSlice(self: *Statement, index: c_int) StoreError!?[]const u8 {
        if (sqlite.sqlite3_column_type(self.stmt, index) == sqlite.SQLITE_NULL) return null;
        const text = sqlite.sqlite3_column_text(self.stmt, index) orelse return error.InvalidData;
        return std.mem.span(text);
    }

    fn columnBlobOwned(self: *Statement, allocator: std.mem.Allocator, index: c_int) StoreError![]u8 {
        const bytes = sqlite.sqlite3_column_bytes(self.stmt, index);
        const blob_ptr = sqlite.sqlite3_column_blob(self.stmt, index);
        if (bytes == 0) return allocator.alloc(u8, 0);
        if (blob_ptr == null) return error.InvalidData;
        const slice = @as([*]const u8, @ptrCast(blob_ptr.?))[0..@intCast(bytes)];
        return allocator.dupe(u8, slice);
    }
};

fn now() i64 {
    var timestamp: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &timestamp);
    return @as(i64, @intCast(timestamp.sec)) * std.time.ns_per_s + @as(i64, @intCast(timestamp.nsec));
}

fn encodeTerminalGridLines(grid: models.TerminalGridInput) StoreError![]u8 {
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(std.heap.c_allocator);

    for (grid.lines, 0..) |line, index| {
        if (index > 0) try buffer.append(std.heap.c_allocator, '\n');
        try buffer.appendSlice(std.heap.c_allocator, line);
    }

    return buffer.toOwnedSlice(std.heap.c_allocator);
}

/// Every sqlite failure used to collapse to a bare `error.Database`, and the
/// handle carrying the explanation was taken as a parameter and then discarded.
/// So a store that would not open — including the migration failure that made
/// the app unlaunchable — reached the user as "Project operation failed (code
/// 4)" with nothing anywhere saying why.
///
/// This is the same gap the git lookups already closed by keeping stderr; the
/// database layer never got it.
fn checkSqlite(code: c_int, db: ?*sqlite.sqlite3) StoreError!void {
    if (code == sqlite.SQLITE_OK) return;
    if (code == sqlite.SQLITE_DONE) return;
    if (code == sqlite.SQLITE_ROW) return;
    if (db) |handle| {
        if (sqlite.sqlite3_errmsg(handle)) |message| {
            std.log.err("sqlite {d}: {s}", .{ code, std.mem.span(message) });
            return error.Database;
        }
    }
    std.log.err("sqlite {d}", .{code});
    return error.Database;
}
