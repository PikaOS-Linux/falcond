const std = @import("std");
const otter_utils = @import("otter_utils");
const capacity_mod = @import("dmemcg/capacity.zig");
const path_mod = @import("dmemcg/path.zig");

const log = std.log.scoped(.dmemcg);
inline fn ioGlobal() std.Io {
    return otter_utils.io.get();
}

const cgroup_root = path_mod.cgroup_root;
const capacity_path = cgroup_root ++ "/dmem.capacity";
const root_controllers_path = cgroup_root ++ "/cgroup.controllers";
const max_file_size = 128 * 1024;

pub const Region = capacity_mod.Region;
pub const ProtectState = capacity_mod.ProtectState;
pub const parseCapacity = capacity_mod.parseCapacity;
pub const freeRegions = capacity_mod.freeRegions;
pub const formatLowPayload = capacity_mod.formatLowPayload;

pub const parseUnifiedCgroupPath = path_mod.parseUnifiedCgroupPath;
pub const sanitizeProfileName = path_mod.sanitizeProfileName;
pub const canonicalizeSourcePath = path_mod.canonicalizeSourcePath;
pub const cgroupFsPathFromUnified = path_mod.cgroupFsPathFromUnified;

/// Stands in for a profile where a compositor names the program in front.
pub const foreground_idx: u8 = std.math.maxInt(u8);
/// Stands in for a profile for what Steam starts.
pub const steam_idx: u8 = foreground_idx - 1;

pub const Availability = enum {
    available,
    no_cgroup_v2,
    no_dmem_controller,
    no_capacity_file,
    no_regions,
    hierarchy_not_enabled,
    cannot_prepare_parent,
    permission_denied,
};

pub const ParentRecord = struct {
    source_path: []const u8,
    other_child_path: []const u8,
    prepared: bool = false,
    subtree_dmem_enabled: bool = false,
    ref_count: u32 = 0,
    last_error: ?Availability = null,
};

pub const ProfileCgroupRecord = struct {
    source_path: []const u8,
    child_path: []const u8,
    profile_idx: u8,
    profile_name: []const u8,
    ref_count: u32 = 0,
    protected: bool = false,
    zeroed: bool = true,
    last_error: ?Availability = null,
};

pub const PidRecord = struct {
    pid: u32,
    profile_idx: u8,
    source_path: []const u8,
    child_path: []const u8,
};

const ChangedGroup = struct { path: []const u8, before: []const u8 };

pub const Manager = struct {
    allocator: std.mem.Allocator,
    availability: Availability,
    regions: []Region,
    pid_records: std.AutoHashMap(u32, PidRecord),
    parent_records: std.StringHashMap(ParentRecord),
    profile_cgroups: std.StringHashMap(ProfileCgroupRecord),
    root: []const u8 = cgroup_root,
    /// Groups of others, with the `dmem.low` they get back once no game needs them changed.
    changed: std.ArrayList(ChangedGroup) = .empty,
    last_error: ?Availability = null,

    pub fn init(allocator: std.mem.Allocator) Manager {
        var availability: Availability = .available;
        var regions: []Region = &.{};

        if (std.Io.Dir.accessAbsolute(ioGlobal(), cgroup_root, .{})) |_| {} else |err| {
            availability = mapAccessError(err, .no_cgroup_v2);
        }

        if (availability == .available) {
            const controllers = readFileAlloc(allocator, root_controllers_path) catch |err| blk: {
                availability = mapReadError(err, .no_dmem_controller);
                break :blk null;
            };
            if (controllers) |bytes| {
                defer allocator.free(bytes);
                if (!containsToken(bytes, "dmem")) {
                    availability = .no_dmem_controller;
                }
            }
        }

        if (availability == .available) {
            const capacity = readFileAlloc(allocator, capacity_path) catch |err| blk: {
                availability = mapReadError(err, .no_capacity_file);
                break :blk null;
            };
            if (capacity) |bytes| {
                defer allocator.free(bytes);
                regions = parseCapacity(allocator, bytes) catch |err| blk: {
                    log.debug("failed to parse dmem.capacity: {}", .{err});
                    availability = .no_regions;
                    break :blk &.{};
                };
                if (regions.len == 0) availability = .no_regions;
            }
        }

        return .{
            .allocator = allocator,
            .availability = availability,
            .regions = regions,
            .pid_records = std.AutoHashMap(u32, PidRecord).init(allocator),
            .parent_records = std.StringHashMap(ParentRecord).init(allocator),
            .profile_cgroups = std.StringHashMap(ProfileCgroupRecord).init(allocator),
            .last_error = if (availability == .available) null else availability,
        };
    }

    pub fn deinit(self: *Manager) void {
        self.reset();
        freeRegions(self.allocator, self.regions);
        self.pid_records.deinit();
        self.parent_records.deinit();
        self.profile_cgroups.deinit();
        self.changed.deinit(self.allocator);
    }

    pub fn trackPid(self: *Manager, profile_idx: u8, profile_name: []const u8, pid: u32, state: ProtectState) void {
        if (self.availability != .available) return;

        const current_path = readPidCgroupPath(self.allocator, pid) catch |err| {
            self.noteError(mapTrackError(err));
            return;
        };
        defer self.allocator.free(current_path);

        const source_slice = canonicalizeSourcePath(current_path);
        const source_path = self.allocator.dupe(u8, source_slice) catch {
            self.noteError(.cannot_prepare_parent);
            return;
        };
        defer self.allocator.free(source_path);

        self.trackPidInSource(profile_idx, profile_name, pid, source_path, state) catch |err| {
            self.noteError(mapTrackError(err));
        };
    }

    pub fn releasePid(self: *Manager, profile_idx: u8, pid: u32) void {
        const current = self.pid_records.get(pid) orelse return;
        if (current.profile_idx != profile_idx) return;

        const removed = self.pid_records.fetchRemove(pid).?;
        defer self.freePidRecord(removed.value);

        if (self.parent_records.getPtr(removed.value.source_path)) |parent| {
            if (parent.ref_count > 0) parent.ref_count -= 1;
        }

        const key = removed.value.child_path;
        if (self.profile_cgroups.getPtr(key)) |record| {
            if (record.ref_count > 0) record.ref_count -= 1;
            if (record.ref_count == 0) {
                self.writeLow(record, .inactive);
            }
        }
    }

    /// Brings the programs `pid` started before it was tracked into its group; later ones are born there.
    pub fn adoptDescendants(self: *Manager, pid: u32) void {
        const record = self.pid_records.get(pid) orelse return;
        self.adoptChildren(pid, record.child_path);
    }

    fn adoptChildren(self: *Manager, pid: u32, group: []const u8) void {
        const path = std.fmt.allocPrint(self.allocator, "/proc/{d}/task/{d}/children", .{ pid, pid }) catch return;
        defer self.allocator.free(path);
        const list = readFileAlloc(self.allocator, path) catch return;
        defer self.allocator.free(list);
        var it = std.mem.tokenizeAny(u8, list, " \n");
        while (it.next()) |text| {
            const child = std.fmt.parseUnsigned(u32, text, 10) catch continue;
            // One of a profile has its own group.
            if (!self.pid_records.contains(child)) movePidToChild(self.allocator, child, group) catch {};
            // Asked only after the move, so that no program can slip through in between.
            self.adoptChildren(child, group);
        }
    }

    /// Whether `pid` is in a protected group, put there itself or born in it.
    pub fn protectsPid(self: *const Manager, pid: u32) bool {
        const path = readPidCgroupPath(self.allocator, pid) catch return false;
        defer self.allocator.free(path);
        var it = self.profile_cgroups.valueIterator();
        while (it.next()) |record| {
            if (record.protected and path_mod.contains(record.child_path, path)) return true;
        }
        return false;
    }

    /// The program protected for being in front rather than by its profile.
    pub fn protectedForeground(self: *const Manager) ?u32 {
        var it = self.pid_records.valueIterator();
        while (it.next()) |record| {
            if (record.profile_idx == foreground_idx) return record.pid;
        }
        return null;
    }

    /// Removes the groups of `profile_idx` whose programs have all ended.
    pub fn removeEmptied(self: *Manager, profile_idx: u8) void {
        var emptied: std.ArrayList([]const u8) = .empty;
        defer emptied.deinit(self.allocator);

        var it = self.profile_cgroups.valueIterator();
        while (it.next()) |record| {
            if (record.profile_idx != profile_idx or record.ref_count != 0) continue;
            // Refused while a program is left inside.
            std.Io.Dir.deleteDirAbsolute(ioGlobal(), record.child_path) catch |err| if (err != error.FileNotFound) continue;
            emptied.append(self.allocator, record.child_path) catch {};
        }
        for (emptied.items) |key| self.removeProfileRecord(key);
    }

    pub fn activateProfile(self: *Manager, profile_idx: u8) void {
        var it = self.profile_cgroups.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.profile_idx == profile_idx) {
                self.writeLow(entry.value_ptr, .active);
            }
        }
    }

    pub fn deactivateProfile(self: *Manager, profile_idx: u8) void {
        var it = self.profile_cgroups.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.profile_idx == profile_idx) {
                self.writeLow(entry.value_ptr, .inactive);
            }
        }
    }

    pub fn reconcile(self: *Manager) void {
        if (self.availability != .available) return;

        self.removeVanishedCgroups();

        var it = self.pid_records.iterator();
        while (it.next()) |entry| {
            movePidToChild(self.allocator, entry.key_ptr.*, entry.value_ptr.child_path) catch {};
        }

        var pit = self.profile_cgroups.iterator();
        while (pit.next()) |entry| {
            self.writeLow(entry.value_ptr, if (entry.value_ptr.protected) .active else .inactive);
        }
    }

    pub fn reset(self: *Manager) void {
        var active_it = self.profile_cgroups.valueIterator();
        while (active_it.next()) |record| self.writeLow(record, .inactive);

        var pcg_it = self.profile_cgroups.iterator();
        while (pcg_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.source_path);
            self.allocator.free(entry.value_ptr.profile_name);
        }
        self.profile_cgroups.clearRetainingCapacity();

        var parent_it = self.parent_records.iterator();
        while (parent_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.other_child_path);
        }
        self.parent_records.clearRetainingCapacity();

        var pid_it = self.pid_records.iterator();
        while (pid_it.next()) |entry| {
            self.freePidRecord(entry.value_ptr.*);
        }
        self.pid_records.clearRetainingCapacity();
    }

    pub fn trackPidForTest(self: *Manager, profile_idx: u8, profile_name: []const u8, pid: u32, child_path: []const u8, state: ProtectState) void {
        const source_path = canonicalizeSourcePath(child_path);
        self.trackPidInSource(profile_idx, profile_name, pid, source_path, state) catch unreachable;
    }

    fn trackPidInSource(self: *Manager, profile_idx: u8, profile_name: []const u8, pid: u32, source_path: []const u8, state: ProtectState) !void {
        var new_pid_record = true;
        if (self.pid_records.get(pid)) |old| {
            if (old.profile_idx == profile_idx and std.mem.eql(u8, old.source_path, source_path)) {
                new_pid_record = false;
            } else {
                self.releasePid(old.profile_idx, pid);
            }
        }

        var parent = try self.ensureParentRecord(source_path);
        const child_path = try self.profileChildPath(parent.source_path, profile_idx, profile_name);
        defer self.allocator.free(child_path);

        var record = try self.ensureProfileRecord(parent.source_path, child_path, profile_idx, profile_name);

        if (new_pid_record) {
            const pid_record = PidRecord{
                .pid = pid,
                .profile_idx = profile_idx,
                .source_path = try self.allocator.dupe(u8, parent.source_path),
                .child_path = try self.allocator.dupe(u8, record.child_path),
            };
            errdefer self.freePidRecord(pid_record);
            try self.pid_records.put(pid, pid_record);

            parent.ref_count += 1;
            record.ref_count += 1;
        }

        if (self.availability == .available) {
            if (!parent.prepared) {
                self.prepareParentForDmem(parent, record, pid) catch |err| {
                    const mapped = mapTrackError(err);
                    parent.last_error = mapped;
                    record.last_error = mapped;
                    self.noteError(mapped);
                    return;
                };
            } else {
                try makeDir(record.child_path);
            }
        }

        if (self.availability == .available) {
            try movePidToChild(self.allocator, pid, record.child_path);
        }

        self.writeLow(record, state);
    }

    fn ensureParentRecord(self: *Manager, source_path: []const u8) !*ParentRecord {
        if (self.parent_records.getPtr(source_path)) |record| return record;

        const key = try self.allocator.dupe(u8, source_path);
        errdefer self.allocator.free(key);

        const other_child = try std.fmt.allocPrint(self.allocator, "{s}/falcond-dmem-other", .{source_path});
        errdefer self.allocator.free(other_child);

        try self.parent_records.put(key, .{
            .source_path = key,
            .other_child_path = other_child,
        });
        return self.parent_records.getPtr(key).?;
    }

    fn ensureProfileRecord(
        self: *Manager,
        source_path: []const u8,
        child_path: []const u8,
        profile_idx: u8,
        profile_name: []const u8,
    ) !*ProfileCgroupRecord {
        if (self.profile_cgroups.getPtr(child_path)) |record| return record;

        const key = try self.allocator.dupe(u8, child_path);
        errdefer self.allocator.free(key);

        const source_copy = try self.allocator.dupe(u8, source_path);
        errdefer self.allocator.free(source_copy);

        const name_copy = try self.allocator.dupe(u8, profile_name);
        errdefer self.allocator.free(name_copy);

        try self.profile_cgroups.put(key, .{
            .source_path = source_copy,
            .child_path = key,
            .profile_idx = profile_idx,
            .profile_name = name_copy,
        });
        return self.profile_cgroups.getPtr(key).?;
    }

    fn profileChildPath(self: *Manager, source_path: []const u8, profile_idx: u8, profile_name: []const u8) ![]const u8 {
        var prefix_buf: [32]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&prefix_buf, "falcond-dmem-p{d:0>2}-", .{profile_idx});
        var safe_buf: [path_mod.max_child_name_len]u8 = undefined;
        const safe_limit = if (prefix.len >= path_mod.max_child_name_len) 0 else path_mod.max_child_name_len - prefix.len;
        const safe = path_mod.sanitizeProfileName(safe_buf[0..safe_limit], profile_name);
        return std.fmt.allocPrint(self.allocator, "{s}/{s}{s}", .{ source_path, prefix, safe });
    }

    fn prepareParentForDmem(self: *Manager, parent: *ParentRecord, first: *ProfileCgroupRecord, first_pid: u32) !void {
        if (!try containsController(self.allocator, parent.source_path, "dmem")) {
            try enableDmemOnSafeAncestors(self.allocator, parent.source_path);
        }
        if (!try containsController(self.allocator, parent.source_path, "dmem")) return error.HierarchyNotEnabled;

        try makeDir(parent.other_child_path);
        try makeDir(first.child_path);
        try movePidToChild(self.allocator, first_pid, first.child_path);
        try self.moveInternalParentPids(parent.source_path, first.child_path, parent.other_child_path, first.profile_idx, first_pid);
        try writeFile(self.allocator, parent.source_path, "cgroup.subtree_control", "+dmem");

        parent.prepared = true;
        parent.subtree_dmem_enabled = true;
        try writeLowPath(self.allocator, parent.other_child_path, self.regions, .inactive);
    }

    fn moveInternalParentPids(self: *Manager, source_path: []const u8, protected_child: []const u8, other_child: []const u8, profile_idx: u8, first_pid: u32) !void {
        var attempts: u8 = 0;
        while (attempts < 8) : (attempts += 1) {
            const pids = try readCgroupProcs(self.allocator, source_path);
            defer self.allocator.free(pids);
            if (pids.len == 0) return;

            for (pids) |pid| {
                const target = if (pid == first_pid or self.pidBelongsToProfile(pid, profile_idx)) protected_child else other_child;
                movePidToChild(self.allocator, pid, target) catch {};
            }
        }

        return error.ParentStillPopulated;
    }

    fn pidBelongsToProfile(self: *Manager, pid: u32, profile_idx: u8) bool {
        if (self.pid_records.get(pid)) |record| {
            return record.profile_idx == profile_idx;
        }
        return false;
    }

    fn removeVanishedCgroups(self: *Manager) void {
        var vanished_profiles: std.ArrayList([]const u8) = .empty;
        defer vanished_profiles.deinit(self.allocator);

        var pcg_it = self.profile_cgroups.iterator();
        while (pcg_it.next()) |entry| {
            if (!pathExists(entry.value_ptr.child_path)) {
                vanished_profiles.append(self.allocator, entry.key_ptr.*) catch {};
            }
        }

        for (vanished_profiles.items) |key| {
            self.removeProfileRecord(key);
        }

        var vanished_parents: std.ArrayList([]const u8) = .empty;
        defer vanished_parents.deinit(self.allocator);

        var parent_it = self.parent_records.iterator();
        while (parent_it.next()) |entry| {
            if (!pathExists(entry.value_ptr.source_path)) {
                vanished_parents.append(self.allocator, entry.key_ptr.*) catch {};
            }
        }

        for (vanished_parents.items) |key| {
            if (self.parent_records.fetchRemove(key)) |removed| {
                self.allocator.free(removed.key);
                self.allocator.free(removed.value.other_child_path);
            }
        }
    }

    fn removeProfileRecord(self: *Manager, key: []const u8) void {
        const removed = self.profile_cgroups.fetchRemove(key) orelse return;
        defer {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value.source_path);
            self.allocator.free(removed.value.profile_name);
        }

        var to_remove: std.ArrayList(u32) = .empty;
        defer to_remove.deinit(self.allocator);

        var pid_it = self.pid_records.iterator();
        while (pid_it.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.child_path, removed.value.child_path)) {
                to_remove.append(self.allocator, entry.key_ptr.*) catch {};
            }
        }

        for (to_remove.items) |pid| {
            if (self.pid_records.fetchRemove(pid)) |pid_removed| {
                self.freePidRecord(pid_removed.value);
            }
        }
    }

    fn writeLow(self: *Manager, record: *ProfileCgroupRecord, state: ProtectState) void {
        if (self.availability != .available) {
            record.protected = state == .active;
            record.zeroed = state == .inactive;
            return;
        }

        writeLowPath(self.allocator, record.child_path, self.regions, state) catch |err| {
            const mapped = mapTrackError(err);
            record.last_error = mapped;
            record.protected = false;
            self.noteError(mapped);
            self.shieldProtected();
            return;
        };
        record.protected = state == .active;
        record.zeroed = state == .inactive;
        record.last_error = null;
        self.shieldProtected();
    }

    /// The kernel works protection out from the root down, so the game needs it on every group above it. A
    /// group also hands what it has on to everything inside, so any protected group beside that path would
    /// keep its programs' memory from the game: those give theirs up while the game is protected.
    fn shieldProtected(self: *Manager) void {
        while (self.changed.pop()) |group| {
            writeFile(self.allocator, group.path, "dmem.low", group.before) catch {};
            self.allocator.free(group.path);
            self.allocator.free(group.before);
        }

        var it = self.profile_cgroups.valueIterator();
        while (it.next()) |record| {
            if (!record.protected) continue;
            var path: []const u8 = record.source_path;
            while (path_mod.contains(self.root, path) and path.len > self.root.len) {
                self.changeLow(path, .active) catch |err| self.noteError(mapTrackError(err));
                const parent = std.fs.path.dirname(path).?;
                self.lowerUnprotected(parent) catch |err| self.noteError(mapTrackError(err));
                path = parent;
            }
        }
    }

    fn lowerUnprotected(self: *Manager, parent: []const u8) !void {
        var dir = try std.Io.Dir.openDirAbsolute(ioGlobal(), parent, .{ .iterate = true });
        defer dir.close(ioGlobal());
        var it = dir.iterate();
        while (try it.next(ioGlobal())) |entry| {
            if (entry.kind != .directory) continue;
            const path = try std.fs.path.join(self.allocator, &.{ parent, entry.name });
            defer self.allocator.free(path);
            // Groups come and go while this runs.
            if (!self.protects(path)) self.changeLow(path, .inactive) catch {};
        }
    }

    fn changeLow(self: *Manager, path: []const u8, state: ProtectState) !void {
        const low_path = try std.fmt.allocPrint(self.allocator, "{s}/dmem.low", .{path});
        defer self.allocator.free(low_path);
        const before = try readFileAlloc(self.allocator, low_path);
        errdefer self.allocator.free(before);
        const wanted = try formatLowPayload(self.allocator, self.regions, state);
        defer self.allocator.free(wanted);
        if (std.mem.eql(u8, before, wanted)) return self.allocator.free(before);

        const kept = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(kept);
        try self.changed.append(self.allocator, .{ .path = kept, .before = before });
        errdefer _ = self.changed.pop();
        try writeFile(self.allocator, path, "dmem.low", wanted);
    }

    fn protects(self: *Manager, path: []const u8) bool {
        var it = self.profile_cgroups.valueIterator();
        while (it.next()) |record| {
            if (record.protected and path_mod.contains(path, record.source_path)) return true;
        }
        return false;
    }

    fn noteError(self: *Manager, availability: Availability) void {
        self.last_error = availability;
    }

    fn freePidRecord(self: *Manager, record: PidRecord) void {
        self.allocator.free(record.source_path);
        self.allocator.free(record.child_path);
    }
};

fn readPidCgroupPath(allocator: std.mem.Allocator, pid: u32) ![]const u8 {
    const proc_path = try std.fmt.allocPrint(allocator, "/proc/{d}/cgroup", .{pid});
    defer allocator.free(proc_path);

    const content = try readFileAlloc(allocator, proc_path);
    defer allocator.free(content);

    const relative = try path_mod.parseUnifiedCgroupPath(content);
    return try path_mod.cgroupFsPathFromUnified(allocator, relative);
}

fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const io = ioGlobal();
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    const buf = try allocator.alloc(u8, max_file_size);
    errdefer allocator.free(buf);
    const len = try file.readPositionalAll(io, buf, 0);
    return try allocator.realloc(buf, len);
}

fn containsController(allocator: std.mem.Allocator, path: []const u8, controller: []const u8) !bool {
    const controllers_path = try std.fmt.allocPrint(allocator, "{s}/cgroup.controllers", .{path});
    defer allocator.free(controllers_path);
    const bytes = try readFileAlloc(allocator, controllers_path);
    defer allocator.free(bytes);
    return containsToken(bytes, controller);
}

fn containsToken(content: []const u8, token: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, content, " \n\r\t");
    while (it.next()) |item| {
        if (std.mem.eql(u8, item, token)) return true;
    }
    return false;
}

fn enableDmemOnSafeAncestors(allocator: std.mem.Allocator, source_path: []const u8) !void {
    if (!std.mem.startsWith(u8, source_path, cgroup_root)) return error.InvalidCgroupPath;
    var offset: usize = cgroup_root.len;
    while (offset < source_path.len) {
        while (offset < source_path.len and source_path[offset] == '/') offset += 1;
        while (offset < source_path.len and source_path[offset] != '/') offset += 1;
        const ancestor = source_path[0..offset];

        if (try containsController(allocator, ancestor, "dmem")) {
            if (std.mem.eql(u8, ancestor, cgroup_root) or try cgroupProcsEmpty(allocator, ancestor)) {
                writeFile(allocator, ancestor, "cgroup.subtree_control", "+dmem") catch {};
            } else {
                return;
            }
        }
    }
}

fn cgroupProcsEmpty(allocator: std.mem.Allocator, path: []const u8) !bool {
    const pids = try readCgroupProcs(allocator, path);
    defer allocator.free(pids);
    return pids.len == 0;
}

fn readCgroupProcs(allocator: std.mem.Allocator, path: []const u8) ![]u32 {
    const procs_path = try std.fmt.allocPrint(allocator, "{s}/cgroup.procs", .{path});
    defer allocator.free(procs_path);
    const bytes = try readFileAlloc(allocator, procs_path);
    defer allocator.free(bytes);

    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(allocator);
    var it = std.mem.tokenizeAny(u8, bytes, " \n\r\t");
    while (it.next()) |pid_text| {
        const pid = std.fmt.parseUnsigned(u32, pid_text, 10) catch continue;
        try out.append(allocator, pid);
    }
    return try out.toOwnedSlice(allocator);
}

fn makeDir(path: []const u8) !void {
    std.Io.Dir.createDirAbsolute(ioGlobal(), path, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(ioGlobal(), path, .{}) catch return false;
    return true;
}

fn movePidToChild(allocator: std.mem.Allocator, pid: u32, child_path: []const u8) !void {
    const pid_text = try std.fmt.allocPrint(allocator, "{d}", .{pid});
    defer allocator.free(pid_text);
    try writeFile(allocator, child_path, "cgroup.procs", pid_text);
}

fn writeLowPath(allocator: std.mem.Allocator, child_path: []const u8, regions: []const Region, state: ProtectState) !void {
    const payload = try formatLowPayload(allocator, regions, state);
    defer allocator.free(payload);
    try writeFile(allocator, child_path, "dmem.low", payload);
}

fn writeFile(allocator: std.mem.Allocator, dir_path: []const u8, file_name: []const u8, content: []const u8) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, file_name });
    defer allocator.free(path);

    const file = try std.Io.Dir.openFileAbsolute(ioGlobal(), path, .{ .mode = .write_only });
    defer file.close(ioGlobal());
    try file.writeStreamingAll(ioGlobal(), content);
}

fn mapAccessError(err: anyerror, fallback: Availability) Availability {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => .permission_denied,
        error.FileNotFound, error.NotDir => fallback,
        else => fallback,
    };
}

fn mapReadError(err: anyerror, fallback: Availability) Availability {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => .permission_denied,
        error.FileNotFound, error.NotDir => fallback,
        else => fallback,
    };
}

fn mapTrackError(err: anyerror) Availability {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => .permission_denied,
        error.HierarchyNotEnabled => .hierarchy_not_enabled,
        error.FileNotFound, error.NotDir => .hierarchy_not_enabled,
        error.ParentStillPopulated, error.Busy => .cannot_prepare_parent,
        else => .cannot_prepare_parent,
    };
}

test "manager refcounts multiple pids in one profile cgroup and zeroes on final release" {
    var manager = Manager.init(std.testing.allocator);
    defer manager.deinit();
    manager.availability = .no_capacity_file;

    manager.trackPidForTest(7, "Game.exe", 101, "/sys/fs/cgroup/app.scope/falcond-dmem-p07-Game.exe", .active);
    manager.trackPidForTest(7, "Game.exe", 102, "/sys/fs/cgroup/app.scope/falcond-dmem-p07-Game.exe", .active);

    try std.testing.expectEqual(@as(usize, 2), manager.pid_records.count());
    try std.testing.expectEqual(@as(u32, 2), manager.profile_cgroups.get("/sys/fs/cgroup/app.scope/falcond-dmem-p07-Game.exe").?.ref_count);

    manager.releasePid(7, 101);
    try std.testing.expectEqual(@as(u32, 1), manager.profile_cgroups.get("/sys/fs/cgroup/app.scope/falcond-dmem-p07-Game.exe").?.ref_count);
    try std.testing.expect(!manager.profile_cgroups.get("/sys/fs/cgroup/app.scope/falcond-dmem-p07-Game.exe").?.zeroed);

    manager.releasePid(7, 102);
    try std.testing.expectEqual(@as(u32, 0), manager.profile_cgroups.get("/sys/fs/cgroup/app.scope/falcond-dmem-p07-Game.exe").?.ref_count);
    try std.testing.expect(manager.profile_cgroups.get("/sys/fs/cgroup/app.scope/falcond-dmem-p07-Game.exe").?.zeroed);
}

test "runtime errors do not change base availability" {
    var manager = Manager.init(std.testing.allocator);
    defer manager.deinit();
    manager.availability = .available;

    manager.noteError(.permission_denied);

    try std.testing.expectEqual(Availability.available, manager.availability);
    try std.testing.expectEqual(@as(?Availability, .permission_denied), manager.last_error);
}

test "failed parent prep keeps pid ownership record for cleanup" {
    var manager = Manager.init(std.testing.allocator);
    defer manager.deinit();
    manager.availability = .available;

    manager.trackPidForTest(3, "Game.exe", 333, "/definitely/not/a/cgroup/falcond-dmem-p03-Game.exe", .active);

    try std.testing.expectEqual(@as(?u8, 3), if (manager.pid_records.get(333)) |record| record.profile_idx else null);
    try std.testing.expectEqual(@as(usize, 1), manager.profile_cgroups.count());
}

test "moveInternalParentPids propagates cgroup.procs read failure" {
    var manager = Manager.init(std.testing.allocator);
    defer manager.deinit();

    try std.testing.expectError(error.FileNotFound, manager.moveInternalParentPids(
        "/definitely/not/a/cgroup",
        "/definitely/not/a/cgroup/falcond-dmem-p01-Game.exe",
        "/definitely/not/a/cgroup/falcond-dmem-other",
        1,
        100,
    ));
}

test "readFileAlloc reads absolute paths" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const rel_dir = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}/{s}", .{
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
    });
    defer std.testing.allocator.free(rel_dir);
    const rel_dir_z = try std.testing.allocator.dupeZ(u8, rel_dir);
    defer std.testing.allocator.free(rel_dir_z);
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_dir = std.mem.sliceTo(std.c.realpath(rel_dir_z, &real_buf) orelse return error.RealPathFailed, 0);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/controllers", .{abs_dir});
    defer std.testing.allocator.free(path);

    {
        const file = try std.Io.Dir.createFileAbsolute(ioGlobal(), path, .{});
        defer file.close(ioGlobal());
        try file.writeStreamingAll(ioGlobal(), "cpu dmem\n");
    }

    const bytes = try readFileAlloc(std.testing.allocator, path);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("cpu dmem\n", bytes);
}

test "a protected game has every group above it and none beside it" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.allocPrintSentinel(allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path}, 0);
    defer allocator.free(rel);
    const root = std.mem.sliceTo(std.c.realpath(rel, &real_buf) orelse return error.RealPathFailed, 0);

    // As dmemcg-booster leaves a session, with the game in the session's own scope and a browser beside it.
    const Case = struct { path: []const u8, before: []const u8, active: []const u8 };
    const cases = [_]Case{
        .{ .path = "/user.slice", .before = "vram 0\n", .active = "vram 8\n" },
        .{ .path = "/user.slice/session-c1.scope", .before = "vram 8\n", .active = "vram 8\n" },
        .{ .path = "/user.slice/session-c1.scope/falcond-dmem-p01-Game", .before = "vram 0\n", .active = "vram 8\n" },
        .{ .path = "/user.slice/session-c1.scope/falcond-dmem-other", .before = "vram 0\n", .active = "vram 0\n" },
        .{ .path = "/user.slice/user@1000.service", .before = "vram 8\n", .active = "vram 0\n" },
        .{ .path = "/user.slice/user@1000.service/browser.scope", .before = "vram 4\n", .active = "vram 4\n" },
        .{ .path = "/system.slice", .before = "vram 8\n", .active = "vram 0\n" },
    };
    for (cases) |case| {
        const path = try std.mem.concat(allocator, u8, &.{ root, case.path });
        defer allocator.free(path);
        try makeDir(path);
        const low = try std.mem.concat(allocator, u8, &.{ path, "/dmem.low" });
        defer allocator.free(low);
        (try std.Io.Dir.createFileAbsolute(ioGlobal(), low, .{})).close(ioGlobal());
        try writeFile(allocator, path, "dmem.low", case.before);
    }

    var manager = Manager.init(allocator);
    defer manager.deinit();
    freeRegions(allocator, manager.regions);
    manager.regions = try parseCapacity(allocator, "vram 8\n");
    manager.availability = .available;
    manager.root = root;
    const source = try std.mem.concat(allocator, u8, &.{ root, cases[1].path });
    defer allocator.free(source);
    const child = try std.mem.concat(allocator, u8, &.{ root, cases[2].path });
    defer allocator.free(child);
    _ = try manager.ensureProfileRecord(source, child, 1, "Game");

    for ([_]ProtectState{ .active, .active, .inactive }) |state| {
        if (state == .active) manager.activateProfile(1) else manager.deactivateProfile(1);
        for (cases) |case| {
            const low = try std.mem.concat(allocator, u8, &.{ root, case.path, "/dmem.low" });
            defer allocator.free(low);
            const got = try readFileAlloc(allocator, low);
            defer allocator.free(got);
            try std.testing.expectEqualStrings(if (state == .active) case.active else case.before, got);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), manager.changed.items.len);
}
