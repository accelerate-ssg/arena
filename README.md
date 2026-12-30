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
  or which nodes a file produced. When a rebind chains an origin (`objSet` on an
  existing key or `arrSet`, old and new value both with an origin, the two
  differing), the new origin also records the node it replaced: `replacedNode(id)`
  returns it, and `valueHistory(id)` yields `id`, the node it replaced, the one
  that replaced, and so on. Nodes are never freed, so each step still reads as it
  was; a Markdown string replaced by its HTML stays one step back. No other write
  records a replaced node. Neither proc records an access.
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

# Load a file under its origin; every node it creates remembers where it came from.
arena.pushOrigin(arena.registerOrigin(sfJson, "content/about.json"))
let page = arena.loadJson("""{"title": "About", "tags": ["a", "b"]}""")
arena.popOrigin()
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

### Visiting values while loading JSON

`loadJson(arena, data, visitor)` builds the same tree, with the same node ids,
and tells the visitor about each value as the text is parsed, so a caller can
test values on their path or text without walking the tree again. The visitor
is any type with these four procs, resolved at compile time:

```nim
type DraftFinder = object
  path: string
  marks: seq[int]
  drafts: seq[NodeId]

proc enterKey(v: var DraftFinder, key: openArray[char]) =
  v.marks.add(v.path.len)
  v.path.add('.')
  for c in key: v.path.add(c)

proc enterIndex(v: var DraftFinder, index: int) =
  v.marks.add(v.path.len)
  v.path.add("[" & $index & "]")

proc leave(v: var DraftFinder) =
  v.path.setLen(v.marks.pop())

proc scalar(v: var DraftFinder, arena: var Arena, node: NodeId) =
  if v.path.endsWith(".status") and arena.kind(node) == nkString and
      arena.getStr(node) == "draft":
    v.drafts.add(node)

var finder: DraftFinder
let posts = arena.loadJson("""[{"status": "draft"}, {"status": "live"}]""", finder)
```

`enterKey` and `enterIndex` come before a value is parsed, `leave` once it is
complete, and `scalar` right after a scalar node is created (a top-level scalar
gets `scalar` alone). Values arrive in document order: both values of a
repeated key are visited, though only the last is kept. A number too big for its
type is visited as the string node it becomes. On a parse error the visitor has
already seen the events before it, so buffer what you collect if you need all or
nothing. The plain `loadJson` uses a visitor whose procs are empty, and costs
what it did.

## Modules

All are re-exported by `import arena_context_store`.

| Module | Contents |
| --- | --- |
| `types` | `Arena`, `NodeId`, node and origin types, `initArena` |
| `nodes` | scalar nodes: `newStr`, `getInt`, `setBool`, `kind`, … |
| `arrays`, `objects` | containers: `newArr`, `arrPush`, `newObj`, `objGet`, `objSet`, … |
| `api` | idiomatic operators: `[]`, `len`, `set`, `add`, `items`, `pairs` |
| `string_heap` | string storage with a free list |
| `origins` | sources, origins, `pushOrigin`, `originHistory`, `replacedNode`, `valueHistory`, `nodesFrom` |
| `tracking` | consumers and access records: `pushConsumer`, `readSet`, `clearTracking` |
| `invalidation` | `invalidatedBy`: consumers affected by writes |
| `loader_json` | `loadJson` from JSON text, with or without a visitor, `toJson`, `fromJson` |
| `serialize` | `saveArena`, `loadArena` |
| `subtree` | `copySubtree` between arenas, key comparison |

[CHANGELOG.md](CHANGELOG.md) has what changed.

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
