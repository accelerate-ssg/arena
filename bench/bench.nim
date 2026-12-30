## Performance benchmarks for the arena context store.
##
## Run with:  nimble bench
## (or:  nim c -r -d:release --mm:orc --hints:off bench/bench.nim)
##
## Most benchmarks come in arena/JsonNode pairs, since JsonNode is what
## the arena replaces in acc. Workloads are shaped like a real site
## context: a config object plus a posts collection with typical
## frontmatter fields. Each benchmark runs its body several times and
## reports the best trial, so numbers are close to the machine's actual
## capability rather than an average over scheduler noise.

import std/[monotimes, times, json, strutils, strformat, random, tables, sets, os, streams]
import arena_context_store

# ─── Harness ─────────────────────────────────────────────────────────

var sink: int64  ## accumulated by benchmarks so work cannot be optimized away

type Row = tuple[name: string, nsPerOp: float]
var rows: seq[Row]
var section = ""

proc heading(title: string) =
  section = title

template bench(name: string, ops: int, body: untyped) =
  block:
    body  # warmup
    var best = int64.high
    for trial in 0 ..< 5:
      let start = getMonoTime()
      body
      let elapsed = (getMonoTime() - start).inNanoseconds
      if elapsed < best: best = elapsed
    if section.len > 0:
      rows.add((("── " & section), NaN))
      section = ""
    rows.add((name, best.float / ops.float))

proc fmt(ns: float): string =
  if ns != ns: ""  # NaN → section row
  elif ns >= 1_000_000: &"{ns / 1_000_000:>10.2f} ms"
  elif ns >= 1_000: &"{ns / 1_000:>10.2f} µs"
  else: &"{ns:>10.1f} ns"

proc report() =
  echo ""
  echo &"""{"benchmark":<58}{"per op":>13}"""
  echo repeat("─", 71)
  for (name, ns) in rows:
    if ns != ns:
      echo name
    else:
      echo &"  {name:<56}{fmt(ns):>13}"
  echo ""
  echo "(sink: ", sink, ")"

# ─── Workload data ───────────────────────────────────────────────────

proc siteJson(posts: int): JsonNode =
  ## A context shaped like a real site: config plus a posts collection.
  var rng = initRand(42)
  result = %*{
    "site": {
      "name": "Benchmark Site",
      "domains": ["bench.example", "www.bench.example"],
      "deep": {"a": {"b": {"c": {"d": "bottom"}}}},
    }
  }
  var list = newJArray()
  for i in 0 ..< posts:
    list.add(%*{
      "slug": "post-" & $i,
      "title": "Post number " & $i,
      "date": "2026-08-" & $(1 + rng.rand(27)),
      "order": i,
      "published": rng.rand(1.0) > 0.1,
      "tags": ["alpha", "tag-" & $rng.rand(9)],
      "body": repeat("Lorem ipsum dolor sit amet. ", 8),
    })
  result["posts"] = list

let doc1k = siteJson(1000)

proc arenaFrom(j: JsonNode): (Arena, NodeId) =
  var arena = initArena()
  let root = arena.fromJson(j)
  (arena, root)

# ═══ Build ═══════════════════════════════════════════════════════════

heading "Build (1000-post site)"

bench "arena fromJson", 10:
  for i in 0 ..< 10:
    var arena = initArena()
    sink += int64(arena.fromJson(doc1k))

bench "JsonNode deep copy (baseline)", 10:
  for i in 0 ..< 10:
    let copied {.used.} = doc1k.copy()
    sink += copied["posts"].len

bench "arena direct build, 10k int nodes", 10_000:
  var arena = initArena()
  let arr = arena.newArr(initialCap = 16)
  for i in 0 ..< 10_000:
    arena.arrPush(arr, arena.newInt(i))
  sink += arena.nodeCount

bench "JsonNode direct build, 10k ints (baseline)", 10_000:
  var arr = newJArray()
  for i in 0 ..< 10_000:
    arr.add(newJInt(i))
  sink += arr.len

# ═══ Reads ═══════════════════════════════════════════════════════════

heading "Reads"

block:
  var (arena, root) = arenaFrom(doc1k)
  arena.tracking = nil

  bench "arena deep get, 5 levels (site.deep.a.b.c.d)", 1_000_000:
    for i in 0 ..< 1_000_000:
      var n = arena.objGet(root, "site")
      n = arena.objGet(n, "deep")
      n = arena.objGet(n, "a")
      n = arena.objGet(n, "b")
      n = arena.objGet(n, "c")
      sink += int64(arena.objGet(n, "d"))

  let posts = arena.objGet(root, "posts")
  var rng = initRand(7)

  bench "arena arrGet, random index in 1000", 1_000_000:
    for i in 0 ..< 1_000_000:
      sink += int64(arena.arrGet(posts, rng.rand(999)))

  let post0 = arena.arrGet(posts, 0)

  bench "arena objGet, 7-key object, last key", 1_000_000:
    for i in 0 ..< 1_000_000:
      sink += int64(arena.objGet(post0, "body"))

  bench "arena getStr (body, ~220 bytes)", 100_000:
    let body = arena.objGet(post0, "body")
    for i in 0 ..< 100_000:
      sink += arena.getStr(body).len

  bench "arena full iteration, all posts, all fields", 1000:
    for post in arrItems(arena, posts):
      for key, val in objPairs(arena, post):
        sink += int64(val)

block:
  let j = doc1k

  bench "JsonNode deep get, 5 levels (baseline)", 1_000_000:
    for i in 0 ..< 1_000_000:
      sink += j{"site"}{"deep"}{"a"}{"b"}{"c"}{"d"}.getStr.len

  let posts = j["posts"]
  var rng = initRand(7)

  bench "JsonNode index, random in 1000 (baseline)", 1_000_000:
    for i in 0 ..< 1_000_000:
      sink += posts[rng.rand(999)]["order"].getInt

  let post0 = posts[0]

  bench "JsonNode key get, 7-key object (baseline)", 1_000_000:
    for i in 0 ..< 1_000_000:
      sink += post0["body"].getStr.len

  bench "JsonNode full iteration (baseline)", 1000:
    for post in posts:
      for key, val in post:
        sink += ord(val.kind)

# ═══ Wide objects (linear scan behavior) ═════════════════════════════

heading "Last-key lookup by object size (indexed above KeyIndexThreshold)"

for width in [8, 32, 128, 512]:
  block:
    var arena = initArena()
    arena.tracking = nil
    let obj = arena.newObj(initialCap = width)
    for i in 0 ..< width:
      arena.objSet(obj, "key_number_" & $i, arena.newInt(i))
    let lastKey = "key_number_" & $(width - 1)

    bench &"arena objGet, {width:>3}-key object, last key", 200_000:
      for i in 0 ..< 200_000:
        sink += int64(arena.objGet(obj, lastKey))

# ═══ Writes ══════════════════════════════════════════════════════════

heading "Writes"

block:
  var arena = initArena()
  let obj = arena.newObj()
  arena.objSet(obj, "value", arena.newInt(0))
  let slot = arena.newInt(1)

  bench "objSet, rebind existing key", 1_000_000:
    for i in 0 ..< 1_000_000:
      arena.objSet(obj, "value", slot)

  block:
    # Two values from two sources take turns at one key: every rebind
    # chains a new origin onto the one it replaces.
    let oa = arena.registerOrigin(sfYaml, "content/a.yaml")
    let ob = arena.registerOrigin(sfYaml, "content/b.yaml")
    let a = arena.newInt(2)
    let b = arena.newInt(3)
    arena.setNodeOrigin(a, oa)
    arena.setNodeOrigin(b, ob)
    arena.objSet(obj, "value", a)

    bench "objSet, rebind with a differing origin", 1_000_000:
      for i in 0 ..< 1_000_000:
        arena.objSet(obj, "value", (if (i and 1) == 0: b else: a))

    let arr = arena.newArr()
    arena.arrPush(arr, a)

    bench "arrSet, rebind with a differing origin", 1_000_000:
      for i in 0 ..< 1_000_000:
        arena.arrSet(arr, 0, (if (i and 1) == 0: b else: a))

  bench "objSet, append (fresh 16-key objects)", 160_000:
    for o in 0 ..< 10_000:
      let fresh = arena.newObj(initialCap = 4)  # forces growth at 4
      for k in 0 ..< 16:
        arena.objSet(fresh, "k" & $k, slot)

  bench "arrPush, growing array to 100k", 100_000:
    let arr = arena.newArr()
    for i in 0 ..< 100_000:
      arena.arrPush(arr, slot)

  let s = arena.newStr("0123456789abcdef")  # cap leaves in-place room

  bench "setStr, fits in place", 1_000_000:
    for i in 0 ..< 1_000_000:
      arena.setStr(s, "0123456789ABCDEF")

  bench "setStr, forces relocation each time", 100_000:
    var payload = "x"
    for i in 0 ..< 100_000:
      payload.add('y')
      if payload.len > 64: payload.setLen(1)
      arena.setStr(s, payload)

# ═══ Tracking overhead ═══════════════════════════════════════════════

heading "Tracking overhead (same deep-get workload)"

block:
  var (arena, root) = arenaFrom(doc1k)

  template deepGets() =
    for i in 0 ..< 1_000_000:
      var n = arena.objGet(root, "site")
      n = arena.objGet(n, "deep")
      n = arena.objGet(n, "a")
      n = arena.objGet(n, "b")
      n = arena.objGet(n, "c")
      sink += int64(arena.objGet(n, "d"))

  arena.tracking = nil
  bench "tracking disabled (nil)", 6_000_000:
    deepGets()

  arena.tracking = TrackingLog()
  bench "tracking on, no consumer pushed", 6_000_000:
    deepGets()

  bench "consumer pushed, every access recorded", 6_000_000:
    arena.clearTracking()
    arena.pushConsumer(1)
    deepGets()
    arena.popConsumer()

# ═══ Invalidation query ══════════════════════════════════════════════

heading "Invalidation (500 consumers × 200 reads, 100k-record log)"

block:
  var (arena, root) = arenaFrom(doc1k)
  let posts = arena.objGet(root, "posts")

  # 500 page-like consumers each read one post's fields.
  var rng = initRand(11)
  for c in 0'u32 ..< 500:
    arena.pushConsumer(c)
    let post = arena.arrGet(posts, int(c) mod 1000)
    for i in 0 ..< 40:
      for key in ["slug", "title", "date", "order", "published"]:
        discard arena.objGet(post, key)
    arena.popConsumer()

  # A loader rewrites one post's title.
  arena.pushConsumer(9999)
  let victim = arena.arrGet(posts, 3)
  arena.objSet(victim, "title", arena.newStr("changed"))
  arena.popConsumer()

  bench "invalidatedBy over the full log", 10:
    for i in 0 ..< 10:
      sink += arena.invalidatedBy(9999'u32).len

# ═══ Clearing consumers ══════════════════════════════════════════════

heading "Build of 5000 pages: clear, then 100 reads each"

block:
  var (arena, root) = arenaFrom(doc1k)
  let posts = arena.objGet(root, "posts")

  template build() =
    for c in 0'u32 ..< 5000:
      arena.clearTracking(c)
      arena.pushConsumer(c)
      let post = arena.arrGet(posts, int(c) mod 1000)
      for i in 0 ..< 100:
        discard arena.objGet(post, "title")
      arena.popConsumer()
    sink += arena.invalidatedBy(9999'u32).len

  arena.clearTracking()
  bench "first build", 5000:
    build()
  bench "rebuild, every page has records", 5000:
    build()

# ═══ One key per content file ════════════════════════════════════════
#
# What a site generator does with a directory of content: one object,
# one key per file, and per file two lookups that miss followed by the
# objSet that binds it. Run at three sizes so growth with the size of
# the object shows, whatever else the machine is doing.

const slugWords = ["notes", "on", "building", "a", "static", "site",
  "generator", "with", "arena", "allocation", "and", "incremental",
  "rebuilds", "in", "nim"]

proc fileKeys(n: int, equalLength: bool): seq[string] =
  var rng = initRand(3)
  result = newSeq[string](n)
  for i in 0 ..< n:
    if equalLength:
      # The worst case for a scan: same length, long shared prefix.
      result[i] = "/Users/someone/projects/site/src/content/posts/post-" &
                  align($i, 6, '0') & ".md"
    else:
      var parts: seq[string] = @[]
      for w in 0 ..< 2 + rng.rand(4): parts.add(slugWords[rng.rand(slugWords.high)])
      result[i] = parts.join("-") & "-" & $i

heading "One key per content file: 2 missed lookups + objSet per file"

for equalLength in [false, true]:
  for n in [1000, 4000, 16000]:
    block:
      let keys = fileKeys(n, equalLength)
      let shape = if equalLength: "equal-length path keys" else: "varied-length slug keys"

      bench &"{shape}, {n:>5} files", n:
        var arena = initArena()
        arena.tracking = nil
        let dir = arena.newObj()
        let slot = arena.newInt(0)
        for key in keys:
          sink += int64(arena.objGet(dir, key) == InvalidNodeId)
          sink += int64(arena.objGet(dir, key) == InvalidNodeId)
          arena.objSet(dir, key, slot)

heading "One key per content file: one hit per key afterwards"

for equalLength in [false, true]:
  for n in [1000, 4000, 16000]:
    block:
      let keys = fileKeys(n, equalLength)
      let shape = if equalLength: "equal-length path keys" else: "varied-length slug keys"
      var arena = initArena()
      arena.tracking = nil
      let dir = arena.newObj()
      for i, key in keys: arena.objSet(dir, key, arena.newInt(i))

      bench &"{shape}, {n:>5} lookups", n:
        for key in keys:
          sink += int64(arena.objGet(dir, key))

# ═══ Invalidation after many files changed ═══════════════════════════

heading "Invalidation, 50 changed files (2000 pages × 500 reads, 1M-record log)"

block:
  var (arena, root) = arenaFrom(doc1k)
  let posts = arena.objGet(root, "posts")

  for c in 0'u32 ..< 2000:
    arena.pushConsumer(c)
    let post = arena.arrGet(posts, int(c) mod 1000)
    for i in 0 ..< 100:
      for key in ["slug", "title", "date", "order", "published"]:
        discard arena.objGet(post, key)
    arena.popConsumer()

  var writers = initHashSet[uint32]()
  for k in 0'u32 ..< 50:
    let writer = 100_000'u32 + k
    writers.incl(writer)
    arena.pushConsumer(writer)
    arena.objSet(arena.arrGet(posts, int(k)), "title", arena.newStr("changed"))
    arena.popConsumer()

  bench "one invalidatedBy call per changed file", 50:
    var stale = initHashSet[uint32]()
    for writer in writers: stale.incl(arena.invalidatedBy(writer))
    sink += stale.len

  bench "one invalidatedBy call for all 50 writers", 1:
    sink += arena.invalidatedBy(writers).len

  block:
    var union = initHashSet[uint32]()
    for writer in writers: union.incl(arena.invalidatedBy(writer))
    doAssert union == arena.invalidatedBy(writers)

# ═══ Cache ═══════════════════════════════════════════════════════════

heading "Cache through a file (5000-post site, 2M-record log)"

block:
  var (arena, root) = arenaFrom(siteJson(5000))
  let posts = arena.objGet(root, "posts")
  for c in 0'u32 ..< 5000:
    arena.pushConsumer(c)
    let post = arena.arrGet(posts, int(c))
    for i in 0 ..< 80:
      for key in ["slug", "title", "date", "order", "published"]:
        discard arena.objGet(post, key)
    arena.popConsumer()

  let path = getTempDir() / "arena_context_store_bench.cache"

  bench "saveArena", 1:
    let s = newFileStream(path, fmWrite)
    arena.saveArena(s)
    s.close()

  bench "loadArena", 1:
    let s = newFileStream(path, fmRead)
    sink += loadArena(s).nodeCount
    s.close()

  removeFile(path)

type BenchPathVisitor = object
  ## Keeps the current path as text and counts scalars, as a caller
  ## testing each value on its path would.
  path: string
  marks: seq[int]
  scalars: int

proc enterKey(v: var BenchPathVisitor, key: openArray[char]) =
  v.marks.add(v.path.len)
  v.path.add('.')
  for c in key: v.path.add(c)

proc enterIndex(v: var BenchPathVisitor, index: int) =
  v.marks.add(v.path.len)
  v.path.add('[')
  v.path.addInt(index)
  v.path.add(']')

proc leave(v: var BenchPathVisitor) =
  v.path.setLen(v.marks.pop())

proc scalar(v: var BenchPathVisitor, arena: var Arena, node: NodeId) =
  inc v.scalars

# ═══ JSON text to arena ══════════════════════════════════════════════

heading "JSON load (1000-post site as text)"

block:
  let text = $doc1k

  bench "loadJson, text to arena", 1:
    var arena = initArena()
    sink += int64(arena.loadJson(text))

  bench "loadJson with a path visitor", 1:
    var arena = initArena()
    var v: BenchPathVisitor
    sink += int64(arena.loadJson(text, v)) + v.scalars

  bench "parseJson alone (baseline)", 1:
    sink += parseJson(text).len

# ═══ Comparing and copying without JsonNode ══════════════════════════

heading "Compare in place, copy between arenas (1000-post site)"

block:
  var (arena, root) = arenaFrom(doc1k)
  arena.tracking = nil
  let post0 = arena.arrGet(arena.objGet(root, "posts"), 0)
  let body = arena.objGet(post0, "body")
  let bodyText = arena.getStr(body)

  bench "getStr(id) != s, 224-byte string", 1_000_000:
    for i in 0 ..< 1_000_000:
      sink += int64(arena.getStr(body) != bodyText)

  bench "strEquals(id, s), 224-byte string", 1_000_000:
    for i in 0 ..< 1_000_000:
      sink += int64(not arena.strEquals(body, bodyText))

  bench "objGetKey(obj, 6) != key", 1_000_000:
    for i in 0 ..< 1_000_000:
      sink += int64(arena.objGetKey(post0, 6) != "body")

  bench "keyEquals(obj, 6, key)", 1_000_000:
    for i in 0 ..< 1_000_000:
      sink += int64(not arena.keyEquals(post0, 6, "body"))

  bench "copySubtree, whole tree into a fresh arena", 1:
    var fresh = initArena()
    sink += int64(fresh.copySubtree(arena, root))

  bench "toJson + fromJson, the same copy through JsonNode", 1:
    var fresh = initArena()
    sink += int64(fresh.fromJson(arena.toJson(root)))

# ═══ Facade boundary ═════════════════════════════════════════════════

heading "Facade boundary (1000-post site)"

block:
  var (arena, root) = arenaFrom(doc1k)
  arena.tracking = nil

  bench "toJson, whole tree", 10:
    for i in 0 ..< 10:
      sink += arena.toJson(root)["posts"].len

  bench "fromJson + toJson round trip", 10:
    for i in 0 ..< 10:
      var fresh = initArena()
      let r = fresh.fromJson(doc1k)
      sink += fresh.toJson(r)["posts"].len

# ═══ Memory footprint ════════════════════════════════════════════════

block:
  var (arena, root) = arenaFrom(doc1k)
  let
    nodesB = arena.nodes.len * sizeof(Node)
    stringsB = arena.strings.len
    entriesB = arena.entries.len * sizeof(Entry)
    childrenB = arena.children.len * sizeof(NodeId)
    originsB = arena.origins.len * sizeof(Origin) +
               arena.nodeOrigins.len * sizeof(OriginId)
    total = nodesB + stringsB + entriesB + childrenB + originsB
  echo ""
  echo "Memory, 1000-post site (", arena.nodeCount, " nodes):"
  echo &"  nodes     {nodesB div 1024:>6} KiB   ({sizeof(Node)} B/node)"
  echo &"  strings   {stringsB div 1024:>6} KiB"
  echo &"  entries   {entriesB div 1024:>6} KiB"
  echo &"  children  {childrenB div 1024:>6} KiB"
  echo &"  origins   {originsB div 1024:>6} KiB"
  echo &"  total     {total div 1024:>6} KiB"
  sink += int64(root)

report()
