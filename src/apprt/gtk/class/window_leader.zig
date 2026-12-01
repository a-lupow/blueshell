//! Ptyxis-style header bar colors: classify what the active tab is
//! running (root, a remote session, a container) and expose it as a
//! window CSS class (`superuser`, `remote`, `container`) that style.css
//! tints. Mirrors get_leader_kind() in
//! third_party/ptyxis-agent/ptyxis-process-impl.c.
//!
//! Fork-owned: window.zig only carries a timer field and call sites.

const std = @import("std");
const gtk = @import("gtk");

const CoreSurface = @import("../../../Surface.zig");
const terminal = @import("../../../terminal/main.zig");
const surface_agent = @import("surface_agent.zig");

pub const Kind = enum {
    none,
    superuser,
    remote,
    container,
};

/// Milliseconds between probes of the active surface.
pub const tick_ms = std.time.ms_per_s;

/// Same table as ptyxis-process-impl.c. Matched against comm rather
/// than the exe basename: comm stays readable for processes we can't
/// readlink (other users, sandboxes); every name fits comm's 15 chars.
const remote_names = [_][]const u8{
    "mosh", "mosh-client", "rlogin", "scp", "sftp", "slogin", "ssh", "telnet",
};

/// Superuser beats remote beats container.
pub fn classify(euid: ?u32, comm: []const u8, in_container: bool) Kind {
    if (euid) |uid| {
        if (uid == 0) {
            return .superuser;
        }
    }

    for (remote_names) |name| {
        if (std.mem.eql(u8, comm, name)) {
            return .remote;
        }
    }

    if (in_container) {
        return .container;
    }

    return .none;
}

/// Effective uid from the contents of /proc/<pid>/status.
fn parseEuid(status: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Uid:")) {
            continue;
        }

        var fields = std.mem.tokenizeAny(u8, line["Uid:".len..], " \t");
        _ = fields.next(); // real
        const effective = fields.next() orelse return null;

        return std.fmt.parseInt(u32, effective, 10) catch null;
    }

    return null;
}

/// Classify the foreground process of `core_surface`'s pty.
pub fn probe(core_surface: ?*CoreSurface, in_container: bool) Kind {
    const surface = core_surface orelse return classify(null, "", in_container);
    const pgrp = surface_agent.foregroundPgrp(surface) orelse
        return classify(null, "", in_container);

    var status_buf: [2048]u8 = undefined;
    const euid = if (surface_agent.readProcFile(pgrp, "status", &status_buf)) |s|
        parseEuid(s)
    else
        null;

    var comm_buf: [64]u8 = undefined;
    const comm = std.mem.trimEnd(
        u8,
        surface_agent.readProcFile(pgrp, "comm", &comm_buf) orelse "",
        "\n",
    );

    return classify(euid, comm, in_container);
}

/// Terminal palette index each kind borrows its tint from, so the
/// header follows the active theme: red, blue, magenta.
fn paletteIndex(kind: Kind) u8 {
    return switch (kind) {
        .none => 0,
        .superuser => 1,
        .container => 4,
        .remote => 5,
    };
}

var provider: ?*gtk.CssProvider = null;

/// (Re)load the tint CSS from the theme palette. The tint covers the
/// whole top bar; the pieces inside it go transparent so it shows
/// through. Installed above the runtime CSS provider (APPLICATION + 3),
/// whose window-theme=ghostty rule paints windowhandle opaque and would
/// otherwise hide the tint.
pub fn loadCss(widget: *gtk.Widget, palette: *const terminal.color.Palette) void {
    const p = provider orelse p: {
        const p = gtk.CssProvider.new();
        gtk.StyleContext.addProviderForDisplay(
            widget.getDisplay(),
            p.as(gtk.StyleProvider),
            gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 4,
        );
        provider = p;
        break :p p;
    };

    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    inline for (comptime std.enums.values(Kind)) |k| {
        if (k != .none) {
            const c = palette[paletteIndex(k)];
            w.print(
                \\window.{0s} toolbarview > .top-bar {{
                \\  background-image: linear-gradient(rgba({1d},{2d},{3d},0.35), rgba({1d},{2d},{3d},0.35));
                \\}}
                \\window.{0s} toolbarview > .top-bar headerbar,
                \\window.{0s} toolbarview > .top-bar windowhandle,
                \\window.{0s} toolbarview > .top-bar tabbar .box {{
                \\  background: none;
                \\  box-shadow: none;
                \\}}
                \\
            , .{ @tagName(k), c.r, c.g, c.b }) catch return;
        }
    }
    w.writeByte(0) catch return;
    p.loadFromString(@ptrCast(w.buffered().ptr));
}

/// Set exactly one leader-kind CSS class on `widget` (none for `.none`).
pub fn apply(widget: *gtk.Widget, kind: Kind) void {
    inline for (comptime std.enums.values(Kind)) |k| {
        if (k == .none) {
            continue;
        }

        if (k == kind) {
            widget.addCssClass(@tagName(k));
        } else {
            widget.removeCssClass(@tagName(k));
        }
    }
}

test "window_leader: classify precedence" {
    const testing = std.testing;
    try testing.expectEqual(Kind.superuser, classify(0, "ssh", true));
    try testing.expectEqual(Kind.remote, classify(1000, "ssh", true));
    try testing.expectEqual(Kind.remote, classify(null, "mosh-client", false));
    try testing.expectEqual(Kind.container, classify(1000, "bash", true));
    try testing.expectEqual(Kind.none, classify(1000, "bash", false));
    try testing.expectEqual(Kind.none, classify(null, "sshd", false));
}

test "window_leader: parseEuid" {
    const testing = std.testing;
    try testing.expectEqual(@as(?u32, 0), parseEuid("Name:\tsudo\nUid:\t1000\t0\t0\t0\n"));
    try testing.expectEqual(@as(?u32, 1000), parseEuid("Uid:\t1000\t1000\t1000\t1000\n"));
    try testing.expectEqual(@as(?u32, null), parseEuid("Name:\tbash\n"));
}
