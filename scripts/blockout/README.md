# Blockout reference kit

Tools for the Shots port (`app/docs/shots/`). Nothing here ships in the app.

| File | What it does |
|---|---|
| `fetch.sh` | Clones Blockout at `3f2d056`, the commit PrevisCore is translated from, and prints the path. Use it as `BLOCKOUT_DIR`. |
| `extract.ts` | Writes the content resources (`motions.v1.json`, `assets.v1.json`, the two catalogs). |
| `parts.ts` | Runs Blockout's own builders against a recording stand-in for three.js and writes `parts.v1.json`: the starter static assets as flat `PartSpec` records. Fails on a shape `PartShape` cannot express; a tapered cylinder (the tree trunk) becomes a cylinder of the mean radius and is reported. |

```bash
export BLOCKOUT_DIR=$(scripts/blockout/fetch.sh)
bun run scripts/blockout/extract.ts "$TMPDIR/shots-content"
# parts.v1.json, for the starter static assets listed in app/docs/shots/README.md:
bun run scripts/blockout/parts.ts "$TMPDIR/parts.v1.json" vehicle.sedan vehicle.bus furniture.bed furniture.couch \
  furniture.chair furniture.diningTable furniture.desk furniture.door furniture.window prim.cube prim.cylinder \
  prim.wall prim.stairs prim.ramp prop.tree
```

The Blockout checkout is reference material. Read it and import its engine modules by path. Never run `npm`,
its package scripts or its app from it.

The four content files (`motions.v1.json`, `assets.v1.json`, `camera-moves.catalog.v1.json`,
`action-presets.catalog.v1.json`) are copied unchanged into `app/PrevisCore/Sources/PrevisCore/Resources/`.

Licensing: the extracted data is an Apache-2.0 derivative of Blockout. See `LICENSE` and
`NOTICE` (Sam Wasserman).
