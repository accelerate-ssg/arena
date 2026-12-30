## Array operations for the arena context store.
##
## Array children are stored in a contiguous buffer of NodeId values.

import types
import compat
import origins
import tracking

proc newArr*(arena: var Arena, initialCap: int = 4): NodeId =
  ## Create a new empty array node.
  let offset = uint32(arena.children.len)
  let cap = uint32(initialCap)
  # Reserve capacity slots, in one step.
  if initialCap > 0:
    arena.children.growUninit(arena.children.len + initialCap)
    let slots = cast[ptr UncheckedArray[NodeId]](addr arena.children[offset])
    for i in 0 ..< initialCap:
      slots[i] = InvalidNodeId
  result = NodeId(uint32(arena.nodes.len))
  arena.nodes.add(Node(kind: nkArray, childOffset: offset, childLen: 0, childCap: cap))
  if arena.originStack.len > 0:
    arena.nodeOrigins.add(arena.originStack[^1])
  else:
    arena.nodeOrigins.add(InvalidOriginId)
  arena.recordAccess(akWrite, result)

proc arrLen*(arena: Arena, id: NodeId): int =
  ## The length depends on the whole child set, so this is an iterate.
  arena.recordAccess(akIterate, id)
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkArray)
  int(node.childLen)

proc arrGet*(arena: Arena, id: NodeId, index: int): NodeId =
  ## Get child at index. Raises on out-of-bounds.
  arena.recordAccess(akRead, id, uint32(index))
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkArray)
  if index < 0 or uint32(index) >= node.childLen:
    raise newException(IndexDefect, "Array index out of bounds: " & $index)
  arena.children[node.childOffset + uint32(index)]

proc arrGetOrMiss*(arena: Arena, id: NodeId, index: int): NodeId =
  ## Get child at index, or InvalidNodeId when out of bounds. A hit
  ## depends only on the traversed edge; a miss depends on the length —
  ## appending would change the answer — so it records an iterate.
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkArray)
  if index >= 0 and uint32(index) < node.childLen:
    arena.recordAccess(akRead, id, uint32(index))
    arena.children[node.childOffset + uint32(index)]
  else:
    arena.recordAccess(akIterate, id)
    InvalidNodeId

proc arrPush*(arena: var Arena, id: NodeId, val: NodeId) =
  ## Append a value to the array.
  var node = arena.nodes[uint32(id)]
  node.expectKind(nkArray)
  # The written edge is the slot the new element lands in.
  arena.recordAccess(akWrite, id, node.childLen)

  if node.childLen < node.childCap:
    # Fits in existing capacity
    arena.children[node.childOffset + node.childLen] = val
    node.childLen += 1
    arena.nodes[uint32(id)] = node
  else:
    # Must relocate — double capacity, growing the buffer in one step: the
    # existing children, the new one, then empty slots.
    let newCap = max(node.childCap * 2, 4'u32)
    let newOffset = uint32(arena.children.len)
    arena.children.growUninit(arena.children.len + int(newCap))
    let slots = cast[ptr UncheckedArray[NodeId]](addr arena.children[newOffset])
    if node.childLen > 0:
      copyMem(slots, addr arena.children[node.childOffset],
              int(node.childLen) * sizeof(NodeId))
    slots[node.childLen] = val
    for i in node.childLen + 1 ..< newCap:
      slots[i] = InvalidNodeId
    node.childOffset = newOffset
    node.childLen += 1
    node.childCap = newCap
    arena.nodes[uint32(id)] = node

proc arrSet*(arena: var Arena, id: NodeId, index: int, val: NodeId) =
  ## Rebind the child at index. Raises on out-of-bounds. Chains origins
  ## like an object rebind: the new value remembers what it replaced.
  ## When the old and the new value both have an origin and the two differ,
  ## the new value gets a chained origin whose `replaced` is the old node
  ## (see `replacedNode`); otherwise nothing is recorded.
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkArray)
  if index < 0 or uint32(index) >= node.childLen:
    raise newException(IndexDefect, "Array index out of bounds: " & $index)
  arena.recordAccess(akWrite, id, uint32(index))

  let oldValueNode = arena.children[node.childOffset + uint32(index)]
  let prevOrigin = arena.getNodeOrigin(oldValueNode)
  let newOrigin = arena.getNodeOrigin(val)
  if newOrigin != InvalidOriginId and prevOrigin != InvalidOriginId and
     newOrigin != prevOrigin:
    let orig = arena.getOrigin(newOrigin)
    let chained = arena.registerOrigin(orig.format, orig.sourceId, orig.offset,
                                       previous = prevOrigin,
                                       replaced = oldValueNode)
    arena.setNodeOrigin(val, chained)

  arena.children[node.childOffset + uint32(index)] = val

iterator arrItems*(arena: Arena, id: NodeId): NodeId =
  ## Iterate over array children.
  arena.recordAccess(akIterate, id)
  let node = arena.nodes[uint32(id)]
  node.expectKind(nkArray)
  for i in 0'u32 ..< node.childLen:
    yield arena.children[node.childOffset + i]
