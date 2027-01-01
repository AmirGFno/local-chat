# Third-party notices

L Chat bundles third-party artwork and libraries. This file lists what ships with
the app and its licence, so the required credits travel with the code.

## Bundled avatars (`app/assets/avatars/`, `server/web/avatars/`)

The 50 avatar pictures are rendered once from [DiceBear](https://www.dicebear.com)
styles by `scripts/avatars/generate-avatars.js` and committed as PNG files, so
building and running the app needs no network, npm package or CDN.

| Style | Creator | Licence | Source |
|-------|---------|---------|--------|
| Avataaars | Pablo Stanley | Free for personal and commercial use | https://avataaars.com/ |
| Lorelei | Lisa Wischofsky | CC0 1.0 | https://www.figma.com/community/file/1198749693280469639 |
| Adventurer | Lisa Wischofsky | CC BY 4.0 | https://www.figma.com/community/file/1184595184137881796 |
| Bottts | Pablo Stanley | Free for personal and commercial use | https://bottts.com/ |
| Thumbs | DiceBear | CC0 1.0 | https://www.dicebear.com |
| Avatar Illustration System (micah) | Micah Lanier | CC BY 4.0 | https://www.figma.com/community/file/829741575478342595 |

### Attribution (CC BY 4.0)

- **Adventurer** by Lisa Wischofsky — CC BY 4.0
  (https://creativecommons.org/licenses/by/4.0/), source:
  https://www.figma.com/community/file/1184595184137881796
- **Avatar Illustration System** by Micah Lanier — CC BY 4.0
  (https://creativecommons.org/licenses/by/4.0/), source:
  https://www.figma.com/community/file/829741575478342595

The CC0 styles (Lorelei, Thumbs) need no attribution and are credited above
voluntarily.

## Build-time tools (not shipped in the app)

- [DiceBear](https://github.com/dicebear/dicebear) (`@dicebear/core`,
  `@dicebear/collection`) — MIT.
- [@resvg/resvg-js](https://github.com/thx/resvg-js) — MPL-2.0. Used only while
  generating the PNGs.

## App dependencies

Flutter/Dart packages and their licences are listed by `flutter pub deps` and
`flutter licenses`; the Android and Windows builds include the corresponding
licence files of the plugins they compile. The bundled Node.js host ships
`ws` (MIT) and the portable Node.js runtime (MIT) next to the app.
