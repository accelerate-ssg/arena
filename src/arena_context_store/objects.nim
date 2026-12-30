## Object operations for the arena context store.
##
## Objects store key-value pairs in the entries buffer, in insertion order.
## Small objects find a key by a linear scan of their entries. An object that
## grows past KeyIndexThreshold entries also gets a hash index: a region of
## Arena.keyIndex holding an open-addressing table (linear probing) that maps
## a key to its entry. The index only speeds up the search; the entries stay
## the one source of truth for order, keys and values, and every proc records
## exactly the accesses the linear scan would.
##
## An index region at offset `off` is laid out as:
##
##   keyIndex[off]                 mask: slot count - 1 (a power of two)
##   keyIndex[off + 1 + 2*s]       the key's hash, for slot s
##   keyIndex[off + 2 + 2*s]       entry index + 1 (0 = empty slot)
##
## Entry indices are relative to the object, so relocating its entries does
## not touch the index. A table that fills past KeyIndexMaxLoadPercent moves
## to a twice as large region at the end of the buffer, the way entries do;
## the old region is left unused. Once an object has an index it keeps it,
## even if deletes shrink it below the threshold again: whether a lookup uses
## the index is decided by `indexOffset != 0` alone, never by the entry count.

when defined(clang) and defined(arm64):
  # clang's machine outliner, on by default for arm64, replaces instruction
  # sequences that several procs of this module share with calls to one
  # outlined copy. objSet's two overloads and objSetNew are built from one
  # template, so it found plenty, and the calls landed in objSet's hot path:
  # a rebind went from 12.4 to 13.3 ns. Without outlining in this module it
  # takes 10.5, and an append 73 instead of 79 (83 outlined). The rest of
  # the library and of the program is compiled as before.
  {.localPassC: "-mno-outline".}

import types
import compat
import string_heap
import origins
import tracking

const
  KeyIndexThreshold* {.intdefine.} = 16
    ## Objects with more entries than this get a hash index; at or below it
    ## the linear scan is faster. Override with -d:KeyIndexThreshold=N.
  KeyIndexMaxLoadPercent = 50
    ## A table grows once more than this share of its slots is used. Kept
    ## low because misses are common: acc probes for a key before adding it.
  KeyIndexMinSlots = 8'u32
  NotFound = uint32.high

# --- Key hash ---

template fnv1a(key: untyped): uint32 =
  var h = 2166136261'u32
  for c in key:
    h = (h xor uint32(c)) * 16777619'u32
  # Final avalanche (murmur3 fmix32), so that the low bits, which pick the
  # slot, depend on every byte of the key.
  h = h xor (h shr 16)
  h = h * 0x85EBCA6B'u32
  h = h xor (h shr 13)
  h = h * 0xC2B2AE35'u32
  h xor (h shr 16)

proc keyHash*(key: openArray[char]): uint32 =
  ## The hash of an object key: 32-bit FNV-1a with a final mix. It is part of
  ## the persisted index, so it is written out here rather than taken from
  ## std/hashes, and must mean the same in every build. Changing it requires
  ## bumping ArenaCacheVersion.
  fnv1a(key)

proc keyHash*(key: openArray[byte]): uint32 =
  ## The hash of a key held as bytes; equal to the hash of the same string.
  fnv1a(key)

# --- Creation ---

proc newObj*(arena: var Arena, initialCap: int = 8): NodeId =
  ## Create a new empty object node.
  let offset = uint32(arena.entries.len)
  let cap = uint32(initialCap)
  # Reserve capacity slots, in one step.
  if initialCap > 0:
    arena.entries.growUninit(arena.entries.len + initialCap)
    let slots = cast[ptr UncheckedArray[Entry]](addr arena.entries[offset])
    for i in 0 ..< initialCap:
      slots[i] = Entry(keyOffset: 0, keyLen: 0, valueNode: InvalidNodeId)
  result = NodeId(uint32(arena.nodes.len))
  arena.nodes.add(Node(kind: nkObject, entryOffset: offset, entryCount: 0,
                        entryCap: cap, indexOffset: 0))
  if arena.originStack.len > 0:
    arena.nodeOrigins.add(arena.originStack[^1])
  else:
    arena.nodeOrigins.add(InvalidOriginId)
  arena.recordAccess(akWrite, result)

proc objLen*(arena: Arena, id: NodeId): int =
  ## The length depends on the whole key set, so this is an iterate.
  arena.recordAccess(akIterate, id)
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkObject)
  int(node.entryCount)

# --- Key search ---

proc keysMatch(arena: Arena, entry: Entry, key: string): bool =
  ## Check if an entry's key matches the given string.
  if entry.keyLen != uint32(key.len):
    return false
  if entry.keyLen == 0:
    return true
  equalMem(unsafeAddr arena.strings[entry.keyOffset],
           unsafeAddr key[0], int(entry.keyLen))

proc keysMatch(arena: Arena, entry: Entry, key: openArray[char]): bool =
  ## Check if an entry's key matches the given bytes. Kept apart from the
  ## `string` overload, whose code the small-object lookups depend on.
  if entry.keyLen != uint32(key.len):
    return false
  if entry.keyLen == 0:
    return true
  equalMem(unsafeAddr arena.strings[entry.keyOffset],
           unsafeAddr key[0], int(entry.keyLen))

proc entryHash(arena: Arena, entry: Entry): uint32 =
  if entry.keyLen == 0:
    keyHash("")
  else:
    keyHash(arena.strings.toOpenArray(int(entry.keyOffset),
                                      int(entry.keyOffset + entry.keyLen) - 1))

type Probe = object
  hash: uint32   ## the key's hash
  slot: uint32   ## where the key is, or the empty slot it would go in
  entry: uint32  ## the entry index, or NotFound

proc probe(arena: Arena, off, entryOffset: uint32, key: openArray[char]): Probe {.noinline.} =
  ## Search the index at `off`, of an object whose entries start at
  ## `entryOffset`, for `key`. Not inlined, and given the offsets rather than
  ## the Node, so that the linear path of the callers stays as small as it
  ## was before objects had an index: small objects are the common case.
  let h = keyHash(key)
  let mask = arena.keyIndex[off]
  var s = h and mask
  while true:
    let at = off + 1 + 2 * s
    let e = arena.keyIndex[at + 1]
    if e == 0:
      return Probe(hash: h, slot: s, entry: NotFound)
    # The stored hash spares a key comparison on almost every other slot.
    if arena.keyIndex[at] == h and
        keysMatch(arena, arena.entries[entryOffset + e - 1], key):
      return Probe(hash: h, slot: s, entry: e - 1)
    s = (s + 1) and mask

# --- Index maintenance ---

proc overLoad(count, slots: uint32): bool {.inline.} =
  uint64(count) * 100 > uint64(slots) * KeyIndexMaxLoadPercent

proc allocIndex(arena: var Arena, slots: uint32): uint32 =
  ## Append an empty table of `slots` slots and return its offset.
  if arena.keyIndex.len == 0:
    arena.keyIndex.add(0)  # offset 0 means "no index"
  result = uint32(arena.keyIndex.len)
  arena.keyIndex.setLen(arena.keyIndex.len + 1 + 2 * int(slots))
  arena.keyIndex[result] = slots - 1

proc place(arena: var Arena, off, h, entryPlusOne: uint32) =
  ## Put an entry in the first empty slot from its home slot.
  let mask = arena.keyIndex[off]
  var s = h and mask
  while arena.keyIndex[off + 2 + 2 * s] != 0:
    s = (s + 1) and mask
  arena.keyIndex[off + 1 + 2 * s] = h
  arena.keyIndex[off + 2 + 2 * s] = entryPlusOne

proc buildIndex(arena: var Arena, node: var Node) =
  ## Index every entry of an object that has no index yet.
  var slots = KeyIndexMinSlots
  while overLoad(node.entryCount, slots):
    slots *= 2
  let off = arena.allocIndex(slots)
  for i in 0'u32 ..< node.entryCount:
    arena.place(off, arena.entryHash(arena.entries[node.entryOffset + i]), i + 1)
  node.indexOffset = off

proc indexObject(arena: var Arena, id: NodeId) {.noinline.} =
  ## Give the object an index. Works on its record in place, so that objSet
  ## never takes the address of its own copy, which would cost every call.
  arena.buildIndex(arena.nodes[uint32(id)])

proc growIndex(arena: var Arena, node: var Node) =
  ## Move the index to a table twice the size, at the end of the buffer. The
  ## stored hashes are reused: no key is read again.
  let old = node.indexOffset
  let oldSlots = arena.keyIndex[old] + 1
  let off = arena.allocIndex(oldSlots * 2)
  for s in 0'u32 ..< oldSlots:
    let e = arena.keyIndex[old + 2 + 2 * s]
    if e != 0:
      arena.place(off, arena.keyIndex[old + 1 + 2 * s], e)
  node.indexOffset = off

proc unindex(arena: var Arena, off, slot, removed: uint32) =
  ## Take entry `removed`, found at `slot`, out of the table at `off`, after
  ## the entries behind it moved down one place.
  let mask = arena.keyIndex[off]
  for s in 0'u32 .. mask:
    let e = arena.keyIndex[off + 2 + 2 * s]
    if e > removed + 1:
      arena.keyIndex[off + 2 + 2 * s] = e - 1
  # Backward-shift deletion: pull later members of the probe run into the
  # hole, so no lookup stops early at it. A member may move back to the hole
  # unless its home slot lies cyclically in (hole, j].
  var hole = slot
  var j = (hole + 1) and mask
  while arena.keyIndex[off + 2 + 2 * j] != 0:
    let home = arena.keyIndex[off + 1 + 2 * j] and mask
    if ((j - home) and mask) >= ((j - hole) and mask):
      arena.keyIndex[off + 1 + 2 * hole] = arena.keyIndex[off + 1 + 2 * j]
      arena.keyIndex[off + 2 + 2 * hole] = arena.keyIndex[off + 2 + 2 * j]
      hole = j
    j = (j + 1) and mask
  arena.keyIndex[off + 1 + 2 * hole] = 0
  arena.keyIndex[off + 2 + 2 * hole] = 0

# --- Lookup and mutation ---
#
# Each public proc below is the linear scan small objects always had, plus
# one unlikely check that sends an indexed object to work done out of line
# (probe, indexedGet, indexAppended, indexObject). Keep the index work out of
# these bodies: templates read the properties of small objects through
# objGet, and a Node copied to memory, an extra call or a block that also
# appears in another proc (which the C compiler may then turn into a shared
# call) costs every one of those reads. On arm64 with clang the outliner
# that does this is off for this module (see the top of the file).

proc indexedGet(arena: Arena, id: NodeId, off, entryOffset: uint32,
                key: string): NodeId {.noinline.} =
  let i = arena.probe(off, entryOffset, key).entry
  if i != NotFound:
    arena.recordAccess(akRead, id, i)
    return arena.entries[entryOffset + i].valueNode
  arena.recordAccess(akIterate, id)
  InvalidNodeId

proc objGet*(arena: Arena, id: NodeId, key: string): NodeId =
  ## Look up a key in the object. Returns InvalidNodeId if not found.
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkObject)
  if unlikely(node.indexOffset != 0):
    return arena.indexedGet(id, node.indexOffset, node.entryOffset, key)
  for i in 0'u32 ..< node.entryCount:
    let entry = arena.entries[node.entryOffset + i]
    if keysMatch(arena, entry, key):
      # A hit depends only on the traversed edge.
      arena.recordAccess(akRead, id, i)
      return entry.valueNode
  # A miss depends on the whole key set: adding the key changes the answer.
  arena.recordAccess(akIterate, id)
  InvalidNodeId

proc indexAppended(arena: var Arena, id: NodeId, h, slot: uint32) {.noinline.} =
  ## Index the entry objSet just appended to an indexed object: its key has
  ## hash `h` and belongs in `slot`, unless the table must grow first.
  var node = arena.nodes[uint32(id)]
  if overLoad(node.entryCount, arena.keyIndex[node.indexOffset] + 1):
    arena.growIndex(node)
    arena.place(node.indexOffset, h, node.entryCount)
    arena.nodes[uint32(id)] = node
  else:
    arena.keyIndex[node.indexOffset + 1 + 2 * slot] = h
    arena.keyIndex[node.indexOffset + 2 + 2 * slot] = node.entryCount

proc emptySlot(arena: Arena, off: uint32, key: openArray[char]): Probe {.noinline.} =
  ## The hash of a key that is not in the index at `off`, and the slot
  ## `probe` would report for it: the first empty one from its home slot.
  let h = keyHash(key)
  let mask = arena.keyIndex[off]
  var s = h and mask
  while arena.keyIndex[off + 2 + 2 * s] != 0:
    s = (s + 1) and mask
  Probe(hash: h, slot: s, entry: NotFound)

template appendEntry(arena, id, node, key, val, h, slot: untyped) =
  ## Append `key` to the object `id`, whose record `node` holds and which has
  ## no such key yet; `h` and `slot` are where the key goes in its index, if
  ## it has one. The written edge is the slot the new entry lands in.
  arena.recordAccess(akWrite, id, node.entryCount)
  if node.entryCount < node.entryCap:
    let (keyOff, keyLen, _) = arena.allocString(key)
    arena.entries[node.entryOffset + node.entryCount] = Entry(
      keyOffset: keyOff, keyLen: keyLen, valueNode: val
    )
    node.entryCount += 1
  else:
    # Must relocate — double capacity
    let newCap = max(node.entryCap * 2, 8'u32)
    let newOffset = uint32(arena.entries.len)
    # Copy existing entries
    for i in 0'u32 ..< node.entryCount:
      arena.entries.add(arena.entries[node.entryOffset + i])
    # Add the new entry
    let (keyOff, keyLen, _) = arena.allocString(key)
    arena.entries.add(Entry(keyOffset: keyOff, keyLen: keyLen, valueNode: val))
    # Fill remaining capacity
    for i in node.entryCount + 1 ..< newCap:
      arena.entries.add(Entry(keyOffset: 0, keyLen: 0, valueNode: InvalidNodeId))
    node.entryOffset = newOffset
    node.entryCount += 1
    node.entryCap = newCap
  arena.nodes[uint32(id)] = node
  if unlikely(node.indexOffset != 0):
    arena.indexAppended(id, h, slot)
  elif unlikely(node.entryCount > uint32(KeyIndexThreshold)):
    # Wide enough now to be worth an index.
    arena.indexObject(id)

template objSetBody(arena, id, key, val: untyped) =
  ## The body of both objSet overloads, so that each is compiled for its
  ## own key type and the `string` one stays the code it always was.
  var node = arena.nodes[uint32(id)]
  node.expectKind(nkObject)
  var i = NotFound
  var h, slot: uint32
  if unlikely(node.indexOffset != 0):
    let p = arena.probe(node.indexOffset, node.entryOffset, key)
    (i, h, slot) = (p.entry, p.hash, p.slot)
  else:
    for j in 0'u32 ..< node.entryCount:
      if keysMatch(arena, arena.entries[node.entryOffset + j], key):
        i = j
        break

  if i != NotFound:
    # Rebinding an existing edge.
    arena.recordAccess(akWrite, id, i)
    # Chain origins if both old and new values have different origins
    let prevOrigin = arena.getNodeOrigin(arena.entries[node.entryOffset + i].valueNode)
    let newOrigin = arena.getNodeOrigin(val)
    if newOrigin != InvalidOriginId and prevOrigin != InvalidOriginId and newOrigin != prevOrigin:
      let orig = arena.getOrigin(newOrigin)
      let chained = arena.registerOrigin(orig.format, orig.sourceId, orig.offset,
                                         previous = prevOrigin,
                                         replaced = arena.entries[node.entryOffset + i].valueNode)
      arena.setNodeOrigin(val, chained)
    arena.entries[node.entryOffset + i].valueNode = val
    return

  # Key not found — append.
  appendEntry(arena, id, node, key, val, h, slot)

proc objSet*(arena: var Arena, id: NodeId, key: string, val: NodeId) =
  ## Set a key-value pair. Overwrites if key exists, appends if not.
  ## Rebinding a key whose old and new value both have an origin, the two
  ## differing, gives the new value a chained origin whose `replaced` is the
  ## old node (see `replacedNode`); otherwise nothing is recorded.
  objSetBody(arena, id, key, val)

proc objSet*(arena: var Arena, id: NodeId, key: openArray[char], val: NodeId) =
  ## `objSet` with the key given as bytes, so a slice of a buffer, such as
  ## another arena's string heap, is copied straight into this arena's
  ## without a `string` to hold it. Writes the entries, index, origins and
  ## records the `string` overload writes for the same key.
  ##
  ## `key` may lie in this arena's own string heap (a slice of another key
  ## or string in it): `allocString` copies such bytes out before the heap
  ## grows, so there is no precondition on the caller.
  objSetBody(arena, id, key, val)

proc hasKeyUnrecorded(arena: Arena, node: Node, key: openArray[char]): bool =
  ## Whether the object holds `key`, recording nothing.
  if node.indexOffset != 0:
    return arena.probe(node.indexOffset, node.entryOffset, key).entry != NotFound
  for j in 0'u32 ..< node.entryCount:
    if keysMatch(arena, arena.entries[node.entryOffset + j], key):
      return true
  false

proc objSetNew*(arena: var Arena, id: NodeId, key: openArray[char], val: NodeId) =
  ## Append the pair `key`, `val` to an object that is known not to hold
  ## `key` yet, without searching for it. For such a key the result is
  ## exactly `objSet`'s: the same `(akWrite, id, entryCount)` record, the
  ## same growth of the entry block, and the key index built or updated the
  ## same way once the object is wider than KeyIndexThreshold.
  ##
  ## Precondition: `key` is not in the object. Breaking it leaves the object
  ## with the key twice, which no other proc expects; builds without
  ## `-d:release` or `-d:danger` check it and raise AssertionDefect. `key`
  ## may lie in this arena's own string heap, as for `objSet`.
  var node = arena.nodes[uint32(id)]
  node.expectKind(nkObject)
  when compileOption("assertions") and not defined(release) and not defined(danger):
    doAssert not arena.hasKeyUnrecorded(node, key),
      "objSetNew: the object already holds the key"
  var h, slot: uint32
  if unlikely(node.indexOffset != 0):
    let p = arena.emptySlot(node.indexOffset, key)
    (h, slot) = (p.hash, p.slot)
  appendEntry(arena, id, node, key, val, h, slot)

proc objDelete*(arena: var Arena, id: NodeId, key: string): bool =
  ## Remove a key, keeping the order of the rest. Returns false, and records
  ## nothing, when the key is absent. The entries after it move down one
  ## slot, so every slot from the removed one to the old end is written:
  ## readers of the removed edge or of a shifted one invalidate, and so does
  ## every iterator of the object.
  var node = arena.nodes[uint32(id)]
  node.expectKind(nkObject)
  var slot = 0'u32
  var i = NotFound
  if unlikely(node.indexOffset != 0):
    let p = arena.probe(node.indexOffset, node.entryOffset, key)
    (slot, i) = (p.slot, p.entry)
  else:
    for j in 0'u32 ..< node.entryCount:
      if keysMatch(arena, arena.entries[node.entryOffset + j], key):
        i = j
        break
  if i == NotFound:
    return false
  for j in i ..< node.entryCount:
    arena.recordAccess(akWrite, id, j)
  for j in i ..< node.entryCount - 1:
    arena.entries[node.entryOffset + j] = arena.entries[node.entryOffset + j + 1]
  arena.entries[node.entryOffset + node.entryCount - 1] =
    Entry(keyOffset: 0, keyLen: 0, valueNode: InvalidNodeId)
  node.entryCount -= 1
  if node.indexOffset != 0:
    arena.unindex(node.indexOffset, slot, i)
  arena.nodes[uint32(id)] = node
  true

proc objHas*(arena: Arena, id: NodeId, key: string): bool =
  ## Presence depends on the key set — adding or removing the key changes
  ## the answer — so this is an iterate regardless of hit or miss.
  arena.recordAccess(akIterate, id)
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkObject)
  if unlikely(node.indexOffset != 0):
    return arena.probe(node.indexOffset, node.entryOffset, key).entry != NotFound
  for i in 0'u32 ..< node.entryCount:
    if keysMatch(arena, arena.entries[node.entryOffset + i], key):
      return true
  false

proc objGetKey*(arena: Arena, id: NodeId, index: int): string =
  ## Get the key at a given index in the object's entries.
  arena.recordAccess(akRead, id, uint32(index))
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkObject)
  if index < 0 or uint32(index) >= node.entryCount:
    raise newException(IndexDefect, "Entry index out of bounds: " & $index)
  let entry = arena.entries[node.entryOffset + uint32(index)]
  readString(arena, entry.keyOffset, entry.keyLen)

proc objGetVal*(arena: Arena, id: NodeId, index: int): NodeId =
  ## Get the value NodeId at a given index in the object's entries.
  arena.recordAccess(akRead, id, uint32(index))
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkObject)
  if index < 0 or uint32(index) >= node.entryCount:
    raise newException(IndexDefect, "Entry index out of bounds: " & $index)
  arena.entries[node.entryOffset + uint32(index)].valueNode

iterator objPairs*(arena: Arena, id: NodeId): (string, NodeId) =
  ## Iterate over key-value pairs in the object.
  arena.recordAccess(akIterate, id)
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkObject)
  for i in 0'u32 ..< node.entryCount:
    let entry = arena.entries[node.entryOffset + i]
    yield (readString(arena, entry.keyOffset, entry.keyLen), entry.valueNode)

iterator objKeys*(arena: Arena, id: NodeId): string =
  ## Iterate over keys in the object.
  arena.recordAccess(akIterate, id)
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkObject)
  for i in 0'u32 ..< node.entryCount:
    let entry = arena.entries[node.entryOffset + i]
    yield readString(arena, entry.keyOffset, entry.keyLen)
