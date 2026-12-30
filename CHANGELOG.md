# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.3.0] - 2026-12-30

### Added

- `loadJson(arena, data, visitor)`: builds the same tree as `loadJson(arena,
  data)` and calls the visitor's `enterKey`, `enterIndex`, `leave` and `scalar`
  for each value while the text is parsed, in document order. The procs are
  resolved at compile time; the plain `loadJson` passes empty ones and is as
  fast as before.
- `Origin.replaced`, `replacedNode(arena, id)` and `valueHistory(arena, id)`:
  a rebind that chains an origin (`objSet` on an existing key, `arrSet`, when
  old and new value both have an origin and the two differ) records the node it
  replaced, so the earlier values of a key or index stay reachable.
  `registerOrigin` takes it as an optional last parameter.

### Changed

- **Breaking:** the saved layout of `saveArena` changed (`Origin` grew a
  field): `ArenaCacheVersion` is now 4, and arenas saved by an older version
  are rejected by `loadArena` with `ArenaCacheError`.

### Removed

- **Breaking:** the loader registry. `registerLoader`, `load`, `loadFormat`,
  `jsonLoader`, `registerJsonLoader`, the types `LoadProc` and `LoaderEntry`,
  the field `Arena.loaders` and the module `arena_context_store/loader` are
  gone. Load JSON with `loadJson`, pushing an origin around it with
  `registerOrigin` and `pushOrigin`/`popOrigin` to tag the nodes. The saved
  layout of `saveArena` does not change: the registry was never saved.
- **Breaking:** `reserve(arena, ...)` and `resetArena(arena)`, added in 0.2.0.
- `plan.md`, the original design document. The README replaces it.

## [0.2.0] - 2026-12-21

### Changed

- `clearTracking(consumerId)` no longer scans the access log. It notes where
  the consumer's records end, and the next query or save removes the records
  of every cleared consumer in one pass. Clearing each page before rendering
  it made a build quadratic in its number of pages: on an 1,800-page site it
  took 40% of the time.
- `arena.tracking.accesses`, the raw field, can therefore hold records of
  consumers that have been cleared. `accesses(arena)` and the other queries
  leave them out, as before. To empty the log, call `clearTracking(arena)`
  rather than shortening the field.
- `saveArena` writes each buffer as one block of memory instead of field by
  field, and `loadArena` reads it the same way. The file depends on the memory
  layout of the program that wrote it. The header describes that layout, and a
  program with another one rejects the file with `ArenaCacheError`.
  `ArenaCacheVersion` is 2, so caches from earlier versions are rejected too.
- `objGet`, `objSet`, `objHas` and `objDelete` find a key of a wide object
  through a hash index instead of scanning every entry. An object gets an
  index once it grows past `KeyIndexThreshold` entries (16; build with
  `-d:KeyIndexThreshold=N` for another value) and keeps it. Binding 16,000
  content files in one directory object, two lookups and a set per file,
  cost 28–86 µs per file and now costs 0.2–0.3 µs. Smaller objects are still
  searched linearly. Entry order, results and the access records are
  unchanged.
- The index lives in a new buffer, `Arena.keyIndex`, which `saveArena` writes
  with the others. `ArenaCacheVersion` is 3, so caches from version 2 are
  rejected and regenerated.
- The unused object field `Node.trieOffset` is now `Node.indexOffset`: the
  offset of the object's index, or 0 for none.
- `toJson` reads each node once, straight from the buffers, and creates each
  container at its final size: about 30% faster on a 10,000-node tree. It
  records one read per node, where a scalar used to be recorded twice, and
  still records both a read and an iterate for each array and object.
- `jsonLoader` builds the arena from the parser's tokens, without a
  `JsonNode` tree in between: about 30% faster. A container's node is now
  created when it closes, so its children have lower ids than it does.
- `recordAccess` is inlined into the procs that call it.
- `copySubtree` copies strings and keys from one string heap straight into
  the other and appends each key without searching for it: about half the
  time on a 10,000-node tree.
- `loadJson` keeps the keys of open objects in one scratch buffer and builds
  objects of up to `KeyIndexThreshold` distinct keys without the duplicate
  search: about 12% faster on the same tree.
- `newObj`, `newArr` and `arrPush` reserve and grow their slots in one step,
  and `allocString` writes each new region once. Building through `fromJson`
  is about 25% faster, and `arrPush` on a growing array about 40%.
- With clang on arm64, `objects.nim` is compiled with `-mno-outline`. The
  machine outliner shared code between the `objSet` variants through calls
  that landed in their hot path. No other module or compiler is affected.

### Added

- `invalidatedBy(arena, writerIds)` takes a set of writers and returns the
  union of what `invalidatedBy(arena, w)` returns for each: a writer is left
  out only of the effect of its own writes. It passes over the log twice
  however many writers there are, where one query per writer passes twice
  each: with 50 changed files and a million records, 6 ms instead of 320 ms.
- `loadJson(arena, data)` parses JSON text into a new subtree, the same one
  `fromJson(parseJson(data))` builds, and raises `JsonParsingError` for what
  `parseJson` rejects. The nodes created before an error stay in the arena,
  unreachable; parse into a scratch arena for all or nothing.
- `strEquals(id, s)` and `strEquals(a, aId, b, bId)` compare string nodes
  in the heap instead of copying them out, as `getStr(id) == s` does. They
  record what `getStr` records, on each side of a comparison across arenas.
- `keyEquals(obj, index, key)` answers what `objGetKey(obj, index) == key`
  answers, with the same bounds error and record, without copying the key.
- `sameKeys(a, aObj, b, bObj)` says whether two objects, in one arena or
  two, have the same keys in the same order. It records an iterate of each.
- `copySubtree(dst, src, id)` copies a subtree of one arena into another.
  The new nodes take `dst`'s current origin and are recorded as writes,
  exactly as building the same tree by hand would; nothing is recorded in
  `src`. Copying within one arena raises `ValueError`.
- `keyHash(key)`, the 32-bit hash the key index uses (FNV-1a with a final
  mix). It is written into the cache, so it is the same in every build;
  changing it requires a new `ArenaCacheVersion`.
- `newStr`, `objSet` and `allocString` overloads that take `openArray[char]`,
  so a string or key can be created from a slice of a buffer without a
  temporary `string`. The slice may lie in the arena's own string heap.
- `objSetNew(obj, key, val)` appends a key known to be absent without
  searching for it. It writes the same record, growth and key index as
  `objSet` does for a new key. Giving it a key the object already holds
  leaves the key in twice; builds without `-d:release` or `-d:danger` check
  and raise `AssertionDefect`.
- `reserve(arena, nodes, strings, entries, children)` makes room in the
  buffers ahead of time, each amount in addition to what the arena holds.
- `resetArena(arena)` empties an arena for reuse and keeps the memory of its
  buffers, its loaders and whether tracking is on. Every id handed out
  before is invalid afterwards.

### Fixed

- `jsonLoader` pops its origin when the text does not parse. It used to
  leave the origin on the stack, tagging whatever was created next.

## [0.1.2] - 2026-11-24

### Added

- `objDelete(obj, key)` removes a key from an object, keeping the order of
  the rest. It records a write on the removed slot and on every slot that
  moves down, so readers of those edges and every iterator of the object
  invalidate. An absent key returns false and records nothing.

## [0.1.1] - 2026-09-08

### Fixed

- `clearTracking(consumerId)` no longer goes quadratic: it removed
  records with per-element `seq.delete`, shifting the tail once per
  removed record. Called once per content file against a growing access
  log, this dominated large builds (98% of load-phase CPU on a
  3,200-file site). Now a single-pass compaction.

## [0.1.0] - 2026-08-25

First tagged release. The arena context store holds a static site generator's
build context in flat arena buffers, recording where every value came from and
which consumer read it, so an incremental rebuild can tell exactly what a change
made stale.

### Added

- A whole context tree — null, bool, int, float, string, array and object — held
  in a handful of flat, growable buffers instead of a graph of heap-allocated
  objects, with every value addressed by a `NodeId` that indexes the node table
  directly and is never reused, so ids held in dependency records or in a saved
  cache stay valid for the life of the arena.
- One byte heap shared by strings and object keys, stored null-terminated and
  allocated with roughly double the needed capacity, so an edit that still fits
  is written in place while an edit that overflows relocates the string and
  returns the old region to an offset-sorted free list that later allocations
  draw on, first fit, before growing the heap.
- Object entries and array child ids in shared growable buffers, with keys found
  by linear scan, capacity doubled and contents relocated on overflow,
  positional access to an object's keys and values, and iterators over array
  items, object keys and object pairs.
- In-place scalar mutation with `setBool`, `setInt`, `setFloat` and `setStr`,
  and single-slot rebinding with `arrSet`, so updating a value keeps the
  `NodeId` that other nodes, dependency records and caches already point at.
- A Nim-facing facade over the primitives — `[]` for object keys and array
  indices, `len`, `set`, `add`, and `items`/`pairs` iterators. Reads, the
  bracket operators and every iterator take an immutable `Arena` and only
  creation and mutation require `var`, so a template engine can render from a
  read-only view of the context.
- Lookup semantics template engines expect: a missing object key, and an
  out-of-range or negative `arrGetOrMiss` index, yield `InvalidNodeId` rather
  than raising. A wrong-kind access instead raises `ValueError` — a real raise
  rather than an assert, so kind confusion still fails loudly in a release build
  — as does `len` on a scalar, while an out-of-range `arrGet`, `arrSet` or
  positional entry access raises `IndexDefect`.
- Origin tagging: a node created while an origin is pushed records the source
  format, an interned source path and a byte offset, and a push/pop origin stack
  lets a loader attribute a whole file's tree without touching each node
  individually. Nodes created outside any pushed origin carry no origin.
- Overwrite chaining: rebinding an object key or array slot with a value from a
  different source chains the new origin to the one it replaced, so
  `originHistory` and `originDepth` report how a slot came to hold what it
  holds, while `findSource` and `nodesFrom` invert the tagging to list the nodes
  a source file currently owns — judged by current origin, so a node since
  overwritten from elsewhere no longer counts as that file's.
- An access log recording reads, iterations and writes against the consumer id
  on top of the consumer stack, and nothing at all while no consumer is pushed,
  with `readSet`, `iterateSet` and `writeSet` answering per consumer. It lives
  behind a reference so recording works through an immutable arena,
  `clearTracking` drops the records of one consumer or of all of them before a
  re-run, and setting `Arena.tracking` to nil switches recording off for a full
  build where nothing will consume it.
- Edge-precise accesses, distinguishing a read of a node's own value from the
  traversal of a single container edge, and recording length checks, key
  listings, presence checks and missed lookups as a dependency on the
  container's whole edge set. A consumer that read `site.title` therefore
  depends on the two edges it traversed and the string it landed on, not on
  everything bound in the objects it passed through.
- `invalidatedBy`, answering the incremental-rebuild question — given what one
  writer changed, which consumers now hold stale output — by indexing the small
  write set and scanning the log once, either over an explicit list of write
  records or over everything a named writer has written since its records were
  cleared. Because a consumer records every edge along the paths it traversed,
  rebinding a whole subtree at one edge reaches that subtree's deep readers with
  no transitive walk.
- `retireSubtree`, marking every node and container edge of a subtree being
  replaced wholesale as written, so a consumer that reached one of those nodes
  through a handle it held directly, rather than through an edge from an
  ancestor, is invalidated along with everyone else.
- A loader registry dispatching file content by extension suffix, matched
  case-insensitively, or by explicit format name, raising `ValueError` when
  nothing is registered for either. A JSON loader comes with it, installed by
  `registerJsonLoader`, tagging everything it builds with the file's origin;
  `fromJson` and `toJson` convert individual `JsonNode` values at a boundary.
- `saveArena` and `loadArena`, moving a whole arena — nodes, the string heap and
  its free list, entries, children, sources and origins — through a versioned
  binary stream written field by field, so the file does not depend on Nim's
  in-memory layout. It remains a machine-local cache in native byte order, and a
  wrong magic number or version is rejected with `ArenaCacheError` rather than
  migrated. The access log travels with the data, so a cold process that loads a
  previous build's arena can answer invalidation queries about it, while the
  loader registry and the origin and consumer stacks do not persist.
- A benchmark suite, run with `nimble bench`, measuring the arena against
  `JsonNode` on a site-shaped workload — building, deep and indexed reads,
  iteration, wide-object key scans from 8 to 512 keys, writes, tracking in each
  of its three states, the invalidation query at dev-server scale and the
  `toJson` boundary — and reporting how much memory each buffer occupies.
- A test suite of eleven files, run by `run_tests.sh`, covering the string heap,
  arrays, objects, the Nim-facing API, origins, access tracking, invalidation,
  the loader registry, serialization round trips and end-to-end scenarios.
