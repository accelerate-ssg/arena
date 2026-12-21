import std/[unittest, json, math, strutils, streams]
import arena_context_store

proc objOf(arena: var Arena, keys: openArray[string]): NodeId =
  result = arena.newObj(initialCap = keys.len)
  for k in keys:
    arena.objSet(result, k, arena.newNull())

# Nim copies an arena argument into a temporary when a later argument of
# the same call mutates that arena, so the proc would see a stale snapshot.
# These helpers create the nodes first.

let noKeys: seq[string] = @[]

proc sameKeysOf(a: var Arena, ka: openArray[string],
                b: var Arena, kb: openArray[string]): bool =
  let x = a.objOf(ka)
  let y = b.objOf(kb)
  sameKeys(a, x, b, y)

proc sameKeysOf(a: var Arena, x: NodeId,
                b: var Arena, kb: openArray[string]): bool =
  let y = b.objOf(kb)
  sameKeys(a, x, b, y)

template copyOf(dst, src: var Arena, make: untyped): NodeId =
  block:
    let made = make
    dst.copySubtree(src, made)

suite "Subtree - keyEquals":
  test "equal and unequal keys":
    var arena = initArena()
    let obj = arena.objOf(["title", "date"])
    check arena.keyEquals(obj, 0, "title")
    check arena.keyEquals(obj, 1, "date")
    check not arena.keyEquals(obj, 0, "date")
    check not arena.keyEquals(obj, 0, "titlf")
    check not arena.keyEquals(obj, 0, "titles")
    check not arena.keyEquals(obj, 0, "")

  test "the empty key":
    var arena = initArena()
    let obj = arena.objOf(["", "x"])
    check arena.keyEquals(obj, 0, "")
    check not arena.keyEquals(obj, 0, "x")
    check not arena.keyEquals(obj, 1, "")

  test "NUL and non-ASCII bytes in keys":
    var arena = initArena()
    let obj = arena.objOf(["a\0b", "ñ"])
    check arena.keyEquals(obj, 0, "a\0b")
    check not arena.keyEquals(obj, 0, "a\0c")
    check arena.keyEquals(obj, 1, "ñ")
    check not arena.keyEquals(obj, 1, "n")

  test "an object after objDelete":
    var arena = initArena()
    let obj = arena.objOf(["a", "b", "c"])
    check arena.objDelete(obj, "a")
    check arena.keyEquals(obj, 0, "b")
    check arena.keyEquals(obj, 1, "c")
    expect IndexDefect:
      discard arena.keyEquals(obj, 2, "c")

  test "answers what objGetKey == key answers":
    var arena = initArena()
    let obj = arena.objOf(["one", "two", "", "three"])
    for i in 0 ..< 4:
      for key in ["one", "two", "", "three", "on", "onee"]:
        check arena.keyEquals(obj, i, key) == (arena.objGetKey(obj, i) == key)

  test "bounds errors match objGetKey":
    var arena = initArena()
    let obj = arena.objOf(["a"])
    let empty = arena.newObj()
    for (o, i) in [(obj, 1), (obj, 5), (empty, 0), (obj, -1)]:
      var mine, theirs: string
      try:
        discard arena.keyEquals(o, i, "a")
      except CatchableError, Defect:
        mine = $getCurrentException().name
      try:
        discard arena.objGetKey(o, i)
      except CatchableError, Defect:
        theirs = $getCurrentException().name
      check mine.len > 0
      check mine == theirs

  test "wrong kind raises like objGetKey":
    var arena = initArena()
    let arr = arena.newArr()
    let s = arena.newStr("a")
    expect ValueError:
      discard arena.keyEquals(arr, 0, "a")
    expect ValueError:
      discard arena.keyEquals(s, 0, "a")

  test "records what objGetKey records":
    proc run(arena: var Arena, useKeyEquals: bool) =
      let obj = arena.objOf(["a", "b"])
      let s = arena.newStr("x")
      arena.clearTracking()
      arena.pushConsumer(4)
      for i in [0, 1, 2, -1]:
        try:
          if useKeyEquals: discard arena.keyEquals(obj, i, "b")
          else: discard arena.objGetKey(obj, i)
        except CatchableError, Defect:
          discard
      try:
        if useKeyEquals: discard arena.keyEquals(s, 0, "b")
        else: discard arena.objGetKey(s, 0)
      except ValueError:
        discard
      arena.popConsumer()
    var a = initArena()
    var b = initArena()
    a.run(true)
    b.run(false)
    check a.accesses.len == 5
    check a.accesses[1] == AccessRecord(kind: akRead, nodeId: NodeId(0),
                                        edge: 1, consumerId: 4)
    check a.accesses == b.accesses

  test "records nothing without a consumer":
    var arena = initArena()
    let obj = arena.objOf(["a"])
    discard arena.keyEquals(obj, 0, "a")
    check arena.accesses.len == 0

suite "Subtree - sameKeys":
  test "same keys in two arenas":
    var a = initArena()
    var b = initArena()
    discard b.newStr("shift the offsets")
    let x = a.objOf(["title", "", "tags"])
    let y = b.objOf(["title", "", "tags"])
    check sameKeys(a, x, b, y)
    check sameKeys(b, y, a, x)

  test "values do not matter":
    var a = initArena()
    var b = initArena()
    let x = a.newObj()
    a.objSet(x, "k", a.newInt(1))
    let y = b.newObj()
    b.objSet(y, "k", b.newStr("one"))
    check sameKeys(a, x, b, y)

  test "a different key":
    var a = initArena()
    var b = initArena()
    check not sameKeysOf(a, ["a", "b"], b, ["a", "c"])
    check not sameKeysOf(a, ["a", "b"], b, ["a", "bb"])
    check not sameKeysOf(a, ["a", ""], b, ["a", "b"])

  test "objects of different sizes":
    var a = initArena()
    var b = initArena()
    let x = a.objOf(["a", "b"])
    check not sameKeysOf(a, x, b, ["a"])
    check not sameKeysOf(a, x, b, ["a", "b", "c"])
    check not sameKeysOf(a, x, b, noKeys)

  test "same keys in another order":
    var a = initArena()
    var b = initArena()
    check not sameKeysOf(a, ["a", "b"], b, ["b", "a"])

  test "empty objects":
    var a = initArena()
    var b = initArena()
    check sameKeysOf(a, noKeys, b, noKeys)

  test "an object after objDelete":
    var a = initArena()
    var b = initArena()
    let x = a.objOf(["a", "b", "c"])
    let y = b.objOf(["a", "c"])
    check not sameKeys(a, x, b, y)
    check a.objDelete(x, "b")
    check sameKeys(a, x, b, y)

  test "two objects in the same arena":
    var a = initArena()
    let x = a.objOf(["p", "q"])
    let y = a.objOf(["p", "q"])
    let z = a.objOf(["p", "r"])
    check sameKeys(a, x, a, y)
    check sameKeys(a, x, a, x)
    check not sameKeys(a, x, a, z)

  test "wrong kind on either side raises":
    var a = initArena()
    var b = initArena()
    let x = a.objOf(["a"])
    let arr = b.newArr()
    expect ValueError:
      discard sameKeys(a, x, b, arr)
    expect ValueError:
      discard sameKeys(b, arr, a, x)

  test "records an iterate in each arena, even when the sizes differ":
    var a = initArena()
    var b = initArena()
    let x = a.objOf(["a", "b"])
    let y = b.objOf(["a"])
    a.clearTracking()
    b.clearTracking()
    a.pushConsumer(1)
    b.pushConsumer(2)
    check not sameKeys(a, x, b, y)
    a.popConsumer()
    b.popConsumer()
    check a.accesses == @[AccessRecord(kind: akIterate, nodeId: x, edge: NoEdge, consumerId: 1)]
    check b.accesses == @[AccessRecord(kind: akIterate, nodeId: y, edge: NoEdge, consumerId: 2)]

  test "records both iterates when both are in one arena":
    var a = initArena()
    let x = a.objOf(["a"])
    let y = a.objOf(["b"])
    a.clearTracking()
    a.pushConsumer(5)
    check not sameKeys(a, x, a, y)
    a.popConsumer()
    check a.accesses == @[
      AccessRecord(kind: akIterate, nodeId: x, edge: NoEdge, consumerId: 5),
      AccessRecord(kind: akIterate, nodeId: y, edge: NoEdge, consumerId: 5),
    ]

  test "records nothing without a consumer":
    var a = initArena()
    var b = initArena()
    discard sameKeysOf(a, ["a"], b, ["a"])
    check a.accesses.len == 0
    check b.accesses.len == 0

const sample = """
{
  "title": "Hello",
  "draft": false,
  "weight": -3,
  "ratio": 0.25,
  "nothing": null,
  "": "empty key",
  "tags": ["a", "b", [], {}, [1, [2, [3]]]],
  "author": {"name": "Ann", "links": {"web": "https://example.org", "x": ""}},
  "empty": {},
  "list": []
}
"""

proc buildByHand(arena: var Arena, j: JsonNode): NodeId =
  ## What a caller writes by hand: containers sized to fit, each child built
  ## before it is attached. The oracle for copySubtree's nodes and records.
  case j.kind
  of JNull: arena.newNull()
  of JBool: arena.newBool(j.getBool())
  of JInt: arena.newInt(j.getInt())
  of JFloat: arena.newFloat(j.getFloat())
  of JString: arena.newStr(j.getStr())
  of JArray:
    let arr = arena.newArr(initialCap = j.len)
    for child in j:
      let c = arena.buildByHand(child)
      arena.arrPush(arr, c)
    arr
  of JObject:
    let obj = arena.newObj(initialCap = j.len)
    for key, val in j:
      let v = arena.buildByHand(val)
      arena.objSet(obj, key, v)
    obj

suite "Subtree - copySubtree":
  test "every scalar kind":
    var src = initArena()
    var dst = initArena()
    let n = copyOf(dst, src, src.newNull())
    let t = copyOf(dst, src, src.newBool(true))
    let f = copyOf(dst, src, src.newBool(false))
    let lo = copyOf(dst, src, src.newInt(int64.low))
    let hi = copyOf(dst, src, src.newInt(int64.high))
    let half = copyOf(dst, src, src.newFloat(-0.5))
    let nan = copyOf(dst, src, src.newFloat(NaN))
    let empty = copyOf(dst, src, src.newStr(""))
    let bytes = copyOf(dst, src, src.newStr("a\0é"))
    let relocated = src.newStr("x")
    src.setStr(relocated, 'z'.repeat(300))
    let long = dst.copySubtree(src, relocated)
    check dst.nodeCount == 10
    check dst.kind(n) == nkNull
    check dst.getBool(t) == true
    check dst.getBool(f) == false
    check dst.getInt(lo) == int64.low
    check dst.getInt(hi) == int64.high
    check dst.getFloat(half) == -0.5
    check classify(dst.getFloat(nan)) == fcNan
    check dst.getStr(empty) == ""
    check dst.getStr(bytes) == "a\0é"
    check dst.getStr(long) == 'z'.repeat(300)

  test "nested and empty containers round-trip through toJson":
    var src = initArena()
    let root = src.fromJson(parseJson(sample))
    var dst = initArena()
    discard dst.newStr("something already here")
    let copy = dst.copySubtree(src, root)
    check copy != root
    check dst.toJson(copy) == src.toJson(root)
    check $dst.toJson(copy) == $src.toJson(root)
    check dst.nodeCount == 1 + src.nodeCount

  test "an empty array and an empty object at the root":
    var src = initArena()
    var dst = initArena()
    let a = copyOf(dst, src, src.newArr())
    let o = copyOf(dst, src, src.newObj())
    check dst.arrLen(a) == 0
    check dst.objLen(o) == 0
    var twin = initArena()
    discard twin.newArr(initialCap = 0)
    discard twin.newObj(initialCap = 0)
    check dst.children.len == twin.children.len
    check dst.entries.len == twin.entries.len

  test "containers get the capacity they need":
    var src = initArena()
    let root = src.fromJson(parseJson(sample))
    # Grown one key at a time, so src holds more capacity than it uses.
    var wide = src.newObj(initialCap = 1)
    for i in 0 ..< 100:
      src.objSet(wide, "k" & $i, src.newInt(i))
    src.objSet(root, "wide", wide)
    var dst = initArena()
    let copy = dst.copySubtree(src, root)
    var twin = initArena()
    discard twin.buildByHand(src.toJson(root))
    check dst.entries.len == twin.entries.len
    check dst.children.len == twin.children.len
    check dst.entries.len < src.entries.len
    check dst.toJson(copy) == src.toJson(root)

  test "an unset slot stays unset":
    var src = initArena()
    let arr = src.newArr()
    let one = src.newInt(1)
    src.arrPush(arr, one)
    src.arrPush(arr, InvalidNodeId)
    var dst = initArena()
    let copy = dst.copySubtree(src, arr)
    check dst.arrLen(copy) == 2
    check dst.getInt(dst.arrGet(copy, 0)) == 1
    check dst.arrGet(copy, 1) == InvalidNodeId
    check dst.nodeCount == 2

  test "a wide object with a few thousand keys":
    var src = initArena()
    let obj = src.newObj()
    for i in 0 ..< 3000:
      src.objSet(obj, "key-" & $i, src.newStr("value " & $i))
    var dst = initArena()
    let copy = dst.copySubtree(src, obj)
    check dst.objLen(copy) == 3000
    var twin = initArena()
    discard twin.buildByHand(src.toJson(obj))
    check dst.entries.len == twin.entries.len
    check sameKeys(src, obj, dst, copy)
    for i in 0 ..< 3000:
      check dst.keyEquals(copy, i, "key-" & $i)
      check strEquals(src, src.objGetVal(obj, i), dst, dst.objGetVal(copy, i))
    check dst.toJson(copy) == src.toJson(obj)

  test "the copy is independent of the original":
    var src = initArena()
    let root = src.fromJson(parseJson(sample))
    var dst = initArena()
    let copy = dst.copySubtree(src, root)
    let before = src.toJson(root)

    src.setStr(src.objGet(root, "title"), "Changed in src")
    src.arrPush(src.objGet(root, "tags"), src.newInt(9))
    src.objSet(src.objGet(root, "author"), "added", src.newNull())
    check dst.toJson(copy) == before

    let after = src.toJson(root)
    dst.setStr(dst.objGet(copy, "title"), "Changed in dst, and longer than before")
    dst.setInt(dst.objGet(copy, "weight"), 100)
    check dst.objDelete(dst.objGet(copy, "author"), "name")
    dst.arrPush(dst.objGet(copy, "list"), dst.newBool(true))
    check src.toJson(root) == after

  test "new nodes carry dst's pushed origin, not src's":
    var src = initArena()
    let srcOrigin = src.registerOrigin(sfJson, "content/a.json")
    src.pushOrigin(srcOrigin)
    let root = src.fromJson(parseJson(sample))
    src.popOrigin()
    var dst = initArena()
    for i in 0 ..< 3:
      discard dst.registerOrigin(sfYaml, "other-" & $i & ".yaml")
    let dstOrigin = dst.registerOrigin(sfComputed, "reconcile")
    check dstOrigin != srcOrigin
    let first = dst.nodeCount
    dst.pushOrigin(dstOrigin)
    discard dst.copySubtree(src, root)
    dst.popOrigin()
    check dst.nodeCount - first == src.nodeCount
    for i in first ..< dst.nodeCount:
      check dst.getNodeOrigin(NodeId(uint32(i))) == dstOrigin
      check dst.originDepth(NodeId(uint32(i))) == 0
    for i in 0 ..< src.nodeCount:
      check src.getNodeOrigin(NodeId(uint32(i))) == srcOrigin

  test "without a pushed origin, new nodes have none":
    var src = initArena()
    src.pushOrigin(src.registerOrigin(sfJson, "a.json"))
    let root = src.fromJson(parseJson(sample))
    src.popOrigin()
    var dst = initArena()
    discard dst.copySubtree(src, root)
    for i in 0 ..< dst.nodeCount:
      check dst.getNodeOrigin(NodeId(uint32(i))) == InvalidOriginId

  test "writes the records building the same tree by hand writes":
    var src = initArena()
    let root = src.fromJson(parseJson(sample))
    let tree = src.toJson(root)

    proc prepare(): Arena =
      result = initArena()
      discard result.newStr("before")
      discard result.newObj()
      result.clearTracking()

    var dst = prepare()
    dst.pushConsumer(9)
    let copy = dst.copySubtree(src, root)
    dst.popConsumer()

    var twin = prepare()
    twin.pushConsumer(9)
    let built = twin.buildByHand(tree)
    twin.popConsumer()

    check copy == built
    check dst.accesses.len > 0
    check dst.accesses == twin.accesses
    check $dst.nodes == $twin.nodes
    check dst.entries == twin.entries
    check dst.children == twin.children

  test "records nothing in src":
    var src = initArena()
    let root = src.fromJson(parseJson(sample))
    src.clearTracking()
    src.pushConsumer(1)
    var dst = initArena()
    dst.pushConsumer(2)
    discard dst.copySubtree(src, root)
    dst.popConsumer()
    src.popConsumer()
    check src.accesses.len == 0
    check dst.accesses.len > 0

  test "copying within one arena is refused before anything is written":
    var arena = initArena()
    let root = arena.fromJson(parseJson(sample))
    arena.clearTracking()
    arena.pushConsumer(1)
    let count = arena.nodeCount
    let entries = arena.entries.len
    expect ValueError:
      discard arena.copySubtree(arena, root)
    arena.popConsumer()
    check arena.nodeCount == count
    check arena.entries.len == entries
    check arena.accesses.len == 0

  test "a copied arena is a different arena":
    var src = initArena()
    let root = src.fromJson(parseJson(sample))
    var dst = src
    dst.tracking = TrackingLog()
    let copy = dst.copySubtree(src, root)
    check dst.toJson(copy) == src.toJson(root)
    check dst.nodeCount == 2 * src.nodeCount

  test "an object wider than the index threshold: every key, then save and load":
    var src = initArena()
    let obj = src.newObj(initialCap = 2)
    for i in 0 ..< 40:
      let v = src.newStr("v" & $i)
      src.objSet(obj, "key-" & $i, v)
    let e = src.newStr("empty")
    src.objSet(obj, "", e)
    var dst = initArena()
    discard dst.newStr("before")
    let copy = dst.copySubtree(src, obj)
    check dst.nodes[uint32(copy)].indexOffset != 0
    check dst.objLen(copy) == 41
    for i in 0 ..< 40:
      check dst.getStr(dst.objGet(copy, "key-" & $i)) == "v" & $i
    check dst.getStr(dst.objGet(copy, "")) == "empty"
    check dst.objGet(copy, "missing") == InvalidNodeId
    # The copy holds what building it by hand holds, index included.
    var twin = initArena()
    discard twin.newStr("before")
    discard twin.buildByHand(src.toJson(obj))
    check dst.keyIndex == twin.keyIndex
    check dst.strings == twin.strings
    check dst.entries == twin.entries
    # Through save and load.
    var s = newStringStream()
    dst.saveArena(s)
    s.setPosition(0)
    var loaded = loadArena(s)
    check loaded.nodes[uint32(copy)].indexOffset != 0
    for i in 0 ..< 40:
      check loaded.getStr(loaded.objGet(copy, "key-" & $i)) == "v" & $i
      check loaded.keyEquals(copy, i, "key-" & $i)
    check loaded.getStr(loaded.objGet(copy, "")) == "empty"
    check loaded.objGet(copy, "missing") == InvalidNodeId
    check loaded.toJson(copy) == src.toJson(obj)
    # And it keeps growing like any object.
    let more = loaded.newInt(1)
    loaded.objSet(copy, "key-40", more)
    check loaded.objGet(copy, "key-40") == more
    check loaded.objGet(copy, "key-39") != InvalidNodeId

  test "holds what building the same tree by hand holds, wide objects included":
    var src = initArena()
    let root = src.fromJson(parseJson(sample))
    let wide = src.newObj(initialCap = 1)
    for i in 0 ..< 70:
      let v = if i mod 2 == 0: src.newStr("s" & $i) else: src.newInt(i)
      src.objSet(wide, "k" & $i, v)
    src.objSet(root, "wide", wide)
    let tree = src.toJson(root)

    proc prepare(): Arena =
      result = initArena()
      let o = result.registerOrigin(sfJson, "dst.json")
      result.pushOrigin(o)
      discard result.newStr("before")
      result.popOrigin()
      result.clearTracking()

    var dst = prepare()
    dst.pushOrigin(dst.registerOrigin(sfComputed, "copy"))
    dst.pushConsumer(9)
    let copy = dst.copySubtree(src, root)
    dst.popConsumer()
    dst.popOrigin()

    var twin = prepare()
    twin.pushOrigin(twin.registerOrigin(sfComputed, "copy"))
    twin.pushConsumer(9)
    let built = twin.buildByHand(tree)
    twin.popConsumer()
    twin.popOrigin()

    check copy == built
    check dst.accesses == twin.accesses
    # Buffer by buffer: saved bytes would also compare the padding of the
    # records, which holds whatever the stack held.
    check $dst.nodes == $twin.nodes
    check dst.strings == twin.strings
    check dst.stringFreeList == twin.stringFreeList
    check dst.entries == twin.entries
    check dst.children == twin.children
    check dst.keyIndex == twin.keyIndex
    check dst.sources == twin.sources
    check dst.origins == twin.origins
    check dst.nodeOrigins == twin.nodeOrigins
