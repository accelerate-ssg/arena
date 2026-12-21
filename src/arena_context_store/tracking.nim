## Always-on access tracking for the arena context store.
##
## Every read and write operation is recorded when a consumer is active
## (pushed via pushConsumer). Consumers are identified by uint32 IDs.
## Use readSet/iterateSet/writeSet to query which nodes a consumer accessed.
##
## Accesses distinguish reads of a node's own value (akRead with NoEdge),
## traversals of a single container edge (akRead with an edge index), and
## dependencies on a container's whole edge set (akIterate). See AccessRecord
## in types.nim for the invalidation semantics.
##
## The log lives behind a ref (Arena.tracking) so recording works through an
## immutable Arena: read procs never need var access. Setting Arena.tracking
## to nil disables tracking entirely.

import std/tables
import types

# --- Consumer management ---

proc pushConsumer*(arena: Arena, consumerId: uint32) =
  ## Push a consumer onto the context stack. All subsequent reads/writes
  ## will be attributed to this consumer.
  assert arena.tracking != nil, "Tracking is disabled"
  arena.tracking.consumerStack.add(consumerId)

proc popConsumer*(arena: Arena) =
  ## Pop the current consumer from the context stack.
  assert arena.tracking != nil, "Tracking is disabled"
  assert arena.tracking.consumerStack.len > 0, "Consumer stack underflow"
  arena.tracking.consumerStack.setLen(arena.tracking.consumerStack.len - 1)

proc currentConsumer*(arena: Arena): uint32 =
  ## Return the current consumer ID, or InvalidConsumerId if none.
  if arena.tracking != nil and arena.tracking.consumerStack.len > 0:
    arena.tracking.consumerStack[^1]
  else:
    InvalidConsumerId

# --- Internal recording ---

proc recordAccess*(arena: Arena, kind: AccessKind, nodeId: NodeId,
                   edge: uint32 = NoEdge) {.inline.} =
  ## Record an access if a consumer is active. Called by read/write procs.
  ## `edge` is the entry index (objects) or child index (arrays) when the
  ## access traversed a single edge of a container.
  if arena.tracking != nil and arena.tracking.consumerStack.len > 0:
    arena.tracking.accesses.add(AccessRecord(
      kind: kind,
      nodeId: nodeId,
      edge: edge,
      consumerId: arena.tracking.consumerStack[^1],
    ))

# --- Clearing ---

proc settle*(arena: Arena) =
  ## Drop the records of every consumer cleared since the last time, in one
  ## pass over the log. Whatever reads the log calls this first.
  let log = arena.tracking
  if log == nil or log.cleared.len == 0:
    return
  var
    kept = 0
    consumer = InvalidConsumerId
    gone = log.cleared.getOrDefault(InvalidConsumerId, 0)
  for i in 0 ..< log.accesses.len:
    let id = log.accesses[i].consumerId
    # A consumer's records mostly follow each other.
    if id != consumer:
      consumer = id
      gone = log.cleared.getOrDefault(id, 0)
    if i >= gone:
      if kept != i:
        log.accesses[kept] = log.accesses[i]
      inc kept
  log.accesses.setLen(kept)
  log.cleared.clear()
  log.settledLen = kept

# --- Query ---

proc accesses*(arena: Arena): seq[AccessRecord] =
  ## The raw access log. Empty if tracking is disabled.
  if arena.tracking != nil:
    arena.settle()
    arena.tracking.accesses
  else:
    @[]

proc accessSet(arena: Arena, consumerId: uint32, kind: AccessKind): seq[NodeId] =
  ## Unique NodeIds the consumer touched with the given access kind.
  ## Iterates the log in place — the `accesses` proc would copy it.
  if arena.tracking == nil:
    return
  arena.settle()
  for rec in arena.tracking.accesses:
    if rec.consumerId == consumerId and rec.kind == kind:
      var found = false
      for existing in result:
        if existing == rec.nodeId:
          found = true
          break
      if not found:
        result.add(rec.nodeId)

proc readSet*(arena: Arena, consumerId: uint32): seq[NodeId] =
  ## Return unique NodeIds read by the given consumer.
  arena.accessSet(consumerId, akRead)

proc iterateSet*(arena: Arena, consumerId: uint32): seq[NodeId] =
  ## Return unique NodeIds whose edge set the given consumer depends on
  ## (iteration, length checks, and missed lookups).
  arena.accessSet(consumerId, akIterate)

proc writeSet*(arena: Arena, consumerId: uint32): seq[NodeId] =
  ## Return unique NodeIds written by the given consumer.
  arena.accessSet(consumerId, akWrite)

proc clearTracking*(arena: Arena) =
  ## Remove all access records.
  if arena.tracking != nil:
    arena.tracking.accesses.setLen(0)
    arena.tracking.cleared.clear()
    arena.tracking.settledLen = 0

proc clearTracking*(arena: Arena, consumerId: uint32) =
  ## Remove access records for a specific consumer.
  ##
  ## Only notes where they end. A build clears every page before rendering
  ## it, against a log that grows with every page, so a scan here is
  ## quadratic: it took 40% of the build of an 1,800-page site. `settle`
  ## removes the records of all cleared consumers at once.
  let log = arena.tracking
  if log == nil or log.accesses.len == 0:
    return
  log.cleared[consumerId] = log.accesses.len
  # Nothing may read the log for a long time, so it is also settled whenever
  # it has doubled, which keeps the cost per record constant.
  if log.accesses.len > 2 * log.settledLen + 4096:
    arena.settle()

proc retireSubtree*(arena: Arena, id: NodeId) =
  ## Record a write on every node of a subtree that is being replaced
  ## wholesale, and on every edge of each container in it. Readers that
  ## reached those nodes directly — through a handle rather than an edge
  ## from an ancestor — are invalidated like any other reader of what
  ## was rebound. Reads nothing into the log while walking.
  if arena.tracking == nil or arena.tracking.consumerStack.len == 0:
    return
  var stack = @[id]
  while stack.len > 0:
    let node = stack.pop()
    if node == InvalidNodeId:
      continue
    arena.recordAccess(akWrite, node)
    let n = arena.nodes[uint32(node)]
    case n.kind
    of nkArray:
      for i in 0'u32 ..< n.childLen:
        arena.recordAccess(akWrite, node, i)
        stack.add(arena.children[n.childOffset + i])
    of nkObject:
      for i in 0'u32 ..< n.entryCount:
        arena.recordAccess(akWrite, node, i)
        stack.add(arena.entries[n.entryOffset + i].valueNode)
    else:
      discard
