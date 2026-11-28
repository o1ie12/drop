# Drop

One SAT word or math concept a day, from your Mac's menu bar.

Click the drop in the menu bar to see today's card: a word with its meaning, an example and a tip, or a math rule with a worked example. Tap **Knew it** or **Didn't know**. Misses come back 3 days later. The drop is filled until you've looked at today's card.

The window shows your streak, how often you knew words vs math, the last 30 days, the review list and settings (mix, appearance, accent, a daily reminder, open at login).

## Drops file

The cards live in a plain text file, `~/Downloads/claude/drops.md` by default:

```
## word: corroborate
meaning: to support or confirm with evidence
example: The new data corroborate the researcher's earlier claim.
tip: Its opposite is "undermine."

## math: Circle equation
rule: (x - h)² + (y - k)² = r²
example: (x - 3)² + (y + 2)² = 16 has center (3, -2) and radius 4.
```

The app shows how many new cards are left and warns when fewer than 7 remain. Use another file with:

```sh
defaults write io.github.o1ie12.drop dropsPath ~/path/to/drops.md
```

Private: everything stays on your Mac. No network connections.

## Build

Needs Xcode Command Line Tools (`xcode-select --install`). Requires macOS 14 or later.

```sh
./build.sh             # builds build/Drop.app
./build.sh --install   # builds and installs into /Applications
```

## License

MIT
