# Changelog

## 0.6.0

### Highlights

- **Rebuilds are always correct.** Every page is re-rendered and a file is written only when its bytes change, so an edit reaches every list, tag page and feed that shows it. Files nothing produces any more are removed.
- **Much faster and lighter.** 5,000 posts build in about 0.1 s (was 0.7 s) using 145 MB (was 505 MB). See the README for a comparison with Hugo.
- **CommonMark-compliant Markdown** (all 652 spec examples), plus GFM tables, task lists, strikethrough, autolinks and footnotes.
- **Images:** intrinsic sizes on Markdown images, `image_max_width`, WebP output with `image_format = "webp"`, `resize()` and `image()` in templates.
- **Multilingual sites:** `post.fr.md` or one `content_dir` per language, translations, `t("key")`, per-language layout variants.
- **Sub-path deployments:** `base_url = "https://user.github.io/project/"` prefixes every URL.
- **Templates:** macros, `a if cond else b`, `is` tests, about 15 more filters.
- **Links:** `[text](other-post.md)` and `![](../img/x.png)` resolve relative to the source file; broken links are reported.
- **CLI:** `cairn import hugo`, `cairn new layouts`, `--timings`, `--force`, `-j`, `-q`, `--host`.
- **Dev server:** native file watching on Linux, macOS and Windows, concurrent connections, in-browser error overlay.

### Upgrading from 0.5

Most sites build unchanged. These are the differences you may notice.

**URLs and ordering**

- Section directories are slugified in URLs: `content/My Docs/` is published at `/my-docs/`.
- Dots become dashes in slugs: `v1.2-notes.md` is published at `/v1-2-notes/`. Add `slug` or `url` to the front matter to keep an old address, or `aliases` to redirect it.
- Tags are listed alphabetically and sections by `weight`, then name. Previously both followed directory order, which differed between machines.

**Things that are now reported instead of silently accepted**

- Front matter that opens with `---` or `+++` and never closes.
- Mis-indented YAML (the keys after it used to be dropped).
- Two sources that would write the same output file, including a file in `static/` that collides with a page.
- Unknown keys and wrong value types in `cairn.toml` (warnings).
- `url` and `aliases` that point outside the site (warnings; the value is ignored).

**Markdown**

The renderer now follows the CommonMark specification, which is also what Hugo's renderer implements. Where the old renderer deviated, output changes:

- A blank line ends an HTML block that starts with a tag such as `<div>`. Markdown written between `<div>` and `</div>` with blank lines around it is now rendered as Markdown instead of being passed through. Remove the blank lines to keep it raw, or keep them to get formatting inside the element.
- A link reference definition (`[name]: https://…`) must start a paragraph; directly under a line of text it is part of that paragraph.
- Only a list that starts at `1.` can interrupt a paragraph.
- Items of a loose list (one with blank lines between items) are rendered as `<li>` followed by a newline and `<p>`.
- Entities are decoded (`&copy;` is written as `©`), and link destinations are percent-encoded (`/my page` becomes `/my%20page`).
- `~~ text ~~` with spaces inside the tildes is no longer struck through.

**Other**

- `cairn new site` no longer copies the built-in theme into the new site. Run `cairn new layouts` when you want to edit it.
- Files in `content/` that are not Markdown are always published next to their page or directory. Previously only files in bundles were.
- Fingerprinted copies are written only for assets a template passes to `fingerprint()`, not for every static file.
- The search index trims page bodies once it would exceed `search_max_kb` (default 2048). Set it to `0` for the old behaviour.
- The build cache format changed, so the first build after upgrading rewrites every file.
