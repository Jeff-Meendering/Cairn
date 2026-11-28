+++
title = "Introducing Cairn: Fast Static Sites in Zig"
date = 2026-03-10
lastmod = 2026-03-12
description = "A leaf bundle post showcasing shortcodes, colocated assets, syntax highlighting, GFM tables, and footnotes."
tags = ["zig", "release", "architecture"]
categories = ["announcements"]
series = ["cairn-internals"]
aliases = ["/posts/introducing-cairn/"]

[params]
author_key = "lead"
+++

Cairn is a clean-room, Hugo-style static site generator written in idiomatic Zig 0.16+. It ships as a single tiny binary with build-time syntax highlighting, full-text search, taxonomies, and pagination built in[^1].

<!--more-->

## Architecture Overview

Every page is parsed into structured ASTs and rendered in parallel with per-task arena allocators:

{{< figure src="architecture.svg" caption="Cairn build pipeline from content/ to public/" alt="Cairn pipeline diagram" >}}

{{% callout type="tip" title="Colocated Bundle Assets" %}}
Notice that `architecture.svg` lives right next to `index.md` inside `content/blog/hello-cairn/` and is copied automatically beside the rendered page!
{{% /callout %}}

## Build-Time Syntax Highlighting

Code blocks are tokenized at build time—zero client-side highlighter JavaScript required:

```zig
const std = @import("std");

pub fn main() void {
    const answer: u32 = 42;
    std.debug.print("Cairn ready: {d}\n", .{answer});
}
```

## Feature Checklist

- [x] Real TOML, YAML, and JSON parsers
- [x] Compiled template engine with inheritance & filters
- [x] CommonMark + GFM tables, task lists, and footnotes
- [x] Parallel rendering & incremental manifest invalidation

| Subsystem | Implementation | Allocation Strategy |
| :--- | :---: | ---: |
| Frontmatter & Config | Pure Zig TOML/YAML/JSON | Build arena |
| Templates | AST + auto-escaping | Per-task arena |
| Highlighting | Token-based lexer | Per-task arena |

[^1]: Footnotes render with accessible bidirectional links automatically.
