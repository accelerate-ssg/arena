## Benchmarks of node creation: copying a subtree, loading JSON text,
## building small objects directly, and many small trees into one scratch
## arena.
##
## Build with:
##   nim c -d:release --mm:orc --hints:off --out:<outside the tree> bench/node_creation.nim
##
## To compare two versions of the library, build both with
## `--passC:-falign-functions=64` and run them interleaved: otherwise rows
## move by several percent with the binary's code layout alone.
##
## Every row is the best of 9 trials, with tracking off (`tracking = nil`).
## Rows that need a proc this checkout lacks are left out, so the same
## source builds against an older library for before/after runs.

import std/[monotimes, times, strutils, strformat, json]
import arena_context_store

var sink: int64

type Row = tuple[name: string, nsPerOp: float, unit: string]
var rows: seq[Row]

template bench(name: string, ops: int, unit: string, body: untyped) =
  block:
    # Each row runs in a proc of its own, so that rows added or left out do
    # not move the code of the others (build with -falign-functions=64 to
    # compare two libraries row by row).
    proc run() {.nimcall, noinline.} =
      body
    run()  # warmup
    var best = int64.high
    for trial in 0 ..< 9:
      let start = getMonoTime()
      run()
      let elapsed = (getMonoTime() - start).inNanoseconds
      if elapsed < best: best = elapsed
    rows.add((name, best.float / ops.float, unit))

const
  Keys = ["title", "slug", "date", "author", "lang", "kind", "tag", "path"]
  Values = ["Hello", "hello-1", "2026-12-21", "Jonas", "en", "post", "nim",
            "/a/b"]
  ObjectsBig = 33_333            ## 1 + 33,333 * 9 = 300,000 nodes
  NodesBig = 1 + ObjectsBig * 9
  SmallObjects = 100_000
  SmallTrees = 3_000
  ObjectsSmall = 11              ## 1 + 11 * 9 = 100 nodes per tree

proc buildBig(arena: var Arena, objects: int): NodeId =
  ## An array of objects of 8 short string members.
  result = arena.newArr(initialCap = objects)
  for i in 0 ..< objects:
    let o = arena.newObj(initialCap = 8)
    for k in 0 ..< 8:
      let v = arena.newStr(Values[k] & $(i mod 100))
      arena.objSet(o, Keys[k], v)
    arena.arrPush(result, o)

proc smallTreeJson(seed: int): string =
  ## An object of 11 objects of 8 short string members: 100 nodes.
  var j = newJObject()
  for i in 0 ..< ObjectsSmall:
    var o = newJObject()
    for k in 0 ..< 8:
      o[Keys[k]] = %(Values[k] & $((seed + i) mod 100))
    j["item" & $i] = o
  $j

var src = initArena()
src.tracking = nil
let bigRoot = src.buildBig(ObjectsBig)
doAssert src.nodeCount == NodesBig
let bigJson = $src.toJson(bigRoot)

var smallJsons: seq[string]
for t in 0 ..< SmallTrees:
  smallJsons.add(smallTreeJson(t))

# ─── Copy and load ───────────────────────────────────────────────────

bench "copySubtree, 300k-node tree", NodesBig, "node":
  var dst = initArena()
  dst.tracking = nil
  sink += int64(uint32(dst.copySubtree(src, bigRoot)))

when declared(reserve):
  bench "copySubtree, 300k-node tree, reserved", NodesBig, "node":
    var dst = initArena()
    dst.tracking = nil
    dst.reserve(nodes = src.nodes.len, strings = src.strings.len,
                entries = src.entries.len, children = src.children.len)
    sink += int64(uint32(dst.copySubtree(src, bigRoot)))

bench &"loadJson, 300k-node tree ({bigJson.len div 1024} KiB)", NodesBig, "node":
  var dst = initArena()
  dst.tracking = nil
  sink += int64(uint32(dst.loadJson(bigJson)))

# ─── Direct building ─────────────────────────────────────────────────

bench "build objects of 8 ints", SmallObjects, "object":
  var arena = initArena()
  arena.tracking = nil
  for i in 0 ..< SmallObjects:
    let o = arena.newObj(initialCap = 8)
    for k in 0 ..< 8:
      let v = arena.newInt(k)
      arena.objSet(o, Keys[k], v)
  sink += int64(arena.nodeCount)

bench "build objects of 8 short strings", SmallObjects, "object":
  var arena = initArena()
  arena.tracking = nil
  for i in 0 ..< SmallObjects:
    let o = arena.newObj(initialCap = 8)
    for k in 0 ..< 8:
      let v = arena.newStr(Values[k])
      arena.objSet(o, Keys[k], v)
  sink += int64(arena.nodeCount)

when declared(objSetNew):
  bench "build objects of 8 ints, objSetNew", SmallObjects, "object":
    var arena = initArena()
    arena.tracking = nil
    for i in 0 ..< SmallObjects:
      let o = arena.newObj(initialCap = 8)
      for k in 0 ..< 8:
        let v = arena.newInt(k)
        arena.objSetNew(o, Keys[k], v)
    sink += int64(arena.nodeCount)

  bench "build objects of 8 short strings, objSetNew", SmallObjects, "object":
    var arena = initArena()
    arena.tracking = nil
    for i in 0 ..< SmallObjects:
      let o = arena.newObj(initialCap = 8)
      for k in 0 ..< 8:
        let v = arena.newStr(Values[k])
        arena.objSetNew(o, Keys[k], v)
    sink += int64(arena.nodeCount)

bench "newInt alone", SmallObjects * 8, "node":
  var arena = initArena()
  arena.tracking = nil
  for i in 0 ..< SmallObjects * 8:
    sink += int64(uint32(arena.newInt(i)))

bench "newStr alone (short)", SmallObjects * 8, "node":
  var arena = initArena()
  arena.tracking = nil
  for i in 0 ..< SmallObjects * 8:
    sink += int64(uint32(arena.newStr(Values[i and 7])))

# ─── Many small trees ────────────────────────────────────────────────

bench "3,000 x loadJson 100 nodes, fresh initArena each", SmallTrees, "tree":
  for t in 0 ..< SmallTrees:
    var arena = initArena()
    arena.tracking = nil
    sink += int64(uint32(arena.loadJson(smallJsons[t])))

when declared(resetArena):
  bench "3,000 x loadJson 100 nodes, one arena reset", SmallTrees, "tree":
    var arena = initArena()
    arena.tracking = nil
    for t in 0 ..< SmallTrees:
      arena.resetArena()
      sink += int64(uint32(arena.loadJson(smallJsons[t])))

bench "3,000 x copySubtree 100 nodes, fresh initArena each", SmallTrees, "tree":
  for t in 0 ..< SmallTrees:
    var arena = initArena()
    arena.tracking = nil
    for i in 0 ..< ObjectsSmall:
      sink += int64(uint32(arena.copySubtree(src, src.arrGet(bigRoot, i))))

when declared(resetArena):
  bench "3,000 x copySubtree 100 nodes, one arena reset", SmallTrees, "tree":
    var arena = initArena()
    arena.tracking = nil
    for t in 0 ..< SmallTrees:
      arena.resetArena()
      for i in 0 ..< ObjectsSmall:
        sink += int64(uint32(arena.copySubtree(src, src.arrGet(bigRoot, i))))

# ─── Report ──────────────────────────────────────────────────────────

echo ""
echo &"""{"benchmark":<56}{"per op":>12}"""
echo repeat("─", 76)
for (name, ns, unit) in rows:
  let shown = if ns >= 1000: &"{ns / 1000:>9.2f} µs" else: &"{ns:>9.1f} ns"
  echo &"  {name:<54}{shown:>12} / {unit}"
echo ""
echo "(sink: ", sink, ")"
