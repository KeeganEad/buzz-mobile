/**
 * Generate the mobile emoji dataset from emoji-mart.
 *
 * Desktop's emoji picker, autocomplete, and reaction display names all read
 * `@emoji-mart/data/sets/15/native.json` (see
 * block/buzz-app's `src/bundled/emoji/emoji-mart.ts` and
 * `src/features/messages/reaction-name.ts`). Mobile can't consume the npm package,
 * so this script projects the same source into a trimmed JSON asset that ships
 * with the Flutter app. Same ids, same names, same keywords, same category
 * order — so a `:shortcode:` means the same thing on both clients.
 *
 * The output is committed. Regenerate it after buzz-app bumps emoji-mart:
 * `EMOJI_MART_DATA=<buzz-app>/node_modules/@emoji-mart/data/sets/15/native.json node scripts/generate-emoji-data.mjs`
 */
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const mobileRoot = path.resolve(__dirname, "..");

const DATA_SUBPATH = "@emoji-mart/data/sets/15/native.json";
// The dataset comes from a block/buzz-app checkout's install.
const SOURCE = process.env.EMOJI_MART_DATA;
const OUTPUT = path.join(mobileRoot, "assets/emoji/emoji-data.json");

let raw;
try {
  raw = readFileSync(SOURCE, "utf8");
} catch {
  console.error(
    `Missing emoji-mart data at ${SOURCE ?? "(EMOJI_MART_DATA unset)"}.\n` +
      "Run `pnpm install` in a block/buzz-app checkout, then point\n" +
      "EMOJI_MART_DATA at its copy, so mobile projects the same dataset as\n" +
      "the desktop picker:\n" +
      `  EMOJI_MART_DATA=<buzz-app>/node_modules/${DATA_SUBPATH}`,
  );
  process.exit(1);
}

const data = JSON.parse(raw);

// Category order is emoji-mart's own, which is the order desktop's picker
// renders. Preserve it verbatim rather than re-sorting.
const categories = data.categories.map((category) => ({
  id: category.id,
  emoji: category.emojis.filter((id) => {
    const entry = data.emojis[id];
    return Boolean(entry?.skins?.some((skin) => skin.native));
  }),
}));

// Keys are deliberately short (`n`/`u`/`k`) — the map is ~1.9k entries and the
// asset ships in the app bundle.
const emoji = {};
for (const category of categories) {
  for (const id of category.emoji) {
    const entry = data.emojis[id];
    emoji[id] = {
      n: entry.name,
      // Keep every skin variation. The app flattens these into selectable
      // tiles and maps every glyph back to this desktop-identical shortcode.
      u: entry.skins.map((skin) => skin.native).filter(Boolean),
      k: entry.keywords ?? [],
    };
  }
}

const payload = { categories, emoji };

mkdirSync(path.dirname(OUTPUT), { recursive: true });
// Trailing newline keeps the file diff-friendly; no indentation because the
// asset is machine-read only and indentation would roughly double its size.
writeFileSync(OUTPUT, `${JSON.stringify(payload)}\n`, "utf8");

console.log(
  `Wrote ${path.relative(mobileRoot, OUTPUT)} — ` +
    `${categories.length} categories, ${Object.keys(emoji).length} emoji.`,
);
