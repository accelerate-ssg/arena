import std/[unittest, tables, strutils, random]
import arena_context_store/types
import arena_context_store/nodes
import arena_context_store/arrays
import arena_context_store/objects
import arena_context_store/origins
import arena_context_store/tracking

suite "Object - Creation":
  test "create empty object":
    var arena = initArena()
    let obj = arena.newObj()
    check arena.kind(obj) == nkObject
    check arena.objLen(obj) == 0

  test "create object with custom capacity":
    var arena = initArena()
    let obj = arena.newObj(initialCap = 32)
    check arena.objLen(obj) == 0

  test "multiple objects are independent":
    var arena = initArena()
    let o1 = arena.newObj()
    let o2 = arena.newObj()
    check o1 != o2
    check arena.objLen(o1) == 0
    check arena.objLen(o2) == 0

suite "Object - Set and Get":
  test "set and get single key":
    var arena = initArena()
    let obj = arena.newObj()
    let val = arena.newStr("hello")
    arena.objSet(obj, "greeting", val)
    check arena.objLen(obj) == 1
    check arena.objGet(obj, "greeting") == val
    check arena.getStr(arena.objGet(obj, "greeting")) == "hello"

  test "set and get multiple keys":
    var arena = initArena()
    let obj = arena.newObj()
    let v1 = arena.newStr("Alice")
    let v2 = arena.newInt(30)
    let v3 = arena.newBool(true)
    arena.objSet(obj, "name", v1)
    arena.objSet(obj, "age", v2)
    arena.objSet(obj, "active", v3)
    check arena.objLen(obj) == 3
    check arena.getStr(arena.objGet(obj, "name")) == "Alice"
    check arena.getInt(arena.objGet(obj, "age")) == 30
    check arena.getBool(arena.objGet(obj, "active")) == true

  test "get nonexistent key returns InvalidNodeId":
    var arena = initArena()
    let obj = arena.newObj()
    check arena.objGet(obj, "missing") == InvalidNodeId

  test "overwrite existing key":
    var arena = initArena()
    let obj = arena.newObj()
    let v1 = arena.newStr("old")
    let v2 = arena.newStr("new")
    arena.objSet(obj, "key", v1)
    check arena.getStr(arena.objGet(obj, "key")) == "old"
    arena.objSet(obj, "key", v2)
    check arena.objLen(obj) == 1  # still 1 entry
    check arena.getStr(arena.objGet(obj, "key")) == "new"

  test "keys are case-sensitive":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "Name", arena.newStr("upper"))
    arena.objSet(obj, "name", arena.newStr("lower"))
    check arena.objLen(obj) == 2
    check arena.getStr(arena.objGet(obj, "Name")) == "upper"
    check arena.getStr(arena.objGet(obj, "name")) == "lower"

  test "empty string key":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "", arena.newInt(42))
    check arena.objLen(obj) == 1
    check arena.getInt(arena.objGet(obj, "")) == 42

  test "unicode keys":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "名前", arena.newStr("太郎"))
    check arena.getStr(arena.objGet(obj, "名前")) == "太郎"

suite "Object - Has":
  test "objHas returns true for existing key":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "key", arena.newNull())
    check arena.objHas(obj, "key") == true

  test "objHas returns false for missing key":
    var arena = initArena()
    let obj = arena.newObj()
    check arena.objHas(obj, "missing") == false

suite "Object - Capacity Growth":
  test "grow beyond initial capacity":
    var arena = initArena()
    let obj = arena.newObj(initialCap = 2)
    arena.objSet(obj, "a", arena.newInt(1))
    arena.objSet(obj, "b", arena.newInt(2))
    # This triggers reallocation
    arena.objSet(obj, "c", arena.newInt(3))
    check arena.objLen(obj) == 3
    check arena.getInt(arena.objGet(obj, "a")) == 1
    check arena.getInt(arena.objGet(obj, "b")) == 2
    check arena.getInt(arena.objGet(obj, "c")) == 3

  test "many keys (stress test - linear scan)":
    var arena = initArena()
    let obj = arena.newObj(initialCap = 2)
    let count = 100
    for i in 0 ..< count:
      arena.objSet(obj, "key" & $i, arena.newInt(int64(i)))
    check arena.objLen(obj) == count
    for i in 0 ..< count:
      check arena.getInt(arena.objGet(obj, "key" & $i)) == int64(i)

suite "Object - Index Access":
  test "get key by index":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "first", arena.newInt(1))
    arena.objSet(obj, "second", arena.newInt(2))
    check arena.objGetKey(obj, 0) == "first"
    check arena.objGetKey(obj, 1) == "second"

  test "get value by index":
    var arena = initArena()
    let obj = arena.newObj()
    let v1 = arena.newInt(10)
    let v2 = arena.newInt(20)
    arena.objSet(obj, "a", v1)
    arena.objSet(obj, "b", v2)
    check arena.objGetVal(obj, 0) == v1
    check arena.objGetVal(obj, 1) == v2

suite "Object - Iteration":
  test "iterate empty object":
    var arena = initArena()
    let obj = arena.newObj()
    var count = 0
    for key, val in arena.objPairs(obj):
      count += 1
    check count == 0

  test "iterate object pairs":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "x", arena.newInt(1))
    arena.objSet(obj, "y", arena.newInt(2))
    arena.objSet(obj, "z", arena.newInt(3))
    var keys: seq[string]
    var vals: seq[int64]
    for key, val in arena.objPairs(obj):
      keys.add(key)
      vals.add(arena.getInt(val))
    check keys == @["x", "y", "z"]
    check vals == @[1'i64, 2, 3]

  test "iterate object keys":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "alpha", arena.newNull())
    arena.objSet(obj, "beta", arena.newNull())
    var keys: seq[string]
    for key in arena.objKeys(obj):
      keys.add(key)
    check keys == @["alpha", "beta"]

suite "Object - Delete":
  test "delete keeps the order of the remaining keys":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "a", arena.newInt(1))
    arena.objSet(obj, "b", arena.newInt(2))
    arena.objSet(obj, "c", arena.newInt(3))
    check arena.objDelete(obj, "b")
    check arena.objLen(obj) == 2
    check arena.objGet(obj, "b") == InvalidNodeId
    var keys: seq[string]
    for key in arena.objKeys(obj):
      keys.add(key)
    check keys == @["a", "c"]
    check arena.getInt(arena.objGet(obj, "c")) == 3

  test "delete of an absent key returns false":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "a", arena.newInt(1))
    check not arena.objDelete(obj, "missing")
    check arena.objLen(obj) == 1

  test "a deleted key can be set again":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "a", arena.newInt(1))
    arena.objSet(obj, "b", arena.newInt(2))
    check arena.objDelete(obj, "a")
    arena.objSet(obj, "a", arena.newInt(3))
    var keys: seq[string]
    for key in arena.objKeys(obj):
      keys.add(key)
    check keys == @["b", "a"]
    check arena.getInt(arena.objGet(obj, "a")) == 3

  test "delete the last key leaves an empty object":
    var arena = initArena()
    let obj = arena.newObj(initialCap = 1)
    arena.objSet(obj, "only", arena.newInt(1))
    check arena.objDelete(obj, "only")
    check arena.objLen(obj) == 0

suite "Object - Nested":
  test "object containing objects":
    var arena = initArena()
    let outer = arena.newObj()
    let inner = arena.newObj()
    arena.objSet(inner, "nested_key", arena.newStr("nested_val"))
    arena.objSet(outer, "child", inner)
    let got = arena.objGet(outer, "child")
    check arena.kind(got) == nkObject
    check arena.getStr(arena.objGet(got, "nested_key")) == "nested_val"

  test "object containing arrays":
    var arena = initArena()
    let obj = arena.newObj()
    let arr = newArr(arena)
    arrPush(arena, arr, arena.newInt(1))
    arrPush(arena, arr, arena.newInt(2))
    arena.objSet(obj, "items", arr)
    let gotArr = arena.objGet(obj, "items")
    check arena.kind(gotArr) == nkArray

  test "independent objects don't interfere after growth":
    var arena = initArena()
    let o1 = arena.newObj(initialCap = 2)
    let o2 = arena.newObj(initialCap = 2)
    # Fill both past capacity
    for i in 0 ..< 10:
      arena.objSet(o1, "a" & $i, arena.newInt(int64(i)))
      arena.objSet(o2, "b" & $i, arena.newInt(int64(i * 100)))
    # Verify both are intact
    for i in 0 ..< 10:
      check arena.getInt(arena.objGet(o1, "a" & $i)) == int64(i)
      check arena.getInt(arena.objGet(o2, "b" & $i)) == int64(i * 100)

# ─── Key index ───────────────────────────────────────────────────────
#
# Objects wider than KeyIndexThreshold get a hash index in arena.keyIndex.
# These tests are written against the constant, not a literal, so they keep
# covering the boundary when the threshold is tuned.

const T = KeyIndexThreshold

proc indexed(arena: Arena, obj: NodeId): bool =
  arena.nodes[uint32(obj)].indexOffset != 0

proc keysOf(arena: Arena, obj: NodeId): seq[string] =
  for key in arena.objKeys(obj):
    result.add(key)

proc fill(arena: var Arena, obj: NodeId, keys: openArray[string]) =
  for i, key in keys:
    arena.objSet(obj, key, arena.newInt(int64(i)))

proc checkAll(arena: Arena, obj: NodeId, keys: openArray[string]): bool =
  ## Every key is found at its position, and objHas agrees.
  result = arena.objLen(obj) == keys.len
  for i, key in keys:
    let v = arena.objGet(obj, key)
    if v != arena.objGetVal(obj, i) or not arena.objHas(obj, key):
      return false

proc firstFullCollision(): (string, string) =
  ## Two different keys with the same 32-bit hash, found by brute force.
  var seen = initTable[uint32, string]()
  for i in 0 ..< 4_000_000:
    let key = "c" & $i
    let h = keyHash(key)
    if h in seen:
      return (seen[h], key)
    seen[h] = key
  raise newException(AssertionDefect, "no collision found")

suite "Object - Key hash":
  test "the hash is pinned: it is persisted in the cache":
    # A change here must bump ArenaCacheVersion.
    check keyHash("") == 0xAB3E7C0B'u32
    check keyHash("a") == 0x1A80B1B3'u32
    check keyHash("content/posts/hello-world.md") == 0x1133C2EB'u32
    check keyHash("名前") == 0x52F71A8B'u32

  test "the hash of heap bytes equals the hash of the string":
    let s = "posts/2024/01/x.md"
    var bytes: seq[byte]
    for c in s: bytes.add(byte(c))
    check keyHash(bytes) == keyHash(s)

suite "Object - Key index":
  test "small objects have no index; one past the threshold does":
    var arena = initArena()
    let obj = arena.newObj()
    var keys: seq[string]
    for i in 0 ..< T:
      keys.add("k" & $i)
    arena.fill(obj, keys)
    check not arena.indexed(obj)
    arena.objSet(obj, "one more", arena.newNull())
    keys.add("one more")
    check arena.indexed(obj)
    check arena.checkAll(obj, keys)

  test "several thousand keys: hits, misses, has, rebinds, order":
    var arena = initArena()
    let obj = arena.newObj(initialCap = 2)
    var keys: seq[string]
    for i in 0 ..< 5000:
      keys.add("content/posts/" & $i & ".md")
    arena.fill(obj, keys)
    check arena.indexed(obj)
    check arena.checkAll(obj, keys)
    for i, key in keys:
      check arena.getInt(arena.objGet(obj, key)) == int64(i)
    for i in 5000 ..< 6000:
      check arena.objGet(obj, "content/posts/" & $i & ".md") == InvalidNodeId
      check not arena.objHas(obj, "content/posts/" & $i & ".md")
    check arena.objGet(obj, "content/posts/") == InvalidNodeId
    check arena.objGet(obj, "") == InvalidNodeId
    # Rebind every other key in place.
    for i in countup(0, keys.high, 2):
      arena.objSet(obj, keys[i], arena.newInt(-int64(i)))
    check arena.objLen(obj) == keys.len
    check arena.keysOf(obj) == keys
    for i, key in keys:
      let want = if i mod 2 == 0: -int64(i) else: int64(i)
      check arena.getInt(arena.objGet(obj, key)) == want

  test "growth through several table relocations":
    var arena = initArena()
    let obj = arena.newObj(initialCap = 1)
    var keys: seq[string]
    var offsets: seq[uint32]
    for i in 0 ..< 3000:
      let key = "g" & $i
      arena.objSet(obj, key, arena.newInt(int64(i)))
      keys.add(key)
      let off = arena.nodes[uint32(obj)].indexOffset
      if off != 0 and (offsets.len == 0 or offsets[^1] != off):
        offsets.add(off)
        # Right after each relocation every key is still found.
        check arena.checkAll(obj, keys)
    check offsets.len >= 4
    check arena.checkAll(obj, keys)

  test "crossing the threshold in both directions":
    var arena = initArena()
    let obj = arena.newObj()
    var keys: seq[string]
    for i in 0 ..< T + 5:
      keys.add("x" & $i)
      arena.objSet(obj, keys[^1], arena.newInt(int64(i)))
      check arena.checkAll(obj, keys)
    check arena.indexed(obj)
    # Delete back down below the threshold, checking at every step.
    while keys.len > T div 2:
      let victim = keys[keys.len div 2]
      check arena.objDelete(obj, victim)
      keys.delete(keys.len div 2)
      check arena.objGet(obj, victim) == InvalidNodeId
      check arena.checkAll(obj, keys)
      check arena.keysOf(obj) == keys
    # And up again past it.
    for i in 0 ..< T * 2:
      keys.add("y" & $i)
      arena.objSet(obj, keys[^1], arena.newInt(int64(i)))
      check arena.checkAll(obj, keys)
    check arena.keysOf(obj) == keys

  test "keys colliding in the table":
    # Keys whose hashes share the low 12 bits land on the same slot in any
    # table of up to 4096 slots, forming one long probe cluster.
    var colliding: seq[string]
    let target = keyHash("seed") and 0xFFF'u32
    var i = 0
    while colliding.len < 3 * T:
      let key = "s" & $i
      if (keyHash(key) and 0xFFF'u32) == target:
        colliding.add(key)
      inc i
    var arena = initArena()
    let obj = arena.newObj()
    var keys: seq[string]
    # Interleave with ordinary keys so clusters also wrap other entries.
    for j, key in colliding:
      keys.add(key)
      keys.add("plain" & $j)
    arena.fill(obj, keys)
    check arena.indexed(obj)
    check arena.checkAll(obj, keys)
    for j in 0 ..< 200:
      let probe = "miss" & $j
      check arena.objGet(obj, probe) == InvalidNodeId
    # Deleting from the middle of the cluster keeps the rest reachable.
    for victim in [colliding[0], colliding[5], colliding[^1], colliding[T]]:
      check arena.objDelete(obj, victim)
      keys.delete(keys.find(victim))
      check arena.objGet(obj, victim) == InvalidNodeId
      check arena.checkAll(obj, keys)
    arena.objSet(obj, colliding[5], arena.newInt(555))
    keys.add(colliding[5])
    check arena.checkAll(obj, keys)
    check arena.getInt(arena.objGet(obj, colliding[5])) == 555

  test "keys with the same full hash are told apart":
    let (a, b) = firstFullCollision()
    check a != b
    check keyHash(a) == keyHash(b)
    var arena = initArena()
    let obj = arena.newObj()
    var keys: seq[string]
    for i in 0 ..< T + 1:
      keys.add("f" & $i)
    keys.add(a)
    arena.fill(obj, keys)
    check arena.indexed(obj)
    check arena.objGet(obj, b) == InvalidNodeId
    check not arena.objHas(obj, b)
    check not arena.objDelete(obj, b)
    arena.objSet(obj, b, arena.newInt(77))
    keys.add(b)
    check arena.checkAll(obj, keys)
    check arena.getInt(arena.objGet(obj, b)) == 77
    check arena.getInt(arena.objGet(obj, a)) == int64(T + 1)
    check arena.objDelete(obj, a)
    keys.delete(keys.find(a))
    check arena.objGet(obj, a) == InvalidNodeId
    check arena.getInt(arena.objGet(obj, b)) == 77
    check arena.checkAll(obj, keys)

  test "empty key, last-byte differences, equal-length long keys":
    var arena = initArena()
    let obj = arena.newObj()
    let long = repeat('L', 300)
    var keys = @[""]
    for c in "abcdefghij":
      keys.add("prefix/shared/" & c)
    for c in "0123456789":
      keys.add(long & c)
    arena.fill(obj, keys)
    check arena.indexed(obj)
    check arena.checkAll(obj, keys)
    check arena.getInt(arena.objGet(obj, "")) == 0
    check arena.objGet(obj, "prefix/shared/") == InvalidNodeId
    check arena.objGet(obj, "prefix/shared/k") == InvalidNodeId
    check arena.objGet(obj, long) == InvalidNodeId
    check arena.objGet(obj, long & "x") == InvalidNodeId
    check arena.objDelete(obj, "")
    keys.delete(0)
    check arena.objGet(obj, "") == InvalidNodeId
    check arena.checkAll(obj, keys)
    arena.objSet(obj, "", arena.newInt(9))
    keys.add("")
    check arena.checkAll(obj, keys)

  test "delete from the front, the middle and the end of an indexed object":
    var arena = initArena()
    let obj = arena.newObj()
    var keys: seq[string]
    for i in 0 ..< 4 * T:
      keys.add("d" & $i)
    arena.fill(obj, keys)
    for where in ["front", "middle", "end", "front", "third", "end"]:
      let pos = case where
        of "front": 0
        of "middle": keys.len div 2
        of "third": keys.len div 3
        else: keys.high
      let victim = keys[pos]
      check arena.objDelete(obj, victim)
      keys.delete(pos)
      check arena.objGet(obj, victim) == InvalidNodeId
      check not arena.objHas(obj, victim)
      check arena.checkAll(obj, keys)
      check arena.keysOf(obj) == keys
    for i in 0 ..< 3 * T:
      keys.add("new" & $i)
      arena.objSet(obj, keys[^1], arena.newInt(int64(i)))
    check arena.checkAll(obj, keys)
    check arena.keysOf(obj) == keys

  test "deleting every key of an indexed object, then refilling it":
    var arena = initArena()
    let obj = arena.newObj()
    var keys: seq[string]
    for i in 0 ..< 3 * T:
      keys.add("e" & $i)
    arena.fill(obj, keys)
    for key in keys:
      check arena.objDelete(obj, key)
    check arena.objLen(obj) == 0
    for key in keys:
      check arena.objGet(obj, key) == InvalidNodeId
    arena.fill(obj, keys)
    check arena.checkAll(obj, keys)

  test "two indexed objects whose regions interleave do not disturb each other":
    var arena = initArena()
    let o1 = arena.newObj(initialCap = 1)
    let o2 = arena.newObj(initialCap = 1)
    var k1, k2: seq[string]
    for i in 0 ..< 2000:
      k1.add("one/" & $i)
      arena.objSet(o1, k1[^1], arena.newInt(int64(i)))
      k2.add("two/" & $i)
      arena.objSet(o2, k2[^1], arena.newInt(int64(i * 10)))
      if i mod 3 == 0 and i > 2 * T:
        let victim = k1[i div 2]
        check arena.objDelete(o1, victim)
        k1.delete(i div 2)
    check arena.indexed(o1) and arena.indexed(o2)
    check arena.nodes[uint32(o1)].indexOffset != arena.nodes[uint32(o2)].indexOffset
    check arena.checkAll(o1, k1)
    check arena.checkAll(o2, k2)
    check arena.keysOf(o1) == k1
    check arena.keysOf(o2) == k2
    for key in k2:
      check arena.objGet(o1, key) == InvalidNodeId
    for i in 0 ..< 2000:
      check arena.getInt(arena.objGet(o2, "two/" & $i)) == int64(i * 10)

  test "an arena not made by initArena still indexes correctly":
    var arena = Arena(tracking: TrackingLog())
    let obj = arena.newObj()
    var keys: seq[string]
    for i in 0 ..< 3 * T:
      keys.add("z" & $i)
    arena.fill(obj, keys)
    check arena.indexed(obj)
    check arena.checkAll(obj, keys)

  test "rebinding a key of an indexed object chains origins":
    var arena = initArena()
    let obj = arena.newObj()
    var keys: seq[string]
    for i in 0 ..< 2 * T:
      keys.add("o" & $i)
    arena.fill(obj, keys)
    let first = arena.registerOrigin(sfJson, "a.json")
    let second = arena.registerOrigin(sfYaml, "b.yaml")
    arena.pushOrigin(first)
    arena.objSet(obj, "o7", arena.newInt(1))
    arena.popOrigin()
    arena.pushOrigin(second)
    let v = arena.newInt(2)
    arena.popOrigin()
    arena.objSet(obj, "o7", v)
    check arena.objGet(obj, "o7") == v
    check arena.originHistory(v).len == 2
    check arena.getOrigin(arena.getNodeOrigin(v)).previous == first

suite "Object - Key index access records":
  test "an indexed object records exactly what the linear path would":
    # A random sequence of gets, sets, has and deletes on an object above
    # the threshold. The expected records are computed from entry positions
    # in a plain model of the object, the way the linear scan defines them.
    var arena = initArena()
    let obj = arena.newObj(initialCap = 2)
    var model: seq[string]
    for i in 0 ..< 4 * T:
      model.add("r" & $i)
    arena.fill(obj, model)
    var values: seq[NodeId]
    for i in 0 ..< 2000:
      values.add(arena.newInt(int64(i)))

    var rng = initRand(20261221)
    var expected: seq[AccessRecord]
    let consumer = 7'u32
    proc rec(kind: AccessKind, edge = NoEdge): AccessRecord =
      AccessRecord(kind: kind, nodeId: obj, edge: edge, consumerId: consumer)

    arena.pushConsumer(consumer)
    for step in 0 ..< 2000:
      let key = "r" & $rng.rand(6 * T)  # about a third of them absent
      let pos = model.find(key)
      case rng.rand(3)
      of 0:
        let got = arena.objGet(obj, key)
        if pos >= 0:
          check got != InvalidNodeId
          expected.add(rec(akRead, uint32(pos)))
        else:
          check got == InvalidNodeId
          expected.add(rec(akIterate))
      of 1:
        arena.objSet(obj, key, values[step])
        if pos >= 0:
          expected.add(rec(akWrite, uint32(pos)))
        else:
          expected.add(rec(akWrite, uint32(model.len)))
          model.add(key)
      of 2:
        check arena.objHas(obj, key) == (pos >= 0)
        expected.add(rec(akIterate))
      else:
        check arena.objDelete(obj, key) == (pos >= 0)
        if pos >= 0:
          for j in pos ..< model.len:
            expected.add(rec(akWrite, uint32(j)))
          model.delete(pos)
    arena.popConsumer()

    check arena.indexed(obj)
    check arena.tracking.accesses.len == expected.len
    check arena.tracking.accesses == expected
    check arena.keysOf(obj) == model
