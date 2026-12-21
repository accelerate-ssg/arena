import std/[unittest, streams, strutils]
import arena_context_store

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

  test "a slice of the arena's own string heap, while the heap grows":
    var arena = initArena()
    let first = arena.newStr("the first string")
    let obj = arena.newObj()
    arena.objSet(obj, "the first key", first)
    let keyEntry = arena.entries[arena.nodes[uint32(obj)].entryOffset]
    var last = first
    var moves = 0
    for i in 0 ..< 3000:
      let before = arena.strings.capacity
      let n = arena.nodes[uint32(last)]
      last = arena.newStr(arena.heapSlice(n.strOffset, n.strLen))
      if arena.strings.capacity != before:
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
