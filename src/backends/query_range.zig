const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const bc = @import("../parse/bytecode.zig");
const parseOut = @import("../parse_txt.zig");
const graph = @import("graph.zig");

const Availability = struct {
    ok: bool = false,
    /// First and last+1 frame where the keyref has a non-NaN value.
    lo: u32 = 0,
    hi: u32 = 0,
};

const Bound = struct {
    frame: u32,
    text: []const u8,
};

fn findColumn(columns: []const parseOut.Column, name: []const u8) ?*const parseOut.Column {
    for (columns, 0..) |column, i| {
        if (std.mem.eql(u8, column.name, name)) return &columns[i];
    }
    return null;
}

fn availabilityOf(column: *const parseOut.Column) Availability {
    var first: usize = 0;
    while (first < column.values.len and std.math.isNan(column.values[first])) : (first += 1) {}
    if (first == column.values.len) return .{};

    var last: usize = column.values.len - 1;
    while (last > first and std.math.isNan(column.values[last])) : (last -= 1) {}

    return .{
        .ok = true,
        .lo = column.skip + @as(u32, @intCast(first)),
        .hi = column.skip + @as(u32, @intCast(last)) + 1,
    };
}

fn formatLower(
    alloc: Allocator,
    name: []const u8,
    access: bc.BytecodeOp.PushTypes.AccessType,
    frame: u32,
) ![]const u8 {
    const suffix = if (access == .prev) ":prev" else "";
    return std.fmt.allocPrint(
        alloc,
        "\"{s}\"{s} does not exist until frame {}",
        .{ name, suffix, frame },
    );
}

fn formatUpper(
    alloc: Allocator,
    name: []const u8,
    access: bc.BytecodeOp.PushTypes.AccessType,
    frame: u32,
) ![]const u8 {
    const suffix = if (access == .prev) ":prev" else "";
    return std.fmt.allocPrint(
        alloc,
        "\"{s}\"{s} ends at frame {}",
        .{ name, suffix, frame },
    );
}

fn addReason(
    reasons: *std.ArrayList([]const u8),
    alloc: Allocator,
    text: []const u8,
) !void {
    for (reasons.items) |existing| {
        if (std.mem.eql(u8, existing, text)) return;
    }
    try reasons.append(alloc, text);
}

fn writeReasonList(writer: *Io.Writer, reasons: []const []const u8) !void {
    for (reasons, 0..) |reason, i| {
        if (i != 0) {
            if (i == reasons.len - 1) {
                try writer.writeAll(" and ");
            } else {
                try writer.writeAll(", ");
            }
        }
        try writer.writeAll(reason);
    }
}

pub fn run(
    io: Io,
    gpa: Allocator,
    pageAlloc: Allocator,
    graphs: *const graph.Graphs,
    writer: *Io.Writer,
    bytecode: *bc.BytecodeInterpreter,
) !void {
    var diagnostic: ?[]const u8 = null;
    const parsed = parseOut.parseDbgFile(io, gpa, pageAlloc, graphs.use, &diagnostic) catch |e| {
        if (diagnostic) |message| {
            std.log.err("Failed to parse '{s}': {s}", .{ graphs.use, message });
        }
        return e;
    };
    defer parsed.deinit(gpa, io);
    const columns = parsed.columns;

    const frames = try gpa.alloc(bc.Frame, bytecode.keyrefNames.len);
    defer gpa.free(frames);
    const availability = try gpa.alloc(Availability, bytecode.keyrefNames.len);
    defer gpa.free(availability);

    var maxFrame: u32 = 0;
    for (bytecode.keyrefNames, 0..) |name, i| {
        if (findColumn(columns, name)) |column| {
            frames[i] = .{ .skip = column.skip, .values = column.values };
            availability[i] = availabilityOf(column);
            maxFrame = @max(
                maxFrame,
                column.skip + @as(u32, @intCast(column.values.len)),
            );
        } else {
            frames[i] = .{ .skip = 0, .values = &.{} };
            availability[i] = .{};
        }
    }

    bytecode.store.frames = frames;
    bytecode.store.maxFrame = maxFrame;
    bytecode.store.leftFrame = .nil;
    bytecode.store.rightFrame = .nil;

    var maxStack: u32 = 1;
    for (graphs.graph) |g| {
        if (g.filter.left) |left| {
            maxStack = @max(maxStack, try bytecode.getMaxStackUsage(left.value));
        }
        if (g.filter.right) |right| {
            maxStack = @max(maxStack, try bytecode.getMaxStackUsage(right.value));
        }
        maxStack = @max(maxStack, try bytecode.getMaxStackUsage(g.x.value));
        for (g.y) |axis| {
            maxStack = @max(maxStack, try bytecode.getMaxStackUsage(axis.value));
        }
        for (g.annotation) |annotation| {
            maxStack = @max(maxStack, try bytecode.getMaxStackUsage(annotation.line));
            maxStack = @max(maxStack, try bytecode.getMaxStackUsage(annotation.x));
            maxStack = @max(maxStack, try bytecode.getMaxStackUsage(annotation.y));
            for (annotation.value) |value| {
                maxStack = @max(maxStack, try bytecode.getMaxStackUsage(value));
            }
        }
    }

    const stack = try gpa.alloc(f32, maxStack);
    defer gpa.free(stack);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const arenaAlloc = arena.allocator();

    for (graphs.graph, 0..) |g, graphIndex| {
        bytecode.store.leftFrame = .nil;
        bytecode.store.rightFrame = .nil;
        bytecode.setFilterBounds(g.filter, stack);

        try writer.print("graph {}:\n", .{graphIndex});

        if (g.filter.left != null or g.filter.right != null) {
            if (g.filter.left != null) {
                const bound = bytecode.store.leftFrame;
                try writer.print(
                    "  filter left bound: {}{s}\n",
                    .{ bound.value, if (bound.isNil()) " (unrestricted)" else "" },
                );
            }
            if (g.filter.right != null) {
                const bound = bytecode.store.rightFrame;
                try writer.print(
                    "  filter right bound: {}{s}\n",
                    .{ bound.value, if (bound.isNil()) " (unrestricted)" else "" },
                );
            }
        } else {
            try writer.writeAll("  filter: none\n");
        }

        const baseStart: u32 = bytecode.store.leftFrame.orElse(0);
        const baseEnd: u32 = if (bytecode.store.rightFrame.isNil())
            maxFrame
        else
            @min(bytecode.store.rightFrame.value, maxFrame);

        var rangeStart = baseStart;
        var rangeEnd = baseEnd;

        var lower: std.ArrayList(Bound) = .empty;
        var upper: std.ArrayList(Bound) = .empty;
        var forced: std.ArrayList([]const u8) = .empty;

        if (g.filter.left != null) {
            const frame = bytecode.store.leftFrame.value;
            try lower.append(arenaAlloc, .{
                .frame = frame,
                .text = try std.fmt.allocPrint(
                    arenaAlloc,
                    "filter left bound is {}",
                    .{frame},
                ),
            });
        }
        if (g.filter.right != null) {
            const frame = bytecode.store.rightFrame.value;
            try upper.append(arenaAlloc, .{
                .frame = frame,
                .text = try std.fmt.allocPrint(
                    arenaAlloc,
                    "filter right bound is {}",
                    .{frame},
                ),
            });
        }

        var analysis: bc.KeyrefAnalysis = .{};
        defer analysis.deinit(gpa);
        try bytecode.collectKeyrefs(gpa, g.x.value, false, &analysis);
        for (g.y) |axis| {
            try bytecode.collectKeyrefs(gpa, axis.value, false, &analysis);
        }

        for (analysis.uses.items) |use| {
            if (use.isGlobal()) continue;

            const name = bytecode.keyrefNames[use.keyrefId];
            const avail = availability[use.keyrefId];
            if (!avail.ok) {
                try forced.append(arenaAlloc, try std.fmt.allocPrint(
                    arenaAlloc,
                    "\"{s}\" has no data in \"{s}\"",
                    .{ name, graphs.use },
                ));
                rangeStart = rangeEnd;
                continue;
            }

            const lo = if (use.access == .prev) avail.lo + 1 else avail.lo;
            const hi = if (use.access == .prev) avail.hi + 1 else avail.hi;

            if (lo > baseStart) {
                try lower.append(arenaAlloc, .{
                    .frame = lo,
                    .text = try formatLower(arenaAlloc, name, use.access, lo),
                });
            }
            if (hi < baseEnd) {
                try upper.append(arenaAlloc, .{
                    .frame = hi,
                    .text = try formatUpper(arenaAlloc, name, use.access, hi),
                });
            }

            rangeStart = @max(rangeStart, lo);
            rangeEnd = @min(rangeEnd, hi);
        }

        if (baseStart < baseEnd) {
            for (analysis.uses.items) |use| {
                if (!use.isGlobal()) continue;

                const name = bytecode.keyrefNames[use.keyrefId];
                const avail = availability[use.keyrefId];
                if (!avail.ok) {
                    try forced.append(arenaAlloc, try std.fmt.allocPrint(
                        arenaAlloc,
                        "\"{s}\" has no data in \"{s}\"",
                        .{ name, graphs.use },
                    ));
                    continue;
                }

                if (avail.hi <= baseStart or avail.lo >= baseEnd) {
                    try forced.append(arenaAlloc, try std.fmt.allocPrint(
                        arenaAlloc,
                        "\"{s}\" has no data in the filter window [{}, {})",
                        .{ name, baseStart, baseEnd },
                    ));
                }
            }
        }

        const empty = rangeStart >= rangeEnd or forced.items.len != 0;
        if (empty) {
            try writer.writeAll("  will not output any frames\n");
        } else {
            try writer.print(
                "  will output frames [{}, {}) ({} frames)\n",
                .{ rangeStart, rangeEnd, rangeEnd - rangeStart },
            );
        }

        var reasons: std.ArrayList([]const u8) = .empty;
        for (forced.items) |reason| {
            try addReason(&reasons, arenaAlloc, reason);
        }
        for (lower.items) |bound| {
            if (bound.frame == rangeStart) {
                try addReason(&reasons, arenaAlloc, bound.text);
            }
        }
        for (upper.items) |bound| {
            if (bound.frame == rangeEnd) {
                try addReason(&reasons, arenaAlloc, bound.text);
            }
        }

        if (reasons.items.len != 0) {
            try writer.writeAll("  because: ");
            try writeReasonList(writer, reasons.items);
            try writer.writeAll("\n");
        } else if (!empty) {
            try writer.writeAll(
                "  because: every keyref used by x and y is available for the whole range\n",
            );
        }

        if (analysis.impure) {
            try writer.writeAll(
                "  note: determined bounds might not reflect actual bounds due to the presence of if()/conditional expressions\n",
            );
        }
    }
}
