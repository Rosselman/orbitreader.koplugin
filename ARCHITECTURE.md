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
| `FD/` | `floating_dict.koplugin/` |
| `TP/` | `textpopup.koplugin/` |
| `RM/` | `readermenuredesign.koplugin/` |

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
  5. Refresh with `footer:onUpdateFooter(true)`, which repaints only `footer_content.dimen` (L2265-2276, 2388-2398), or with `UIManager:setDirty(ui.dialog, "ui")`. **Never** use `refreshFooter(true, true)` on CRE because it fires `SetPageBottomMargin` and re-paginates the book.
  6. Re-apply in `onReaderReady`.

### 5.1 BookOrbit Widget-Level `orbit_footer.lua`, `Theme.StatusIcon` & Bar Modes
- **Instance-level hook set:**
  1. `footer.progress_bar.paintTo`: scoped strictly to the footer's bar instance (never mutates `ProgressWidget.paintTo` globally). Thick bars (`not progress_style_thin` and `h >= max(5, px(6))`) paint a `1 px` bordered BookOrbit pill track with proportional fill (`p.accent` on color, `INK.black` on grayscale) and chapter ticks inverted `INK.white` over filled segments and `INK.black` over unfilled segments (when `toc_markers ~= false` and not `chapter_progress_bar`). Thin bars (`progress_style_thin == true` or `h < 5`) paint a crisp flat hairline bar (`Theme.paintTrack(..., flat = true)`) with crisp ticks.
  2. `footer.updateFooterText`: replaces `footer.text_container[1]` with a BookOrbit `HorizontalGroup` built strictly from `footer.mode_index` (preserving user item selection, order, `all_at_once` vs tap-to-cycle, and 0/1/2 `Dynamic filler` segments via pixel-exact `HorizontalSpan`s):
     - `battery`: scaled `Theme.BatteryIcon` (`width`/`height` matched to the footer font cap height, proportional fill, terminal nub, charging tick) + regular sans `%` (honoring aux battery and `battery_hide_threshold`).
     - `time`: bold sans clock via `datetime.secondsToHour` honoring `twelve_hour_clock`, with no `⌚` / `🕓` prefix.
     - Adjacent `battery` + `time` on the same segment (in either order) omit the separator and join with clean spacing (`[BatteryBar] 82%  12:43`).
     - Pure-`Blitbuffer` `Theme.StatusIcon` mini-icons (`orbit_theme.lua`, toggled via `footer_item_icons = true`): `chapter_progress` (`→|` for `pages_left`), `pages_left` (stacked sheet corner for `pages_left_book`), `time_left` (hourglass for `book_time_to_read`), `chapter_time_left` (stopwatch for `chapter_time_to_read`), `frontlight` (sun), `frontlight_warmth` (warm crescent), `wifi` (2-arc signal, dimmed when off), `mem_usage` (IC chip), and `bookmark_count` (ribbon outline). Deliberately omits redundant icons on `time`, `page_progress`, and `percentage`.
     - Remaining items strip noisy stock `symbol_prefix` glyphs, replace ` | ` pipe separators with ` · ` (honoring explicit `"bullet"`, `"dot"`, `"none"`), use `NotoSans-Regular.ttf` at `text_font_size` while preserving customized non-`NotoSans` `text_font_face` / `item_font_name`, and clamp `book_title` / `book_author` / `book_chapter` with `max_width` so right-aligned status items never overflow.
  3. `view.paintTo` & `view.onReaderFooterVisibilityChange` (instance-scoped on `footer.view`, guarded against recursive `ReaderView:paintTo` rerenders via `painting_depth`):
     - **`"bottom"` (default):** original `ReaderView:paintTo` paints `ReaderFooter` at the bottom edge unchanged.
     - **`"top"`:** temporarily hides `view.footer_visible` inside `orig_view_paint` (preserving it everywhere else), then paints an opaque `INK.white` strip (optional `1 px` `INK.g2` hairline divider via `top_bar_divider`) + styled `ReaderFooter` anchored at `(x, y)`. When KOReader's own progress bar is visible and configured `"below"` (stock bottom default), it flips above the status text row to match the X4 top layout (while respecting `"alongside"` and `"left"`/`"center"`/`"right"` alignment).
     - **`"both"` (Dual BookOrbit Bars):** paints the bottom `ReaderFooter` normally and adds a matched opaque top strip anchored at `(x, y)` with configurable left preset (`top_bar_left`: `"author_title"`, `"book_title"`, `"chapter_title"`, `"title_chapter"`, or `"none"`), optional right `[BatteryBar] [pct%]  [bold HH:MM]` cluster (`top_bar_right_status = true`), and an X4-style slim top progress bar **above** the status text row (`px(2)` top bezel inset → slim track aligned flush with header margins → `px(2)` gap → status text row → `px(2)` bottom pad; `top_progress_bar`: `"book"` | `"chapter"` | `"off"`, `top_progress_style`: `"pill"` `max(4, px(3))` | `"thick"` `max(6, px(5))` | `"thin"` `max(2, px(2))`, `top_progress_ticks = false`). Bordered pills use a literal `1 px` border clamped so compact high-DPI pills keep at least a `2 px` inner lane. When `dedup_bottom_status = true`, omits `battery` and `time` from the bottom bar; when `dedup_bottom_progress = true`, suppresses bottom progress bar painting (and sets `progress_bar.width = 0` in `"alongside"` mode) without altering `footer.height` or `footer.settings`.
     - **Stack-derived HUD bar suppression (`hide_bars_on_hud = true`):** `OrbitOverlay` registers/unregisters with `OrbitFooter` on `onShow` / `close` / `onCloseWidget`, and `OrbitFooter.isSuppressedByOverlay(ui)` checks live against `UIManager:isWidgetShown` / `UIManager._window_stack` (pruning stale entries on abrupt closes). While active, `ReaderView:paintTo` temporarily hides `footer_visible`, skips `paintTopBar` / `paintFooterAtTop`, and paints opaque `INK.white` clear strips over active top and bottom bar bands without altering `footer.height` or `ui.typeset` margins. `OrbitFooter.markBarsDirty(ui)` schedules top/bottom dirty rects on HUD open and close.
     - **EPUB top-margin floor (`ui.typeset.onSetPageMargins`):** instance-level shadow on `ReaderTypeset` (`readerui.lua:356`, `readertypeset.lua:541-552`) clamps the effective pixel `top` margin passed to `ui.document:setPageMargins` to at least `topBarHeight(footer, s) + px(3)` whenever `"top"` / `"both"` mode is active, visible, and `not reclaim_height`, preventing line 1 clipping behind the opaque top strip without mutating `unscaled_margins`, `configurable`, `doc_settings`, or `G_reader_settings`. Temporarily wraps `doc.setPageMargins` inside `orig_ts` to avoid double `crengine` re-layouts, re-syncs unconditionally on `enable()` (`onReaderReady`) and visibility/mode changes, and restores stock margins + `onSetPageMargins` on `disable()`.
     - **Off-screen thumbnail guard (`isOffscreenTarget`):** skips custom top-bar drawing when `bb` is smaller than `view.dimen` (e.g. `readerthumbnail.lua:512`), or when `bb ~= Screen.bb` and `view.dimen.w < Screen:getWidth()`. Intentionally does **not** check `view.render_mode`, because KOReader stores the DjVu/PDF color render mode there (`readerview.lua:51, 972-973`) and it is non-nil on normal screen renders.
     - **Partial E Ink refreshes (`markTopBarDirty`):** live footer updates (`updateFooterText` with `force_repaint = true`, covering `auto_refresh_time`, charging, frontlight, Wi-Fi, and tap-to-cycle), `view:onReaderFooterVisibilityChange()`, dynamic `footer_position` transitions, and `disable()` mark the exact top-strip `Geom` dirty so top/dual bars never go stale until the next page turn.
     - **No top tap zone** is registered, preserving KOReader's top menu / OrbitReader quick-settings gestures untouched.
  4. `footer.updateFooterContainer` & `footer.onTocReset`: re-apply shadows/row widget and invalidate the chapter-tick cache.
- **Height & Night Mode invariance:** `footer.height`, `footer.bottom_padding`, `footer.text_container.dimen.h`, `footer.settings`, and `G_reader_settings` are never mutated, preventing EPUB re-pagination. Monochrome ink tokens (`INK.black` / `INK.g3` / `INK.g4` / `INK.white`) rely on KOReader's single-pass Night Mode inversion without double-inverting.
- **Pairing with `crengine`'s internal `Alt status bar` (`creoptions.lua:670-681`):** `status_line` (`0` = enabled, `1` = disabled) renders `crengine`'s independent top status header above page text and is not part of `ReaderFooter`. Disable it via **`Bottom menu → Gear tab → Alt Status Bar → Off`** (`Top menu → Gear → Status bar → Alt status bar` only configures its displayed fields) for a clean single top bar, or pair it with `orbit_footer`.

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
| `orbit_footer.lua` | Instance-level `progress_bar.paintTo` shadow with chapter ticks and muted caption | `OrbitFooter.enable(ui)`, `.disable(ui)`, `.isEnabled(ui)` |
| `orbit_highlight.lua` | Instance-level `ui.highlight` shadow (`onShowHighlightMenu`, `showHighlightDialog`, `showHighlightNoteOrDialog`) for floating selection/highlight card | `OrbitHighlight.enable(ui, plugin)`, `.disable(ui)`, `.isEnabled(ui)`, `.close(ui)` |
| `orbit_dict.lua` | Dual instance-level `showDict` shadow on `ui.dictionary` + `ui.wikipedia` with adaptive card/sheet and in-place cascade breadcrumbs | `OrbitDict.enable(ui, plugin)`, `.disable(ui)`, `.isEnabled(ui)`, `.close(ui)` |
| `orbit_list_ui.lua` | Shared live-underlay paginated bottom-sheet shell (`packUniform` $O(1)$ and `packPages` greedy packer) | `OrbitList.Sheet`, `.packUniform`, `.packPages`, `.buildHeader`, `.buildPager`, `.buildEmpty` |
| `orbit_toc.lua` | Instance-level `ui.toc.onShowToc` shadow with collapsible branches, handmade ToC support, and `Stock…` re-entry bypass | `OrbitToc.enable(ui, plugin)`, `.disable(ui)`, `.isEnabled(ui)`, `.close(ui)` |
| `orbit_bookmarks.lua` | Instance-level `ui.bookmark.onShowBookmark` shadow with exact dogear classification, pointer-identity mutations, and BookOrbit sync safety | `OrbitBookmarks.enable(ui, plugin)`, `.disable(ui)`, `.isEnabled(ui)`, `.close(ui)`, `.classify(item)` |
| `orbit_search.lua` | Instance-level `ui.search` shadows (`onShowFindAllResults`, `gotoResultsItem`, `onShowSearchDialog`, `searchText`) with $O(1)$ PTF snippets and bottom match steppers | `OrbitSearch.enable(ui, plugin)`, `.disable(ui)`, `.isEnabled(ui)`, `.close(ui)` |
| `orbit_frontlight.lua` | Instance-level `ui.devicelistener.onShowFlDialog` shadow with proven `v1.3.6` scalar-only arm64-safe `Call*MethodA` / `jvalue` JNI bridge (zero array reflection, zero `GetIntArrayRegion`, `PushLocalFrame`/`PopLocalFrame` guarded, strict `Modifier.isStatic` dispatch, top-level `pcall` crash fences), upstream `OnyxSdkLightsController.kt` / `DeviceController` parity (`CTM_BR=7`, `TEMP=6`, `CTM_ALL=4`), pure-Lua discrete `0..32` `±1` stepping with exact `last_b_step`/`last_w_step` capture & sequence-guarded `80ms` post-wake restore across `Off → On` (no `UIManager:getTime()`), expanded `Pan`/`PanRelease`/`Swipe`/`HoldPan` sliders, **`Frontlight diagnostics…`**, and **`Full E Ink Refresh`** / **`Screen Rotation`** display pills | `OrbitFrontlight.enable`, `.disable`, `.open`, `.close`, `.buildInlineCard`, `.getState`, `.setBrightnessPct`, `.setBrightnessStep`, `.setWarmthPct`, `.setWarmthStep`, `.showDiagnostics` |
| `orbit_sysmenu.lua` | System-only top-hung BookOrbit menu preserving the `v1.3.2` `System` view (book/status header, full-width `← BookOrbit` pill, bordered expandable `tab_item_table` categories with guaranteed `OrbitReader` reachability, and bottom `KOReader File Browser` / `Exit KOReader` pills; no tab bar or `Device` tab) | `OrbitSysMenu.open(ui, plugin, tab_or_state)`, `.close(ui)`, `.current(ui)` |
| `orbit_updater.lua` | Native GitHub Release OTA updater (`SHA256SUMS.txt` via `ffi/sha2`, pure-FFI `Archiver.Reader`, atomic swap + rollback, `UIManager:askForRestart`) | `OrbitUpdater.compareVersions`, `.httpsGet`, `.checkForUpdates`, `.installRelease`, `.extractAndSwap`, `.maybeAutoCheck` |
| `icons/` | Stroke SVGs (`stroke="#000000"`, `fill="none"`) referenced as `orbit.<name>`. Config tabs keep KOReader's `appbar.*` icons. | — |

### Settings (own file `settings/orbitreader.lua` via LuaSettings; never in G_reader_settings)

| Key | Default | Meaning |
|---|---|---|
| `overlay_enabled` | true | Tap opens orbit cards |
| `tap_zone` | `"center"` | `"center"` {1/4,1/5,1/2,3/5}, `"wide"` {1/8,1/8,3/4,3/4}, or `"top"` (MENU + MENU_EXT taps only; swipe-down untouched). Old `medium` / `narrow` values map to `center`. |
| `card_style` | `"outline"` | `"outline"` or `"soft"` (`"ink"` reserved) |
| `config_sheet` | true | Replace the stock bottom ConfigDialog |
| `custom_footer` | true | Restyle the persistent reader status bar (`orbit_footer`, submenu: `Reader status bar`) |
| `footer_item_icons` | true | Show pure-`Blitbuffer` `Theme.StatusIcon` mini-icons beside footer items |
| `footer_position` | `"bottom"` | Status bar placement (`bottom` \| `top` \| `both`) |
| `top_bar_left` | `"author_title"` | Dual top bar left preset (`author_title` \| `book_title` \| `chapter_title` \| `title_chapter` \| `none`) |
| `top_bar_right_status` | true | Show `[BatteryBar] [pct%]  [bold HH:MM]` on the dual top bar |
| `top_bar_divider` | false | Optional `1 px` `INK.g2` hairline divider under the top status bar |
| `top_progress_bar` | `"book"` | X4 Pro top progress bar in `"both"` mode (`book` \| `chapter` \| `off`) |
| `top_progress_style` | `"pill"` | Top progress bar style (`pill` \| `thick` \| `thin`) |
| `top_progress_ticks` | false | Show inverted chapter ticks on top progress bar (`book` mode) |
| `dedup_bottom_status` | true | Hide duplicate `battery` & `time` on the bottom bar in `"both"` mode |
| `dedup_bottom_progress` | true | Suppress duplicate bottom progress bar in `"both"` mode (height invariant) |
| `hide_bars_on_hud` | true | Suppress passive top & bottom status bars while the center-tap reader HUD is open |
| `highlight_menu` | true | Replace text-selection & highlight popups (`orbit_highlight`) |
| `dict_sheet` | true | Replace dictionary & Wikipedia popups (`orbit_dict`) |
| `toc_sheet` | true | Replace Table of Contents (`orbit_toc`) |
| `bookmarks_sheet` | true | Replace Bookmarks & annotations browser (`orbit_bookmarks`) |
| `search_sheet` | true | Replace full-text search results & match steppers (`orbit_search`) |
| `bookmarks_filter` | `"all"` | Persisted browser filter (`all` \| `highlight` \| `note` \| `bookmark`) |
| `bookmarks_sort` | `"book"` | Persisted browser sort (`book` \| `recent`) |
| `frontlight_card` | true | Replace frontlight dialog via `ui.devicelistener` (`orbit_frontlight`) |
| `frontlight_driver` | `"auto"` | Light backend (`auto` \| `powerd` \| `onyx_direct` \| `onyx_sdk` \| `onyx_warmth` \| `onyx_adb` \| `onyx_color` \| `off`) |
| `sys_menu` | true | Replace `ReaderMenu` / `TouchMenu` (`orbit_sysmenu`) |
| `client_mode` | true | Route `Home` and end-of-book `File browser` to BookOrbit when available |
| `auto_check_updates` | false | Passive 24h GitHub Release check when already online (no Wi-Fi prompt) |
| `last_update_check_ts` | 0 | Epoch timestamp of last completed update check |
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

---

## 8. Dictionary & Highlight Subsystems

Phase 3 turns KOReader's text-selection, existing-highlight, dictionary, and Wikipedia popups into cohesive BookOrbit-styled surfaces (`orbit_highlight.lua` and `orbit_dict.lua`) while preserving BookOrbit's two-way highlight/note sync and instance-level reversibility.

### 8.1 BookOrbit Two-Way Annotation Sync Contract (`BO/`)

#### Sync cadence (no live `AnnotationsModified` listener)
- BookOrbit does **not** listen for `AnnotationsModified` or `AnnotationModified` while reading. It only *emits* `Event:new("AnnotationsModified", ...)` when applying remote server changes to an open book (`BO/bookorbit_annotations.lua:491, 537, 567, 581`; `BO/bookorbit_bookmarks.lua:187, 200`).
- Two-way exchange runs on book open via `onReaderReady()` (`BO/main.lua:981-1010`), which schedules `getOpenAnnotationScheduler()` (`OPEN_ANNOTATION_SYNC_DELAY = 2`, `BO/main.lua:65, 560-592`; `BO/bookorbit_open_annotation_scheduler.lua:21-89`) → `requestAnnotationExchange` → `exchangeAnnotationsForOpenBook` (`BO/main.lua:732-751, 1096-1193`).
- Local edits during a reading session are captured synchronously from `ui.annotation.annotations` by `BookOrbitBookSync.capture(self)` (`BO/bookorbit_book_sync.lua`) on:
  - `_onCloseDocument` (`BO/main.lua:1285-1305`)
  - `_onSuspend` (`BO/main.lua:1333-1344`)
  - manual `onBookOrbitSyncBook` (`BO/main.lua:1262-1281` / `BookSheet` `"Sync now"` at `BO/bookorbit_book_sheet.lua:318-342`)
  - full-library sweeps (`BO/bookorbit_sweep.lua`).
- **Implication:** `orbit_highlight.lua` does not call any BookOrbit sync API; it only needs to mutate KOReader's annotation table through stock methods and events so BookOrbit sees every edit identically to stock KOReader.

#### Single live `ReaderHighlight` hook — `BookOrbitNoteStamp.install(self.ui)`
- Installed unconditionally in `BookOrbit:onReaderReady()` (`BO/main.lua:1009`; `BO/bookorbit_note_stamp.lua:17-30`).
- Guards with `_bookorbit_note_stamp` and wraps `ui.highlight.writePdfAnnotation(self, action, item, content)` on the instance: when `action == "content" and type(item) == "table" and item.drawer`, it stamps `item.datetime_updated = os.date("%Y-%m-%d %H:%M:%S")` before delegating to the original (even on EPUBs, where stock `writePdfAnnotation` returns early).
- **Why:** KOReader natively stamps `datetime_updated` only when a save flips an item between highlight (`note == nil`) and note (`note ~= nil`), not when rewriting an existing note's text (`BO/bookorbit_note_stamp.lua:4-10`; `KO/ui/widget/bookmarkbrowser.lua:2118-2138`). BookOrbit backs this up with DJB2 `annNoteHashes` (`BO/bookorbit_annotations.lua:90-128, 770-776`).

#### Normalization, identity, `entryHash`, and sidecar marker
- **Identity key:** `md5(datetime .. "|" .. pos0)` (`BO/bookorbit_annotations.lua:61-63`), where `datetime` matches `^%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d$` (`BO/bookorbit_sidecar.lua:93-95`) and `pos0` is serialized via `BookOrbitSidecar.serializePos` (string XPointer or PDF `{"page":%d,"x":%.2f,"y":%.2f}` JSON, `BO/bookorbit_sidecar.lua:110-118`).
- **Highlight vs bookmark vs note** (all stored in `ui.annotation.annotations`):
  - Highlight (`normalizeAnnotations`, `BO/bookorbit_sidecar.lua:15-20, 145-173`): `ALLOWED_DRAWERS[a.drawer]` (`"lighten"`, `"underscore"`, `"strikeout"`, `"invert"`), `not a.bookorbit_pending_verification`, valid `datetime`, and serializable `pos0`.
  - Dogear bookmark (`normalizeBookmarks`, `BO/bookorbit_sidecar.lua:188-218`; `BO/bookorbit_bookmarks.lua:90-92`): `a.drawer == nil` and string `a.page` (numeric PDF bookmarks are dropped).
  - Note: **not** a separate entity — simply `a.note` (`<= 5000` bytes, `BO/bookorbit_sidecar.lua:158`) on a highlight item.
- **Watermark & `entryHash` rule (critical):** `entryHash` (`BO/bookorbit_sidecar.lua:127-128`) hashes `datetime`, `datetimeUpdated`, `pos0`, `pos1`, and `note` — **not `color` or `drawer` directly**. Recoloring and drawer-style changes upload only because `ReaderAnnotation:onAnnotationsModified` (`KM/readerannotation.lua:529-533`) stamps `item.datetime_updated`, advancing `effective > annWatermark` (`BO/bookorbit_annotations.lua:772-778`) and invalidating `annSignature` (`BO/bookorbit_sidecar.lua:172`). Mutating `item.color` or `item.drawer` *without* firing `AnnotationsModified` silently breaks sync.
- **Sidecar marker:** `BookOrbitSidecar.EXCHANGE_MARKER = "bookorbit_exchanged_at"` (`BO/bookorbit_sidecar.lua:33, 46-84`) marks `"known"` sidecars so empty `keys` with `keysComplete = true` authoritatively propagates deletions without wiping server highlights on a freshly downloaded book (`"new"`). `orbitreader` never writes or clears this key.

#### Mandatory mutation contract for `orbit_highlight.lua`
| Operation | Required stock call / event | Why it matters |
|---|---|---|
| Create highlight | Set `hl.selected_text.drawer` & `.color` (preserving them if extending to sentence), update `view.highlight.saved_drawer` / `saved_color`, call `hl:saveHighlight(true)` (`KM/readerhighlight.lua:2321-2364`), then `hl:clear()` + `Theme.dirtyUnder(ui)` | Appends sorted item, writes PDF annotation on `ui.paging`, updates footer, fires `AnnotationsModified` with `nb_highlights_added = 1, index_modified = index`. |
| Recolor / change style | Mutate `item.color` or `item.drawer` (`lighten` / `underscore` / `strikeout` / `invert`), then call `hl:applyHighlightChanges(item)` (`KM/readerhighlight.lua:2456-2466`) | Rewrites PDF annotation on `ui.paging`, dirties screen, and fires `Event:new("AnnotationsModified", { item })` so `datetime_updated` is stamped and `view.highlight.page_boxes` invalidates. |
| Add / edit / delete note | Call `hl:addNote()` (`KM/readerhighlight.lua:2438-2445`) or `hl:editNote(index)` (`L2447-2454` → `KO/ui/widget/bookmarkbrowser.lua:2061-2138`) | Calls `hl:writePdfAnnotation("content", anno, ...)` (triggers `BookOrbitNoteStamp`!) and fires `AnnotationsModified` / `onAnnotationsModified`. |
| Delete highlight | Call `hl:deleteHighlight(index)` (`KM/readerhighlight.lua:2430-2436`) | Calls `writePdfAnnotation("delete", item)` + `ui.bookmark:removeItemByIndex(index)` (`KM/readerbookmark.lua:446-454`), emitting `AnnotationsModified` with `index_modified = -index`. |

*(Note: `saveHighlightFormatted`, `editHighlight`, and `writeToCacheFile` do not exist in KOReader.)*

#### Highlight color swatches (Color E Ink vs Grayscale)
- BookOrbit annotation sync passes `a.color` through verbatim (`truncate(a.color, 30)`, `BO/bookorbit_sidecar.lua:156`) with no hardcoded color whitelist.
- BookOrbit's own quote views drop `entry.color` and `entry.drawer`, rendering a solid `INK.black` vertical rule and `INK.ge` note box on both color and grayscale panels (`BO/bookorbit_detail_data.lua:576-580`; `BO/bookorbit_detail_view.lua:1028`; `BO/bookorbit_text_pages.lua:209-214`; `BO/bookorbit_highlight_sheet.lua:89-93`).
- On the dashboard, the `"highlight"` tile uses `FAM.yellow` (`wash = "#fcefae"`, ×1.4 chroma boost on E Ink, HLS `+0.5` night rotation, `BO/bookorbit_board_colour.lua:41, 51, 122-134, 246-254, 394-415`) vs `INK.ge` / `INK.gd` on monochrome (`BO/bookorbit_board_widgets.lua:1886`).
- KOReader's 9 highlight colors (`red`, `orange`, `yellow`, `green`, `olive`, `cyan`, `blue`, `purple`, `gray`) are defined in `KM/readerhighlight.lua:29-39` and `KB/blitbuffer.lua:2999-3008` and resolved via `hl:getHighlightColorCode(color, true)` (`KM/readerhighlight.lua:43-65`), honoring `highlight_custom_colors` and night-mode RGB inversion.

---

### 8.2 Selection & Existing-Highlight Lifecycle (`KM/`, `TP/`, `RM/`, `AL/`)

#### Call chains & state fields
- **New selection:** `onHoldRelease(_, ges)` (`KM/readerhighlight.lua:2129-2204`) handles single-word gating (`is_word_selection` → `lookupDictWord()` unless `long_final_hold` or `highlight_action_on_single_word`), `select_mode` continuation, and `default_highlight_action` (`"ask"` calls **`self:onShowHighlightMenu()`** with `index == nil` at `L2161, 2180`).
- **Existing highlight tap:** `onTap(_, ges)` (`KM/readerhighlight.lua:1007-1039`) → `showChooseHighlightDialog(highlights_tapped)` (`L1285-1317`) → **`showHighlightNoteOrDialog(index)`** (`L1319-1395`):
  - If `anno.note ~= nil`: stock opens a `TextViewer` whose `"Highlight menu"` button calls `showHighlightDialog(index)` (`L1385`).
  - If `anno.note == nil`: calls **`showHighlightDialog(index)`** (`L1397-1521`).
  - Inside `showHighlightDialog(index)`, tapping `"…"` deep-copies `item` into `self.selected_text` (`self.hold_pos` stays `nil`) and calls `self:onShowHighlightMenu(index)` (`L1452-1453`).
- **`highlight_prompt`:** `showHighlightPrompt(caller_callback, prompt)` (`KM/readerhighlight.lua:2599-2663`) opens stock `ButtonSelector` when `default_highlight_action == "highlight"` or `G_reader_settings` `"highlight_prompt"` is set.
- **`selected_text` fields:** `text`, `pos0`, `pos1`, `sboxes` (screen rects on CRE, page rects on PDF), `pboxes` (native PDF page rects; set on CRE only by `extendSelection`), plus optional `color`, `drawer`, `datetime`, `note`, `is_extended`, `ext` (`KM/readerhighlight.lua:1765-1783, 1966, 2283-2298, 2706-2739`).
- **Screen-coordinate anchor conversion (`KM/readerhighlight.lua:1579-1590`; `KM/readerview.lua:317-326`; `TP/textpopup.koplugin/main.lua:567-608`):**
  - `boxes = index and hl:getHighlightVisibleBoxes(index) or (selected and (selected.sboxes or selected.pboxes))`.
  - **Rolling / CRE (`ui.rolling`):** `boxes` are already in screen coordinates. If `nil` for a saved highlight, query `ui.document:getScreenBoxesFromPositions(item.pos0, item.pos1, true)` (`AL/aleph_highlight.lua:1230-1233`).
  - **Paging / PDF (`ui.paging`):** transform **every** box via `ui.view:pageToScreenTransform(page, box)` (returns `nil` if off-screen). For multi-page `item.ext`, transform per visible page in `view:getCurrentPageList()` (`AL/aleph_handles.lua:51-60`).
  - Anchor placement (`TP/textpopup.koplugin/main.lua:599-607`; `FD/main.lua:1520-1544`): if `selection_bottom > sh / 2` (or card fits cleanly above `selection_top`), place card above; otherwise place below `selection_bottom`.

#### Button registry (`_highlight_buttons`)
- `ReaderHighlight:addToHighlightDialog(idx, fn_button)` (`KM/readerhighlight.lua:1523-1527`) stores factories iterated via `ffiUtil.orderedPairs(self._highlight_buttons)` (`L1535-1567`).
- Each factory `fn_button(hl, index)` returns `{ text / text_func, callback, hold_callback, enabled / enabled_func, show_in_highlight_dialog_func, ... }` (`KM/readerhighlight.lua:108-274`; `KO/ui/widget/buttontable.lua:65-103`).
- Stock keys: `"01_select"` (`Select`/`Extend`), `"02_highlight"`, `"03_copy"`, `"04_add_note"`, `"05_wikipedia"`, `"06_dictionary"`, `"07_translate"`, `"08_share_text"`, `"09_view_html"`, `"10_user_dict"`, `"11_follow_link"`, `"12_0_make_handmade_toc_item"` (`KM/readerhandmade.lua:382-415`), `"12_search"`.

#### Translator handoff (`KO/ui/translator.lua`, `KM/readerhighlight.lua:2062-2127`)
- `ReaderHighlight:translate(index)` extends to sentence segment on CRE (note: `extendXPointersToSentenceSegment` returns a fresh table without `.color`/`.drawer`, `KM/readerhighlight.lua:2066-2069`) and calls `onTranslateText(text, index)` (`L2091-2098`).
- `Translator:showTranslation(text, detailed_view, source_lang, target_lang, ui_highlight, index)` (`KO/ui/translator.lua:637-657`) preserves `ui_highlight` and `index`. If the user taps "Add to note" in the translation viewer (`KO/ui/translator.lua:763-776`), it closes `ui_highlight.highlight_dialog`, nils it, and calls `ui_highlight:editNote(index, false, note_text)` (existing) or restores `selected_text = selected_text or selected_text_backup` and calls `ui_highlight:addNote(note_text)` (new).

#### Selection cleanup & `selected_text` invariants
- There is **no** `onCloseHighlightDialog`: stock uses `ReaderHighlight:onClose(keep_highlight)` (`KM/readerhighlight.lua:3088-3097`), which closes `self.highlight_dialog` and calls `self:clear()` only when `not keep_highlight`.
- Assign **`hl.highlight_dialog = popup`** whenever showing our popup so `onClose`, `onHighlightSearch`, `Translator`, `DictQuickLookup`, `reloadDocument`, and `switchDocument` close it cleanly.
- **Never call `hl:clear()` inside `onCloseWidget()`**: Dictionary (`"06_dictionary"` calls `this:onClose(true)`), Copy (`"03_copy"`), Translate (`"07_translate"`), Wikipedia (`"05_wikipedia"`), and Search (`"12_search"`) all expect `selected_text` (and `hold_pos` for Dictionary's Highlight button and delayed clear) to survive closing the popup. Call `if hl.hold_pos then hl:clear() end` only on outside-tap / `Back` cancel.
- **`hl:clear()` guard (`KM/readerhighlight.lua:976-981`):** does nothing when `hl.hold_pos == nil`. For existing highlights (`index ~= nil`), deep-copy `item` into `hl.selected_text` while evaluating/running `_highlight_buttons`, and explicitly nil `hl.selected_text = nil` when backing out if `hl.hold_pos == nil` (lesson from `AL/aleph_highlight.lua:654-672, 1205`).
- **`extendXPointersToSentenceSegment` pitfall (`AL/aleph_highlight.lua:404-437`):** always save/restore `{ color, drawer, note, datetime, is_extended }` across sentence extension before calling `saveHighlight(false)` (or verify `item.color` / `item.drawer` after `saveHighlight(true)`).
- **CRe rerender race (`AL/aleph_highlight.lua:1089-1096`):** avoid holding open selections while `ui.rolling and ui.rolling.rendering_state ~= nil`.

#### Instance-level hook choice vs donor repos
- **Donor comparison:**
  - `TP/textpopup.koplugin/main.lua:253-293` uses clean **instance-level** shadowing of `ui.highlight.onShowHighlightMenu` with an owner guard (`_textpopup_owner`), `pcall` fallback to stock, and restore on `onCloseDocument`/`onCloseWidget`. It does *not* intercept `showHighlightDialog` or `showHighlightNoteOrDialog`.
  - `RM/readermenuredesign.koplugin/main.lua:15, 206-227` monkeypatches `ReaderHighlight.onShowHighlightMenu` and `DictQuickLookup.buildButtonLayout` **globally at class level** (irreversible, hard-coded icon names). We do **not** follow this pattern.
  - `AL/aleph_highlight.lua:1285-1434` patches `ReaderHighlight` globally and missed `showHighlightNoteOrDialog`, forcing it to sniff `TextViewer:init` button labels (`AL/aleph_bookmark.lua:113-132`).
- **`orbit_highlight.lua` decision:** shadow **three** methods purely on the **`ui.highlight` instance** (preserving `rawget` originals; setting back to `nil` restores stock completely):
  1. `ui.highlight.onShowHighlightMenu` (all 3 call sites in `KM/readerhighlight.lua:1453, 2161, 2180`)
  2. `ui.highlight.showHighlightDialog` (both call sites at `KM/readerhighlight.lua:1385, 1393`)
  3. `ui.highlight.showHighlightNoteOrDialog` (`KM/readerhighlight.lua:1287, 1319` — so tapping a highlight that already has a note opens our card directly with the note preview inline instead of a stock `TextViewer`).

---

### 8.3 Dictionary & Wikipedia Lookup Lifecycle (`KM/`, `KO/`, `FD/`, `RM/`, `AL/`)

#### Full lookup chain
- **Dictionary:** `ReaderHighlight:lookupDictWord()` (`KM/readerhighlight.lua:2016`), highlight `"Dictionary"` (`L2426`), or `Event:new("LookupWord", word, is_sane, boxes, highlight, link, dict_close_callback)` → `ReaderDictionary:onLookupWord(...)` (`KM/readerdictionary.lua:842-864`, saving `self.highlight = highlight` at `L852`) → `cleanSelection` (`L1090-1138`) → `stardictLookup` (`L1431-1512`) → `startSdcv` + `languagesupport:extraDictionaryFormCandidates` (`L1349-1429`) → `rawSdcv` (`L1237-1347`) → `tidyMarkup` (`L1039-1088`) → **`self:showDict(word, results, boxes, link, dict_close_callback)`** (`L1511, 1514-1565`).
  - Note: HTML internal links (`bword://word` or bare word) go through `onHtmlDictionaryLinkTapped(dictionary, link)` (`KM/readerdictionary.lua:866-905`), which sets `self.highlight = nil` and calls `stardictLookup` directly (bypassing `onLookupWord`).
  - Note: When `results[1].no_result` and (`not fuzzy_search` or presets exist), `showNoResultsDialog` (`KM/readerdictionary.lua:1505-1508, 1567-1645`) opens an `InputDialog` and skips `showDict`.
- **Wikipedia:** `ReaderWikipedia` extends `ReaderDictionary` with `is_wiki = true` (`KM/readerwikipedia.lua:25-29`). `ReaderUI` creates **two separate module instances**, `ui.dictionary` and `ui.wikipedia` (`KO/apps/reader/readerui.lua:219-231`). `ReaderWikipedia:onLookupWikipedia` → `lookupWikipedia` (`KM/readerwikipedia.lua:395-536`) calls **`self:showDict(...)`** (`L535`) on `ui.wikipedia`.
- **Single construction site:** **`ReaderDictionary:showDict` at `KM/readerdictionary.lua:1517`** is the **only** `DictQuickLookup:new` call in all of KOReader.

#### Dual-instance hook choice (`ui.dictionary.showDict` + `ui.wikipedia.showDict`)
- Compare donors: `FD/main.lua:7252-7358` shadows only `ui.dictionary.showDict` (misses `ui.wikipedia`) and intercepts `addToDictButtons` globally. `RM/main.lua:206-227` patches `DictQuickLookup.buildButtonLayout` globally. `AL/aleph_dictionary.lua:349-363` patches `DictQuickLookup.init` globally.
- **`orbit_dict.lua` decision:** shadow `showDict` at the **instance level on both `ui.dictionary` AND `ui.wikipedia`** (restorable to `rawget` original / `nil`). Inside the wrapper, reuse KOReader's entire `sdcv` / fuzzy / deinflection / Wikipedia network engine and satisfy `showDict`'s housekeeping contract (`KM/readerdictionary.lua:1514-1565`):
  1. Distinguish mode via `mod_self.is_wiki` (`true` on `ui.wikipedia`).
  2. Set `mod_self.dict_window = popup` before `UIManager:show(popup)`.
  3. If `mod_self.lookup_progress_msg` is visible and covered by `popup_dimen`, set `no_refresh_on_close = true` (`L1540-1551`), and **always** call `mod_self:dismissLookupInfo()` (`KM/readerdictionary.lua:1150-1155, 1554`; also done in `FD/main.lua:7353-7355`), even on empty/error results.
  4. Inhibit stray post-lookup input when `not results.lookup_cancelled` and elapsed time exceeds `mod_self.quick_dismiss_before_delay` (`L1557-1563`).
  5. Track cascade popups (and optionally mirror `DictQuickLookup.window_list` at `KO/ui/widget/dictquicklookup.lua:176, 688, 1437-1443` with `:onClose(no_clear)`, `.is_wiki`, `.lang` for wiki language inheritance and FILO close-all via `onHoldClose`, `L1698-1705`).

#### `results[i]` schema & 0-result tables
- `results` is **never** `{}` when passed to `showDict`; 0-result, no-dict, disabled-dict, and Wikipedia error cases all pass a **1-entry synthetic table** (`KM/readerdictionary.lua:1386-1394, 1414-1424, 1471-1482`; `KM/readerwikipedia.lua:513-534`).
- Outer property: `results.lookup_cancelled` (`KM/readerdictionary.lua:1425-1428`).
- Per-entry fields: `dict`, `word` (matched headword; original query is `showDict`'s `word` arg — there is no `ifl_word`), `definition`, `is_html` (`sametypesequence=h`, always `nil` for Wikipedia), `css`, `dictionary_resource_directory`, `ifo_lang = { lang_in, lang_out }` (nested table, `KM/readerdictionary.lua:157, 165, 1043-1044`), `no_result`, `lookup_cancelled`, `is_wiki_fullpage`, `lang`, `rtl_lang`, `images`, `lang_links`.

#### Extensibility (`_dict_buttons`) & cleanup
- `DictQuickLookup.tweak_buttons_func` does **not** exist in current KOReader. Modern plugins register via `ReaderDictionary:addToDictButtons(spec)` (`KM/readerdictionary.lua:194-200`), stored on **`ui.dictionary._dict_buttons`** (`KO/ui/widget/dictquicklookup.lua:979-1050`).
- `spec` fields: `id`, `menu_text`, `text`, `text_func` (note `Button` calls 0-arg `text_func()` at `KO/ui/widget/button.lua:91`; support calling `spec.text_func(popup)`), `show_func(popup)`, `enabled`, `enable_func(popup)`, `callback(popup)`, `hold_callback(popup)`, `conditional`, `row_group`.
- **VocabBuilder compatibility shim (`AL/aleph_dictionary.lua:125-143`; `KO/ui/widget/dictquicklookup.lua:840-842`):** `vocabbuilder` (`id = "vocabulary"`) mutates its button via `popup.button_table:getButtonById(id)` (`:setText`, `:disable`, `:enableDisable`, `:refresh`). Provide a lightweight `button_table:getButtonById(id)` shim on `orbit_dict` (or re-query `text_func` / `enable_func` and repaint after `spec.callback(popup)`).
- **Popup close & highlight cleanup (`KO/ui/widget/dictquicklookup.lua:1651-1682`):**
  - If `save_highlight`: call `self.highlight:saveHighlight()` then `self.highlight:clear()`.
  - Else if `self.highlight and not no_clear`: grab `clear_id = self.highlight:getClearId()` synchronously (`KM/readerhighlight.lua:946-949`, prevents trailing `hold_release` glitches) and schedule `self.highlight:clear(clear_id)` after `DELAY_CLEAR_HIGHLIGHT_S`.
  - Always invoke `self.dict_close_callback()` (clears parent definition selection or restores temporary dict presets).
- **Cascade lookups inside definitions:**
  - Single taps on `<a href>` fire `html_link_tapped_callback(link)` (`KO/ui/widget/htmlboxwidget.lua:487-512`) → `mod_self:onHtmlDictionaryLinkTapped(dict, link)`.
  - Selecting a word inside a definition relies on the **outer `InputContainer`** declaring `HoldStartText` (`ges = "hold"`), `HoldPanText` (`ges = "hold_pan"`), and `HoldReleaseText` (`ges = "hold_release"`, `args = function(text, hold_duration, ...)`) — neither `HtmlBoxWidget` nor `TextBoxWidget` registers hold gestures itself (`KO/ui/widget/textboxwidget.lua:2319-2457`; `KO/ui/widget/htmlboxwidget.lua:433-503`; `FD/main.lua:2261, 3205`).
  - Pass `new_dict_close_callback = function() self:clearDictionaryHighlight() end` on child `LookupWord` events (`KO/ui/widget/dictquicklookup.lua:2532-2538`).

#### HTML & Text Widget Layout/Lifecycle Gotchas (enforce in `tests/smoke.lua` before Phase 3B!)
1. **Mandatory non-nil `dialog`:** `ScrollHtmlWidget:scrollToRatio` / `scrollText` (`KO/ui/widget/scrollhtmlwidget.lua:149, 190`) and `ScrollTextWidget:updateScrollBar` (`KO/ui/widget/scrolltextwidget.lua:177`) access **`self.dialog.movable.alpha` with no nil guard**. Passing `dialog = nil` crashes on the very first page flip.
2. **Mandatory content & sizing parameters:** `ScrollTextWidget` requires non-nil `text`, `face` (`KO/ui/widget/textboxwidget.lua:151` crashes on `self.face.size`), `width`, `height`, and `dialog`. `ScrollHtmlWidget` requires non-nil `html_body` (`KO/ui/widget/htmlboxwidget.lua:233`), `width`, `height`, `dialog`, and pixel-scaled `default_font_size = Screen:scaleBySize(pt)`.
3. **`ScrollTextWidget` drops `bgcolor`:** `ScrollTextWidget:init` (`KO/ui/widget/scrolltextwidget.lua:52-75`) forwards `fgcolor` to `TextBoxWidget`, **not** `bgcolor` (defaults to white). On `Soft` (`INK.ge`) cards, set `text_widget.bgcolor = p.card_bg` (and HTML `body { background-color: ... }`).
4. **Explicit `free()` & image cleanup (no MuPDF leaks):**
   - `HtmlBoxWidget:setContent(...)` does **not** close the prior MuPDF `self.document` or free `self.bb` (`KO/ui/widget/htmlboxwidget.lua:247, 340-346`). Always call `scroll_widget:free()` before replacing it on dictionary switch (`KO/ui/widget/dictquicklookup.lua:1302-1304`) — while *never* freeing the outer popup container if reusable buttons hold multiline `TextBoxWidget`s (`L1299-1301`).
   - Call `unscheduleClearHighlightAndRedraw()` before/on close (`KO/ui/widget/htmlboxwidget.lua:588-593`; `free()` does not cancel it).
   - Free Wikipedia `im.bb` and `im.hi_bb` across `self.results` in `onCloseWidget()` (`KO/ui/widget/dictquicklookup.lua:1423-1434`); `TextBoxWidget:free()` does not free them.
5. **Pagination asymmetry & tap-scroll hijack:** `HtmlBoxWidget` exposes 1-indexed `page_number` and `page_count` (not `page_num`), while `TextBoxWidget` exposes `virtual_line_num`, `getAllLineCount()`, and `getVisLineCount()` (`scroll_by_pan = false` by default). Call `scroll_widget:setTapScrollEnabled(false)` if managing tap regions directly, since `onTapScrollText` splits on `Screen:getWidth() / 2` (`KO/ui/widget/scrollhtmlwidget.lua:214-220`; `KO/ui/widget/scrolltextwidget.lua:310-318`).
6. **MuPDF CSS units & IPA font fallback:** Always include `@page { margin: 0; font-family: 'Noto Sans'; }` (default Nimbus lacks IPA glyphs), use `em` / `%` only (never `px` or `rem`, which MuPDF does not DPI-scale), and append `result.css` (`KO/ui/widget/dictquicklookup.lua:1175-1226`; cf. `FD/main.lua:1860-1923`).
7. **Group caching (`VerticalGroup` / `HorizontalGroup`):** Never mutate children after `:getSize()`; rebuild immutable trees on dict switch, expand/collapse, or page flip, and dirty `Theme.rootWindow(ui)` when card geometry changes.

---

### 8.4 Proposed Phase 3B Module Design

| Module | Interface | Hooked Instance Methods |
|---|---|---|
| `orbit_highlight.lua` | `OrbitHighlight.enable(ui, plugin)`, `.disable(ui)`, `.isEnabled(ui)` | `ui.highlight.{ onShowHighlightMenu, showHighlightDialog, showHighlightNoteOrDialog }` |
| `orbit_dict.lua` | `OrbitDict.enable(ui, plugin)`, `.disable(ui)`, `.isEnabled(ui)` | `ui.dictionary.showDict`, `ui.wikipedia.showDict` |

- **`orbit_highlight.lua` (floating card anchored clear of selection bounding box):**
  - Above selection when `selection_bottom > sh / 2` (or fits cleanly above `selection_top`), else below.
  - **Row 1:** 1-tap circular color swatches (KOReader colors resolved via `getHighlightColorCode(name, true)` on color E Ink; monochrome style/shade pills on B&W) + drawer style chip (`Fill` / `Underline` / `Strike` → `lighten` / `underscore` / `strikeout`). New selection: 1-tap creates highlight in that color; existing highlight: 1-tap calls `applyHighlightChanges(item)`.
  - **Row 2:** Primary pills (`Define`, `Note`, `Copy`, `Search`, conditional `Delete` on existing highlights, and `⋯` overflow sheet for `Wikipedia`, `Translate`, `Share`, `Extend`/boundary nudge, and any third-party `_highlight_buttons` entries).
  - Existing highlight with `anno.note ~= nil`: shows compact note preview line above Row 1 (tapping opens `editNote(index)`).
- **`orbit_dict.lua` (adaptive card / `16 dp` bottom sheet):**
  - Compact floating card anchored clear of `word_boxes` for short plain-text/single-page definitions (with `Expand` pill); automatically opens as (or expands into) a `16 dp` rounded bottom sheet (or centered `max 540 dp` card on `LW >= 700`) for multi-paragraph, HTML, or Wikipedia entries.
  - **Header:** bold headword (`results[i].word`), muted IPA/phonetics (parsed when present), dictionary switcher pill chips with result counts (rebuilding the body after `scroll_widget:free()`), cascade breadcrumb trail (`word 1 › word 2` — cf. `FD/main.lua:2533-2610`), and `✕` close (hold closes whole cascade via `onHoldClose`).
  - **Body:** `ScrollHtmlWidget` (`is_html`) or `ScrollTextWidget` styled with BookOrbit typography/margins and `bg` matching card style, plus discrete `‹ 1/N ›` page-flip buttons (no kinetic scroll).
  - **Footer pills:** `Highlight`, `Note` (delegating to `ui.highlight:addNote()` when root `highlight` is present), `Vocab` (when `ui.dictionary._dict_buttons.vocabulary` exists), `Wikipedia`, and `⋯` overflow (remaining `_dict_buttons` entries + `Stock…` escape hatch calling the saved original `showDict`).
- **`main.lua` Gear menu settings (independent, reversible, stored in `orbitreader.lua`):**
  - `highlight_menu = true` (`BookOrbit-style selection & highlight menu`)
  - `dict_sheet = true` (`BookOrbit-style dictionary & Wikipedia popup`)
  - Both enabled in `onReaderReady` and cleanly unwound in `onCloseWidget` or when toggled off.

#### Phase 3B implementation notes
- **Icons:** added 6 stroke SVGs (`note`, `copy`, `trash`, `globe`, `expand`, `vocab`) in `orbitreader.koplugin/icons/` using explicit `stroke="#000000"` and `fill="none"`.
- **Sentence extension preservation (`orbit_highlight.lua`):** `saveNewHighlight` runs `extendXPointersToSentenceSegment` on `ui.rolling` before setting `sel.color` / `sel.drawer`, calls `hl:saveHighlight(false)`, and re-asserts `ann[idx].color` / `.drawer` so older KOReader builds cannot snap chosen colors back to yellow.
- **In-place scroll reuse (`orbit_dict.lua`):** page flips call `scroll_widget:scrollText(d)` and `build(true)` (detaching `self.card` without freeing `scroll_widget`), avoiding MuPDF document churn. Only dict switches, breadcrumb pushes/pops, expand, and close call `freeScrollWidget()` (`unscheduleClearHighlightAndRedraw()` → `free()`).
- **CSS safety:** `OrbitDict.baseCss` uses `@page { margin: 0; font-family: 'Noto Sans'; }` and strictly `em` / `%` units; per-dictionary `entry.css` is appended after a `/* dict-css */` marker so tests validate our base CSS strictly while preserving dictionary styles verbatim.
- **Button shim:** `DictPopup.button_table:getButtonById(id)` returns handles backed by `_btn_overrides[id]`, so `vocabbuilder` updates (`setText`, `disable`, `enable`, `enableDisable`, `refresh`) persist on the rendered `Vocab` pill across page flips and refresh cleanly.

---

## 9. In-Book Navigation & List Sheets (ToC, Bookmarks, Search)

`_reference/koreader` already contained all required upstream modules and widgets (`frontend/apps/reader/modules/{readertoc,readerhandmade,readerbookmark,readersearch,readerlink,readerannotation,readerpagemap,readerdogear,readerrolling,readerpaging,readerview}.lua` and `frontend/ui/widget/{menu,bookmarkbrowser,inputdialog,inputtext,buttondialog,keyvaluepage,skimtowidget,eventlistener}.lua`). Upstream KOReader has **no** `frontend/ui/widget/bookmarkdetails.lua` (bookmark details live inside `bookmarkbrowser.lua` using `TextViewer`/`KeyValuePage`) and **no** `frontend/ui/widget/findbox.lua` (match steppers are `ButtonDialog`s inside `readersearch.lua`). Donor list views in `BO/` and `AL/` were already checked out and audited.

Additional prefix used below: `OR/` = `orbitreader.koplugin/`.

---

### 9.1 Shared Paginated List Container (`BO/`, `AL/`)

#### Full-screen `MenuPage` vs tall `16 dp` rounded bottom sheet
- **Full-screen / scrim `MenuPage`:** Both `BO/bookorbit_menu_page.lua:24-55, 99, 110-113, 162-164` and `AL/aleph_menu_page.lua:26-83, 135-175, 235-237` implement a single `InputContainer` subclass with `covers_fullscreen = true`, switching mode via `backdrop` / `dismiss_outside` (`SCRIM = 0.62`).
  - `BO/` copies the full `Screen.bb` (~8.5 MB on color E Ink); `AL/`'s `grayBackdrop` converts into `Blitbuffer.TYPE_BB8` (~2 MB). Both free `backdrop_bb` in `onCloseWidget()`.
  - `AL/`'s `fitScreen()` (`L135-154`) rebuilds full-screen pages on resize/rotation and schedules `close()` on `backdrop` sheets whose captured scrim is stale.
- **Live-underlay sheets (`covers_fullscreen = false` / `nil`):** `AL/aleph_panel.lua:28-38, 102-115` omits `backdrop_bb` so the live reader page remains visible underneath, repainting `before:combine(now)` via `Theme.dirtyUnder`-style root dirtying when geometry shrinks. Responsive breakpoints in donor sheets:
  - `BO/bookorbit_list_view.lua:1148-1273` (`LW >= 760` centered popover vs full-width `16 dp` top-rounded sheet).
  - `BO/bookorbit_book_sheet.lua:273-299` & `AL/aleph_reader_sheet.lua:470-496` (`LW >= 700` centered `520-540 dp` card vs full-width `16 dp` top-rounded sheet — already adopted by `OR/orbit_configsheet.lua:623-626` and `OR/orbit_dict.lua:669-680`).
  - `AL/aleph_toc.lua:158-200` (tall centered `16 dp` bordered modal panel, `min(sw - 2*mx, px(760))`).
- **Decision for `orbit_list_ui.lua`:** Tall `16 dp` rounded bottom sheet with **no `backdrop_bb` scrim** (`covers_fullscreen = false`, live reader text peeking above):
  - **Narrow (`LW < 700`):** full width `sw`, `Theme.RoundedBox` with `top_only = true`, `16 dp` top corner radius, capped at ~`85%` of `sh`, bottom-anchored.
  - **Wide (`LW >= 700`):** centered bordered `16 dp` floating card (`min(px(560), sw - 2*mx)`, bottom margin `px(24)`), matching `OR/orbit_configsheet.lua:623-626` and `OR/orbit_dict.lua:669-680`.
  - Avoids 2–8.5 MB scrim copies and stale-scrim rotation failures while staying visually consistent with BookOrbit and OrbitReader's in-book sheets.

#### Discrete variable-height pagination & active-item auto-positioning
- **Greedy bin-packer (`TextPages.pack`, `BO/bookorbit_text_pages.lua:45-59`; `AL/aleph_text_pages.lua:52-66`):** Packs measured item heights sequentially into `page_h` with `gap`. The `index > first` guard guarantees every page takes at least one item even when an entry exceeds `page_h`; callers clamp probe height to `math.min(h, body_h)` (`BO/bookorbit_text_pages.lua:237`; `AL/aleph_bookmarks.lua:495`).
- **Two-pass footer pager reservation (`BO/bookorbit_highlight_sheet.lua:27-39, 60-78`; `AL/aleph_toc.lua:121-156`):** Compute pages against `max_body_h` without a pager first; only if `#pages > 1` reserve the `44 dp` pager bar + `8 dp` gap and re-pack/re-window. Keep `body_h` constant across multi-page turns so partial refreshes repaint only `panel_rect` (`BO/bookorbit_menu_page.lua:87-92`; `AL/aleph_toc.lua:206`). Whenever sheet height or position changes (filter switch, collapse/expand, close), call `Theme.dirtyUnder(ui, before:combine(now))` (`OR/orbit_theme.lua:323-331`).
- **Initial page auto-positioning:**
  - Uniform rows (`AL/aleph_toc.lua:85-87, 151-154`): `page = math.ceil(active_index / per_page)` clamped to `[1, pages]`.
  - Variable rows (`AL/aleph_bookmarks.lua:501-505, 659-670, 904-909`): store `want_item` (last entry with `pageno <= current`), then select the page whose `range.first .. range.last` contains `want_item`.

#### Hit-sink scoping, `VerticalGroup`/`HorizontalGroup` hygiene & gestures
- **Probe isolation:** Measurement probes MUST run with `hits = nil` (or inside a nested collector, `AL/aleph_bookmarks.lua:522`; `BO/bookorbit_board_ui.lua:678-725`) and call `probe:free()` immediately after reading `probe:getSize().h` (mirroring `BO/bookorbit_text_pages.lua:36-41, 237`). Build live rows only for `range.first .. range.last` with a fresh `self.hits = {}`. Never attach hit areas to disabled pager chevrons.
- **Immutable groups:** KOReader's `VerticalGroup` (`KO/ui/widget/verticalgroup.lua:11-31, 48-55, 67-68`) and `HorizontalGroup` (`KO/ui/widget/horizontalgroup.lua:12-38, 51-56, 74-75`) cache `_size` and `_offsets` on first `:getSize()`. Always assemble children in a plain Lua table and pass them into fresh `:new(children)` trees on every page turn, filter switch, or collapse toggle.
- **Gestures & keys:**
  - `west` → `+1`, `east` → `-1` (`BO/bookorbit_text_pages.lua:130-134`; `AL/aleph_toc.lua:251-255`).
  - `south` inside the bottom sheet → close (avoiding BookOrbit's top-hung `MenuPage` `north`-close quirk at `BO/bookorbit_menu_page.lua:168-172`; cf. `AL/aleph_reader_sheet.lua:707-714`).
  - Outside tap (outside `panel_rect`) → close + `Theme.dirtyUnder(ui)`.
  - `Back` closes (or pops internal sub-sheet); `PgFwd`/`PgBack` turn sheet pages (`BO/bookorbit_menu_page.lua:60-66, 174-192`).

---

### 9.2 Table of Contents Lifecycle (`KM/`, `KO/`, `AL/`)

#### Entry paths & lazy `fillToc()` contract
- **Every external entry funnels into `ui.toc:onShowToc()`** (`KM/readertoc.lua:820-1120`):
  - Dispatcher `ShowToc` (`KO/dispatcher.lua:209`), ReaderMenu `table_of_contents` (`KM/readertoc.lua:1441-1448`), `toc_alt_toc` (`L1455-1508`), and `OR/orbit_overlay.lua:539-540` (`Contents` pill).
- **Internal stock re-entry paths:** `showTocDialog()` (`KM/readertoc.lua:1214, 1240, 1257, 1271`) and `searchToc()` (`L1292, 1336`) close `self.toc_menu` and call `self:onShowToc()` again to rebuild the stock menu.
- **Mandatory lazy `fillToc()`:** `ReaderToc:init()` calls `resetToc()` leaving `self.toc = nil` (`KM/readertoc.lua:55, 104-127`). Always call **`ui.toc:fillToc()`** (`L161-175`), which fetches `document:getToc()` and invokes `validateAndFixToc()` (`L177-317`, computing `toc_depth`, `seq_in_level`, and repairing out-of-order engine page numbers).
- **Non-existent APIs:** `validateToc`, `isTocValid`, `hasToc`, `toc_empty`, `getHandmadeToc`, and `ui.pagemap:getPageLabel` do **not** exist in KOReader.

#### Item schema, `ui.handmade`, pagemap labels & hidden flows
- **`ui.toc.toc[i]` fields:** `title`, `page` (1-based), `depth` (1-based), `xpointer` (CRE string; `nil` on PDF), `seq_in_level`, optional `fixed_page`/`orig_page`. Stock `onShowToc()` injects `index`, `indent`, `text`, `mandatory`, `state` (`KM/readertoc.lua:880-893, 1122-1168`). **Never mutate `ui.toc.toc[i]`** — project into read-only entry tables (`AL/aleph_toc.lua:78-88`), cleaning titles via `ui.toc:cleanUpTocTitle(title, true)` (`KM/readertoc.lua:92-98`) + `\n` → `" "`.
- **`ui.handmade` integration:** `ReaderHandMade:setupToc()` (`KM/readerhandmade.lua:357-374`) shadows `self.document.getToc` on the document instance and emits `UpdateToc`. **`ui.toc.toc` therefore already includes handmade chapters after `fillToc()`.** Use `ui.toc:getTitle()` (`KM/readertoc.lua:69-78`) / `ui.handmade:isHandmadeTocEnabled()` (`KM/readerhandmade.lua:94-96`) for header badges.
- **Page display:**
  - If `ui.pagemap and ui.pagemap:wantsPageLabels()` (`KM/readerpagemap.lua:331-333`), call `ui.pagemap:getXPointerPageLabel(item.xpointer or ui.document:getPageXPointer(item.page), true)` (`L360-363`; avoids `AL/aleph_toc.lua:68`'s dead `getPageLabel` call).
  - Else if `document:hasHiddenFlows()`, format via `getPageFlow` / `getPageNumberInFlow` (`"[p]flow"` for `flow > 0`, `KM/readertoc.lua:1134-1166`).
  - Else display `item.page`.
- **Hierarchical chapter lengths:** Compute read-only with a `prev_by_depth` stack matching `completeTocWithChapterLengths()` (`KM/readertoc.lua:319-347`), since stock only populates `item.chapter_length` when stock `onShowToc` executes.

#### Hierarchy, collapse/expand & active chapter resolution
- Stock defaults to `collapse_depth = 2` (`KM/readertoc.lua:33, 880-893`) and auto-expands ancestors with `expandParentNode(idx)` (`L791-806`), with no expand/collapse-all. `AL/aleph_toc.lua:38, 86, 99` is flat-only (`MAX_DEPTH = 4`, `px(16)` indent).
- **`orbit_toc` design:** Collapsible parent rows (`toc[i+1].depth > toc[i].depth`) with dedicated disclosure chevron hit areas + a header **Expand all / Collapse all** chip when `max_depth > 1`, starting collapsed at depth `>= 2` with the active chapter's ancestors auto-expanded.
- **Active chapter resolution:** `ui.toc:getTocIndexByPage(pos)` (`KM/readertoc.lua:384-445`). Pass `ui.rolling and ui.rolling.xpointer or ui:getCurrentPage()` for sub-page CRE accuracy via `getAccurateTocIndexByXPointer()` (safer than `ui.toc.pageno`, which can be `nil` before the first `PageUpdate`).

#### Exact jump contract, BiDi cleanup & `OrbitOverlay` `↩ Return to p. N` sync
- Stock jump (`KM/readertoc.lua:954-960`): close menu (`BD.resetInvert()` if `BD.invert()` ran at `L822-824`), call `ui.link:addCurrentLocationToStack()` (`KM/readerlink.lua:792-796`), then dispatch `GotoXPointer(item.xpointer, item.xpointer)` when `item.xpointer` exists, else `GotoPage(item.page)`.
- **Double-push avoidance (`OR/main.lua:277-286, 314-355`):** `OrbitReader:setOriginIfNeeded()` already calls `ui.link:addCurrentLocationToStack(location)`, and `goToOrigin()` pops by reference (`stack[#stack] == o.location`). Furthermore, `onPageUpdate` / `onPosUpdate` wipes `self.origin` unless `self._navigating == true`. Therefore, inside `UIManager:nextTick` after closing `orbit_toc`:
  1. If `plugin and not plugin.origin`, call `plugin:setOriginIfNeeded()`; else call `ui.link:addCurrentLocationToStack()`.
  2. Wrap `GotoXPointer(item.xpointer, item.xpointer)` / `GotoPage(item.page)` with `plugin._navigating = true ... plugin._navigating = false`.

#### Instance hook choice on `ui.toc` & Aleph pitfalls
- Shadow **`ui.toc.onShowToc`** strictly at the instance level (saving `rawget`, owner-checked restore, `pcall` fallback).
- **Stock re-entry hijack trap (missed by `AL/aleph_toc.lua:268-282`):** Pass through to stock `onShowToc` whenever `ui.toc.search_string ~= nil` OR `stock_session == true`. When `"Stock…"` opens stock ToC, wrap `toc_menu.close_callback` so `stock_session` clears on `UIManager:nextTick` only if no new stock `toc_menu` opened on that tick (keeping `showTocDialog` and `searchToc` rebuilds inside stock cleanly).

---

### 9.3 Bookmarks & Annotations Browser + BookOrbit Dogear Sync (`KM/`, `KO/`, `BO/`, `AL/`)

#### BookOrbit two-way dogear sync contract (`BO/bookorbit_bookmarks.lua`, `BO/bookorbit_sidecar.lua`)
- Gated on `annotation_sync` + capability `"bookmarkSync"` (`BO/bookorbit_bookmarks.lua:40-52`); endpoints `POST /koreader/plugin/bookmarks/exchange` and `/exchange-ack` (`BO/bookorbit_api.lua:663-669`).
- Eligibility (`BO/bookorbit_sidecar.lua:93-95, 199-221`; `BO/bookorbit_bookmarks.lua:90-92`):
  `a.drawer == nil and isDeviceDatetime(a.datetime) and type(a.page) == "string" and a.page ~= ""`.
- **Trap 1 — CRE vs PDF dogears:** CRE (`ui.rolling`) stores a string XPointer in `a.page` (syncs). PDF/paging (`ui.paging`) stores an integer page number in `a.page` (`KM/readerbookmark.lua:361-365, 558-560`), which `normalizeBookmarks` silently drops (`BO/bookorbit_sidecar.lua:196-198`; `BO/bookorbit_bookmarks.lua:446-449`).
- **Trap 2 — Dogear rename/note field (`a.note` vs `a.text`):**
  - Device → Server (`BO/bookorbit_sidecar.lua:205-212`) uploads `datetime`, `datetimeUpdated`, `pos = truncate(a.page, 4000)`, `pageno`, `chapter` (500B), and **`note` (500B cap vs 5000B for highlight notes at `L158`)**. **`a.text` is NOT uploaded.**
  - Server → Device `applyTitleFields` (`BO/bookorbit_bookmarks.lua:144-153`) sets `item.text = T(_("in %1"), chapter)` and `item.note = (title ~= chapter) and title or nil`.
  - **Contract:** Renaming a dogear MUST write `item.note` (never `item.text`), leave `item.datetime`, `item.page`, and `doc_settings["bookorbit_exchanged_at"]` untouched (`BO/bookorbit_sidecar.lua:33-84`), and stamp `datetime_updated` via `AnnotationsModified`.
- Identity key: `md5(datetime .. "|" .. pos)` (`BO/bookorbit_bookmarks.lua:79-88`). DJB2 `bookmarkHash` + order-independent `bm_signature` (`BO/bookorbit_sidecar.lua:182-220`) hashes `note` and `chapter`; `exchangeBook` always uploads the full set in 50-item chunks (`BO/bookorbit_bookmarks.lua:8-13, 36, 323-367`).
- **Trap 3 — Sidecar-synced web dogears lack `chapter` & `text`:** `applySidecar` (`BO/bookorbit_bookmarks.lua:225-273`) writes `chapter = nil, text = nil` + `annotations_externally_modified = true`, and `updateAnnotations` (`KM/readerannotation.lua:346-370`) does not backfill `chapter`. Display MUST fall back to `pcall(ui.toc.getTocTitleByPage, ui.toc, item.page)` without mutating `item`.

#### Unified `ui.annotation.annotations` schema & CRE vs PDF differences
- Single sorted array (`KM/readerannotation.lua:11, 63-80, 120-138, 397-458`); on the same page, dogears sort before highlights (`L419, 454`).
- **Exact type classification (`KO/ui/widget/bookmarkbrowser.lua:92-99, 696-727`; `KM/readerannotation.lua:564-575`):**
  - `drawer == nil` → `"bookmark"` (even when `note ~= nil`!)
  - `drawer ~= nil and note ~= nil` → `"note"`
  - `drawer ~= nil and note == nil` → `"highlight"`
  - Avoid `AL/aleph_bookmarks.lua:93-99, 234, 412`'s bug, which calls a non-existent `bm.getBookmarkType`, misclassifies noted dogears as `"note"`, and suppresses dogear notes.
- **CRE vs PDF fields:** `page` (CRE: XPointer string; PDF: integer page), `pos0`/`pos1` (CRE: XPointers, `pos0 == page`; PDF: `{page, x, y, zoom, rotation}` tables; `nil` on dogear), `pboxes`/`ext` (PDF), `epubcfi` (CRE).
- **Live page display & invalid XPointers:** Prefer `ui.bookmark:getBookmarkPageString(item.page)` (`KM/readerbookmark.lua:592-608`, handling pagemap labels and hidden flows) guarded by `pcall` and `document:isXPointerInDocument(item.page)` on CRE (`KM/readerannotation.lua:384-395`; `KM/readerrolling.lua:1475-1486`), falling back to `item.pageref or item.pageno or "?"` (cached values update lazily on `onSaveSettings`/`onCloseDocument`, `KM/readerannotation.lua:232-248, 346-353`).
- **Exact jump dispatch (`KO/ui/widget/bookmarkbrowser.lua:2239-2257`; `KM/readerbookmark.lua:508-514`):** Close sheet, record origin (`setOriginIfNeeded` or `addCurrentLocationToStack`) + `plugin._navigating = true`, then call **`ui.bookmark:gotoBookmark(anno.page, anno.pos0)`** (emits `GotoXPointer(page, pos0)` on CRE for margin marker, `GotoPage(page, pos0)` on PDF for zoomed viewport pan at `KM/readerpaging.lua:1144-1161`).

#### Safe in-sheet mutations per item type

| Mutation | Highlight / Highlight+Note (`drawer ~= nil`) | Dogear Bookmark (`drawer == nil`) |
|---|---|---|
| **Edit note / rename** | `ui.bookmark:setBookmarkNote(idx)` (`KM/readerbookmark.lua:637-639`) drops the 4th `note_updated_callback` arg. For immediate in-sheet refresh, use an `InputDialog` replicating `BookmarkBrowser:editBookmarkNote` (`KO/ui/widget/bookmarkbrowser.lua:2050-2163`): set `anno.note` (`nil` if `""`), call **`ui.highlight:writePdfAnnotation("content", anno, value or "")`** (triggers `BookOrbitNoteStamp`, `BO/bookorbit_note_stamp.lua:22-26`), emit `AnnotationsModified` (with `nb_highlights_added = ±1, nb_notes_added = ∓1` on type flip, else `{ anno }`), dirty `ui.dialog` if `note_mark`. | Replicate via `InputDialog`: set `anno.note` (`nil` if `""`, ≤ 500B), emit `Event:new("AnnotationsModified", { anno })` (stamps `datetime_updated`), leave `anno.text`/`page`/`datetime` untouched. **Never** pass `is_new_note = true` (Cancel deletes item at `KO/ui/widget/bookmarkbrowser.lua:2088-2091`). |
| **Recolor / restyle** | Mutate `anno.color` / `anno.drawer`, call **`ui.highlight:applyHighlightChanges(anno)`** (`KM/readerhighlight.lua:2456-2466`). | Disabled / N/A (`drawer == nil`). |
| **Delete** | Call **`ui.bookmark:removeItem(anno, idx)`** (`KM/readerbookmark.lua:437-444`). | Call **`ui.bookmark:removeItem(anno, idx)`** (`L437-444`). **Trap 4 (KOReader plain-dogear delete quirk):** `removeItemByIndex` (`L446-454`) has `if item.note ... elseif item.drawer ...` with **no `else`**, omitting `AnnotationsModified` for plain dogears, and `ReaderDogear:onSetDogearVisibility` (`KM/readerdogear.lua:125-128`) does not dirty the screen. Emit `Event:new("AnnotationsModified", { anno, index_modified = -idx })` when `not anno.drawer and not anno.note`, and dirty `ui.view.dogear:getRefreshRegion()` / `Theme.dirtyUnder(ui)` when on the current page. |
| **Create dogear** | — | Call **`ui.bookmark:onToggleBookmark()`** (`KM/readerbookmark.lua:340-387`), noting `bookmark_prompt` (`L382-384`) and keeping `dogear_visible` synced. |

- **Live index invalidation:** Store the `anno` table reference on each row and re-resolve its live index in `ui.annotation.annotations` by pointer identity before every mutation (protecting against deletes and async `BookOrbitBookmarks.applyLive` / `BookOrbitAnnotations.applyLive`, `BO/main.lua:560-592, 1134`).

#### Instance hook choice on `ui.bookmark`
- Shadow **`ui.bookmark.onShowBookmark`** purely at the instance level (`KM/readerbookmark.lua:60-65`; `KO/dispatcher.lua:213, 477`; `KO/ui/widget/skimtowidget.lua:277-280`; `OR/orbit_overlay.lua:546-547`).
- Leave `setBookmarkNote`, `showBookmarkDetails`, `onSearchBookmark`, and `BookOrbitNoteStamp` unhooked. Store browser filter/sort exclusively in `orbitreader.lua` (never `G_reader_settings`, avoiding `AL/aleph_bookmarks.lua:918-938` class patching and dead `nativeState` fields). Provide a `"Stock…"` escape hatch for bulk-select, PDF embedded-annotation import, and `.annotations.lua` export (`KO/ui/widget/bookmarkbrowser.lua:808-984, 1285-1315`).

---

### 9.4 In-Book Full-Text Search & Floating Match Stepper (`KM/`, `KO/`, `AL/`)

#### Entry points & routing
- `ui.search` (`KO/apps/reader/readerui.lua:410-414`): Dispatcher `ShowFulltextSearchInput` → `onShowFulltextSearchInput` (`KM/readersearch.lua:295`), `ShowFindAllResults` → `onShowFindAllResults` (`L784`), `GoToStartPage` → `onGoToStartPage` (`L1141`). (`onShowSearch` does **not** exist on `ReaderSearch`.)
- Callers: `OR/orbit_overlay.lua:526-527` (`Search` pill) → `ui.search:onShowFulltextSearchInput()`; `OR/orbit_highlight.lua:830-837` and `OR/orbit_dict.lua:1005-1011` → `hl:onHighlightSearch()` (`KM/readerhighlight.lua:2400-2412`) / `ui.search:searchText(text)` (`KM/readersearch.lua:240-247`).
- **Default `searchText` behavior:** When `fulltext_search_find_all` is off (KOReader default), stock `searchText` runs `searchCallback(0, text)` (incremental forward stepper) rather than `findAllText`.

#### Query input (`InputDialog`) reuse vs direct-phrase launch
- Stock `onShowFulltextSearchInput` (`KM/readersearch.lua:295-411`) owns `InputDialog`, `VirtualKeyboard`, Android IME (`Device:startTextInput` / `stopTextInput`, `KO/ui/widget/inputtext.lua:152, 579-581, 769-777, 1027`), physical keyboards, NFC normalization (`L266`), `checkRegex` + SRELL errors (`L99-110, 270-280`), `check_button_case`, `whole_words`, and CRE-only `Ignore diacritics` / `Regex` checkboxes (`L336-406`).
- **Invariant:** Never call `searchCallback(reverse, nil)` unless `self.check_button_case` and `self.input_dialog` exist (`KM/readersearch.lua:267`).
- **Decision:** Leave `ui.search.onShowFulltextSearchInput` **unhooked** so blank search and editing the query pill reuse KOReader's full `InputDialog` + IME stack. Provide a 1-tap **`Aa`** case-sensitivity pill in the results sheet header that flips `rs.case_insensitive` and re-runs `Trapper:wrap(function() rs:findAllText(rs.last_search_text) end)` directly (busting `last_search_hash` without touching `check_button_case`).

#### Engine execution & CRE vs PDF/Kopt result schemas
- **`findAllText(search_text)` (`KM/readersearch.lua:749-782`):** Runs `ui.document:findAllText(search_text, case_insensitive, nb_context_words, max_hits=5000, use_regex, search_flags)` inside `Trapper:dismissableRunInSubprocess` with `last_search_hash` caching (`L759-761`). Whole-word adds `0x1000` on CRE or wraps spaces on PDF (`L752-757`).
- **Raw `findall_results[i]` schema (`KM/readersearch.lua:793-815, 968-981`):**
  - `start`: CRE string XPointer vs PDF 1-indexed page number.
  - `["end"]`: CRE string XPointer vs PDF `nil`.
  - `boxes`: CRE `nil` vs PDF array of native doc rects (transform via `document:nativeToPageRectTransform(page, box)`).
  - Context fields: `prev_text`, `matched_word_prefix`, `matched_text`, `matched_word_suffix`, `next_text`.
  - **Do NOT depend on `item.idx` / `item.text` / `item.mandatory`** (injected lazily only by stock `onShowFindAllResults` / `Menu:updateItems`, `KO/ui/widget/menu.lua:1107`); read raw fields and track 1-based Lua array indices.
- **Incremental `search()` (`KM/readersearch.lua:431-495, 676-747`):** Returns `res.page` + page-rect array on PDF (assigned to `view.highlight.temp[res.page]`, jumped via 0-indexed `onGotoLink({ page = res.page - 1 })`) vs `{ start, ["end"] }` XPointer array on CRE.

#### Two stock floating on-page match steppers & cleanup contract
- **Find-all stepper (`gotoResultsItem`, `KM/readersearch.lua:957-1139`):** Local centered `ButtonDialog` (not stored on `self`).
  - CRE jump (`L962-974`): call `onGotoXPointer(item.start)` (single arg, no `marker_xp` flash) *before* `document:getTextFromXPointers(item.start, item["end"], true)`.
  - PDF jump (`L975-984`): **`skim_mode = true; ui.paging:enterSkimMode()`**, `nativeToPageRectTransform`, 0-indexed `onGotoLink({ page = page - 1 }, not save_loc)`, and 1-indexed `view.highlight.temp[page] = boxes`. (`AL/aleph_search.lua:436-443` omits `enterSkimMode` / `exitSkimMode`, breaking zoomed/reflowed PDFs.)
- **Incremental stepper (`onShowSearchDialog`, `KM/readersearch.lua:413-673`):** Stored at `self.search_dialog` (`ButtonDialog`), stepping via `searchFromStart` / `searchNext` / `searchFromEnd` / `onGoToStartPage` plus zoomed PDF `paging:onGotoViewRel(±1, true)`.
- **Cleanup (`restorePageView`, `KM/readersearch.lua:1151-1159`):** Both wire `tap_close_callback` → `restorePageView()`, which runs `ui.highlight:clear()` (clears `view.highlight.temp` and CRE selection unconditionally even when `hold_pos == nil`, `KM/readerhighlight.lua:965-981`), `ui.paging:exitSkimMode()`, and dirties `self.dialog`.

#### Instance hook choice on `ui.search`
- Shadow **four** methods strictly on the **`ui.search` instance** (preserving `rawget`, `pcall` fallback, zero `ReaderSearch` class or `ReaderLink` patching):
  1. `ui.search.onShowFindAllResults` → BookOrbit results sheet (query pill → stock `InputDialog`, `Aa` live case toggle, `All · Current chapter` filter pills, bolded raw-field context snippets, chapter/page metadata, `↺ Start page`, `Stock…`; preserves empty-cache fallback & `showErrorNotification`).
  2. `ui.search.gotoResultsItem` → Orbit bottom-docked floating match stepper (`covers_fullscreen = false`, `‹ i / N › · Results · ↺ · ✕`; pass-through outside gestures/keys to `ui`; full CRE `getTextFromXPointers` & PDF `skim_mode` + `nativeToPageRectTransform` + 0-indexed `onGotoLink` parity; `restorePageView()` + `Theme.dirtyUnder(ui)` on close).
  3. `ui.search.onShowSearchDialog` → Orbit bottom-docked incremental stepper (`|◁ ‹ query › ▷| ↺ ✕`, stored on `rs.search_dialog`, full `restorePageView()` cleanup).
  4. `ui.search.searchText` → direct phrase search from `OrbitHighlight`/`OrbitDict` runs `rs.ui.highlight:clear(); rs:searchCallback(nil, text)` (find-all-first so selected-word searches land in the results sheet with hit counts).
- Leave `onShowFulltextSearchInput`, `findAllText`, `search`, `searchCallback`, `onGoToStartPage`, `restorePageView`, and `showErrorNotification` unhooked so 100% of search execution, `Trapper` cancellation, caching, and IME stay native.

---

### 9.5 Proposed Phase 4B Module Design, Gear Toggles & Smoke-Suite Invariants

| Module | Interface | Hooked Instance Methods |
|---|---|---|
| `orbit_list_ui.lua` | `OrbitList.Sheet`, `.packPages`, `.buildHeader`, `.buildPager`, `.buildEmpty` | *(shared UI primitive, no hooks)* |
| `orbit_toc.lua` | `OrbitToc.enable(ui, plugin)`, `.disable(ui)`, `.isEnabled(ui)`, `.close(ui)` | `ui.toc.onShowToc` |
| `orbit_bookmarks.lua` | `OrbitBookmarks.enable(ui, plugin)`, `.disable(ui)`, `.isEnabled(ui)`, `.close(ui)` | `ui.bookmark.onShowBookmark` |
| `orbit_search.lua` | `OrbitSearch.enable(ui, plugin)`, `.disable(ui)`, `.isEnabled(ui)`, `.close(ui)` | `ui.search.{ onShowFindAllResults, gotoResultsItem, onShowSearchDialog, searchText }` |

- **`main.lua` Gear toggles (stored in `orbitreader.lua`, never `G_reader_settings`):** `toc_sheet = true`, `bookmarks_sheet = true`, `search_sheet = true`, wired into `onReaderReady`, `onSetDimensions`, `onCloseDocument`, `onCloseWidget`, `onSettingChanged`, and closing any active floating search stepper when `OrbitOverlay` opens. `OrbitOverlay` (`Contents`/`Bookmarks`/`Search`), `OrbitHighlight` (`Search`), and `OrbitDict` (`Search`) already invoke `ui.toc:onShowToc`, `ui.bookmark:onShowBookmark`, `ui.search:onShowFulltextSearchInput`, and `ui.search:searchText` directly.
- **New `tests/smoke.lua` invariants to enforce before Phase 4B code:**
  1. **List container & probe hygiene:** variable-height `packPages` oversized-row safety; probe measurement adds zero hits to `sheet.hits` and frees every probe (`TextBoxWidget` alloc == free); zero `VerticalGroup`/`HorizontalGroup` mutation after `:getSize()` across page flips, filter switches, and ToC collapse/expand; `south` dismiss & `west`/`east` page turns; `Theme.dirtyUnder(ui)` on height shrink/close.
  2. **ToC invariants:** lazy `fillToc()` called when `ui.toc.toc == nil`; `ui.toc.toc[i]` strictly unmutated; handmade ToC chapters via `document.getToc` shadow visible; active-chapter ancestor auto-expansion + initial page auto-position; single push (no double-push) to `ui.link.location_stack` + `plugin.origin` preserved across `GotoXPointer`/`GotoPage`; `"Stock…"` session bypass allows `showTocDialog`/`searchToc` re-entries when `ui.toc.search_string ~= nil` or `stock_session` is active; `BD.resetInvert()` parity.
  3. **Bookmarks & BookOrbit dogear sync invariants:** exact classification (`drawer == nil and note ~= nil` → `"bookmark"` with rendered note); dogear rename writes `item.note` (never `item.text`), bumps `datetime_updated` via `AnnotationsModified`, preserves `item.datetime`/`item.page`/`doc_settings["bookorbit_exchanged_at"]`; highlight note edit invokes `writePdfAnnotation("content", ...)` hitting `BookOrbitNoteStamp`; highlight recolor calls `applyHighlightChanges`; plain dogear delete emits `AnnotationsModified` and dirties dogear region; sidecar-synced web dogear (`chapter == nil, text == nil`) falls back to `getTocTitleByPage` without mutating `item`; live pointer-identity index re-resolution survives external `annotations` shifts while open; `gotoBookmark(anno.page, anno.pos0)` passes both args on CRE & PDF.
  4. **Full-text search & floating stepper invariants:** raw `findall_results[i]` rendering without `item.idx`/`item.text`; header `Aa` toggle flips `case_insensitive` and busts `last_search_hash` via `Trapper:wrap(findAllText)` without touching `check_button_case`; CRE jump calls single-arg `onGotoXPointer(item.start)` before `getTextFromXPointers(start, end, true)`; PDF jump calls `enterSkimMode()`, transforms `item.boxes` via `nativeToPageRectTransform`, passes 0-indexed `page - 1` to `onGotoLink` and 1-indexed `page` to `view.highlight.temp[page]`; stepper close / `onCloseDocument` / `OrbitOverlay` open calls `restorePageView()` (exiting `skim_mode` & clearing temp highlight) and `Theme.dirtyUnder(ui)`; `searchText` skips `InputDialog` while blank/edit delegates to stock `onShowFulltextSearchInput`.
  5. **Instance-hook reversibility:** disabling each toggle and `onCloseWidget()` restores exact `rawget` slots on `ui.toc`, `ui.bookmark`, `ui.search` with `gsettings_writes == 0`.

#### Phase 4B implementation notes
- **Icons:** added 3 stroke SVGs (`chevron-down`, `skip-back`, `skip-forward`) in `orbitreader.koplugin/icons/` using explicit `stroke="#000000"` and `fill="none"`.
- **Uniform vs packed pagination (`orbit_list_ui.lua`):** `packUniform` slices ToC and Search in $O(1)$ with zero probe widgets; `packPages` uses BookOrbit's two-pass greedy bin-packer for Bookmarks, requiring probes to run with `hits = nil` and call `probe:free()` immediately. Multi-page sheets wrap their rows in a fixed-height `TopBox` so page turns dirty only `card_rect` (`"partial"`), while geometry changes dirty `prev_rect:combine(new_rect)` via `Theme.dirtyUnder`.
- **Stock ToC re-entry guard (`orbit_toc.lua`):** wraps `toc_menu.close_callback` on `"Stock…"` handoff to schedule `stock_session = false` after `0.1s` (cancelled if `showTocDialog`/`searchToc` immediately re-enters `onShowToc`), keeping stock rebuilds inside stock until the user genuinely closes ToC.
- **Dogear rename & IME teardown (`orbit_bookmarks.lua`):** `InputDialog` Save and Cancel both call `dlg:onClose()` before `UIManager:close(dlg)`. Dogear renames truncate UTF-8 safely to `<= 500` bytes into `item.note` only; highlight note edits invoke `writePdfAnnotation("content", ...)` and emit accurate `nb_highlights_added`/`nb_notes_added` deltas on type flip; plain dogear deletes emit `AnnotationsModified` and dirty `ui.view.dogear:getRefreshRegion()`.
- **Raw search snippets (`orbit_search.lua`):** builds 2-line context snippets directly from raw `findall_results[i]` fields using `TextBoxWidget.PTF_HEADER` / `PTF_BOLD_START` / `PTF_BOLD_END` (zero HTML tags, zero `ScrollHtmlWidget`), and keeps `Aa` live in place even when flipping case yields 0 hits.

---

## 10. Native Menu Replacement & Dedicated BookOrbit Client Shell

`_reference/koreader` sparse checkout was widened with `frontend/ui/elements` and `frontend/device/android` so `reader_menu_order.lua`, `common_exit_menu_table.lua`, `common_settings_menu_table.lua`, `android/device.lua`, and `android/powerd.lua` are all verified directly against upstream source.

---

### 10.1 `ReaderMenu` Lifecycle, Entry Paths & `show_bottom_menu` Interaction (`KM/`, `KO/`, `OR/`)

#### All entry paths into stock `ReaderMenu`
- **Top-edge touch zones (`KM/readermenu.lua:90-174`, registered on `onReaderReady` and re-run on `onSetDimensions` `:451`):**
  - `readermenu_tap` / `readermenu_ext_tap` → `onTapShowMenu(ges)` (`:483-491`, gated on `activation_menu ~= "swipe"`).
  - `readermenu_swipe` / `readermenu_ext_swipe` / `readermenu_pan` / `readermenu_ext_pan` → `onSwipeShowMenu(ges)` (`:472-481`, gated on `activation_menu ~= "tap" and ges.direction == "south"`, fires `HandledAsSwipe` `:478`).
  - Both compute `tab_index` via `_getTabIndexFromLocation(ges)` (`:454-470`).
- **Hardware `Menu` key (`KM/readermenu.lua:37-52`):** Touch devices bind `PressMenu` → `onPressMenu()` (`:493-499`, fires `ShowConfigMenu` if `show_bottom_menu` is `nilOrTrue`); non-touch devices bind `KeyPressShowMenu` → `onKeyPressShowMenu()` (`:501-503`, calls `onShowMenu()` directly).
- **`ShowMenu` event (`KO/dispatcher.lua:82`):** → `onShowMenu(tab_index, do_not_show)` (`KM/readermenu.lua:396-431`, does NOT fire `ShowConfigMenu`).
- **`MenuSearch` event (`KO/dispatcher.lua:83`):** → `onMenuSearch()` (`KM/readermenu.lua:572-575`), which calls `onShowMenu(nil, true)` (**`do_not_show = true`**) and expects `self.menu_container[1]:onShowMenuSearch()`.
- **Internal rebuilds:** `onSetDimensions` (`:442-452`) and `onRebuildMenu` (`:517-562`, calls `teardownMenu()` then `onShowMenu(nil, true)`).
- **`OrbitOverlay` (`OR/orbit_overlay.lua:271, 519-524, 554-561`):** `Menu` pill calls `onTapShowMenu()` (fallback `onShowMenu()`), and top-edge south swipe calls `onSwipeShowMenu(ges)`. In Phase 5B, add hold-on-`Menu` as a direct stock menu escape hatch.

#### Lazy one-shot `setUpdateItemTable()` & `reader_menu_order.lua`
- Top tabs in `KO/ui/elements/reader_menu_order.lua:4-12` (matching `ReaderMenu:getDefaultMenuButtons()` at `KM/readermenu.lua:54-77`):
  - `navi` (`table_of_contents`, `bookmarks`, `book_map`, `page_browser`, `go_to`, `skim_to`, `autoturn`, `go_to_previous_location`, `go_to_next_location`, `L13-30`)
  - `typeset` (`document_settings`, `set_render_style`, `style_tweaks`, `change_font`, `typography`, `switch_zoom_mode`, `page_overlap`, `highlight_options`, `L45-64`)
  - `setting` (`frontlight`, `night_mode`, `network`, `screen`, `taps_and_gestures`, `navigation`, `document`, `language`, `device`, `status_bar`, `L65-80`)
  - `tools` (`read_timer`, `calibre`, `exporter`, `statistics`, `progress_sync`, `cloudstorage`, `profiles`, `more_tools`, `L169-196`)
  - `search` (`search_settings`, `dictionary_lookup`, `vocabbuilder`, `wikipedia_lookup`, `translate_current_page`, `fulltext_search`, `fulltext_search_findall_results`, `bookmark_search`, `L197-220`)
  - `filemanager` (empty action tab, `L221`)
  - `main` (`history`, `open_previous_document`, `favorites`, `collections`, `bookmark_browser`, `book_status`, `book_info`, `ota_update`, `help`, `exit_menu`, `L222-239`)
- Plugins register in `init()` via `registerToMainMenu(self)` (`KM/readermenu.lua:577-584`). `setUpdateItemTable()` (`:176-352`) runs lazily on first open: invokes `widget:addToMainMenu(self.menu_items)` (`:340-345`: `bookorbit` adds `menu_items.bookorbit` and optional `bookorbit_tab`, `BO/bookorbit_main_menu.lua:337-383`; `orbitreader` adds `menu_items.orbitreader`, `OR/main.lua:697-814`), then `MenuSorter:mergeAndSort("reader", self.menu_items, require("ui/elements/reader_menu_order"))` (`:348-351`) **destructively nils `self.menu_items`**.
- **One-shot invariant:** Always guard `if menu.tab_item_table == nil then menu:setUpdateItemTable() end` — never call `setUpdateItemTable()` unconditionally while `tab_item_table` is non-nil (only `teardownMenu()` resets it at `:514`).

#### Cleanup paths
- `ReaderMenu` has **no** `onCloseMenu` method. Actual cleanup methods:
  - `ReaderMenu:onCloseReaderMenu()` (`KM/readermenu.lua:433-440`): saves `last_tab_index`, calls `onSaveSettings()`, closes `self.menu_container`, sets `self.menu_container = nil`.
  - `ReaderMenu:onTapCloseMenu()` (`:505-508`): calls `onCloseReaderMenu()` **and** fires `Event:new("CloseConfigMenu")`.

#### `show_bottom_menu` & unified `ui.menu` hook ownership
- Stock fires `ShowConfigMenu` at three sites: `onSwipeShowMenu` (`KM/readermenu.lua:474-476`), `onTapShowMenu` (`:485-487`), and `onPressMenu` (`:494-496` — **currently missed by `OR/main.lua:520-534`**!).
- **Unified `ui.menu` wrapper in `OR/main.lua`:** One single wrapper owns `ui.menu.{ onTapShowMenu, onSwipeShowMenu, onPressMenu, onShowMenu, onCloseReaderMenu, onRebuildMenu }` so toggling `sys_menu` and `config_sheet` in any order cannot scramble `rawget` unwind checks:
  - **`sys_menu = true`:** `onTapShowMenu` / `onSwipeShowMenu` / `onPressMenu` open `OrbitSysMenu` directly **without** calling stock (suppressing `ShowConfigMenu` so `OrbitSysMenu` opens alone; `_menu_opening` stays `false`).
  - **`sys_menu = false` (or `Stock menu…` invoked):** sets `plugin._menu_opening = true` + stock bypass, fires `ShowConfigMenu` when `Device:isTouchDevice() and G_reader_settings:nilOrTrue("show_bottom_menu")` (pairing stock `ConfigDialog` + `TouchMenu`), calls stock `onShowMenu`, then clears both flags.
  - **`do_not_show == true` pass-through:** `onShowMenu(this, tab_index, do_not_show)` MUST delegate directly to stock whenever `do_not_show` is truthy (`onMenuSearch` / `onRebuildMenu`).
  - **`onCloseReaderMenu`:** closes any open `OrbitSysMenu` (saving `last_tab_index`) and forwards to stock `onCloseReaderMenu`.
  - **`onRebuildMenu`:** if `OrbitSysMenu` is open, snapshots nav state, closes it, calls stock `onRebuildMenu` (clearing `tab_item_table`), and reopens `OrbitSysMenu` on `nextTick`.

---

### 10.2 Dynamic `TouchMenu` Item Schema & `touchmenu_instance` Contract (`KO/`, `AL/`, `KI/`, `FD/`)

#### Complete schema (`KO/ui/widget/touchmenu.lua`, `KO/ui/widget/menu.lua:1608-1622`, `KO/ui/widget/container/inputcontainer.lua:377-409`)
- **Tab-level (`tab_item_table[i]`):** `id`, `icon`, `remember` (`false` skips auto-restore), `callback()` (0-arg action tabs such as `filemanager` and `bookorbit_tab`).
- **List-level:** `max_per_page`, `ignored_by_menu_search`, `open_on_menu_item_id_func`, `needs_refresh` + `refresh_func()` (`touchmenu.lua:811-813`).
- **Item-level:** `text` (filter `"KOMenu:separator"` sentinel), `text_func()`, `text_star_func()`, `font_func(orig_size)`, `enabled` (only explicit `false` disables), `enabled_func()`, `checked`, `checked_func()` (marks checkable), `radio`, `separator`, `sub_item_table`, `sub_item_table_func()`, `checkmark_callback()` (0-arg, triggers instead of submenu open when tapping check strip), `tap_input` / `tap_input_func()`, `callback(touchmenu_instance)` / `callback_func()`, `keep_menu_open`, `check_callback_updates_menu`, `check_callback_closes_menu`, `hold_input` / `hold_input_func()`, `hold_callback(touchmenu_instance, item)` / `hold_callback_func()`, `hold_keep_menu_open` (default `nil` = keep open; only explicit `false` closes before hold action), `help_text`, `help_text_func(self)` (note: receives `TouchMenu` when enabled; `ReaderFooter` at `KM/readerfooter.lua:751, 1083-1086` opens an `InputDialog`, calls `touchmenu_instance:updateItems()`, and returns `nil`!). Note: `dim` is **not** used by `TouchMenu`.

#### Exhaustive `touchmenu_instance` contract
- **KOReader core (`KO/`):** `:updateItems()` (83 call sites, 0 args) and `:closeMenu()` (6 call sites: `KM/readerbookmark.lua:85`, `KM/readerlink.lua:481,496`, `KM/readerstyletweak.lua:1220`, `KM/readertoc.lua:1481,1496`).
- **Third-party plugins (`FD/main.lua:5348-6522`, `KI/lib/bookshelf_settings.lua:1210-1215, 4989`, `KI/main.lua:130-131, 523`):** mutate in-place **or** reassign **`.item_table`** before calling `:updateItems()`, and read **`.show_parent`** to close/re-show the menu container around live editors.
- **Shim requirements on `OrbitSysMenu` (extending `InputContainer`):** expose `:updateItems()` (idempotent; re-syncs top of nav stack if `self.item_table` was reassigned), `:closeMenu()` (idempotent), `.item_table`, `.show_parent = self`, `.tab_item_table`, `.page`, `:backToUpperMenu()`, `:switchMenuTab()`, and inherit `:onInput(spec)` / `:closeInputDialog()`.
- **Tap priority (`touchmenu.lua:878-934`):** (1) `checkmark_callback` (updates + stays open) → (2) `tap_input`/`tap_input_func` (closes before `onInput` unless `keep_menu_open`) → (3) `sub_item_table`/`sub_item_table_func` (drill-down if `# > 0`, skips `callback`) → (4) `callback`/`callback_func(self)`: if `checked or checked_func`, stays open and auto-calls `updateItems()` unless `check_callback_updates_menu` or `check_callback_closes_menu`; else if `keep_menu_open`, stays open without auto-refresh; else closes **after** `callback(self)`.
- **Hold priority (`touchmenu.lua:237-249, 936-977`):** disabled items show `help_text_func(self) or help_text` and stay open. Enabled items: (1) `hold_input`/`hold_input_func` (closes first only if `hold_keep_menu_open == false`) → (2) `hold_callback`/`hold_callback_func(self, item)` (closes first only if `hold_keep_menu_open == false`) → (3) `help_text_func(self) or help_text` (no popup if `nil`).
- **Donor note:** `AL/aleph_topbar.lua:332-454` patches `TouchMenu` globally rather than walking it; `KI/kindleui_settings.lua:1169-1323` is a standalone walker.

---

### 10.3 Dedicated BookOrbit Client / Appliance Routing (`BO/`, `KO/`, `KM/`)

#### FileManager drop-out paths & exit actions
- **`Event:new("Home")` → `ReaderUI:onHome()` (`KO/apps/reader/readerui.lua:935-941`):** Triggered by hardware `Home` key (`:551`), Dispatcher `filemanager` (`KO/dispatcher.lua:67`), `ReaderBack:onBack()` (`KM/readerback.lua:172-175`), stacked widget `onHome` daisy-chains (`inputcontainer.lua:410-437`, `touchmenu.lua:1007-1014`, `menu.lua:1460-1468`), and BookOrbit's own `"File browser"` action (`BO/bookorbit_main_menu.lua:458-465`).
- **Direct `onClose() + showFileManager()` paths (bypass `Event:new("Home")`):** stock `ReaderMenu` `filemanager` tab (`KM/readermenu.lua:65-75`) and `ReaderStatus:openFileBrowser()` (`KM/readerstatus.lua:169-173`, end-of-book actions). Leave `ReaderUI:showReader()` failure fallbacks (`readerui.lua:672, 734, 754, 764`) untouched (no active document).
- **Exit-tab actions (`KO/ui/elements/common_exit_menu_table.lua:8-57`):** `restart_koreader` → `UIManager:broadcastEvent(Event:new("Restart"))` (`:21-26`), `sleep` → `UIManager:suspend()` (`:32-39`), `reboot` → `UIManager:askForReboot()` (`:40-48`), `poweroff` → `UIManager:askForPowerOff()` (`:49-57`), `exit` → `UIManager:broadcastEvent(Event:new("Exit"))` (`:15-20`).

#### BookOrbit Home mode & `PluginShare` contract
- **Only two `PluginShare` keys exist in `BO/`:**
  1. `PluginShare.bookorbit_return_home`: cleared in reader `init()` (`BO/main.lua:194-195`), written in `onCloseWidget()` (`:1465-1468`) when `catalog_auto_open == "home" and not self.skip_return_home_once`, consumed within `10s` by FM `onShow()` (`:1395-1405`).
  2. `PluginShare.bookorbit_auto_open_done`: guards once-per-process startup auto-open (`:927-935`).
- **Critical correction:** `bookorbit_skip_return_home_once` is **NOT** a `PluginShare` key — it is an **instance field `bo.skip_return_home_once`** on `ui.bookorbit` (`BO/bookorbit_main_menu.lua:458-465`, `BO/main.lua:1466`).
- `openBookOrbit()` → `browseCatalog(false)` → `openCatalogBrowser()` (`BO/main.lua:1199-1235`) overlays `BookOrbitCatalog` on top of the still-open `ReaderUI` without closing the book. Picking a book routes through `ui:switchDocument(local_path)` (`BO/bookorbit_catalog_download.lua:353-373`), which never emits `Home`.

#### Live per-book **`Sync now`** bridge
- Use **`bo:onBookOrbitSyncBook({ quiet = true, on_done = cb })`** (`BO/main.lua:1262-1281`; mirrors `BO/bookorbit_book_sheet.lua:318-342`), with fallback `Event:new("BookOrbitSyncBook")` — **NOT** `BookOrbitSyncNow` (heavy full-library sweep).
- Passing `quiet = true` suppresses the modal `"Progress was not changed."` notice (`BO/bookorbit_book_sync.lua:206-245`) while still passing `err` to `on_done(err)` (format via `bo:syncErrorLabel(err)`) and preserving conflict prompts.

#### Reversible `client_mode = true` contract
- **Native dispatch order:** `WidgetContainer:handleEvent` (`KO/ui/widget/container/widgetcontainer.lua:80-88, 100-106`) propagates `Event:new("Home")` to child plugins **before** `ReaderUI:onHome()`, so `OrbitReader:onHome()` intercepts cleanly with **zero `ReaderUI` monkeypatching**.
- **Guard order in `OrbitReader:onHome()`:**
  1. Return `false` unless `self.active and self:getSetting("client_mode") and self.ui and self.ui.document`.
  2. Resolve `bo = Bridge.instance(self.ui)`; return `false` if `nil` (never trap the user without BookOrbit).
  3. If `bo.skip_return_home_once or self._allow_filemanager_once`, clear `self._allow_filemanager_once = nil` and return `false`.
  4. **Mandatory repaint unfreeze:** call **`UIManager:setSuspendRepaints(false)`** before returning `true` (avoiding the 2-second repaint freeze + watchdog flash left by stacked `onHome` daisy-chains at `KO/ui/uimanager.lua:166-195`).
  5. Close open Orbit floating UI, invoke `Bridge.openDashboard(self.ui)`, return `true`.
- **Explicit `"KOReader File Browser"` escape:** set **both** `bo.skip_return_home_once = true` (preventing immediate bounce-back when `catalog_auto_open == "home"`) **and** `self._allow_filemanager_once = true` before emitting `Event:new("Home")`.
- Optional instance-level shadow on `ui.status.openFileBrowser` (`KM/readerstatus.lua:169-173`) to route end-of-book `"File browser"` to BookOrbit when `client_mode = true`; never hook `ReaderUI:showFileManager`.

---

### 10.4 Inline Frontlight / Warmth & Quick Device Controls (`KO/`, `AL/`, `OR/`)

#### `Device`, `BasePowerD` & `AndroidPowerD` APIs
- **Capabilities (`KO/device/generic/device.lua:111-114, 373-375, 994-996`):** `hasFrontlight()`, `hasNaturalLight()`, `hasNaturalLightMixer()`, `hasNaturalLightApi()`, `ambientBrightnessLevel()`. (No `hasSeamlessNaturalLight` / `hasLightSensor`.)
- **Brightness (`KO/device/generic/powerd.lua:7-28, 108-167, 210-226, 318-323`):** always **native** `[fl_min, fl_max]`; `isFrontlightOn()`, `frontlightIntensity()`, `setIntensity(v)`, `toggleFrontlight()`, `turnOffFrontlight()`, `turnOnFrontlight()`, `updateResumeFrontlightState()`.
- **Warmth scale asymmetry (`KO/device/generic/powerd.lua:10-12, 38, 169-175, 228-252`):** `fl_warmth_min`/`fl_warmth_max` are native, while `frontlightWarmth()` / `setWarmth(w)` use KOReader's normalized `0..100` scale via `toNativeWarmth(ko)` / `fromNativeWarmth(nat)`.
- **Critical `PowerD` traps:**
  1. `turnOnFrontlight()` silently returns `false` when `fl_intensity == fl_min` (`generic/powerd.lua:159`): `"Off"` MUST call `turnOffFrontlight()` (preserving `fl_intensity`); toggling on when `toggleFrontlight()` fails falls back to `setIntensity(last_nonzero or math.max(fl_min + 1, ...))`.
  2. Always call `powerd:updateResumeFrontlightState()` (`:117-120`) after interactive changes so suspend/resume doesn't revert them.
  3. Step warmth in native units with a wide-range guard (`if delta ~= 0 and fromNativeWarmth(nxt) == cur_ko then nxt = toNativeWarmth(cur_ko + sign) end`) for `fl_warmth_max > 100` (e.g. Android `0..255`).
- **Android / Onyx Boox specifics (`KO/device/android/powerd.lua:4-93`, `KO/device/android/device.lua:85-86, 524-552`):**
  - `hasFrontlight = android.hasLights`, `hasNaturalLight = android.isWarmthDevice` (`android/device.lua:85-86`).
  - `AndroidPowerD` defaults `fl_min = 0, fl_max = 100` scaled by `bright_diff = getScreenMaxBrightness() - getScreenMinBrightness()`, raising `fl_min = math.ceil(min_bright * fl_max / bright_diff)` when `min_bright ~= 0` (`android/powerd.lua:22-31`).
  - `setIntensityHW()` calls `android.enableFrontlightSwitch()` (`:15`); `setWarmthHW()` caches `self.fl_warmth_native` (`:49-52`); on `android.hasStandaloneWarmth()`, `turnOffFrontlightHW()` sets warmth to `fl_warmth_min` and `turnOnFrontlightHW()` restores `fl_warmth_native` and returns `false` unconditionally (`:68-91`) — re-read `powerd:isFrontlightOn()` after toggling rather than trusting return value alone.
  - `Device:showLightDialog()` (`android/device.lua:524-552`) defers `_showLightDialog()` to `nextTick`, opens Android's native Java `LightDialog` (`android.lights.showDialog(...)`), polls `dialogState()`, and on `ALIGHTS_DIALOG_OK` reloads `frontlightIntensityHW()`/`frontlightWarmthHW()` and broadcasts `FrontlightStateChanged`.
- **Quick settings menu entries (`KO/ui/elements/common_settings_menu_table.lua`):** `frontlight` emits `Event:new("ShowFlDialog")` (`:32-39`), `night_mode` emits `ToggleNightMode` (`:259-265`), `network` delegates to `NetworkMgr:getMenuTable` (`:266-269`), `screen_rotation` loads `screen_rotation_menu_table.lua` (`:273`), and `fullscreen` calls `Device:toggleFullscreen()` (`:304-322`).

#### Cleanest reversible hook strategy
- Shadow **`ui.devicelistener.onShowFlDialog`** strictly at the instance level (`KO/apps/reader/readerui.lua:452-456`, `KO/device/devicelistener.lua:59, 196-198`, returning `true` when handled — **never** patch singleton `Device.showLightDialog`).
- Update `OR/orbit_overlay.lua:499-506` to emit `ui:handleEvent(Event:new("ShowFlDialog"))` (falling back to `Device:showLightDialog()` only if `not ui.devicelistener`).
- Wrap both capability probing and runtime writes in `pcall`, falling back to saved stock `onShowFlDialog` / `Device:showLightDialog()`, and include a `"Stock…"` escape pill for Aura One `NaturalLightWidget` / Android native `LightDialog`.

---

### 10.5 Proposed Phase 5B Module Design, Gear Toggles & Smoke-Suite Invariants

| Module | Interface | Hooked Instance Methods |
|---|---|---|
| `orbit_sysmenu.lua` | `OrbitSysMenu.open(ui, plugin, tab)`, `.close(ui)`, `.current(ui)` | *(driven by unified `ui.menu` hook in `main.lua`)* |
| `orbit_frontlight.lua` | `OrbitFrontlight.enable(ui, plugin)`, `.disable(ui)`, `.isEnabled(ui)`, `.open(ui, plugin)`, `.close(ui)` | `ui.devicelistener.onShowFlDialog` |
| `main.lua` | Unified `ui.menu` hook, `OrbitReader:onHome()`, `Bridge.syncBook(ui, opts)` | `ui.menu.{ onTapShowMenu, onSwipeShowMenu, onPressMenu, onShowMenu, onCloseReaderMenu, onRebuildMenu }` (+ optional `ui.status.openFileBrowser`) |

- **`orbit_sysmenu.lua` (3-tab BookOrbit sheet: `Book · Device · System`):**
  - `Book`: title/author header + `← BookOrbit`, `This book`, `Sync now` (`Bridge.syncBook`), curated 1-tap rows (`Typography & Style`, `Table of Contents`, `Bookmarks & Notes`, `Search in Book`, `Document Info`, `Page Browser`, `Book Map`, `Skim Document`, `Autoturn`).
  - `Device`: `Frontlight & Warmth` (when `Device:hasFrontlight()`), `Night Mode`, `Full E Ink Refresh`, `Rotation`, `Wi-Fi`, `SSH Server` (when present), `OrbitReader Settings`.
  - `System`: dynamic paginated drill-down explorer over `ui.menu.tab_item_table` with breadcrumbs, BookOrbit check/radio indicators, `touchmenu_shim` (`updateItems`, `closeMenu`, `.item_table`, `.show_parent = self`, `onInput`), hold-callback/help support, plus explicit `Stock Menu…`, `KOReader File Browser` (sets `bo.skip_return_home_once = true` + `_allow_filemanager_once = true`), `Sleep`, `Restart KOReader`, and `Exit KOReader`.
- **`orbit_frontlight.lua`:** on/off toggle, `[−] value [+]` steppers for brightness and warmth (when `hasNaturalLight()`), quick presets (`Off / Dim / Reading / Bright`), `pcall` fallback, and `Stock…` escape.
- **`main.lua` Gear toggles (`orbitreader.lua`, zero `G_reader_settings` writes):** `sys_menu = true`, `frontlight_card = true`, `client_mode = true`.
- **New `tests/smoke.lua` invariants to enforce before Phase 5B code:**
  1. **Unified `ui.menu` hook ownership & toggle permutations:** toggling `sys_menu` and `config_sheet` in both orders restores exact `rawget` slots on `ui.menu` and `ui.config` with `gsettings_writes == 0`; `sys_menu = true` suppresses `ShowConfigMenu` on tap/swipe/`onPressMenu`; `Stock menu…` sets `_menu_opening` and pairs stock `ConfigDialog` + `TouchMenu`; `onShowMenu(nil, true)` passes straight through to stock; `setUpdateItemTable()` called at most once while `tab_item_table` is non-nil.
  2. **`touchmenu_shim` compatibility:** `checked_func` stays open + auto `updateItems`; `check_callback_updates_menu` / `check_callback_closes_menu`; `keep_menu_open`; non-checkable auto-close after `callback`; `hold_keep_menu_open` default keep-open vs explicit `false`; `hold_callback(shim, item)` 2nd arg; `help_text_func(shim)` returning `nil`; plugin reassigning `shim.item_table` + `updateItems()`; `shim.show_parent == sheet`; `checkmark_callback`; `sub_item_table_func`; `needs_refresh`/`refresh_func`.
  3. **Client-mode & `BookOrbit` home lifecycle:** `OrbitReader:onHome()` runs before `ReaderUI:onHome()`, clears `UIManager:setSuspendRepaints(false)`, routes to `Bridge.openDashboard(ui)` when `client_mode = true` and BookOrbit available; passes through when `client_mode = false`, BookOrbit absent, or `bo.skip_return_home_once == true`; Orbit's `"KOReader File Browser"` escape sets both `bo.skip_return_home_once = true` and `_allow_filemanager_once = true`; `Bridge.syncBook` calls `bo:onBookOrbitSyncBook({ quiet = true, ... })` (single dispatch, fallback `BookOrbitSyncBook`).
  4. **Frontlight & `PowerD` invariants:** `ui.devicelistener.onShowFlDialog` intercepts `ShowFlDialog` (including from `OrbitOverlay` Light pill) without touching `Device.showLightDialog`; Off calls `turnOffFrontlight()` (preserving `fl_intensity`); toggling on when `fl_intensity == fl_min` falls back to non-zero intensity; `updateResumeFrontlightState()` runs on every change; wide-range warmth (`0..255`) avoids stall rounding; throwing `powerd` triggers clean `pcall` fallback to stock `onShowFlDialog`; disabling restores `rawget(ui.devicelistener, "onShowFlDialog") == nil`.

#### Phase 5B implementation notes
- **Icons:** added 5 stroke SVGs (`sync`, `sun`, `refresh`, `power`, `check`) in `orbitreader.koplugin/icons/` using explicit `stroke="#000000"` and `fill="none"`.
- **Unified `ui.menu` ownership (`main.lua`):** consolidated all 6 `ui.menu` shadows (`onTapShowMenu`, `onSwipeShowMenu`, `onPressMenu`, `onShowMenu`, `onCloseReaderMenu`, `onRebuildMenu`) into `self._menu_hook`, removing the split menu shadow from `installConfigSheetHook()`. Toggling `sys_menu` and `config_sheet` in any order keeps exact `rawget` unwind symmetry.
- **Dedicated client routing (`main.lua`):** `OrbitReader:onHome()` clears `UIManager:setSuspendRepaints(false)` before routing to `Bridge.openDashboard(ui)` (returning `false` when `client_mode = false`, BookOrbit is absent, or `bo.skip_return_home_once` / `_allow_filemanager_once` is set). `openFileBrowserEscape()` sets both `bo.skip_return_home_once = true` and `_allow_filemanager_once = true`. `ui.status.openFileBrowser` is shadowed instance-locally while `client_mode = true`.
- **`Bridge.syncBook` (`main.lua`):** invokes `bo:onBookOrbitSyncBook({ quiet = true, on_done = cb })` once (fallback `BookOrbitSyncBook`), displaying a brief `Notification` toast on completion or error via `bo:syncErrorLabel(err)`.
- **Overlay updates (`orbit_overlay.lua`):** Light pill emits `ShowFlDialog` when `ui.devicelistener` exists; `≡ Menu` tap calls `ui.menu:onShowMenu()` directly (works in swipe-only mode); `≡ Menu` hold invokes `plugin:openStockMenu()`.

#### Final v1.0.0 visual cohesion updates
- **Top-hung `OrbitSysMenu` (`orbit_list_ui.lua`, `orbit_sysmenu.lua`):** switched to `anchor = "top"` matching BookOrbit's `MenuSheet` — flush at `y = 0` with `bottom_only = true` (`Theme.RoundedBox` / `Theme.fillBottomRounded`, square top corners, `16 dp` bottom corners, side/bottom firm border without a top border) on narrow viewports (`LW < 700`), and centered at `y = px(24)` on wide viewports (`LW >= 700`). Captures a single `0.62` lightened `backdrop_bb` scrim on open (re-captured only on `onSetDimensions`, freed synchronously on close before `tickAfterNext` BookOrbit snapshots, and full-screen dirtied via `Theme.dirtyUnder(self.ui, nil)`), closes on `north` swipe (ignoring `south`), includes a header search icon button (`header_search`) and close `✕`, and renders rows inside grouped `12 dp` rounded section cards with internal `INK.gb` hairline dividers.
- **Shared `Theme.statusCluster` (`orbit_theme.lua`, `orbit_overlay.lua`, `orbit_sysmenu.lua`):** replaced plain `"Wi-Fi · % · HH:MM"` text with a reusable immutable `HorizontalGroup` matching BookOrbit's header cluster: `orbit.wifi` / `orbit.wifi-off` icon (`15 dp`, dimmed when off), live-painted `Theme.BatteryIcon` (`21×11 dp` rounded outline, `2×4.5 dp` terminal nub, proportional `0..100%` fill bar, and charging tick), regular-weight muted `INK.g4` percentage, and bold primary-ink clock via `datetime.secondsToHour` honoring `twelve_hour_clock` (no middle dots).
- **Non-modal z-order & duplicate-dialog guard (`orbit_sysmenu.lua`, `orbit_list_ui.lua`, `orbit_frontlight.lua`):** removed `modal = true` from `SysMenu`, `OrbitList.Sheet`, and `LightCard` to match stock `TouchMenu`. KOReader's `UIManager:show` (`uimanager.lua:251-265`) inserts non-modal widgets (`SortWidget`, `Menu`, `KeyValuePage`, `FontList`, `PathChooser`, `BookStatusWidget`) *below* any `modal = true` frame on `_window_stack`. With `modal = nil`, child widgets always appear on top immediately. In addition, `OrbitSysMenu` now closes before invoking non-checkable actions without `keep_menu_open`, exposes `:close_callback()` on its `touchmenu_instance` proxy, ignores taps/holds/swipes while not topmost (`_isTopWindow()`), and applies a next-tick re-entrancy lock (`_dispatching_callback`) to block duplicate spawns on rapid or same-tick double-taps.
