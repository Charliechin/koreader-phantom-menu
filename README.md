# Phantom Menu: an Atlus-style sleep screen for KOReader

A KOReader user patch that turns the sleep screen into a stylized game-menu screen, inspired by the
menus of Atlus games like Persona: black speed rays, a jagged splash, your book's cover pinned at an
angle, a ransom-note title, a tilted calendar card, and a slanted menu with your reading progress.

<p align="center"><img src="screenshots/preview.png" width="420" alt="Phantom menu sleep screen preview"></p>

Everything on it comes from the book that is open when the device goes to sleep:

| On screen | Comes from |
|---|---|
| Ransom-note title | the book's title (text in parentheses is dropped; long titles wrap to up to 3 lines) |
| Tilted cover and the art texture behind it | the book's cover |
| Menu: *Resume · Progress · Time* | current page, percentage read, and time left from KOReader's reading statistics |
| Last menu row | *Series · Book n* when the book has a series, otherwise *Author* |
| Calendar card | today's date, weekday, and time of day (*Morning*, *Afternoon*, *Late night*, …) |
| Bottom ticker | author and series |

The scraps and splash are seeded from the title, so each book always gets the same layout.

## Install

1. Copy `2-phantom-menu-screensaver.lua` into the `patches/` folder of your KOReader installation
   (on a Kindle: `koreader/patches/`; create the folder if it does not exist).
2. Restart KOReader.
3. Enable it in **Settings → Screen → Sleep screen → Wallpaper → Show phantom menu on sleep screen**.

Tested on KOReader v2026.07.2 on a Kindle Paperwhite (1236 × 1648). The layout is designed at that
size and scales to other screens.

## Colour themes
On a colour e-ink screen (Kaleido, Gallery 3, ...) the screen can be drawn in the colours of the
Persona games. Pick one in **Settings → Screen → Sleep screen → Wallpaper → Phantom menu theme**:

| Theme | Colours |
| --- | --- |
| Classic (default) | black and white, as before |
| Persona 3 | navy and electric blue |
| Persona 4 | black and yellow |
| Persona 5 | black, red and white |

The book cover stays in its own colours. Colour themes need a colour screen with colour rendering
enabled (**Settings → Screen → Colour**); on any other screen the classic look is used whatever theme is picked.
The palettes are the `THEMES` table at the top of the patch, so adding or tweaking one is a few lines.

## Behaviour

- **Only inside a book.** The screen needs a book to draw from; when the device sleeps from the file
  browser, KOReader's normal sleep screen is shown instead.
- **Safe fallback.** If drawing fails for any reason, the patch logs a warning to `crash.log`
  (`Phantom menu: failed to draw …`) and falls back to the normal sleep screen.
- **Night mode.** The screen looks the same with night mode on or off.
- **Books without a cover** get the splash and menu without the cover card.

## How it works

KOReader has no arbitrary-angle rotation or polygon drawing, so the patch carries small helpers for
both: a scanline polygon filler and a rotated blit with optional masks. The whole screen is drawn into
an offscreen buffer (8-bit greyscale, or 32-bit colour for the colour themes) and copied to the screen in one go. Ransom letters use a few fonts bundled
with KOReader (Noto Sans, Noto Serif, Droid Sans Mono) at three sizes, which keeps KOReader's font
cache small.

## Uninstall

Pick another sleep screen in the same menu, and delete the file from `patches/` (or rename it to end in
`.disabled`).

## Credits

An original layout drawing on the visual language of Atlus game menus. It is not affiliated with or
endorsed by Atlus or SEGA, and it contains no assets from their games. The preview shows a sample book
cover, which belongs to its publisher.
