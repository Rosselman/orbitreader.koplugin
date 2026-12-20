# orbitreader.koplugin — Architecture & Reference Audit

orbitreader is a KOReader plugin that only runs inside the reader. It restyles the in-book chrome to match the BookOrbit home dashboard (`bookorbit.koplugin`). It never modifies BookOrbit and never touches the File Manager or Home.

All `file:line` references are relative to `_reference/`. These prefixes are used throughout:

| Prefix | Path |
|---|---|
| `BO/` | `bookorbit/koreader-plugin/bookorbit.koplugin/` |
| `KO/` | `koreader/frontend/` |
| `KM/` | `koreader/frontend/apps/reader/modules/` |
| `KB/` | `koreader-base/ffi/` (only `blitbuffer.lua`, fetched from koreader-base master) |
| `KT/` | `kobotoolbar.koplugin/` |
| `AL/` | `aleph.koplugin/` |
| `KI/` | `kindleui.koplugin/` |
| `HL/` | `hairline.koplugin/` |

> [!NOTE]
> Every reference repo publishes its Lua source on its default branch, so no release archive had to be fetched. KOReader's reader modules live at `frontend/apps/reader/modules`, not at the top-level `apps/reader/modules` path given in the brief. The sparse checkout was widened to cover them.

---

## 1. BookOrbit runtime contract

### 1.1 Registration
- The plugin class is `WidgetContainer:extend{ name = "bookorbit", ... }` (BO/main.lua:68-80). `_meta.lua` sets only `fullname`/`description` (BO/_meta.lua).
- ReaderUI loads plugins in path order (KO/pluginloader.lua:289) and registers each one with `self:registerModule(plugin_module.name, instance)` (KO/apps/reader/readerui.lua:464-477).
  - **The live instance is therefore `self.ui.bookorbit`.**
  - `registerModule` overwrites the instance's `name` with `"reader" .. name`, so it becomes `"readerbookorbit"` (KO/apps/reader/readerui.lua:94-98). Match on the `ui.bookorbit` key, never on `instance.name`.
  - Secondary lookup: `PluginLoader:getPluginInstance("bookorbit")` (KO/pluginloader.lua:573-575).
- `bookorbit.koplugin` sorts before `orbitreader.koplugin`, so its instance already exists when our `init` runs. We still resolve it lazily, at tap time.
- `MainMenu.install(BookOrbit)` copies all `bookorbit_main_menu.lua` functions onto the class (BO/main.lua:87, BO/bookorbit_main_menu.lua:746-752). That makes `openBookOrbit`, `openBookSheet` and `openSignIn` instance methods.
- `in_reader = self.ui ~= nil and self.ui.document ~= nil` (BO/main.lua:194).

### 1.2 Dispatcher actions (BO/main.lua:965-979)

| Action id | Event | Scope |
|---|---|---|
| `bookorbit_sync_now` | `BookOrbitSyncNow` | general |
| `bookorbit_sync_book` | `BookOrbitSyncBook` | reader |
| `bookorbit_push_progress` | `BookOrbitPushProgress` | reader |
| `bookorbit_pull_progress` | `BookOrbitPullProgress` | reader |
| **`bookorbit_this_book`** | **`BookOrbitThisBook`** | reader |
| **`bookorbit_open_dashboard`** | **`BookOrbitOpenDashboard`** | general |

`Dispatcher:registerAction` only adds entries to `settingsList` (KO/dispatcher.lua:676-682). Firing an action means sending its event (KO/dispatcher.lua:1626-1640).

### 1.3 Reader menu items (BO/bookorbit_main_menu.lua:337-382)
- **`Open BookOrbit`** (`id = "open_dashboard"`): `UIManager:tickAfterNext(function() self:openBookOrbit() end)` (L339-346).
  - `MainMenu:openBookOrbit()` (L385-391): if not `isLoggedIn()`, it calls `openSignIn(function() self:browseCatalog(false) end)`. Otherwise it calls `browseCatalog(false)`.
  - `BookOrbit:browseCatalog(prefer_cached)` (BO/main.lua:1228-1235) leads to `openCatalogBrowser` (BO/main.lua:1199-1223). That function returns early if `self.catalog_browser` is set. Otherwise it creates a `BookOrbitCatalog` widget and calls `UIManager:show` on it **on top of the still-open ReaderUI**.
  - **No document is closed.** The book stays open underneath, and closing the catalog returns to the page (`close_callback`, L1217-1220).
- **`This book`** (`id = "this_book"`, only inserted when `self.ui.document`): `tickAfterNext(function() if self:isLoggedIn() then self:openBookSheet() else self:openSignIn() end end)` (L348-358).
  - `MainMenu:openBookSheet()` (L411-414) leads to `require("bookorbit_book_sheet").open(self)`. That builds a MenuPage with `backdrop = true, dismiss_outside = true`, stores it in `plugin.book_sheet`, and shows it with `UIManager:show(page, "ui")` (BO/bookorbit_book_sheet.lua:389-422).
- Event entry points (with built-in login checks):
  - `onBookOrbitOpenDashboard()` (BO/main.lua:1374-1382): if the catalog is open and topmost, it opens the catalog menu sheet. Otherwise it calls `browseCatalog(false)`. Returns `true`.
  - `onBookOrbitThisBook()` (BO/main.lua:1384-1391): `promptLogin()` when logged out, otherwise `openBookSheet()`. Returns `true`.
  - `isLoggedIn()` = server_url, username and userkey all non-nil (BO/main.lua:272-274).

### 1.4 Document closing and cleanup flow
- The document is only switched or closed when the user picks a book inside the catalog. `self._manager.ui:switchDocument(local_path)` is called after `close_callback()` (BO/bookorbit_catalog_download.lua:355-366). "Files" sets `skip_return_home_once` and sends `Event:new("Home")` (BO/bookorbit_main_menu.lua:458-465).
- On close, ReaderUI broadcasts `CloseDocument`. BookOrbit only handles it when auto-sync is on: `registerEvents` assigns `self.onCloseDocument = self._onCloseDocument` (BO/main.lua:1443-1463). `_onCloseDocument` remembers the chapter map, captures a snapshot, enqueues it in the lifecycle outbox, and drains (BO/main.lua:1285-1305).
- `onCloseWidget` sets `PluginShare.bookorbit_return_home = os.time()` in Home mode, which makes the FM-side instance reopen the dashboard (BO/main.lua:1465-1477 and 1397-1405).
- **Implications for orbitreader:**
  - Close our overlay *before* invoking BookOrbit. Then run the call on `tickAfterNext`, mirroring the menu callbacks, so BookOrbit's backdrop captures the page and not our card.
  - Close our widgets in our own `onCloseDocument` / `onCloseWidget`.
  - Never hold references to `ui.bookorbit` across documents.

### 1.5 Bridge resolution order (implemented in `main.lua` → `BookOrbitBridge`)
1. `ui.bookorbit` (or `PluginLoader:getPluginInstance("bookorbit")`).
2. Dashboard: `bo:openBookOrbit()` (menu parity, including the sign-in callback). Fallback `bo:onBookOrbitOpenDashboard()`. Final fallback: send `Event:new("BookOrbitOpenDashboard")` through `UIManager:sendEvent`.
3. This book: `bo:isLoggedIn()` true → `bo:openBookSheet()`, otherwise `bo:openSignIn()`. Fallback `bo:onBookOrbitThisBook()`. Final fallback: send `Event:new("BookOrbitThisBook")`.
4. Every step runs inside `pcall`. A failure logs, shows a short notice, and never raises into the reader.

---

## 2. BookOrbit visual tokens and buffer painting

### 2.1 Units
- BookOrbit never calls `Size.*` or `Screen:scaleBySize` directly. Every size goes through `BoardMetrics.px(n) = ceil(n * dp)` (BO/bookorbit_board_metrics.lua:155-158).
  - `dp = base * adj * user_scale`.
  - `base` = short side / 600, averaged with DPI/160 only under a DPI override.
  - `adj` = clamp(sqrt(3.6 in / short side in), 0.78, 1.12).
  - `user_scale` defaults to 1.05 (L25-26, L89-117).
- Fonts: `Font:getFace(file, n * adj * user_scale)`. `getFace` applies scaleBySize itself (L165-178, L200-205).
- orbitreader reproduces this formula in `orbit_theme.dp()`. It is anchored on `Screen:scaleBySize` (`base = Screen:scaleBySize(1000)/1000`) so it follows KOReader's DPI override. BookOrbit's density step is applied on top.

### 2.2 Geometry tokens (dp)

| Element | Value | Source |
|---|---|---|
| Card / tile radius | 12 | BO/bookorbit_menu_ui.lua:64; BO/bookorbit_board_widgets.lua:1883-1890 |
| Card border (Outline) | `max(1, px(1))`, `INK.g8` | menu_ui.lua:43-45, 65 |
| Card border (Ink / strong) | `max(1, px(1.5))`, black | board_widgets.lua:1888 |
| Card horizontal pad | 16 | menu_ui.lua:47 |
| Hairline divider | `max(1, round(dp*0.75))`, `INK.gb` | menu_ui.lua:39-41, 71-74 |
| Sheet (top/bottom) radius | 16, border 1.5 black, pad 16 | BO/bookorbit_dialog_ui.lua:45, 59-60; AL/aleph_reader_sheet.lua:468-498 |
| Pill | h 44, radius `floor(h/2)`, pad_x 18, icon gap 8, outline border 1.5 | menu_ui.lua:169-186 |
| Chip | h 26, pad 7/10, radius h/2, bg `INK.ge` | menu_ui.lua:189-199 |
| Segmented | h 40, outer r 10, border 1.5 black; selected seg r 8 black | menu_ui.lua:126-152 |
| Stepper | 36 circle buttons, border 1.5, value 18 bold + unit 12 `g4`, gap 10 | menu_ui.lua:154-165 |
| Toggle | 48×28, knob 20 | menu_ui.lua:103-113 |
| Focus ring | `max(2, px(2.5))`, r 8 | BO/bookorbit_menu_page.lua:104-109 |
| Page side margin | 16 / 20 / 24 / 28 by layout width | menu_ui.lua:25-28 |

### 2.3 Tile palettes (BO/bookorbit_board_widgets.lua:1883-1890; setting `catalog_board.tiles` ∈ {outline, soft, ink}, BO/bookorbit_board_store.lua:28-31)

| Style | bg | border | text |
|---|---|---|---|
| **Outline** (default) | white | `max(1, px(1))` `INK.g8` (0x88) | black / muted `g4` |
| **Soft** | `INK.ge` (0xEE) | none | black / muted `g4` |
| **Ink** | white | `max(1, px(1.5))` black | black |
| `ink` chrome (hero) | black | none | white / quiet `gb` |

- Grays are `Blitbuffer.COLOR_*` Color8 constants (BO/bookorbit_board_metrics.lua:37-61).
- Muted text is `g4`, secondary body text is `g3`, and on-ink quiet text is `gb` (board_widgets.lua:84,174; dialog_ui.lua:204).
- Colour accents come from 11 families of `{ink, deep, tint, wash}` hex values (BO/bookorbit_board_colour.lua:31-61).
  - `Colour.paint(hex)` returns a cached `Blitbuffer.ColorRGB32(r,g,b,0xFF)` (L286-295).
  - Colour is enabled by `Screen:isColorEnabled() and Blitbuffer.isColor8 and Blitbuffer.ColorRGB32` (L206-217).
  - On e-ink, panel colours are boosted ×1.4 (L248-256).
  - Every accessor takes the gray it replaces and returns that gray when colour is off. This is the grayscale fallback contract we copy.

### 2.4 Typography
- Faces: `NotoSans-Regular.ttf`, `NotoSans-Italic.ttf`, `NotoSerif-Regular.ttf`, `NotoSerif-Italic.ttf` (BO/bookorbit_board_metrics.lua:29-34). Bold is the widget `bold = true` flag, i.e. synthetic (BO/bookorbit_board_ui.lua:228,247).
- Sizes (nominal):

| Use | Size |
|---|---|
| Page title | 22 bold |
| Sheet title | 18 bold |
| Row label | 16 |
| Pill | 15 bold |
| Segmented | 14, bold when selected |
| Section label / tile header | 13 bold |
| Sub / caption | 13 or 12 in `g4` |
| Chip | 12 bold |

  Sources: menu_ui.lua:91,136,161-174,194,230-245,281-283; dialog_ui.lua:107-130.

### 2.5 Colour helpers and RGB565
- `BoardUI.isRGB(c) = not Blitbuffer.isColor8(c)`. It tests truthiness and never compares against nil, because cdata `__eq` would break (BO/bookorbit_board_ui.lua:46-57).
- `paintBorder` and `paintRoundedRect` switch to `paintBorderRGB32` / `paintRoundedRectRGB32` for RGB colours (L73-87).
- `rgbCanvas` handles Android night-mode inversion (L59-71).
- `ColourLine` paints glyphs into a white-on-black BB8 mask, then calls `colorblitFromRGB32` (L175-208). TextWidget itself paints gray only.
- **RGB565 / `TYPE_BBRGB16` (=3, KB/blitbuffer.lua:649-651):** the only special case is `BoardUI.snapshot`, which promotes RGB16 canvases to RGB32 (BO/bookorbit_board_ui.lua:1017-1020).
  - RGB colours painted on gray buffers degrade to luma `(4898R+9618G+1869B)>>14` (KB/blitbuffer.lua:464-467, 2058-2211).
  - No painter dithers. Dithering happens only through `UIManager:setDirty(..., dither=true)`. BookOrbit passes `dither=true` for colour tiles (BO/bookorbit_catalog_board.lua:811-829), and aleph does the same (AL/aleph_panel.lua:84-91).

### 2.6 Rounded corners over an open page
- **FrameContainer:paintTo** (KO/ui/widget/container/framecontainer.lua:104-171):
  - Background: `paintRoundedRect` (Color8) or `paintRoundedRectRGB32`, with radius `radius + bordersize` (L123-127).
  - Border: always the **gray** `bb:paintBorder(..., anti_alias = G_reader_settings:nilOrTrue("anti_alias_ui"))` (L134-140). An RGB border therefore becomes its luma.
  - `invert` / `dim` and inner borders are square (L146-170).
- **Blitbuffer:**
  - `paintRoundedRect` = `paintBorder(x,y,w,h,r,c,r)` (quarter discs plus bands) followed by an inner `paintRect`. It has no AA (KB/blitbuffer.lua:2483-2510).
  - `paintRoundedCorner` uses the C path for Color8 (AA optional) and a Lua midpoint loop for RGB (KB/blitbuffer.lua:2325-2397). It writes only pixels inside the arc.
- **Neither BookOrbit nor FrameContainer masks corners.** Pixels outside the arc are never written, so whatever is already in `Screen.bb` shows through.
  - BookOrbit gets clean corners because its full-screen pages paint white or a lightened backdrop first (BO/bookorbit_menu_page.lua:98-104).
  - Tile refreshes dirty the parent window, so the background is repainted underneath (BO/bookorbit_catalog_board.lua:824,856).
- **UIManager repaint semantics** (KO/ui/uimanager.lua:1350-1395):
  - It finds the topmost `covers_fullscreen` widget and paints upward from it.
  - A widget is repainted when it, *or any widget beneath it*, is dirty.
- **orbitreader rules (enforced in `orbit_theme`):**
  1. Floating cards are non-fullscreen widgets above ReaderUI. On first show the page is already in `Screen.bb`, so the corners show the live page. That is correct.
  2. When a card changes height or position, or a pill changes shape, dirty **`ui.dialog`** (the ReaderUI window) instead of the card. The page is then repainted under the corner arcs and no stale pixels are left.
  3. Never use `UIManager:widgetInvert` or `invert = true` for tap feedback on rounded shapes, because they are square and would invert the page pixels outside the arc. Repaint the pressed state with a filled pill instead.
  4. For RGB fills or borders, route through `paintRoundedRectRGB32` / `paintBorderRGB32`, as `BoardUI.box` does (L570-607). Never pass RGB to FrameContainer's `color`.
  5. On colour panels, pass `dither = true` to `UIManager:show/setDirty` for regions that contain colour.
  6. Night mode: `Screen.bb` is inverted. Gray paints go through the C path, which honours the inversion. For RGB paints on Android, use the `rgbCanvas` viewport trick.

---

## 3. Reader tap overlay and input priority

### 3.1 How touch zones resolve (KO/ui/widget/container/inputcontainer.lua)
- `registerTouchZones` (L144-181): `overrides = {X}` adds a DepGraph edge so that **our zone is tested before X**. Re-registering the same id replaces the zone (L149-151).
- `onGesture` (L266-285) walks `_ordered_touch_zones`. A handler that returns false or nil **falls through** to the next zone. Zones only compete with zones of the same `ges`.
- ReaderUI is an InputContainer (KO/apps/reader/readerui.lua:77), so zones are registered on `self.ui`.

### 3.2 Stock zones that matter
- Defaults (`koreader/defaults.lua:59-69`):

| Zone | Region |
|---|---|
| MENU | top 1/8 |
| MENU_EXT | x 1/4..3/4, y < 1/5 |
| CONFIG | bottom 1/8 |
| CONFIG_EXT | x 1/4..3/4, y > 4/5 |
| MINIBAR | bottom 1/13 |
| **FORWARD** | **x ≥ 1/4, full height** (includes the centre) |
| BACKWARD | x < 1/4 |

- `readermenu_tap` / `_ext_tap` / `_swipe` / `_pan` are registered in `initGesListener` on ReaderReady (KM/readermenu.lua:97-174).
  - `onTapShowMenu` (L483-491) also fires `ShowConfigMenu` when `show_bottom_menu` is set.
  - `onSwipeShowMenu` only reacts to swipes going south (L472-481).
- `readerconfigmenu_tap` / `_ext_tap` / `_swipe` / `_pan` are registered in `ReaderConfig:init` (KM/readerconfig.lua:23, 49-131).
- `tap_forward` / `tap_backward` live in KM/readerrolling.lua:373-390 and KM/readerpaging.lua:111-128.
- Highlights (KM/readerhighlight.lua:290-365):
  - `readerhighlight_tap` is full-screen and overrides the menu, config, footer and page-turn taps. Its handler only consumes taps that land on an existing highlight (L1008-1039).
  - `readerhighlight_hold`, `_hold_release` and `_hold_pan` are hold gestures, so a tap zone can never steal them.
- `tap_link` overrides almost everything (KM/readerlink.lua:76-111). `readerfooter_tap` covers MINIBAR (KM/readerfooter.lua:901-927).

### 3.3 kobotoolbar (proven pattern)
- Zones (KT/main.lua:305-335):
  - `kobotoolbar_tap`: centre `{1/4, 1/8, 1/2, 3/4}`, overrides `tap_forward` and `tap_backward`.
  - Optional top and bottom zones override the readermenu/readerconfigmenu/readerfooter ids.
  - The handler returns `false` when disabled, so the tap passes through.
- `ZONES_BEFORE_US = {tap_link, readerhighlight_tap, readerhighlight_tap_select_mode}` (KT/main.lua:33-46). `fixZoneOrder` adds `dg:addNodeDep(our_id, id)` and reserializes the order (L339-361). `hookZoneRegistration` re-applies this after every (un)register (L363-380).
- It registers no hold, swipe or pan zones, so dictionary/highlight holds and the top-edge swipe-down are untouched (KT/main.lua:12).
- Overlay widget (KT/kobotoolbar_widget.lua):
  - Full-screen `InputContainer` without `covers_fullscreen` (L308-325). It paints only its bands (L384-399).
  - `onHudGesture` always returns true (L977-1023).
  - A south swipe from `y < h/8` closes the toolbar and calls `ui.menu:onSwipeShowMenu` (L980-986, 724-732).
  - Swipes outside the panels close it and re-dispatch `Event:new("Gesture", ev)` to the reader, so page turns survive (L1013-1018).
  - A tap outside closes it (L1078-1079). Actions use close-then-`nextTick(pcall(fn))` (L708-716).
  - "Return to page N": `ui.link:addCurrentLocationToStack()` before jumps. The origin pill sends `RestoreBookLocation` and clears the origin on manual page turns (KT/main.lua:438-488; pill geometry KT/kobotoolbar_widget.lua:588-617). Ticks come from `ui.toc:getTocTicksFlattened()` (L532-538).

### 3.4 aleph
- aleph does **not** touch the menu tap zones. It wraps TouchMenu and ReaderMenu at class level for the top menu (AL/aleph_topbar.lua:329-453).
- It replaces the bottom menu by monkeypatching **`ReaderConfig.onShowConfigMenu`** at class level, with `pcall(Sheet.open)` and a fallback to the original (AL/aleph_reader_sheet.lua:742-765).
- Sheet style (AL/aleph_reader_sheet.lua:266-498):
  - Below 700 dp it is a full-width bottom sheet with radius 16 rounded only at the top. At 700 dp or wider it is a centred popover (max 540 dp).
  - Header: 52×78 cover, 18 bold title, `MenuUI.chip`.
  - 64 dp tiles with radius 12. 42 dp quick-row buttons.
  - Uses BookOrbit `BoardMetrics.INK` grays.
- MenuPage (AL/aleph_menu_page.lua:28-237):
  - `covers_fullscreen` with a lightened `Screen.bb` backdrop (`lightenRect` 0.62).
  - Smallest hit area wins, with 14 dp slop. `dismiss_outside` closes on outside taps.
- Non-covering `aleph_panel` dithers on colour (AL/aleph_panel.lua:84-111).

### 3.5 orbitreader decision
- Register **one** tap zone, `orbitreader_tap`:
  - Region: centre `{x=1/4, y=1/5, w=1/2, h=3/5}` by default, or `{1/8, 1/8, 3/4, 3/4}` for a "wide" setting.
  - `overrides = {tap_forward, tap_backward, readermenu_ext_tap, readerconfigmenu_ext_tap}`.
- Apply kobotoolbar's `fixZoneOrder`, so `tap_link`, `readerhighlight_tap` and `readerhighlight_tap_select_mode` still win.
- Register **no** swipe, pan or hold zones. The top-edge swipe-down and all holds stay stock.
- The overlay is a full-screen modal `InputContainer` that is not `covers_fullscreen`:
  - Tapping outside the cards closes it.
  - A south swipe from the top edge closes it and opens `ReaderMenu`.
  - Other swipes close it and re-dispatch the gesture.
  - Back closes it.

---

## 4. Schema-driven ConfigDialog replacement

### 4.1 Option schema (KO/ui/data/creoptions.lua, KO/ui/data/koptoptions.lua, KO/ui/widget/configdialog.lua)
- Shape: `{ prefix = "copt"|"kopt", { icon = "appbar.x", options = { … } }, … }` (creoptions.lua:49-51; koptoptions.lua:39-40).
- **Both tables are module singletons shared with ConfigDialog and Dispatcher. Never mutate them.**
- Widget kind is decided by field presence, in this order (configdialog.lua:431-667):
  1. `item_text` → text choices, e.g. font_size. `item_font_size` may be a table.
  2. `item_icons` / `item_icons_func(configurable, document)` → icon choices.
  3. `toggle` → ToggleSwitch labels, plus "⋮" when `more_options`.
  4. `buttonprogress = true` → ButtonProgressWidget, plus "⋮" (`more_options`) and −/+ (`fine_tune` + `fine_tune_param.value_step`, which no stock option uses).
- Fields:
  - `name`, `name_text`, `name_text_func(configurable, document)`, `alt_name_text`, `name_text_hold_callback`, `help_text[_func]`
  - `values` (stored), `args` (event args, parallel to values), `labels`, `default_value`, `default_pos`
  - `event`, `current_func()`, `hide_on_apply`, `alternate=false`
  - `show=false`, `show_func(configurable, document)`, `enabled_func(configurable, document)`
  - `advanced`: ignored, because `show_advanced` is hard-coded to true (configdialog.lua:203)
  - Layout hints: `height`, `row_count`, `width`, `spacing`, `item_align_center`
- **`depend_on` and `delay_repaint` do not exist** anywhere in KOReader (zero grep hits). Conditional rows are expressed only through `show_func`, `enabled_func` and `show`. orbitreader re-evaluates both after every change, exactly as `ConfigDialog:update()` does (configdialog.lua:1027).
- `more_options_param`:
  - SpinWidget keys: `value_min/max/step/hold_step`, `precision`, `unit`, `value_table` + `value_table_shift`, `other_button{text, other_option}`.
  - DoubleSpinWidget is used when `left_min` is present: `left_*/right_*`, `names = {n1, n2}`.
  - The param's `name`, `name_text` and `event` override the option's own (configdialog.lua:1124-1394).

### 4.2 Inventory
**CreOptions:**

| Tab | Options |
|---|---|
| rotation | rotation_mode (icons, current_func) :55; visible_pages (toggle, enabled when view_mode==0) :103 |
| crop | h_page_margins (buttonprogress of {l,r} tables + DoubleSpin) :134; sync_t_b_page_margins :179; t_page_margin / b_page_margin (buttonprogress + DoubleSpin `names={t,b}`) :196/:249 |
| pageview | view_mode :306; block_rendering_mode :319; render_dpi (+spin) :334; line_spacing (buttonprogress 13 + spin 50-200) :363 |
| textsize | font_size (item_text) :418; font_fine_tune (toggle, `values={}`, args ±0.5, `ChangeSize`, spinner edits font_size via SetFontSize) :430; **word_spacing** (toggle of {scale,reduction} tables + DoubleSpin) :459; **word_expansion** (toggle + spin 0-20 %, other_button → cjk_width_scaling) :502; cjk_width_scaling (show=false) :545 |
| contrast | font_gamma (buttonprogress of *indices*, labels = gammas, value_table) :573; font_base_weight (+spin) :598; font_hinting :632; font_kerning :647 |
| settings | status_line (inverted {1,0}) :670; embedded_css :683; embedded_fonts (enabled_func) :696; smooth_scaling :724; nightmode_images (show_func night) :737 |

There is **no font-face option**. The face belongs to ReaderFont, which sends `Event:new("SetFont", face)` (KM/readerfont.lua:162-209). The custom sheet adds a synthetic "Font" row that opens ReaderFont's chooser.

**KoptOptions:**

| Tab | Options |
|---|---|
| rotation | rotation_mode :45 |
| crop | trim_page :99; page_margin :124; auto_straighten :141 |
| pagefit | zoom_overlap_h/v :162/:183; zoom_mode_type :204; zoom_range_number :223; zoom_factor :254; zoom_mode_genus :282; zoom_direction :305 (all `DefineZoom`, gated on text_wrap==0 / genus) |
| pageview | page_scroll :346; page_gap_height :359; line_spacing :381 (no event); justification :395 (no event) |
| textsize | font_size :428; font_fine_tune :442; word_spacing :464 (no event); text_wrap "Reflow" :476 |
| contrast | **contrast** :493; saturation (color only) :514; white_threshold :538; page_opt :556; background_cleanup :569; hw/sw_dithering :583/:597; quality :611 |
| settings | doc_language :629; forced_ocr :643; writing_direction :654; defect_size / detect_indent (show=false) :673/:687; nightmode_document :699; **max_columns** (icons, no event) :709 |

### 4.3 Dispatch semantics (must be replicated exactly)
- `onConfigChoose` (configdialog.lua:996-1032) runs on `tickAfterNext`:
  1. `ConfigChange(name, values[pos])` → `ui:handleEvent(Event:new("ConfigChange", name, value))` (L986-989).
  2. Then `Event:new(event, args[pos], when_applied_callback)` (L991-994).
  3. Then `update()`.
- `ConfigChange` writes `document.configurable[name]` (KM/readercoptlistener.lua:228-235; KM/readerkoptlistener.lua:91-99). Both listeners filter by range because `font_size` and `line_spacing` names are shared (cre `< 5` ignored, kopt `> 5` ignored).
- Options with no event only change `configurable`.
- Highlighted index (configdialog.lua:339-426):
  - Uses `current_func()` or `configurable[name]`.
  - Distance is numeric abs, string equality, or tables compared on `[1]`.
  - An exact match wins. Otherwise the **last nearest** value wins.
  - When there are no values, it matches on args.
  - orbitreader must use the same nearest-match logic. kindleui's exact-match check makes rows vanish after a fine-tune (KI/kindleui_aamenu.lua:1284-1299).
- Spinners and steppers use `ConfigChange(name, v)` followed by `event(v)`. DoubleSpin with `names` sends one ConfigChange per name, then the event with `{l, r}` (configdialog.lua:1221-1338).
- Copy table values before committing (configdialog.lua:1061-1062; KI/kindleui_aamenu.lua:1500-1503).
- Persistence:
  - `configurable` is the single per-document table shared by document, ReaderConfig and dialog (KO/apps/reader/readerui.lua:251-258).
  - Saved to doc settings as `copt_*` / `kopt_*` (KM/readerconfig.lua:188-200).
  - Global defaults are written only by "Set as default" (configdialog.lua:1396-1430). orbitreader never writes them.
- Every CRE change re-renders (e.g. UpdatePos, KM/readerfont.lua:224). Stepper taps are debounced (≈0.4 s, KI/kindleui_aamenu.lua:1230-1239) and flushed on close.

### 4.4 ReaderConfig and the wrapper
- `ReaderConfig:init` selects `self.options = document.koptinterface and KoptOptions or CreOptions` (KM/readerconfig.lua:14-32).
  - **`ui.config` exists only when `document.info.configurable`** (KO/apps/reader/readerui.lua:251-258), so it must be nil-checked.
- `onShowConfigMenu` (KM/readerconfig.lua:133-151):
  - Builds `ConfigDialog{document, ui, configurable, config_options = self.options, is_always_active, covers_footer, close_callback}`.
  - Stops the key-selection highlight, sends `DisableHinting`, shows the dialog, sends `HandledAsSwipe`, and returns true.
- Tap, swipe, key and the `ShowConfigMenu` event all funnel into `self:onShowConfigMenu()` (L36-45, 153-165).
- `onCloseCallback` restores hinting (L175-179). `onCloseConfigMenu` (L182-186) is sent by readercropping and the top menu.
- **orbitreader wraps at instance level, not class level** (unlike aleph):
  ```lua
  local cfg = ui.config
  cfg.onShowConfigMenu = function(this, ...)
      if enabled then
          local ok, shown = pcall(ConfigSheet.open, ui, this.options, this.configurable)
          if ok and shown then ui:handleEvent(Event:new("HandledAsSwipe")); return true end
      end
      return ReaderConfigClass.onShowConfigMenu(this, ...)   -- stock fallback
  end
  -- disable: cfg.onShowConfigMenu = nil  (class method visible again)
  ```
  - Event dispatch looks up `self[handler]`, so the instance shadow catches every entry path.
  - Clearing the instance field restores stock behaviour exactly.
  - Instance-level wrapping cannot leak into another ReaderUI or plugin, and `G_reader_settings` is never written.
  - `onCloseConfigMenu` is shadowed the same way to close our sheet.

### 4.5 kindleui notes
- kindleui does not wrap `onShowConfigMenu`. It re-registers the same `readerconfigmenu_tap` ids with a declining handler (KI/kindleui_main.lua:386-443) and commits through ConfigChange followed by the event (KI/kindleui_aamenu.lua:1205-1239).
- Pitfalls we avoid:
  - exact-match current index;
  - ignoring `enabled_func`;
  - ignoring `hide_on_apply`;
  - never passing `when_applied_callback`.

---

## 5. Reversible ReaderFooter styling

- **Structure** (KM/readerfooter.lua):
  - `settings = G_reader_settings:readSetting("footer", default_settings)` (L533). That is the **live global table, so never write to it**.
  - `init` builds `self.progress_bar = ProgressWidget:new{…}` once (L582-590).
  - `updateFooterContainer` (L754-828) rebuilds the frames but **reuses the same `progress_bar` instance**.
- **Painting:**
  - ReaderFooter has no `paintTo` of its own. It inherits WidgetContainer's, which paints `footer_positioner` → `footer_content` (white bg) → `progress_bar`.
  - ReaderView paints it with `if self.footer_visible then self.footer:paintTo(bb,x,y) end` (KM/readerview.lua:251-254).
- **Geometry coupling:**
  - `getHeight() = footer_content:getSize().h` (L975-983).
  - CRE bottom margin = `scaleBySize(margins[4]) + footer:getHeight()` unless `reclaim_height` (KM/readertypeset.lua:546-553).
  - Paging subtracts `getHeight()` from the visible area (KM/readerview.lua:772-773).
  - **Any height change re-renders the book.** orbitreader keeps `height`, `bottom_padding`, bar margins and settings untouched.
- **Ticks:**
  - The stock `setTocMarkers` returns early in thin style (L2218), and `updateStyle(false)` nils the ticks (KO/ui/widget/progresswidget.lua:296).
  - We compute ticks ourselves from `ui.toc:getTocTicksFlattened()` with `last = footer.pages`, mirroring L2227-2255 for hidden flows.
- **hairline** (HL/main.lua):
  - Class-level patches of `init`, `updateFooterContainer` and `addToMainMenu` that are never restored (L337-375).
  - Instance-level `pb.paintTo` shadow, restored with `= nil` (L188-195).
  - A padding "flush" that changes geometry (L208-244).
  - Its height spinner writes `footer.settings`, i.e. G_reader_settings (L271-277).
  - It refreshes with `refreshFooter(true, true)`, which on CRE fires `SetPageBottomMargin` (KM/readerfooter.lua:2664-2679).
  - **We take only the instance-shadow idea.**
- **Minimal reversible wrap set:**
  1. `footer.progress_bar.paintTo = orbit_paintTo`. It paints the track, chapter ticks and fill strictly inside the bar's own `dimen`. Disable with `= nil`.
  2. Optionally shadow `footer.onTocReset` to invalidate our tick cache, calling `ReaderFooter.onTocReset(self)` inside it. Disable with `= nil`.
  3. Do **not** shadow `genFooterText`, because `applyFooterMode` reassigns it (L2479-2491).
  4. Caption typography: the stock `footer_text` TextWidget is the caption. We only recolour it to muted `g4` (instance field `fgcolor`), remember the original value, and restore it on disable.
  5. Refresh with `footer:onUpdateFooter(true)`, which repaints only `footer_content.dimen` (L2265-2276, 2388-2398), or with `UIManager:setDirty(ui.dialog, "ui")`. **Never** use `refreshFooter(true, true)`.
  6. Re-apply in `onReaderReady`.

---

## 6. Module architecture

```mermaid
flowchart TD
    M["main.lua (OrbitReader : WidgetContainer)"] --> T["orbit_theme.lua"]
    M --> B["BookOrbitBridge (in main.lua)"]
    M --> O["orbit_overlay.lua"]
    M --> C["orbit_configsheet.lua"]
    M --> F["orbit_footer.lua"]
    O --> T
    C --> T
    F --> T
    B -. "pcall" .-> BO["ui.bookorbit (bookorbit.koplugin)"]
    O --> B
```

| Module | Responsibility | Interface |
|---|---|---|
| `_meta.lua` | Plugin metadata | `{ name = "orbitreader", fullname, description }` |
| `main.lua` | Gate `init` on `ui.document`. Own the settings, Gear menu entries, tap zone with order fix, and lifecycle (`onReaderReady`, `onCloseDocument`, `onCloseWidget`, `onSetDimensions`). Install and uninstall the config and footer wraps. Host `BookOrbitBridge`. | `OrbitReader.Bridge.available(ui)`, `.openDashboard(ui)`, `.openThisBook(ui)`; `self:getSetting(k)`, `self:setSetting(k,v)`; `self:applyConfigSheetHook()`, `self:applyFooterHook()`; `self:toggleOverlay()` (Phase 2) |
| `orbit_theme.lua` | BookOrbit-matched primitives with no reader state | `dp()`, `px(n)`, `hair()`, `line()`, `face(n, kind)`, `palette(style)`, `isColor()`, `colorFromHex(hex, gray)`, `card{...}`, `pill{...}`, `chip{...}`, `segmented{...}`, `stepper{...}`, `text(str, o)`, `dirtyUnder(ui, region)` |
| `orbit_overlay.lua` (Phase 2) | Full-screen modal InputContainer that paints a top card and a bottom card. Handles tap routing, swipe passthrough and the scrubber with jump-back. | `OrbitOverlay:new{ ui, plugin, settings }`, `:refresh()`, `:close()` |
| `orbit_configsheet.lua` (Phase 2) | Tabbed bottom sheet rendered from `ui.config.options` (Cre or Kopt), with ConfigDialog-exact dispatch and current-index logic, plus show/enabled evaluation | `ConfigSheet.open(ui, options, configurable) → widget|nil`, `ConfigSheet.close(ui)` |
| `orbit_footer.lua` (Phase 2) | Instance-level `progress_bar.paintTo` shadow with chapter ticks and muted caption | `OrbitFooter.enable(ui)`, `.disable(ui)`, `.isEnabled(ui)` |
| `icons/` | Optional SVG overrides. KOReader's built-in icons are used where they exist (`appbar.*`, `bookmark`, `appbar.search`, `appbar.navigation`). | — |

### Settings (own file `settings/orbitreader.lua` via LuaSettings; never in G_reader_settings)

| Key | Default | Meaning |
|---|---|---|
| `overlay_enabled` | true | Tap opens orbit cards |
| `tap_zone` | `"center"` | `"center"` {1/4,1/5,1/2,3/5}, `"wide"` {1/8,1/8,3/4,3/4}, or `"top"` (MENU + MENU_EXT taps only; swipe-down untouched). Old `medium` / `narrow` values map to `center`. |
| `card_style` | `"outline"` | `"outline"` or `"soft"` (`"ink"` reserved) |
| `config_sheet` | true | Replace the stock bottom ConfigDialog |
| `custom_footer` | false | Restyle the persistent footer |
| `ui_scale` | 1.05 | BookOrbit interface size step (1 – 1.2) |

---

## 7. Phase 2 implementation notes

- **Bridge single dispatch:** each step returns `ok`, `absent` or `error`. BookOrbit's openers return `nil` on success, so only `absent` or `error` move on to the next step. A `PluginLoader` instance is accepted only when `inst.ui == ui` (and `ui.document` is set), never a FileManager instance. `openSignIn(on_signed_in)` (BO/bookorbit_signin_page.lua:338, callback at L314) receives a callback that opens the book sheet after a successful sign-in.
- **`Theme.dirtyUnder`** targets `rawget(ui, "dialog") or ui`. ReaderUI is itself the root window. Only its modules carry `dialog = ui`.
- **`show_bottom_menu`:** `ReaderMenu:onTapShowMenu` / `onSwipeShowMenu` fire `ShowConfigMenu` *before* the top menu exists (KM/readermenu.lua:472-491). `main.lua` shadows those two instance methods only to raise a `_menu_opening` flag. It also checks `UIManager:isWidgetShown(ui.menu.menu_container)`. In either case the stock ConfigDialog opens, so the stock top and bottom menus still pair natively.
- **Pickers and defaults:** the sheet stands in for the dialog. It provides `ui`, `configurable`, `config_options`, `dialog_frame.dimen`, `skip_paint` and `update()`, so `ConfigDialog.onConfigMoreChoose`, `onMakeDefault` and `findOptionByName` run unchanged (KO/ui/widget/configdialog.lua:1124-1485). That includes DoubleSpin `names`, `value_table`, `other_button` and set-as-default. `more_options_param` is copied before `show_true_value_func` is added, because the stock code writes it onto the shared schema at L577-579.
- **`hide_on_apply`:** the sheet dismisses itself and passes a `when_applied_callback` that re-opens it on the same tab. ReaderTypeset calls that callback once margins are applied (KM/readertypeset.lua:477-574).
- **Font row:** ReaderFont has no `onShowFontMenu`. The sheet lists `ui.font.face_table` entries that carry a `menu_item_id` in a KOReader `Menu`. Each entry calls the stock callback (`onSetFont` + recent list, KM/readerfont.lua:118-124).
- **Scrubber:** pan only rebuilds the bottom card (`fast` refresh). The document jumps once, on `pan_release`, a tap, or a fast swipe across the track (using `end_pos`). The last painted track geometry is kept, because a burst of pan events can arrive before the next repaint (KO/ui/uimanager.lua:1577-1626).
- **Icons:** stroke SVGs ship in `orbitreader.koplugin/icons/` and are referenced as `orbit.<name>`. They load through `IconWidget{ file = … }` (KO/ui/widget/iconwidget.lua:58-62). Config tabs keep KOReader's own `appbar.*` icons.
- **Tests:** `tests/smoke.lua` runs under LuaJIT with stubbed KOReader modules (`python3 tests/run_smoke.py` uses a system `luajit` or lupa).
