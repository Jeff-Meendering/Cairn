pub const Config = @import("config.zig").Config;
pub const Diagnostics = @import("diagnostics.zig").Diagnostics;
pub const BuildOptions = @import("site.zig").BuildOptions;
pub const BuildSummary = @import("site.zig").BuildSummary;
pub const buildSite = @import("site.zig").buildSite;
pub const runDevServer = @import("server.zig").run;
pub const Manifest = @import("incremental.zig").Manifest;

pub const default_css = @embedFile("theme/style.css");
pub const default_page_template = @embedFile("theme/page.html");
pub const default_highlight_js = @embedFile("theme/highlight.js");

pub const version = "0.4.0";

test {
    _ = @import("slug.zig");
    _ = @import("parser.zig");
    _ = @import("paths.zig");
    _ = @import("renderer.zig");
    _ = @import("server.zig");
    _ = @import("config.zig");
    _ = @import("incremental.zig");
    _ = @import("template.zig");
    _ = @import("site.zig");
    _ = @import("resolver.zig");
}
