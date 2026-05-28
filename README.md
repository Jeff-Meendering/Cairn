# Cairn

<p align="center">
  <img src="assets/mascot.png" alt="Cairn" width="200">
</p>

<p align="center">
  Turn your Obsidian vault into a website.<br>
  Single binary, zero config, builds in milliseconds.
</p>

## Install

Build from source (requires Zig 0.16+):

```sh
zig build -Doptimize=ReleaseFast
cp zig-out/bin/cairn /usr/local/bin/
```

Or after the first release:

```sh
curl -fsSL https://raw.githubusercontent.com/Jeff-Meendering/Cairn/main/install.sh | sh
```

## Usage

Point Cairn at your vault:

```sh
cairn                    # Build current vault → public/
cairn ~/my-vault         # Build a vault by path
cairn dev                # Live preview at localhost:8080
cairn clean              # Remove output
```

Wikilinks, embeds, backlinks, tags, callouts, graph view, search, math — all work without configuration.

## Theming

Cairn ships with a clean default theme. To customize:

```sh
cairn theme              # Exports editable theme to theme/
```

This gives you:

```
theme/
├── style.css            # Colors, layout, typography
├── page.html            # HTML template
└── highlight.js         # Syntax highlighting
```

Edit these files to make the site yours. Set `theme_path = "theme"` in `cairn.toml` to activate.

Install a theme from a URL:

```sh
cairn theme https://github.com/user/cairn-theme-minimal
```

Share themes as folders — no package manager needed.

## Config

Optional. Run `cairn init` to generate a `cairn.toml`:

```toml
site_title = "My Vault"
base_url = "https://example.com"
author = "Your Name"
excluded_folders = [".obsidian", "private"]
enable_rss = true
enable_graph = true
enable_search = true
```

No config file needed — Cairn auto-detects your vault and does the right thing.

## Deploy

Works anywhere that serves static files. Set your build command to `cairn . -o public` and output directory to `public`.