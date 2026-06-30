# Column Tools (macOS)

macOS port of the Notepad++ **Column Tools** plugin by
[VinsWorld](https://github.com/VinsWorldcom/nppColumnTools) for
[Nextpad++](https://nextpad.org) (the macOS port of Notepad++).

Column-oriented helpers, available under **Plugins ▸ Column Tools**.

## Features

### Column highlight
Marks the **caret's column** with a vertical line (Scintilla's `EDGE_LINE`) and
keeps it glued to the caret as you move around — the column equivalent of
"highlight current line". Your pre-existing edge-marker mode/column is
remembered and restored when you turn the highlight back off. Works in both
the main and the secondary (split) view.

### Enable all
One-shot toggle for the column highlight (on Windows this also drove the ruler;
see the limitation below).

### Settings…
* **Backspace Unindents** — Scintilla `SCI_SETBACKSPACEUNINDENTS`.
* **Indent Guides LookForward** — Scintilla `SCI_SETINDENTATIONGUIDES`
  (`SC_IV_LOOKFORWARD`).
* **Start Ruler at 0 / 1** — preserved for config compatibility (see below).

Settings persist to `ColumnTools.ini` in the plugin config directory
(`NPPM_GETPLUGINSCONFIGDIR`), using the same section/key names as the Windows
build so a shared config stays valid.

## Not ported: the horizontal Ruler

The Windows plugin also drew a horizontal **column ruler** above each editor.
That feature is built entirely from Windows-only window surgery — it subclasses
the tab control's window procedure, resizes the raw Scintilla window to carve
out a strip, paints column numbers into that strip, and sets vertical lines from
non-client double-clicks. macOS gives a plugin no equivalent: the host owns the
whole view hierarchy, and there is no plugin API to host a draw-strip above the
editor or to intercept the tab's clicks. Reproducing it would require changing
Nextpad++ itself, which a plugin must not do.

The **Ruler** menu item is kept (it explains this once), and **Column
highlight** covers the same "what column am I in / where is column N" need.

## Building

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j
```

Produces a universal (arm64 + x86_64) `ColumnTools.dylib`. Install it into
`~/Library/Application Support/Nextpad++/plugins/ColumnTools/` (or run
`cmake --install build`).

## License

GPL v2 (same as the original). See [LICENSE](LICENSE).
