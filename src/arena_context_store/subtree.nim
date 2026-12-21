## Comparing object keys in place, and copying a subtree from one arena
## into another.
##
## The comparisons read the buffers directly instead of copying keys out of
## the string heap, and record what the readers they stand in for record.
## Those taking two arenas also work when both are the same arena.

import types
import string_heap
import nodes
import arrays
import objects
import tracking

proc keyBytesEqual(a: Arena, x: Entry, b: Arena, y: Entry): bool {.inline.} =
  x.keyLen == y.keyLen and
    (x.keyLen == 0 or
     equalMem(unsafeAddr a.strings[x.keyOffset], unsafeAddr b.strings[y.keyOffset],
              int(x.keyLen)))

proc keyEquals*(arena: Arena, obj: NodeId, index: int, key: string): bool =
  ## What `objGetKey(obj, index) == key` answers, without copying the key
  ## out. Raises and records like `objGetKey`: `(akRead, obj, index)`.
  arena.recordAccess(akRead, obj, uint32(index))
  let node = arena.nodes[uint32(obj)]
  node.expectKind(nkObject)
  if index < 0 or uint32(index) >= node.entryCount:
    raise newException(IndexDefect, "Entry index out of bounds: " & $index)
  let entry = arena.entries[node.entryOffset + uint32(index)]
  entry.keyLen == uint32(key.len) and
    (entry.keyLen == 0 or
     equalMem(unsafeAddr arena.strings[entry.keyOffset], unsafeAddr key[0],
              int(entry.keyLen)))

proc sameKeys*(a: Arena, aObj: NodeId, b: Arena, bObj: NodeId): bool =
  ## Whether two objects have the same keys in the same order, in the same
  ## arena or in two. The answer depends on each object's whole key set, so
  ## it records `(akIterate, obj)` on each side, in the arena the object
  ## belongs to, before either kind is checked. Raises ValueError if either
  ## node is not an object.
  a.recordAccess(akIterate, aObj)
  b.recordAccess(akIterate, bObj)
  let x = a.nodes[uint32(aObj)]
  let y = b.nodes[uint32(bObj)]
  x.expectKind(nkObject)
  y.expectKind(nkObject)
  if x.entryCount != y.entryCount:
    return false
  for i in 0'u32 ..< x.entryCount:
    if not keyBytesEqual(a, a.entries[x.entryOffset + i],
                         b, b.entries[y.entryOffset + i]):
      return false
  true

template heapChars(arena: Arena, offset, length: uint32): untyped =
  ## The bytes of a string or key in the heap of `arena`, as chars, without
  ## copying them out. Valid until that heap next grows, so only for reading
  ## from another arena than the one written to.
  cast[ptr UncheckedArray[char]](unsafeAddr arena.strings[offset]).toOpenArray(
    0, int(length) - 1)

proc copyNode(dst: var Arena, src: Arena, id: NodeId): NodeId =
  ## The shape and order of `fromJson`: a container is created first, then
  ## each child is copied and attached in turn, so the copy writes the same
  ## nodes and records as building the tree by hand.
  ##
  ## String values and keys go from the heap of `src` straight into that of
  ## `dst`. The keys of an object are distinct, so they are appended with
  ## `objSetNew`, which records and indexes what `objSet` would.
  if id == InvalidNodeId:
    # An unset slot in a container stays unset.
    return InvalidNodeId
  let n = src.nodes[uint32(id)]
  case n.kind
  of nkNull:
    dst.newNull()
  of nkBool:
    dst.newBool(n.boolVal)
  of nkInt:
    dst.newInt(n.intVal)
  of nkFloat:
    dst.newFloat(n.floatVal)
  of nkString:
    dst.newStr(src.heapChars(n.strOffset, n.strLen))
  of nkArray:
    let arr = dst.newArr(initialCap = int(n.childLen))
    for i in 0'u32 ..< n.childLen:
      let child = dst.copyNode(src, src.children[n.childOffset + i])
      dst.arrPush(arr, child)
    arr
  of nkObject:
    let obj = dst.newObj(initialCap = int(n.entryCount))
    for i in 0'u32 ..< n.entryCount:
      let entry = src.entries[n.entryOffset + i]
      let child = dst.copyNode(src, entry.valueNode)
      dst.objSetNew(obj, src.heapChars(entry.keyOffset, entry.keyLen), child)
    obj

proc copySubtree*(dst: var Arena, src: Arena, id: NodeId): NodeId =
  ## A deep copy of the subtree of `src` rooted at `id` into `dst`. Returns
  ## the new root.
  ##
  ## The new nodes are created like any others in `dst`: tagged with its
  ## current origin, and recorded as writes under its current consumer,
  ## exactly as building the same tree with `newObj`/`objSet` and
  ## `newArr`/`arrPush` would. Containers are created with the capacity they
  ## need. Nothing is recorded in `src`.
  ##
  ## `src` must be a tree: a node reached twice is copied twice, and a cycle
  ## never ends. Recurses once per level of nesting.
  ##
  ## Raises ValueError, before writing anything, if `src` and `dst` are the
  ## same arena: the new nodes would land in the buffers being read.
  if unsafeAddr(dst) == unsafeAddr(src):
    raise newException(ValueError, "copySubtree: src and dst are the same arena")
  dst.copyNode(src, id)
