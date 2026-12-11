# Starboard

A keyboard app switcher for macOS: hold the right Command key and press a letter to jump to an app.

<img src="docs/overlay.jpg" width="640" alt="Starboard overlay listing apps by letter">

## Keys

| Keys | Action |
| --- | --- |
| Right ⌘ + letter | Focus the running app whose name starts with that letter. Apps you have used before get launched if they are not running. |
| Same letter again | Cycle the front app's windows. With one window, move to the next app sharing the letter, otherwise hide the app. |
| Right ⌘ + right ⇧ + letter | Cycle between apps sharing the letter. |
| Right ⌘ + ⌥ + letter | Pin that letter to the front app. Repeat to unpin. |
| Right ⌘ + 1-9 | Focus that window of the front app, numbered in creation order. |

Holding right Command shows an overlay with the key map and the front app's numbered windows. Apps sharing a letter are ordered by how often you use them.

## Install

Requires macOS 14 or later and Xcode (or the Command Line Tools: `xcode-select --install`).

```sh
git clone https://github.com/noaahh/starboard.git
cd starboard
./scripts/create-signing-cert.sh   # once per Mac, see Permissions
./scripts/bundle.sh --install      # builds and copies Starboard.app to /Applications
open /Applications/Starboard.app
```

Starboard lives in the menu bar (⌘), where you can enable Launch at Login. To update, `git pull` and run `./scripts/bundle.sh --install` again.

## Permissions

Switching apps needs no permissions. Window cycling and numbered windows need Accessibility, which macOS asks for on first use.

macOS ties that grant to the app's code signature. `create-signing-cert.sh` creates a self-signed "Starboard Local Signing" identity in your login keychain so the grant survives rebuilds. Without it the app is ad-hoc signed and the grant has to be renewed after every build.

## Development

```sh
swift build
swift run Starboard --selftest
STARBOARD_DEBUG=1 dist/Starboard.app/Contents/MacOS/Starboard   # debug log on stderr
```

## License

[MIT](LICENSE)
