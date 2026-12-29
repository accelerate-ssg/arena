# arena_context_store

A flat, arena-allocated data store for structured build data, made for
[acc](https://github.com/accelerate-ssg/acc), the Accelerate static site generator.

A site generator moves page metadata, site configuration and content between
stages: loading files, running scripts, rendering templates. Instead of a tree
of heap objects such as Nim's `JsonNode`, this package keeps that data in a few
contiguous buffers that are indexed by `NodeId` (a distinct `uint32`). That gives three things:

- **Cheap persistence.** `saveArena` and `loadArena` write and read the buffers
  as whole blocks, so build state can be cached between runs.
- **Provenance.** Every node records the origin it came from (source file, format, offset),
  and overwrites chain to the previous origin. You can ask what a node came from,
  or which nodes a file produced.
- **Dependency tracking for incremental builds.** Push a consumer id (a page render,
  a script) and the arena records each node it reads, iterates or writes.
  `invalidatedBy` then tells you which consumers a set of writes affects.

## Data model

Nodes are null, bool, int, float, string, array or object. Strings live in one
string heap. Array children and object entries live in their own buffers.
Objects keep insertion order. Wide objects (more than `KeyIndexThreshold` keys, 16 by default)
get a hash index for key lookup.

## Example

```nim
import std/[json, sets]
import arena_context_store

var arena = initArena()
arena.registerJsonLoader()

# Load a file; every node it creates remembers where it came from.
let page = arena.load("content/about.json", """{"title": "About", "tags": ["a", "b"]}""")
echo arena.getStr(arena[page, "title"])      # About
echo arena.len(arena[page, "tags"])          # 2
echo arena.getSourcePath(arena.getOrigin(arena.getNodeOrigin(page)).sourceId)

# Build nodes directly.
let site = arena.newObj()
arena.set(site, "name", arena.newStr("My site"))

# Record what a consumer (say, a page render) reads.
arena.pushConsumer(1)
discard arena.getStr(arena[site, "name"])
arena.popConsumer()

# A later writer changes the value; find the consumers that must re-run.
arena.pushConsumer(2)
arena.setStr(arena[site, "name"], "Renamed")
arena.popConsumer()
echo arena.invalidatedBy(2'u32)              # {1}

echo arena.toJson(site)
```

## Modules

All are re-exported by `import arena_context_store`.

| Module | Contents |
| --- | --- |
| `types` | `Arena`, `NodeId`, node and origin types, `initArena` |
| `nodes` | scalar nodes: `newStr`, `getInt`, `setBool`, `kind`, … |
| `arrays`, `objects` | containers: `newArr`, `arrPush`, `newObj`, `objGet`, `objSet`, … |
| `api` | idiomatic operators: `[]`, `len`, `set`, `add`, `items`, `pairs` |
| `string_heap` | string storage with a free list |
| `origins` | sources, origins, `pushOrigin`, `originHistory`, `nodesFrom` |
| `tracking` | consumers and access records: `pushConsumer`, `readSet`, `clearTracking` |
| `invalidation` | `invalidatedBy`: consumers affected by writes |
| `loader`, `loader_json` | loader registry by extension or format, JSON loader, `toJson`, `fromJson` |
| `serialize` | `saveArena`, `loadArena` |
| `subtree` | `copySubtree` between arenas, key comparison |

[plan.md](plan.md) has the full design and [CHANGELOG.md](CHANGELOG.md) has what changed.

## Development

Requires Nim 2.0 or later. CI uses 2.4.4.

```bash
./run_tests.sh
```

CI runs each `tests/test_*.nim` with `nim c -r -d:release -p:src --threads:on --mm:orc`
on Linux, macOS (arm64 and x86) and Windows, and builds the benchmarks.

```bash
nimble bench
```

## License

MIT
