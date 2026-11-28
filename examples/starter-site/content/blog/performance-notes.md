+++
title = "Parallel Rendering & Incremental Builds"
date = 2026-01-18
description = "How Cairn keeps rebuilds instantaneous with per-task arenas and dependency hashing."
tags = ["zig", "performance"]
categories = ["engineering"]
+++

Every page render runs inside its own `std.heap.ArenaAllocator` on a worker thread, eliminating lock contention during Markdown parsing and template evaluation.

<!--more-->

## Cache Invalidation

Cairn tracks a composite hash across `cairn.toml`, all templates in `layouts/` and `themes/`, every data file in `data/`, static assets, and each page's source content. Unchanged pages are skipped immediately, while editing any template or config file cleanly rebuilds every affected output.
