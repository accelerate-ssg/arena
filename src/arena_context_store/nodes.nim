## Node creation and scalar access for the arena context store.

import types
import string_heap
import tracking

proc addNode(arena: var Arena, node: Node): NodeId =
  ## Internal: append a node and return its ID.
  result = NodeId(uint32(arena.nodes.len))
  arena.nodes.add(node)
  if arena.originStack.len > 0:
    arena.nodeOrigins.add(arena.originStack[^1])
  else:
    arena.nodeOrigins.add(InvalidOriginId)
  arena.recordAccess(akWrite, result)

proc newNull*(arena: var Arena): NodeId =
  addNode(arena, Node(kind: nkNull))

proc newBool*(arena: var Arena, val: bool): NodeId =
  addNode(arena, Node(kind: nkBool, boolVal: val))

proc newInt*(arena: var Arena, val: int64): NodeId =
  addNode(arena, Node(kind: nkInt, intVal: val))

proc newFloat*(arena: var Arena, val: float64): NodeId =
  addNode(arena, Node(kind: nkFloat, floatVal: val))

proc newStr*(arena: var Arena, val: string): NodeId =
  let (offset, length, cap) = arena.allocString(val)
  addNode(arena, Node(kind: nkString, strOffset: offset, strLen: length, strCap: cap))

proc newStr*(arena: var Arena, val: openArray[char]): NodeId =
  ## A string node holding the bytes of `val`: the node, origin and record
  ## `newStr` of the same `string` makes, without a `string` to hold them,
  ## so a slice of a buffer, such as another arena's string heap, is copied
  ## straight into this arena's.
  ##
  ## `val` may also lie in this arena's own string heap, for example a slice
  ## of another of its strings or keys. Growing the heap would move those
  ## bytes before they are copied, so `allocString` detects this and copies
  ## them out first: no precondition on the caller.
  let (offset, length, cap) = arena.allocString(val)
  addNode(arena, Node(kind: nkString, strOffset: offset, strLen: length, strCap: cap))

proc kind*(arena: Arena, id: NodeId): NodeKind =
  arena.recordAccess(akRead, id)
  arena.nodes[uint32(id)].kind

proc getBool*(arena: Arena, id: NodeId): bool =
  arena.recordAccess(akRead, id)
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkBool)
  node.boolVal

proc getInt*(arena: Arena, id: NodeId): int64 =
  arena.recordAccess(akRead, id)
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkInt)
  node.intVal

proc getFloat*(arena: Arena, id: NodeId): float64 =
  arena.recordAccess(akRead, id)
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkFloat)
  node.floatVal

proc getStr*(arena: Arena, id: NodeId): string =
  arena.recordAccess(akRead, id)
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkString)
  readString(arena, node.strOffset, node.strLen)

proc strEquals*(arena: Arena, id: NodeId, s: string): bool =
  ## Whether the string node equals `s`, compared in the heap without
  ## copying it out: `getStr(id) == s` allocates a copy each time. Raises
  ## and records like `getStr`.
  arena.recordAccess(akRead, id)
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkString)
  if node.strLen != uint32(s.len):
    return false
  node.strLen == 0 or
    equalMem(unsafeAddr arena.strings[node.strOffset], unsafeAddr s[0],
             int(node.strLen))

proc strEquals*(a: Arena, aId: NodeId, b: Arena, bId: NodeId): bool =
  ## Whether two string nodes hold the same bytes. They may be in the same
  ## arena or in two. Records a read of each node in the arena it belongs
  ## to, both before either kind is checked, and raises like `getStr` if
  ## either is not a string.
  a.recordAccess(akRead, aId)
  b.recordAccess(akRead, bId)
  let x = a.nodes[uint32(aId)]
  let y = b.nodes[uint32(bId)]
  x.expectKind(nkString)
  y.expectKind(nkString)
  if x.strLen != y.strLen:
    return false
  x.strLen == 0 or
    equalMem(unsafeAddr a.strings[x.strOffset], unsafeAddr b.strings[y.strOffset],
             int(x.strLen))

proc setStr*(arena: var Arena, id: NodeId, val: string) =
  ## Mutate an existing string node's value.
  arena.recordAccess(akWrite, id)
  arena.nodes[uint32(id)].expectKind(nkString)
  if val.len == 0:
    updateString(arena, arena.nodes[uint32(id)], newSeq[byte](0))
  else:
    updateString(arena, arena.nodes[uint32(id)], val.toOpenArrayByte(0, val.high))

proc setBool*(arena: var Arena, id: NodeId, val: bool) =
  ## Mutate an existing bool node's value.
  arena.recordAccess(akWrite, id)
  arena.nodes[uint32(id)].expectKind(nkBool)
  arena.nodes[uint32(id)].boolVal = val

proc setInt*(arena: var Arena, id: NodeId, val: int64) =
  ## Mutate an existing int node's value.
  arena.recordAccess(akWrite, id)
  arena.nodes[uint32(id)].expectKind(nkInt)
  arena.nodes[uint32(id)].intVal = val

proc setFloat*(arena: var Arena, id: NodeId, val: float64) =
  ## Mutate an existing float node's value.
  arena.recordAccess(akWrite, id)
  arena.nodes[uint32(id)].expectKind(nkFloat)
  arena.nodes[uint32(id)].floatVal = val

proc isNull*(arena: Arena, id: NodeId): bool =
  arena.recordAccess(akRead, id)
  arena.nodes[uint32(id)].kind == nkNull

proc nodeCount*(arena: Arena): int =
  arena.nodes.len
