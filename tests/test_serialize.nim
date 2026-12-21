import std/[unittest, streams, json, sets]
import arena_context_store/types
import arena_context_store/nodes
import arena_context_store/arrays
import arena_context_store/objects
import arena_context_store/api
import arena_context_store/origins
import arena_context_store/tracking
import arena_context_store/invalidation
import arena_context_store/loader
import arena_context_store/loader_json
import arena_context_store/serialize

proc roundTrip(arena: Arena): Arena =
  var s = newStringStream()
  arena.saveArena(s)
  s.setPosition(0)
  loadArena(s)

suite "Serialize - Round trip":
  test "a populated arena survives intact":
    var arena = initArena()
    let oid = arena.registerOrigin(sfYaml, "content/site.yaml")
    arena.pushOrigin(oid)
    let root = arena.fromJson(%*{
      "site": {"name": "Test", "count": 3, "ratio": 1.5, "on": true, "none": nil},
      "posts": [{"slug": "a"}, {"slug": "b"}],
    })
    arena.popOrigin()

    let back = roundTrip(arena)
    check back.toJson(root) == arena.toJson(root)
    check back.nodeCount == arena.nodeCount
    check back.getNodeOrigin(root) == oid
    check back.getSourcePath(back.getOrigin(oid).sourceId) == "content/site.yaml"
    check back.nodesFrom("content/site.yaml").len == arena.nodesFrom("content/site.yaml").len

  test "the access log survives and answers invalidation":
    var arena = initArena()
    let obj = arena.newObj()
    arena.objSet(obj, "a", arena.newInt(1))
    arena.objSet(obj, "b", arena.newInt(2))

    arena.pushConsumer(10)
    discard arena.objGet(obj, "a")
    arena.popConsumer()
    arena.pushConsumer(11)
    discard arena.objGet(obj, "b")
    arena.popConsumer()

    var back = roundTrip(arena)
    # A writer in the RELOADED arena invalidates using the persisted reads.
    back.pushConsumer(99)
    back.objSet(obj, "a", back.newInt(3))
    back.popConsumer()
    let stale = back.invalidatedBy(99'u32)
    check 10'u32 in stale
    check 11'u32 notin stale

  test "the string heap free list survives":
    var arena = initArena()
    let s1 = arena.newStr("short")
    arena.setStr(s1, "long enough to overflow the doubled slack of a five-byte string")
    let freeRegions = arena.stringFreeList.len
    check freeRegions > 0
    let back = roundTrip(arena)
    check back.stringFreeList == arena.stringFreeList
    check back.getStr(s1) == arena.getStr(s1)

  test "a reloaded arena keeps working: writes, merges, queries":
    var arena = initArena()
    let root = arena.fromJson(%*{"posts": [{"title": "One"}]})
    var back = roundTrip(arena)
    # Continue building on the reloaded arena.
    let posts = back.objGet(root, "posts")
    back.arrPush(posts, back.fromJson(%*{"title": "Two"}))
    check back.toJson(root) == %*{"posts": [{"title": "One"}, {"title": "Two"}]}

  test "wrong magic and wrong version are rejected":
    var junk = newStringStream()
    junk.write(0xDEADBEEF'u32)
    junk.setPosition(0)
    expect ArenaCacheError:
      discard loadArena(junk)

    var stale = newStringStream()
    stale.write(0x41435458'u32)
    stale.write(9999'u32)
    stale.setPosition(0)
    expect ArenaCacheError:
      discard loadArena(stale)

  test "an empty arena round trips":
    var arena = initArena()
    let back = roundTrip(arena)
    check back.nodeCount == 0

  test "a file cut short is rejected, wherever the cut is":
    var arena = initArena()
    let root = arena.fromJson(%*{"posts": [{"title": "One", "n": 1, "f": 1.5}]})
    arena.pushConsumer(1)
    discard arena.toJson(root)
    arena.popConsumer()
    var s = newStringStream()
    arena.saveArena(s)
    for len in countup(8, s.data.len - 1, 3):
      expect CatchableError:
        discard loadArena(newStringStream(s.data[0 ..< len]))

  test "a file with another memory layout is rejected":
    var s = newStringStream()
    initArena().saveArena(s)
    s.data[8] = char(uint8(s.data[8]) + 1)
    s.setPosition(0)
    expect ArenaCacheError:
      discard loadArena(s)

suite "Serialize - Key index":
  test "the cache version is 3":
    check ArenaCacheVersion == 3'u32

  test "a version 2 stream is rejected":
    var s = newStringStream()
    s.write(0x41435458'u32)
    s.write(2'u32)
    s.write(0'u32)
    s.setPosition(0)
    expect ArenaCacheError:
      discard loadArena(s)

  test "indexed objects work straight after loading, and keep working":
    var arena = initArena()
    let wide = arena.newObj(initialCap = 2)
    let other = arena.newObj(initialCap = 2)
    var keys, others: seq[string]
    for i in 0 ..< 1000:
      keys.add("content/" & $i & ".md")
      arena.objSet(wide, keys[^1], arena.newInt(int64(i)))
    for i in 0 ..< 3 * KeyIndexThreshold:
      others.add("o" & $i)
      arena.objSet(other, others[^1], arena.newInt(int64(i)))
    check arena.nodes[uint32(wide)].indexOffset != 0
    check arena.nodes[uint32(other)].indexOffset != 0

    var back = roundTrip(arena)
    check back.keyIndex == arena.keyIndex
    for i, key in keys:
      check back.getInt(back.objGet(wide, key)) == int64(i)
      check back.objHas(wide, key)
    check back.objGet(wide, "content/1000.md") == InvalidNodeId

    # Inserts that grow the tables past their loaded size, and deletes.
    for i in 1000 ..< 5000:
      keys.add("content/" & $i & ".md")
      back.objSet(wide, keys[^1], back.newInt(int64(i)))
    for i in 0 ..< 100:
      others.add("p" & $i)
      back.objSet(other, others[^1], back.newInt(int64(i)))
    for victim in [keys[0], keys[2500], keys[^1]]:
      check back.objDelete(wide, victim)
      check back.objGet(wide, victim) == InvalidNodeId
      keys.delete(keys.find(victim))
    var got: seq[string]
    for key in back.objKeys(wide):
      got.add(key)
    check got == keys
    for i, key in keys:
      check back.objGet(wide, key) == back.objGetVal(wide, i)
    for i, key in others:
      check back.objGet(other, key) == back.objGetVal(other, i)

    # And the grown arena round trips again.
    var again = roundTrip(back)
    for i, key in keys:
      check again.objGet(wide, key) == again.objGetVal(wide, i)
