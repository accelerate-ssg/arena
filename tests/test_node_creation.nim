import std/[unittest, streams, strutils, tables, json]
import arena_context_store

proc capOf[T](s: seq[T]): int =
  ## `s.capacity`, which does not compile on Nim 2.0.0. Before 2.0.6 it is
  ## read from the seq's payload, which starts with the capacity, the way
  ## that version's `capacity` means to.
  when (NimMajor, NimMinor, NimPatch) >= (2, 0, 6):
    s.capacity
  else:
    type Raw = object
      len: int
      p: ptr int
    let raw = cast[ptr Raw](unsafeAddr s)
    if raw.p == nil: 0 else: raw.p[] and not (1 shl (sizeof(int) * 8 - 2))

proc canonicalNode(n: Node): Node =
  ## `n` with its padding and unused union bytes zeroed.
  var buf: array[sizeof(Node), byte]
  copyMem(addr buf[0], unsafeAddr n, 1)  # the kind
  template field(name: untyped) =
    copyMem(addr buf[offsetOf(Node, name)], unsafeAddr n.name, sizeof(n.name))
  case n.kind
  of nkNull: discard
  of nkBool: field(boolVal)
  of nkInt: field(intVal)
  of nkFloat: field(floatVal)
  of nkString:
    field(strOffset); field(strLen); field(strCap)
  of nkArray:
    field(childOffset); field(childLen); field(childCap)
  of nkObject:
    field(entryOffset); field(entryCount); field(entryCap); field(indexOffset)
  copyMem(addr result, addr buf[0], sizeof(Node))

proc saveBytes(arena: Arena): string =
  ## Everything the arena saves: nodes, strings, free list, entries,
  ## children, key index, sources, origins, node origins and access records.
  ##
  ## Saved from a copy whose records have their padding zeroed. The blocks
  ## are written as they are in memory, and the padding after the one-byte
  ## kind of a Node, Origin or AccessRecord holds whatever the stack held
  ## when the record was built, so without this two arenas with the same
  ## content can save different bytes.
  var c = arena
  for n in c.nodes.mitems:
    n = canonicalNode(n)
  for o in c.origins.mitems:
    let v = o
    zeroMem(addr o, sizeof(o))
    o.format = v.format
    o.sourceId = v.sourceId
    o.offset = v.offset
    o.previous = v.previous
  if arena.tracking != nil:
    c.tracking = TrackingLog(accesses: arena.accesses)
    for r in c.tracking.accesses.mitems:
      let v = r
      zeroMem(addr r, sizeof(r))
      r.kind = v.kind
      r.nodeId = v.nodeId
      r.edge = v.edge
      r.consumerId = v.consumerId
  var s = newStringStream()
  c.saveArena(s)
  s.data
template chars(s: string): untyped =
  ## `s` as a slice rather than a `string`, so the slice overloads are used.
  s.toOpenArray(0, s.high)

template heapSlice(arena: Arena, offset, length: uint32): untyped =
  ## A slice of the arena's own string heap.
  cast[ptr UncheckedArray[char]](unsafeAddr arena.strings[offset]).toOpenArray(
    0, int(length) - 1)

const Texts = ["", "a", "hello", "ünïcødé", "a\0b", "0123456789abcdef0123"]

proc buildStrings(slices: bool): Arena =
  ## String nodes and object members, through either the `string`
  ## overloads or the slice ones, under a pushed origin and consumer.
  result = initArena()
  let origin = result.registerOrigin(sfJson, "a.json")
  let other = result.registerOrigin(sfYaml, "b.yaml")
  result.pushOrigin(origin)
  result.pushConsumer(7)
  var keys = @Texts
  for i in 0 ..< 20:
    keys.add("key-" & $i)  # wide enough for a key index
  let obj = result.newObj(initialCap = 2)
  let small = result.newObj(initialCap = 0)
  for i, key in keys:
    let text = Texts[i mod Texts.len]
    let v = if slices: result.newStr(text.chars) else: result.newStr(text)
    if slices: result.objSet(obj, key.chars, v) else: result.objSet(obj, key, v)
    if i < Texts.len:
      if slices: result.objSet(small, key.chars, v) else: result.objSet(small, key, v)
  # Rebinding existing keys, the empty one among them, from another origin:
  # the origins chain.
  result.pushOrigin(other)
  for key in ["", "hello", "key-3", "key-19"]:
    let v = result.newInt(1)
    if slices: result.objSet(obj, key.chars, v) else: result.objSet(obj, key, v)
    let w = result.newInt(2)
    if slices: result.objSet(small, key.chars, w) else: result.objSet(small, key, w)
  result.popOrigin()
  result.popConsumer()
  result.popOrigin()

suite "Node creation - slice overloads":
  test "give the same nodes, strings, entries, index, origins and records":
    let viaString = buildStrings(slices = false)
    let viaSlice = buildStrings(slices = true)
    check viaSlice.accesses.len > 0
    check viaSlice.accesses == viaString.accesses
    check viaSlice.nodeOrigins == viaString.nodeOrigins
    check viaSlice.origins == viaString.origins
    check viaSlice.keyIndex == viaString.keyIndex
    check saveBytes(viaSlice) == saveBytes(viaString)

  test "the empty string and the empty key":
    var arena = initArena()
    let s = arena.newStr("".chars)
    check arena.getStr(s) == ""
    let obj = arena.newObj()
    arena.objSet(obj, "".chars, s)
    check arena.objLen(obj) == 1
    check arena.objGet(obj, "") == s
    check arena.objGetKey(obj, 0) == ""
    var twin = initArena()
    let t = twin.newStr("")
    let o = twin.newObj()
    twin.objSet(o, "", t)
    check saveBytes(arena) == saveBytes(twin)

  test "a part of a longer string":
    var arena = initArena()
    let text = "prefix-value-suffix"
    let s = arena.newStr(text.toOpenArray(7, 11))
    check arena.getStr(s) == "value"
    let obj = arena.newObj()
    arena.objSet(obj, text.toOpenArray(0, 5), s)
    check arena.objGet(obj, "prefix") == s

  # Without allocString's guard this still passes in a plain build, since a
  # read of the freed heap usually sees the old bytes. Built with
  # -d:useMalloc and -fsanitize=address it then fails with a
  # heap-use-after-free; with the guard it is clean.
  test "a slice of the arena's own string heap, while the heap grows":
    var arena = initArena()
    let first = arena.newStr("the first string")
    let obj = arena.newObj()
    arena.objSet(obj, "the first key", first)
    let keyEntry = arena.entries[arena.nodes[uint32(obj)].entryOffset]
    var last = first
    var moves = 0
    for i in 0 ..< 3000:
      let before = arena.strings.capOf
      let n = arena.nodes[uint32(last)]
      last = arena.newStr(arena.heapSlice(n.strOffset, n.strLen))
      if arena.strings.capOf != before:
        inc moves
      # A key taken from the heap, as a new key and as a value's text.
      let k = arena.newStr(arena.heapSlice(keyEntry.keyOffset, keyEntry.keyLen))
      check arena.getStr(k) == "the first key"
    check moves > 3
    check arena.getStr(last) == "the first string"
    # A key given as a slice of another key of the same arena.
    let other = arena.newObj(initialCap = 0)
    for i in 0 ..< 40:
      let v = arena.newInt(i)
      arena.objSet(other, arena.heapSlice(keyEntry.keyOffset, keyEntry.keyLen), v)
    check arena.objLen(other) == 1
    check arena.getInt(arena.objGet(other, "the first key")) == 39

proc buildWide(width, initialCap: int, useNew, withDelete: bool): Arena =
  ## An object of `width` keys appended with objSet or objSetNew, under a
  ## pushed origin and consumer, then every key looked up.
  result = initArena()
  result.pushOrigin(result.registerOrigin(sfJson, "a.json"))
  result.pushConsumer(5)
  discard result.newStr("before")
  let obj = result.newObj(initialCap = initialCap)
  var keys: seq[string]
  for i in 0 ..< width:
    keys.add(if i == 5: "" else: "key-" & $i)
  for i, key in keys:
    let v = if i mod 3 == 0: result.newStr("v" & $i) else: result.newInt(i)
    if useNew: result.objSetNew(obj, key, v) else: result.objSet(obj, key, v)
    if withDelete and i == width div 2:
      # An object that had a key taken out, with or without an index.
      check result.objDelete(obj, keys[1])
  for key in keys:
    discard result.objGet(obj, key)
  let later = result.newInt(-1)
  result.objSet(obj, "key-2", later)
  result.popConsumer()
  result.popOrigin()

suite "Node creation - objSetNew":
  test "is objSet on a new key: same entries, growth, index and records":
    var cases = 0
    for width in [1, 7, 8, 9, 16, 17, 18, 32, 33, 34, 64, 65, 66, 100]:
      for initialCap in [0, 1, 8, 16, 17, 200]:
        for withDelete in [false, true]:
          if withDelete and width < 3:
            continue
          let viaSet = buildWide(width, initialCap, useNew = false, withDelete)
          let viaNew = buildWide(width, initialCap, useNew = true, withDelete)
          check viaNew.accesses == viaSet.accesses
          check viaNew.keyIndex == viaSet.keyIndex
          check viaNew.entries == viaSet.entries
          check saveBytes(viaNew) == saveBytes(viaSet)
          if width - ord(withDelete) > KeyIndexThreshold:
            check viaNew.keyIndex.len > 1
          inc cases
    check cases == 162

  test "a slice key, and a key from the arena's own heap":
    var arena = initArena()
    let obj = arena.newObj(initialCap = 0)
    let text = "alpha-beta"
    let a = arena.newInt(1)
    arena.objSetNew(obj, text.toOpenArray(0, 4), a)
    let e = arena.entries[arena.nodes[uint32(obj)].entryOffset]
    let other = arena.newObj(initialCap = 0)
    for i in 0 ..< 30:
      let v = arena.newInt(i)
      if i == 0:
        arena.objSetNew(other, arena.heapSlice(e.keyOffset, e.keyLen), v)
      else:
        arena.objSetNew(other, "k" & $i, v)
    check arena.objGet(obj, "alpha") == a
    check arena.getInt(arena.objGet(other, "alpha")) == 0
    check arena.getInt(arena.objGet(other, "k29")) == 29
    check arena.objLen(other) == 30

  test "a node that is not an object raises":
    var arena = initArena()
    let n = arena.newInt(1)
    let v = arena.newInt(2)
    expect ValueError:
      arena.objSetNew(n, "k", v)

  when not defined(release) and not defined(danger):
    test "a key the object holds fails the check of debug builds":
      var arena = initArena()
      let small = arena.newObj()
      let wide = arena.newObj()
      for i in 0 ..< 20:
        let v = arena.newInt(i)
        arena.objSet(wide, "k" & $i, v)
      let v = arena.newInt(0)
      arena.objSet(small, "k", v)
      arena.pushConsumer(1)
      expect AssertionDefect:
        arena.objSetNew(small, "k", v)
      expect AssertionDefect:
        arena.objSetNew(wide, "k7", v)
      arena.popConsumer()
      check arena.accesses.len == 0
      check arena.objLen(small) == 1
      check arena.objLen(wide) == 20

suite "Node creation - container slots":
  const Empty = Entry(keyOffset: 0, keyLen: 0, valueNode: InvalidNodeId)

  test "newObj and newArr reserve empty slots":
    var arena = initArena()
    discard arena.newArr(initialCap = 0)
    discard arena.newObj(initialCap = 0)
    check arena.children.len == 0
    check arena.entries.len == 0
    let a = arena.newArr(initialCap = 5)
    let o = arena.newObj(initialCap = 3)
    check arena.children == @[InvalidNodeId, InvalidNodeId, InvalidNodeId,
                              InvalidNodeId, InvalidNodeId]
    check arena.entries == @[Empty, Empty, Empty]
    check arena.nodes[uint32(a)].childCap == 5
    check arena.nodes[uint32(o)].entryCap == 3

  test "growth copies the members, adds the new one and leaves empty slots":
    var arena = initArena()
    let a = arena.newArr(initialCap = 2)
    let o = arena.newObj(initialCap = 2)
    var ids: seq[NodeId]
    for i in 0 ..< 3:
      ids.add(arena.newInt(i))
      arena.arrPush(a, ids[^1])
      arena.objSet(o, "k" & $i, ids[^1])
    let an = arena.nodes[uint32(a)]
    check an.childOffset == 2
    check an.childCap == 4
    check arena.children[2 .. 5] == @[ids[0], ids[1], ids[2], InvalidNodeId]
    let on = arena.nodes[uint32(o)]
    check on.entryOffset == 2
    check on.entryCap == 8
    for i in 0 ..< 3:
      check arena.entries[2 + i].valueNode == ids[i]
      check arena.keyEquals(o, i, "k" & $i)
    for i in 3 ..< 8:
      check arena.entries[2 + i] == Empty
    check arena.entries.len == 10
    # An empty object or array that grows from no capacity at all.
    let e = arena.newObj(initialCap = 0)
    let f = arena.newArr(initialCap = 0)
    arena.objSet(e, "x", ids[0])
    arena.arrPush(f, ids[0])
    check arena.objGet(e, "x") == ids[0]
    check arena.arrGet(f, 0) == ids[0]
    check arena.nodes[uint32(e)].entryCap == 8
    check arena.nodes[uint32(f)].childCap == 4

proc treeA(arena: var Arena) =
  ## A tree that leaves something in every buffer: sources and origins, a
  ## free list, an indexed object with a deleted key, access records, an
  ## unbalanced consumer stack.
  let origin = arena.registerOrigin(sfYaml, "a.yaml")
  arena.pushOrigin(origin)
  arena.pushConsumer(1)
  let root = arena.newObj(initialCap = 1)
  for i in 0 ..< 30:
    let v = arena.newStr("value number " & $i)
    arena.objSet(root, "a" & $i, v)
  check arena.objDelete(root, "a3")
  let s = arena.newStr("x")
  let list = arena.newArr(initialCap = 1)
  for i in 0 ..< 10:
    let v = arena.newFloat(i.float)
    arena.arrPush(list, v)
  arena.objSet(root, "list", list)
  arena.objSet(root, "s", s)
  arena.setStr(s, 'y'.repeat(100))  # relocates: a free region
  arena.popOrigin()
  arena.pushConsumer(2)  # left pushed on purpose

proc treeB(arena: var Arena): NodeId =
  ## Another tree, with a wide object, under its own origin and consumer.
  let origin = arena.registerOrigin(sfJson, "b.json")
  arena.pushOrigin(origin)
  let tracked = arena.tracking != nil
  if tracked: arena.pushConsumer(7)
  result = arena.loadJson("""{"title": "B", "tags": ["x", "y"], "n": 3}""")
  let wide = arena.newObj(initialCap = 4)
  for i in 0 ..< 20:
    let v = arena.newInt(i)
    arena.objSet(wide, "b" & $i, v)
  arena.objSet(result, "wide", wide)
  let copied = arena.newStr("tail")
  arena.objSet(result, "tail", copied)
  if tracked: arena.popConsumer()
  arena.popOrigin()

suite "Node creation - reserve":
  test "makes room without changing anything":
    var arena = initArena()
    let before = arena.newStr("before")
    let snapshot = saveBytes(arena)
    arena.reserve(nodes = 1000, strings = 50_000, entries = 2000, children = 500)
    check saveBytes(arena) == snapshot
    check arena.getStr(before) == "before"
    check arena.nodes.capOf >= 1001
    check arena.nodeOrigins.capOf >= 1001
    check arena.strings.capOf >= arena.strings.len + 50_000
    check arena.entries.capOf >= 2000
    check arena.children.capOf >= 500
    arena.reserve()  # nothing more
    check saveBytes(arena) == snapshot
    # Asking for no more than the room there is moves nothing.
    let caps = [arena.nodes.capOf, arena.nodeOrigins.capOf, arena.strings.capOf,
                arena.entries.capOf, arena.children.capOf]
    let at = [cast[uint](addr arena.nodes[0]), cast[uint](addr arena.strings[0])]
    arena.reserve(nodes = 10, strings = 100, entries = 10, children = 10)
    check [arena.nodes.capOf, arena.nodeOrigins.capOf, arena.strings.capOf,
           arena.entries.capOf, arena.children.capOf] == caps
    check [cast[uint](addr arena.nodes[0]), cast[uint](addr arena.strings[0])] == at
    check saveBytes(arena) == snapshot

  test "the buffers do not move while that much is added":
    var src = initArena()
    let root = src.loadJson("""{"a": [1, 2, {"b": "text", "c": [true, null]}], "d": "more"}""")
    var dst = initArena()
    dst.reserve(nodes = src.nodes.len, strings = src.strings.len,
                entries = src.entries.len, children = src.children.len)
    let caps = [dst.nodes.capOf, dst.nodeOrigins.capOf, dst.strings.capOf,
                dst.entries.capOf, dst.children.capOf]
    let copy = dst.copySubtree(src, root)
    check [dst.nodes.capOf, dst.nodeOrigins.capOf, dst.strings.capOf,
           dst.entries.capOf, dst.children.capOf] == caps
    var plain = initArena()
    discard plain.copySubtree(src, root)
    check saveBytes(dst) == saveBytes(plain)
    check dst.toJson(copy) == src.toJson(root)

suite "Node creation - resetArena":
  test "empties every buffer and keeps their capacity":
    var arena = initArena()
    arena.registerJsonLoader()
    arena.treeA()
    check arena.stringFreeList.len > 0
    check arena.keyIndex.len > 1
    check arena.accesses.len > 0
    let log = arena.tracking
    let caps = [arena.nodes.capOf, arena.strings.capOf,
                arena.entries.capOf, arena.children.capOf]
    arena.resetArena()
    check arena.nodes.len == 0
    check arena.strings.len == 0
    check arena.entries.len == 0
    check arena.children.len == 0
    check arena.keyIndex == @[0'u32]
    check arena.stringFreeList.len == 0
    check arena.sources.len == 0
    check arena.origins.len == 0
    check arena.nodeOrigins.len == 0
    check arena.originStack.len == 0
    check arena.currentOrigin() == InvalidOriginId
    check arena.tracking == log
    check arena.accesses.len == 0
    check arena.tracking.cleared.len == 0
    check arena.tracking.settledLen == 0
    check arena.currentConsumer() == InvalidConsumerId
    check arena.loaders.len == 1
    check [arena.nodes.capOf, arena.strings.capOf,
           arena.entries.capOf, arena.children.capOf] == caps
    check saveBytes(arena) == saveBytes(initArena())

  test "tree B after a reset saves what tree B in a fresh arena saves":
    var reused = initArena()
    reused.treeA()
    reused.clearTracking(1)  # a cleared consumer, not yet settled
    reused.resetArena()
    let a = reused.treeB()
    var fresh = initArena()
    let b = fresh.treeB()
    check a == b
    check reused.accesses.len > 0
    check reused.accesses == fresh.accesses
    check reused.nodes[uint32(reused.objGet(a, "wide"))].indexOffset != 0
    check saveBytes(reused) == saveBytes(fresh)
    # And the reused arena keeps working like the fresh one.
    let more = reused.newStr("more")
    let more2 = fresh.newStr("more")
    reused.objSet(a, "more", more)
    fresh.objSet(b, "more", more2)
    check saveBytes(reused) == saveBytes(fresh)

  test "an arena without tracking stays without":
    var arena = initArena()
    arena.tracking = nil
    discard arena.treeB()
    arena.resetArena()
    check arena.tracking == nil
    let root = arena.treeB()
    var fresh = initArena()
    fresh.tracking = nil
    discard fresh.treeB()
    check saveBytes(arena) == saveBytes(fresh)
    check arena.getStr(arena.objGet(root, "title")) == "B"
