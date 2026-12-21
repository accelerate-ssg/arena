import std/[unittest, json, random, sets, tables]
import arena_context_store/types
import arena_context_store/nodes
import arena_context_store/arrays
import arena_context_store/objects
import arena_context_store/tracking
import arena_context_store/invalidation
import arena_context_store/loader_json

proc referenceToJson(arena: Arena, id: NodeId): JsonNode =
  ## toJson as it was before the direct walk: through `kind`, the typed
  ## getters and the iterators.
  case arena.kind(id)
  of nkNull:
    result = newJNull()
  of nkBool:
    result = newJBool(arena.getBool(id))
  of nkInt:
    result = newJInt(arena.getInt(id))
  of nkFloat:
    result = newJFloat(arena.getFloat(id))
  of nkString:
    result = newJString(arena.getStr(id))
  of nkArray:
    result = newJArray()
    for child in arrItems(arena, id):
      result.add(arena.referenceToJson(child))
  of nkObject:
    result = newJObject()
    for key, val in objPairs(arena, id):
      result[key] = arena.referenceToJson(val)

const Keys = ["", "a", "title", "ü", "a b", "k1", "k2", "k3", "\"q\"", "x"]

proc randomTree(arena: var Arena, rng: var Rand, depth: int): NodeId =
  ## A tree with every scalar kind, empty strings and keys, empty and nested
  ## containers, and objects and strings that have been rewritten in place
  ## or moved, so offsets are not simply sequential.
  let pick = if depth <= 0: rng.rand(4) else: rng.rand(8)
  case pick
  of 0: arena.newNull()
  of 1: arena.newBool(rng.rand(1) == 1)
  of 2: arena.newInt(rng.rand(-1_000_000 .. 1_000_000) * (if rng.rand(5) == 0: 1_000_000_000 else: 1))
  of 3: arena.newFloat([0.0, -0.0, 1.5, -2.25e-10, 3.0e300, 0.1][rng.rand(5)])
  of 4:
    let s = arena.newStr(["", "x", "hello world", "ünïcødé", "line\nbreak"][rng.rand(4)])
    if rng.rand(3) == 0:
      arena.setStr(s, "a longer string than before, so it moves")
    s
  of 5, 6:
    let o = arena.newObj(initialCap = rng.rand(0 .. 3))
    for i in 0 ..< rng.rand(0 .. 7):
      let v = arena.randomTree(rng, depth - 1)
      arena.objSet(o, Keys[rng.rand(Keys.high)], v)
    if rng.rand(3) == 0:
      discard arena.objDelete(o, Keys[rng.rand(Keys.high)])
    o
  else:
    let a = arena.newArr(initialCap = rng.rand(0 .. 3))
    for i in 0 ..< rng.rand(0 .. 7):
      let v = arena.randomTree(rng, depth - 1)
      arena.arrPush(a, v)
    if arena.nodes[uint32(a)].childLen > 0 and rng.rand(3) == 0:
      let v = arena.newStr("replaced")
      arena.arrSet(a, 0, v)
    a

proc visits(arena: Arena, id: NodeId, scalars, containers: var int,
            expected: var HashSet[(AccessKind, NodeId, uint32)]) =
  ## Count the nodes a walk from `id` visits, and the records it should leave.
  let n = arena.nodes[uint32(id)]
  expected.incl((akRead, id, NoEdge))
  case n.kind
  of nkArray:
    inc containers
    expected.incl((akIterate, id, NoEdge))
    for i in 0'u32 ..< n.childLen:
      arena.visits(arena.children[n.childOffset + i], scalars, containers, expected)
  of nkObject:
    inc containers
    expected.incl((akIterate, id, NoEdge))
    for i in 0'u32 ..< n.entryCount:
      arena.visits(arena.entries[n.entryOffset + i].valueNode, scalars,
                   containers, expected)
  else:
    inc scalars

suite "toJson - Direct Walk":
  test "output equals the reference on generated trees":
    var rng = initRand(2024)
    for round in 0 ..< 300:
      var arena = initArena()
      let root = arena.randomTree(rng, depth = 4)
      let got = arena.toJson(root)
      let want = arena.referenceToJson(root)
      check got == want
      # `==` on objects ignores key order; the text does not.
      check $got == $want

  test "every scalar kind, empty strings, empty keys and empty containers":
    var arena = initArena()
    let root = arena.newObj()
    arena.objSet(root, "", arena.newStr(""))
    arena.objSet(root, "null", arena.newNull())
    arena.objSet(root, "t", arena.newBool(true))
    arena.objSet(root, "f", arena.newBool(false))
    arena.objSet(root, "min", arena.newInt(int64.low))
    arena.objSet(root, "max", arena.newInt(int64.high))
    arena.objSet(root, "negzero", arena.newFloat(-0.0))
    arena.objSet(root, "obj", arena.newObj(initialCap = 0))
    arena.objSet(root, "arr", arena.newArr(initialCap = 0))
    let nested = arena.newArr()
    arena.arrPush(nested, arena.newObj())
    arena.arrPush(nested, arena.newArr())
    arena.objSet(root, "nested", nested)
    let got = arena.toJson(root)
    check $got == $arena.referenceToJson(root)
    check got[""].getStr() == ""
    check got["min"].getBiggestInt() == int64.low
    check $got["negzero"] == "-0.0"
    check got["obj"].len == 0 and got["obj"].kind == JObject
    check got["arr"].len == 0 and got["arr"].kind == JArray

  test "a top-level scalar":
    var arena = initArena()
    let s = arena.newStr("solo")
    check arena.toJson(s) == newJString("solo")

suite "toJson - Access Records":
  test "one read per scalar, a read and an iterate per container":
    var rng = initRand(77)
    for round in 0 ..< 100:
      var arena = initArena()
      let root = arena.randomTree(rng, depth = 4)
      var scalars, containers = 0
      var expected = initHashSet[(AccessKind, NodeId, uint32)]()
      arena.visits(root, scalars, containers, expected)
      arena.clearTracking()
      arena.pushConsumer(7)
      discard arena.toJson(root)
      arena.popConsumer()
      let log = arena.accesses
      check log.len == scalars + 2 * containers
      var got = initHashSet[(AccessKind, NodeId, uint32)]()
      for rec in log:
        check rec.consumerId == 7
        got.incl((rec.kind, rec.nodeId, rec.edge))
      check got == expected

  test "no records without a consumer":
    var rng = initRand(5)
    var arena = initArena()
    let root = arena.randomTree(rng, depth = 3)
    arena.clearTracking()
    discard arena.toJson(root)
    check arena.accesses.len == 0

  test "works with tracking disabled":
    var rng = initRand(6)
    var arena = initArena()
    let root = arena.randomTree(rng, depth = 3)
    let want = $arena.referenceToJson(root)
    arena.tracking = nil
    check $arena.toJson(root) == want

  test "retiring an empty object invalidates a toJson reader of it":
    const A = 1'u32
    const B = 2'u32
    var arena = initArena()
    let empty = arena.newObj()
    arena.pushConsumer(A)
    check arena.toJson(empty) == newJObject()
    arena.popConsumer()
    arena.pushConsumer(B)
    arena.retireSubtree(empty)
    arena.popConsumer()
    check A in arena.invalidatedBy(B)
