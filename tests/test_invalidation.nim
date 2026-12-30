import std/[unittest, sets, json, tables, random]
import arena_context_store/types
import arena_context_store/nodes
import arena_context_store/arrays
import arena_context_store/objects
import arena_context_store/api
import arena_context_store/tracking
import arena_context_store/invalidation
import loader_registry
import arena_context_store/loader_json

const
  Loader = 1'u32
  PageA = 10'u32
  PageB = 11'u32
  PageC = 12'u32

suite "Invalidation - Scalar Writes":
  test "scalar write invalidates its value readers":
    var arena = initArena()
    let n = arena.newInt(1)
    arena.pushConsumer(PageA)
    discard arena.getInt(n)
    arena.popConsumer()

    arena.pushConsumer(Loader)
    arena.setStr(arena.newStr("x"), "y")  # unrelated write
    arena.popConsumer()
    check PageA notin arena.invalidatedBy(Loader)

    arena.clearTracking(Loader)
    arena.pushConsumer(Loader)
    arena.setInt(n, 2)
    arena.popConsumer()
    check PageA in arena.invalidatedBy(Loader)

  test "setStr invalidates string readers":
    var arena = initArena()
    let s = arena.newStr("before")
    arena.pushConsumer(PageA)
    discard arena.getStr(s)
    arena.popConsumer()

    arena.pushConsumer(Loader)
    arena.setStr(s, "after")
    arena.popConsumer()
    check PageA in arena.invalidatedBy(Loader)

suite "Invalidation - Edge Writes":
  test "rebinding an edge invalidates only that edge's readers":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "a", arena.newInt(1))
    arena.objSet(obj, "b", arena.newInt(2))

    arena.pushConsumer(PageA)
    discard arena.objGet(obj, "a")
    arena.popConsumer()
    arena.pushConsumer(PageB)
    discard arena.objGet(obj, "b")
    arena.popConsumer()

    arena.pushConsumer(Loader)
    arena.objSet(obj, "b", arena.newInt(3))
    arena.popConsumer()

    let stale = arena.invalidatedBy(Loader)
    check PageB in stale
    check PageA notin stale

  test "rebinding an edge invalidates iterators of the container":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "a", arena.newInt(1))

    arena.pushConsumer(PageA)
    for k, v in objPairs(arena, obj): discard
    arena.popConsumer()

    arena.pushConsumer(Loader)
    arena.objSet(obj, "a", arena.newInt(2))
    arena.popConsumer()
    check PageA in arena.invalidatedBy(Loader)

  test "appending a key invalidates iterators and missed lookups":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "present", arena.newInt(1))

    arena.pushConsumer(PageA)
    check arena.objGet(obj, "absent") == InvalidNodeId  # miss
    arena.popConsumer()
    arena.pushConsumer(PageB)
    discard arena.objLen(obj)
    arena.popConsumer()
    arena.pushConsumer(PageC)
    discard arena.objGet(obj, "present")  # untouched edge
    arena.popConsumer()

    arena.pushConsumer(Loader)
    arena.objSet(obj, "absent", arena.newInt(2))
    arena.popConsumer()

    let stale = arena.invalidatedBy(Loader)
    check PageA in stale
    check PageB in stale
    check PageC notin stale

  test "array push invalidates length checks but not element readers":
    var arena = initArena()
    let arr = arena.newArr()
    arena.arrPush(arr, arena.newInt(1))

    arena.pushConsumer(PageA)
    discard arena.arrGet(arr, 0)
    arena.popConsumer()
    arena.pushConsumer(PageB)
    discard arena.arrLen(arr)
    arena.popConsumer()

    arena.pushConsumer(Loader)
    arena.arrPush(arr, arena.newInt(2))
    arena.popConsumer()

    let stale = arena.invalidatedBy(Loader)
    check PageB in stale
    check PageA notin stale

suite "Invalidation - Deletes":
  test "deleting a key invalidates its readers, shifted readers and iterators":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "a", arena.newInt(1))
    arena.objSet(obj, "b", arena.newInt(2))
    arena.objSet(obj, "c", arena.newInt(3))

    arena.pushConsumer(PageA)
    discard arena.objGet(obj, "a")  # before the deleted key
    arena.popConsumer()
    arena.pushConsumer(PageB)
    discard arena.objGet(obj, "b")  # the deleted key
    arena.popConsumer()
    arena.pushConsumer(PageC)
    discard arena.objGet(obj, "c")  # moves down a slot
    arena.popConsumer()
    const Lister = 13'u32
    arena.pushConsumer(Lister)
    for k, v in objPairs(arena, obj): discard
    arena.popConsumer()

    arena.pushConsumer(Loader)
    check arena.objDelete(obj, "b")
    arena.popConsumer()

    let stale = arena.invalidatedBy(Loader)
    check PageA notin stale
    check PageB in stale
    check PageC in stale
    check Lister in stale

  test "deleting an absent key invalidates nothing":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "a", arena.newInt(1))
    arena.pushConsumer(PageA)
    for k, v in objPairs(arena, obj): discard
    arena.popConsumer()

    arena.pushConsumer(Loader)
    check not arena.objDelete(obj, "missing")
    arena.popConsumer()
    check arena.invalidatedBy(Loader).len == 0

suite "Invalidation - Path Transitivity":
  test "rebinding a subtree invalidates deep readers via the traversed edge":
    var arena = initArena()
    let root = arena.newObj()
    let site = arena.newObj()
    arena.objSet(site, "title", arena.newStr("hello"))
    arena.objSet(root, "site", site)
    arena.objSet(root, "other", arena.newInt(1))

    # PageA reads root -> site -> title, recording every edge on the path.
    arena.pushConsumer(PageA)
    discard arena.getStr(arena[arena[root, "site"], "title"])
    arena.popConsumer()
    # PageB reads only root.other.
    arena.pushConsumer(PageB)
    discard arena.getInt(arena[root, "other"])
    arena.popConsumer()

    # A reload rebinds root.site to a freshly built subtree.
    arena.pushConsumer(Loader)
    let newSite = arena.newObj()
    arena.objSet(newSite, "title", arena.newStr("changed"))
    arena.objSet(root, "site", newSite)
    arena.popConsumer()

    let stale = arena.invalidatedBy(Loader)
    check PageA in stale
    check PageB notin stale

  test "writer is excluded from its own invalidation set":
    var arena = initArena()
    let obj = arena.newObj()
    arena.pushConsumer(Loader)
    arena.objSet(obj, "key", arena.newInt(1))
    discard arena.objGet(obj, "key")
    arena.objSet(obj, "key", arena.newInt(2))
    arena.popConsumer()
    check Loader notin arena.invalidatedBy(Loader)

  test "record-list overload does not exclude anyone":
    var arena = initArena()
    let n = arena.newStr("v")
    arena.pushConsumer(PageA)
    discard arena.getStr(n)
    arena.popConsumer()
    let writes = @[AccessRecord(kind: akWrite, nodeId: n, edge: NoEdge, consumerId: PageA)]
    check PageA in arena.invalidatedBy(writes)

suite "Invalidation - Dev Server Flow":
  test "reloading one file invalidates only its readers":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = arena.newObj()

    # Initial load of two content files under the loader consumer.
    arena.pushConsumer(Loader)
    arena.objSet(root, "site", registry.load(arena, "site.json", """{"title": "My Site"}"""))
    arena.objSet(root, "blog", registry.load(arena, "blog.json", """{"posts": ["first", "second"]}"""))
    arena.popConsumer()

    # PageA renders from site.json data, PageB from blog.json data.
    arena.pushConsumer(PageA)
    discard arena.getStr(arena[arena[root, "site"], "title"])
    arena.popConsumer()
    arena.pushConsumer(PageB)
    let posts = arena[arena[root, "blog"], "posts"]
    for post in items(arena, posts):
      discard arena.getStr(post)
    arena.popConsumer()

    # site.json changes on disk: clear the loader's records and reload.
    arena.clearTracking(Loader)
    arena.pushConsumer(Loader)
    arena.objSet(root, "site", registry.load(arena, "site.json", """{"title": "Renamed"}"""))
    arena.popConsumer()

    let stale = arena.invalidatedBy(Loader)
    check PageA in stale
    check PageB notin stale

    # Re-render the stale page against the new data.
    arena.clearTracking(PageA)
    arena.pushConsumer(PageA)
    check arena.getStr(arena[arena[root, "site"], "title"]) == "Renamed"
    arena.popConsumer()

# --- Several writers in one pass ---

proc unionOf(arena: Arena, writers: HashSet[uint32]): HashSet[uint32] =
  ## The reference: one single-writer query per writer.
  for w in writers:
    result.incl(arena.invalidatedBy(w))

proc buildLog(seed: int, consumers, writers: int, actions: int): Arena =
  ## A random tree and a random access log over it. Consumers 100.. read,
  ## iterate and miss; writers 1.. write, and also read what is there, which
  ## includes what other writers wrote.
  var rng = initRand(seed)
  var arena = initArena()
  var objs: seq[NodeId] = @[]
  var arrs: seq[NodeId] = @[]
  var scalars: seq[NodeId] = @[]
  for i in 0 ..< 8:
    let o = arena.newObj()
    for k in 0 ..< 6:
      let v = arena.newInt(k)
      arena.objSet(o, "k" & $k, v)
      scalars.add(v)
    objs.add(o)
  for i in 0 ..< 4:
    let a = arena.newArr()
    for k in 0 ..< 5:
      let v = arena.newInt(k)
      arena.arrPush(a, v)
      scalars.add(v)
    arrs.add(a)

  proc readSome(arena: var Arena, rng: var Rand, objs, arrs, scalars: seq[NodeId]) =
    case rng.rand(5)
    of 0: discard arena.getInt(scalars[rng.rand(scalars.high)])
    of 1: discard arena.objGet(objs[rng.rand(objs.high)], "k" & $rng.rand(8))
    of 2:
      for k, v in objPairs(arena, objs[rng.rand(objs.high)]): discard
    of 3: discard arena.arrGetOrMiss(arrs[rng.rand(arrs.high)], rng.rand(6))
    of 4: discard arena.arrLen(arrs[rng.rand(arrs.high)])
    else: discard arena.objHas(objs[rng.rand(objs.high)], "k" & $rng.rand(8))

  for step in 0 ..< actions:
    if rng.rand(2) == 0:
      let w = uint32(1 + rng.rand(writers - 1))
      arena.pushConsumer(w)
      case rng.rand(6)
      of 0: arena.setInt(scalars[rng.rand(scalars.high)], rng.rand(100))
      of 1:
        let v = arena.newInt(rng.rand(100))
        arena.objSet(objs[rng.rand(objs.high)], "k" & $rng.rand(8), v)
      of 2:
        let v = arena.newInt(rng.rand(100))
        arena.arrPush(arrs[rng.rand(arrs.high)], v)
      of 3:
        let v = arena.newInt(rng.rand(100))
        arena.arrSet(arrs[rng.rand(arrs.high)], 0, v)
      of 4:
        discard arena.objDelete(objs[rng.rand(objs.high)], "k" & $rng.rand(8))
      of 5:
        arena.retireSubtree(objs[rng.rand(objs.high)])
      else:
        readSome(arena, rng, objs, arrs, scalars)
      arena.popConsumer()
    else:
      let c = uint32(100 + rng.rand(consumers - 1))
      arena.pushConsumer(c)
      readSome(arena, rng, objs, arrs, scalars)
      arena.popConsumer()
  arena

suite "Invalidation - Several Writers":
  test "equals the union of the single-writer queries on generated logs":
    var nonEmpty = 0
    for seed in 1 .. 60:
      var arena = buildLog(seed, consumers = 30, writers = 6, actions = 400)
      var rng = initRand(seed * 7919)
      # A lazily cleared consumer and writer, not yet settled.
      arena.clearTracking(uint32(100 + rng.rand(29)))
      arena.clearTracking(uint32(1 + rng.rand(4)))
      for trial in 0 ..< 8:
        var writers = initHashSet[uint32]()
        for i in 0 ..< rng.rand(1 .. 5):
          writers.incl(uint32(1 + rng.rand(5)))
        if rng.rand(3) == 0:
          writers.incl(uint32(100 + rng.rand(29)))  # a reader as "writer"
        let got = arena.invalidatedBy(writers)
        check got == arena.unionOf(writers)
        if got.len > 0: inc nonEmpty
    check nonEmpty > 100

  test "a writer that read another writer's write is reported":
    var arena = initArena()
    let n = arena.newInt(1)
    arena.pushConsumer(1)
    discard arena.getInt(n)
    arena.popConsumer()
    arena.pushConsumer(2)
    arena.setInt(n, 2)
    arena.popConsumer()
    check arena.invalidatedBy([1'u32, 2].toHashSet) == [1'u32].toHashSet

  test "a writer that only read its own write is not reported":
    var arena = initArena()
    let n = arena.newInt(1)
    arena.pushConsumer(1)
    arena.setInt(n, 2)
    discard arena.getInt(n)
    arena.popConsumer()
    arena.pushConsumer(2)
    discard arena.newInt(5)
    arena.popConsumer()
    check arena.invalidatedBy([1'u32, 2].toHashSet).len == 0

  test "two writers on one node invalidate both when both read it":
    var arena = initArena()
    let n = arena.newInt(1)
    for w in [1'u32, 2]:
      arena.pushConsumer(w)
      arena.setInt(n, int(w))
      discard arena.getInt(n)
      arena.popConsumer()
    arena.pushConsumer(PageA)
    discard arena.getInt(n)
    arena.popConsumer()
    check arena.invalidatedBy([1'u32, 2].toHashSet) ==
      [1'u32, 2, PageA].toHashSet

  test "edge writes by two writers reach iterators, each writer included":
    var arena = initArena()
    let obj = arena.newObj()
    for w in [1'u32, 2]:
      arena.pushConsumer(w)
      arena.objSet(obj, "k" & $w, arena.newInt(int(w)))
      for k, v in objPairs(arena, obj): discard
      arena.popConsumer()
    check arena.invalidatedBy([1'u32, 2].toHashSet) == [1'u32, 2].toHashSet
    check arena.invalidatedBy([1'u32].toHashSet) == [2'u32].toHashSet

  test "empty set, unknown ids and no tracking":
    var arena = buildLog(3, consumers = 10, writers = 4, actions = 200)
    check arena.invalidatedBy(initHashSet[uint32]()).len == 0
    check arena.invalidatedBy([9999'u32, 12345].toHashSet).len == 0
    check arena.invalidatedBy([9999'u32, 1].toHashSet) ==
      arena.invalidatedBy(1'u32)
    arena.tracking = nil
    check arena.invalidatedBy([1'u32, 2].toHashSet).len == 0

  test "a cleared writer contributes nothing":
    var arena = initArena()
    let n = arena.newInt(1)
    arena.pushConsumer(PageA)
    discard arena.getInt(n)
    arena.popConsumer()
    arena.pushConsumer(Loader)
    arena.setInt(n, 2)
    arena.popConsumer()
    arena.clearTracking(Loader)
    check arena.invalidatedBy([Loader].toHashSet).len == 0
