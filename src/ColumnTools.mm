// ColumnTools — macOS port
// Original Windows plugin: "Column Tools" by VinsWorld (Vincent Perrier)
// https://github.com/VinsWorldcom/nppColumnTools  (GPL v2)
//
// Column-oriented helpers for the editor:
//   • "Enable all"        — turn Column highlight on/off in one shot.
//   • "Column highlight"  — mark the caret's column with Scintilla's vertical
//                           edge line (EDGE_LINE) and keep it glued to the
//                           caret as you move around. The pre-existing edge
//                           mode/column is remembered and restored on disable.
//   • "Ruler"             — see the host-limitation note below.
//   • "Settings…"         — Backspace Unindents, Indent Guides LookForward and
//                           the (persisted) "Start Ruler at 0/1" preference.
//
// The column-highlight logic is ported faithfully from the Windows source
// (PluginDefinition.cpp: colHi / setColHi / resetEdge + the SCN_UPDATEUI
// re-apply). Only the platform layer changes:
//   ::SendMessage(scintilla, SCI_*, …)   → nppData._sendMessage(sci, …)
//   ::SendMessage(npp, NPPM_*, …)        → nppData._sendMessage(nppHandle, …)
//   GetColumnCaretPos()  (UTF-8→UTF-16→ANSI hand walk, tab-expanding)
//                                        → SCI_GETCOLUMN, which already
//                                          tab-expands and is encoding-correct
//                                          (the Windows hand-walk mis-counted
//                                          multibyte/CJK text; SCI_GETCOLUMN
//                                          is the equivalent, correct call).
//   WritePrivateProfileString / GetPrivateProfileString (ColumnTools.ini)
//                                        → a small hand-rolled INI reader/writer
//                                          over the SAME file/section/key names
//                                          in NPPM_GETPLUGINSCONFIGDIR, so a
//                                          config shared with the Windows build
//                                          stays valid.
//   Win32 IDD_SETTINGS DIALOG            → a programmatic AppKit modal NSWindow.
//   MessageBox                           → NSAlert.
//   ShellExecute(url)                    → -[NSWorkspace openURL:].
//
// ── HOST LIMITATION: the horizontal Ruler is NOT drawn on macOS ──────────────
// The Windows ruler (HorizontalRuler.cpp / NppHorizontalRuler.cpp) is built
// entirely out of raw-Win32 window surgery that has no macOS plugin-API
// equivalent and cannot be reproduced without changing the host:
//   • It SUBCLASSES the tab control's WndProc (SetWindowLongPtr on the
//     "SysTabControl32" HWND) to paint and to catch non-client double-clicks.
//   • It MoveWindow()s the raw Scintilla HWND down by ~1.5 line-heights to
//     carve out a strip, then paints column numbers into GetWindowDC(tabHwnd).
//   • Setting the vertical line is driven by WM_NCLBUTTONDBLCLK on that strip.
// On macOS the host owns the entire NSView hierarchy (tab bar + Scintilla
// view): a plugin cannot reparent or resize the editor view, draw into the
// host's tab area, or intercept the tab's non-client clicks, and there is no
// host message to host a draw-strip above the editor. Per the porting hard
// constraint (missing host feature → document + stop, never patch the host),
// the ruler's *rendering and click-to-set-edge* are intentionally not ported.
// What IS kept so nothing silently misbehaves and a future host hook could
// light it up:
//   • The "Ruler" menu item is present; invoking it explains the limitation
//     once via an NSAlert (and points at Column highlight, which delivers the
//     same "where is column N / where is my caret column" answer).
//   • The "Start Ruler at 0/1" preference is still shown in Settings and still
//     round-trips through ColumnTools.ini (same [HorizontalRuler]/RulerStart
//     key as Windows).
// Everything else — the headline Column-highlight feature, Enable-all,
// Backspace-Unindents and Indent-Guides-LookForward — is fully functional.

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include <map>
#include <string>

// ── plugin-wide state ────────────────────────────────────────────────────────
static const char *PLUGIN_NAME = "Column Tools";
static const int   nbFunc      = 6;

// Menu indices (mirror the Windows MENU_* enum / order exactly).
enum {
    MENU_ENABLE     = 0,
    MENU_SEPARATOR1 = 1,
    MENU_HIGHLIGHT  = 2,
    MENU_RULER      = 3,
    MENU_SEPARATOR2 = 4,
    MENU_SETTINGS   = 5
};

NppData  nppData;          // global so the SendMessage() compat macro resolves
FuncItem funcItem[nbFunc];

// Settings / runtime flags (mirror the Windows globals + their .ini defaults).
static bool gIsActiveHi    = false;   // g_bIsActiveHi   — column highlight on?
static bool gBsUnindent    = false;   // g_bBsUnindent
static bool gIndentGuideLF = false;   // g_bIndentGuideLF
static bool gRulerStart    = false;   // mainHRuler.bRulerStart (start at 1?)

// Original edge state captured at NPPN_READY, restored when highlight disabled.
static int      gEdgeModeOrig = EDGE_NONE;   // g_iEdgeModeOrig
static intptr_t gEdgeColOrig  = 0;           // g_iEdgeColOrig

static bool gReady          = false;  // NPPN_READY seen (host menu exists)
static bool gRulerNoteShown = false;  // show the ruler limitation note once
static bool gStaleEdges     = false;  // highlight was disabled this session:
                                      // on macOS every tab is its OWN editor
                                      // view (not two shared views like
                                      // Windows), so tabs visited while the
                                      // highlight was on still carry our
                                      // EDGE_LINE; heal each as it's activated

// ── platform helpers ─────────────────────────────────────────────────────────
static NppHandle getCurScintilla() {
    int which = -1;
    nppData._sendMessage(nppData._nppHandle, NPPM_GETCURRENTSCINTILLA, 0,
                         (intptr_t)&which);
    return (which == 0) ? nppData._scintillaMainHandle
         : (which == 1) ? nppData._scintillaSecondHandle
         : nppData._scintillaMainHandle;
}

static intptr_t sci(NppHandle h, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(h, msg, w, l);
}

static void setMenuCheck(int idx, bool on) {
    if (!gReady) return;
    nppData._sendMessage(nppData._nppHandle, NPPM_SETMENUITEMCHECK,
                         (uintptr_t)funcItem[idx]._cmdID, on ? 1 : 0);
}

// ── settings persistence (INI under NPPM_GETPLUGINSCONFIGDIR) ─────────────────
// Same file name / section / key names the Windows build uses (ColumnTools.ini),
// so a config dir shared with Windows stays interoperable.
static NSString *configPath() {
    @autoreleasepool {
        char buf[2048] = {0};
        nppData._sendMessage(nppData._nppHandle, NPPM_GETPLUGINSCONFIGDIR,
                             (uintptr_t)sizeof(buf), (intptr_t)buf);
        NSString *cfgRoot = (buf[0] != '\0')
            ? [NSString stringWithUTF8String:buf]
            : [[NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                  NSUserDomainMask, YES).firstObject
                  stringByAppendingPathComponent:@"Nextpad++/plugins/Config"] copy];
        [[NSFileManager defaultManager] createDirectoryAtPath:cfgRoot
                                  withIntermediateDirectories:YES
                                                   attributes:nil error:nil];
        return [cfgRoot stringByAppendingPathComponent:@"ColumnTools.ini"];
    }
}

static std::string trimStr(const std::string &s) {
    size_t a = s.find_first_not_of(" \t\r\n");
    if (a == std::string::npos) return "";
    size_t b = s.find_last_not_of(" \t\r\n");
    return s.substr(a, b - a + 1);
}

// Minimal INI: "[Section]\nKey=Value". Key match is section-qualified, matching
// the Windows GetPrivateProfileString lookups (section, key).
static bool iniGetInt(const std::string &section, const std::string &key, int &out) {
    @autoreleasepool {
        NSString *content = [NSString stringWithContentsOfFile:configPath()
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];
        if (!content) return false;
        std::string cur;
        for (NSString *raw in [content componentsSeparatedByCharactersInSet:
                                   [NSCharacterSet newlineCharacterSet]]) {
            std::string line = trimStr(raw.UTF8String);
            if (line.empty() || line[0] == ';' || line[0] == '#') continue;
            if (line.front() == '[' && line.back() == ']') {
                cur = line.substr(1, line.size() - 2);
                continue;
            }
            if (cur != section) continue;
            size_t eq = line.find('=');
            if (eq == std::string::npos) continue;
            if (trimStr(line.substr(0, eq)) == key) {
                std::string v = trimStr(line.substr(eq + 1));
                if (v.empty()) return false;
                out = atoi(v.c_str());
                return true;
            }
        }
        return false;
    }
}

// Rewrite the whole .ini from current in-memory state. We persist the same keys
// the Windows ~HorizontalRuler destructor wrote that still have meaning on
// macOS (the ruler-geometry/font keys are Windows-only and intentionally
// dropped). Mirrors: [HorizontalRuler]/RulerStart, [ColumnHighlight]/Mode,
// Column, Enable, [BackspaceUnindent]/Enable, [IndentGuidesLookForward]/Enable.
static void iniWriteAll() {
    @autoreleasepool {
        std::string s;
        auto b = [](bool v) { return v ? "1" : "0"; };
        s += "[HorizontalRuler]\n";
        s += std::string("RulerStart=") + b(gRulerStart) + "\n\n";
        s += "[ColumnHighlight]\n";
        s += "Mode="   + std::to_string(gEdgeModeOrig) + "\n";
        s += "Column=" + std::to_string((long long)gEdgeColOrig) + "\n";
        s += std::string("Enable=") + b(gIsActiveHi) + "\n\n";
        s += "[BackspaceUnindent]\n";
        s += std::string("Enable=") + b(gBsUnindent) + "\n\n";
        s += "[IndentGuidesLookForward]\n";
        s += std::string("Enable=") + b(gIndentGuideLF) + "\n";
        NSString *str = [NSString stringWithUTF8String:s.c_str()];
        [str writeToFile:configPath() atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
    }
}

static void loadSettings() {
    int v = 0;
    if (iniGetInt("HorizontalRuler", "RulerStart", v))         gRulerStart    = (v != 0);
    if (iniGetInt("ColumnHighlight", "Mode", v))               gEdgeModeOrig  = v;
    if (iniGetInt("ColumnHighlight", "Column", v))             gEdgeColOrig   = v;
    if (iniGetInt("ColumnHighlight", "Enable", v))             gIsActiveHi    = (v != 0);
    if (iniGetInt("BackspaceUnindent", "Enable", v))           gBsUnindent    = (v != 0);
    if (iniGetInt("IndentGuidesLookForward", "Enable", v))     gIndentGuideLF = (v != 0);
}

// ── ported column-highlight logic (verbatim semantics) ───────────────────────

// The caret's display column (tab-expanded). Replaces the Windows
// GetColumnCaretPos() hand-walk; SCI_GETCOLUMN is the encoding-correct,
// tab-expanding equivalent Scintilla already provides.
static intptr_t getColumnCaretPos(NppHandle h) {
    intptr_t pos = sci(h, SCI_GETCURRENTPOS);
    return sci(h, SCI_GETCOLUMN, (uintptr_t)pos);
}

// resetEdge() — restore the captured edge mode/column on BOTH views (verbatim).
static void resetEdge() {
    sci(nppData._scintillaMainHandle,   SCI_SETEDGEMODE,   (uintptr_t)gEdgeModeOrig);
    sci(nppData._scintillaMainHandle,   SCI_SETEDGECOLUMN, (uintptr_t)gEdgeColOrig);
    sci(nppData._scintillaSecondHandle, SCI_SETEDGEMODE,   (uintptr_t)gEdgeModeOrig);
    sci(nppData._scintillaSecondHandle, SCI_SETEDGECOLUMN, (uintptr_t)gEdgeColOrig);
}

// setColHi() — put the edge line at the caret's column (+ virtual space). Ported
// verbatim from PluginDefinition.cpp::setColHi.
static void setColHi(NppHandle h) {
    bool rect = (bool)sci(h, SCI_SELECTIONISRECTANGLE);
    intptr_t vsp = 0;
    if (rect) {
        vsp = sci(h, SCI_GETRECTANGULARSELECTIONCARETVIRTUALSPACE);
    } else {
        intptr_t selN = sci(h, SCI_GETMAINSELECTION);
        vsp = sci(h, SCI_GETSELECTIONNCARETVIRTUALSPACE, (uintptr_t)selN);
    }

    intptr_t caretPos = getColumnCaretPos(h) + vsp;
    sci(h, SCI_SETEDGEMODE,   (uintptr_t)EDGE_LINE);
    sci(h, SCI_SETEDGECOLUMN, (uintptr_t)caretPos);
}

// colHi() — enable/disable column highlight (verbatim from PluginDefinition.cpp).
static void colHi(bool enable) {
    gIsActiveHi = enable;
    NppHandle h = getCurScintilla();
    if (enable) {
        gStaleEdges = false;
        sci(h, SCI_SETEDGEMODE, (uintptr_t)EDGE_LINE);
        setColHi(h);
    } else {
        // resetEdge() only reaches the currently visible editor(s); other
        // tabs keep their edge line until activated (see gStaleEdges).
        gStaleEdges = true;
        resetEdge();
    }
}

// ── commands ─────────────────────────────────────────────────────────────────

// "Column highlight" toggle (verbatim from colHiToggle). On macOS there is no
// separate working ruler, so "Enable all" tracks the highlight state alone.
static void cmdColHiToggle() {
    if (gIsActiveHi) {
        colHi(false);
        setMenuCheck(MENU_HIGHLIGHT, false);
    } else {
        colHi(true);
        setMenuCheck(MENU_HIGHLIGHT, true);
    }
    setMenuCheck(MENU_ENABLE, gIsActiveHi);
    iniWriteAll();
}

// "Enable all" — on Windows this drove both highlight + ruler. With the ruler
// unavailable on macOS it toggles the column highlight (the one feature
// "Enable all" can actually act on), keeping all three checkmarks consistent.
static void cmdEnableAll() {
    bool turnOn = !gIsActiveHi;
    colHi(turnOn);
    setMenuCheck(MENU_ENABLE,    turnOn);
    setMenuCheck(MENU_HIGHLIGHT, turnOn);
    iniWriteAll();
}

// "Ruler" — explain the host limitation once (see the file header note).
static void cmdRuler() {
    @autoreleasepool {
        if (gRulerNoteShown) return;
        gRulerNoteShown = true;
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleInformational;
        a.messageText = @"Ruler is not available on macOS";
        a.informativeText =
            @"The horizontal column ruler relies on Windows-only window "
             "subclassing and direct resizing of the editor view, which a "
             "plugin cannot do on macOS without changing Nextpad++ itself.\n\n"
             "Use “Column highlight” instead — it marks the "
             "caret’s column with a vertical line and follows the caret as "
             "you move, giving you the same “what column am I in” "
             "answer the ruler provided.";
        [a addButtonWithTitle:@"OK"];
        [a runModal];
    }
}

// Apply the Backspace-Unindents / Indent-Guides-LookForward editor settings to
// the current view (verbatim from doBufferSets).
static void doBufferSets() {
    NppHandle h = getCurScintilla();
    sci(h, SCI_SETBACKSPACEUNINDENTS, (uintptr_t)(gBsUnindent ? 1 : 0));
    if (gIndentGuideLF)
        sci(h, SCI_SETINDENTATIONGUIDES, (uintptr_t)SC_IV_LOOKFORWARD);
}

// ── Settings dialog (programmatic AppKit modal; port of IDD_SETTINGS) ─────────
@interface CTSettingsController : NSObject <NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSButton *chkBsu;     // Backspace Unindents
@property(nonatomic, strong) NSButton *chkIglf;    // Indent Guides LookForward
@property(nonatomic, strong) NSButton *rbn0;       // Start Ruler at 0
@property(nonatomic, strong) NSButton *rbn1;       // Start Ruler at 1
@end

@implementation CTSettingsController

- (void)run {
    const CGFloat W = 420, H = 250;
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
          backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Column Tools Settings";
    self.window.delegate = self;
    self.window.releasedWhenClosed = NO;
    NSView *v = self.window.contentView;

    // Backspace Unindents — checkbox + label (BM_AUTOCHECKBOX in the .rc).
    self.chkBsu = [NSButton checkboxWithTitle:@"Backspace Unindents"
                                       target:self action:@selector(toggleBsu:)];
    self.chkBsu.frame = NSMakeRect(20, H - 50, 360, 22);
    self.chkBsu.state = gBsUnindent ? NSControlStateValueOn : NSControlStateValueOff;
    [v addSubview:self.chkBsu];

    // Indent Guides LookForward.
    self.chkIglf = [NSButton checkboxWithTitle:@"Indent Guides LookForward"
                                        target:self action:@selector(toggleIglf:)];
    self.chkIglf.frame = NSMakeRect(20, H - 82, 360, 22);
    self.chkIglf.state = gIndentGuideLF ? NSControlStateValueOn : NSControlStateValueOff;
    [v addSubview:self.chkIglf];

    // "Start Ruler at:" group box with radios 0 / 1 (IDC_GRP1 / RBN_0 / RBN_1).
    NSBox *box = [[NSBox alloc] initWithFrame:NSMakeRect(20, H - 162, 200, 64)];
    box.title = @"Start Ruler at";
    [v addSubview:box];

    self.rbn0 = [NSButton radioButtonWithTitle:@"0"
                                        target:self action:@selector(pickStart:)];
    self.rbn0.frame = NSMakeRect(20, 14, 70, 20);
    [box addSubview:self.rbn0];

    self.rbn1 = [NSButton radioButtonWithTitle:@"1"
                                        target:self action:@selector(pickStart:)];
    self.rbn1.frame = NSMakeRect(100, 14, 70, 20);
    [box addSubview:self.rbn1];

    self.rbn0.state = gRulerStart ? NSControlStateValueOff : NSControlStateValueOn;
    self.rbn1.state = gRulerStart ? NSControlStateValueOn  : NSControlStateValueOff;

    // Honest note that the ruler preference is presently inert on macOS.
    NSTextField *note = [NSTextField wrappingLabelWithString:
        @"Note: the horizontal ruler itself is unavailable on macOS (Column "
         "highlight covers the same need); this preference is preserved for "
         "config compatibility."];
    note.frame = NSMakeRect(20, H - 210, W - 40, 40);
    note.textColor = [NSColor secondaryLabelColor];
    note.font = [NSFont systemFontOfSize:11];
    [v addSubview:note];

    // Version → GitHub link (IDC_STC_VER SysLink in the .rc).
    NSButton *link = [NSButton buttonWithTitle:@"Column Tools 1.0.0 (macOS)"
                                        target:self action:@selector(openGitHub:)];
    link.bezelStyle = NSBezelStyleInline;
    link.bordered = NO;
    NSDictionary *attrs = @{ NSForegroundColorAttributeName: [NSColor linkColor],
                             NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle) };
    link.attributedTitle = [[NSAttributedString alloc]
        initWithString:@"Column Tools 1.0.0 (macOS)" attributes:attrs];
    link.frame = NSMakeRect(16, 14, 220, 20);
    [v addSubview:link];

    // OK (IDB_OK).
    NSButton *ok = [NSButton buttonWithTitle:@"OK" target:self action:@selector(ok:)];
    ok.frame = NSMakeRect(W - 96, 12, 80, 30);
    ok.keyEquivalent = @"\r";
    [v addSubview:ok];

    [self.window center];
    [NSApp runModalForWindow:self.window];
    [self.window orderOut:nil];
}

// Checkboxes apply live (the Windows dialog called doBufferSets() on each click).
- (void)toggleBsu:(id)s {
    gBsUnindent = (self.chkBsu.state == NSControlStateValueOn);
    doBufferSets();
}
- (void)toggleIglf:(id)s {
    gIndentGuideLF = (self.chkIglf.state == NSControlStateValueOn);
    doBufferSets();
}
- (void)pickStart:(id)s {
    gRulerStart = (self.rbn1.state == NSControlStateValueOn);
}
- (void)openGitHub:(id)s {
    [[NSWorkspace sharedWorkspace] openURL:
        [NSURL URLWithString:@"https://github.com/VinsWorldcom/nppColumnTools"]];
}
- (void)ok:(id)s {
    iniWriteAll();
    [NSApp stopModal];
}
- (void)windowWillClose:(NSNotification *)n {
    iniWriteAll();
    [NSApp stopModal];
}
@end

static void cmdSettings() {
    @autoreleasepool {
        CTSettingsController *c = [[CTSettingsController alloc] init];
        [c run];
    }
}

// ── plugin exports ───────────────────────────────────────────────────────────
extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;
    loadSettings();

    memset(funcItem, 0, sizeof(funcItem));

    strncpy(funcItem[MENU_ENABLE]._itemName, "Enable all", NPP_MENU_ITEM_SIZE - 1);
    funcItem[MENU_ENABLE]._pFunc = cmdEnableAll;
    funcItem[MENU_ENABLE]._pShKey = nullptr;

    funcItem[MENU_SEPARATOR1]._itemName[0] = '\0';   // separator
    funcItem[MENU_SEPARATOR1]._pFunc = nullptr;

    strncpy(funcItem[MENU_HIGHLIGHT]._itemName, "Column highlight", NPP_MENU_ITEM_SIZE - 1);
    funcItem[MENU_HIGHLIGHT]._pFunc = cmdColHiToggle;
    funcItem[MENU_HIGHLIGHT]._init2Check = gIsActiveHi;
    funcItem[MENU_HIGHLIGHT]._pShKey = nullptr;

    strncpy(funcItem[MENU_RULER]._itemName, "Ruler", NPP_MENU_ITEM_SIZE - 1);
    funcItem[MENU_RULER]._pFunc = cmdRuler;
    funcItem[MENU_RULER]._pShKey = nullptr;

    funcItem[MENU_SEPARATOR2]._itemName[0] = '\0';   // separator
    funcItem[MENU_SEPARATOR2]._pFunc = nullptr;

    strncpy(funcItem[MENU_SETTINGS]._itemName, "Settings...", NPP_MENU_ITEM_SIZE - 1);
    funcItem[MENU_SETTINGS]._pFunc = cmdSettings;
    funcItem[MENU_SETTINGS]._pShKey = nullptr;
}

extern "C" NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    *nbF = nbFunc;
    return funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
        case NPPN_READY: {
            gReady = true;
            // Capture the user's original edge state to restore on disable
            // (verbatim from the Windows NPPN_READY handler).
            NppHandle h = getCurScintilla();
            gEdgeModeOrig = (int)sci(h, SCI_GETEDGEMODE);
            gEdgeColOrig  = sci(h, SCI_GETEDGECOLUMN);

            // If highlight was persisted on, re-arm it and sync the menu.
            if (gIsActiveHi) {
                colHi(true);
                setMenuCheck(MENU_HIGHLIGHT, true);
                setMenuCheck(MENU_ENABLE,    true);
            }
            doBufferSets();
            break;
        }

        case SCN_UPDATEUI:
            // Keep the edge line glued to the caret column on the view that
            // fired (verbatim from the Windows SCN_UPDATEUI handler). The host
            // forwards SCN_UPDATEUI to plugins by default.
            if (gIsActiveHi) {
                NppHandle from = (NppHandle)n->nmhdr.hwndFrom;
                if (from == nppData._scintillaMainHandle ||
                    from == nppData._scintillaSecondHandle)
                    setColHi(from);
            }
            break;

        case NPPN_FILEOPENED:
        case NPPN_FILECLOSED:
        case NPPN_BUFFERACTIVATED:
            // Re-apply per-buffer editor settings (verbatim).
            doBufferSets();
            // macOS divergence: tabs are separate editor views, so a tab that
            // got our EDGE_LINE while the highlight was on keeps it after the
            // highlight is turned off. Heal such tabs as they come forward.
            if (!gIsActiveHi && gStaleEdges)
                resetEdge();
            break;

        case NPPN_SHUTDOWN:
            iniWriteAll();
            break;

        default:
            break;
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t m, uintptr_t w, intptr_t l) {
    (void)m; (void)w; (void)l;
    return 1;
}
