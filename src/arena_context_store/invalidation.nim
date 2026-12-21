## Invalidation queries for the arena context store.
##
## Answers the question the incremental rebuild loop asks: given a set of
## writes, which consumers recorded accesses that those writes made stale?
##
## The matching rules follow AccessRecord's semantics (see types.nim):
##
##   write (N, NoEdge)  — the node's own value changed —
##     invalidates consumers that read (N, NoEdge).
##
##   write (N, edge)    — an edge was bound, rebound or appended —
##     invalidates consumers that read that exact (N, edge), and
##     every consumer that iterated N (count, keys and bindings all
##     belong to the edge set).
##
## Because every path to a node passes through the edges above it, a
## consumer that reached a value via lookups has recorded every edge on
## its path. Rebinding any of those edges therefore invalidates it, with
## no transitive walk needed at query time.
##
## Typical dev-server flow:
##   arena.clearTracking(loaderId)
##   ... reload the changed file under pushConsumer(loaderId) ...
##   let stale = arena.invalidatedBy(loaderId)
##   for consumer in stale: re-render it (clearing its records first)
##
## When several files changed, reload each under its own loader id and ask
## once: `arena.invalidatedBy(changedLoaderIds)`.

import std/[tables, sets]
import types
import tracking

proc invalidatedBy*(arena: Arena, writes: openArray[AccessRecord]): HashSet[uint32] =
  ## Return the consumers whose recorded reads or iterates are made stale
  ## by the given write records. Consumers appearing in `writes` themselves
  ## are not excluded — use the writerId overload for that.
  ##
  ## The write set is small (one reloaded file, one step) while the read
  ## log is large, so the writes are indexed and the log is matched in a
  ## single allocation-free scan — never the other way around.
  if arena.tracking == nil:
    return

  var edgeWrites = initHashSet[(NodeId, uint32)]()
  var containersWritten = initHashSet[NodeId]()
  for w in writes:
    if w.kind == akWrite:
      edgeWrites.incl((w.nodeId, w.edge))
      if w.edge != NoEdge:
        containersWritten.incl(w.nodeId)
  if edgeWrites.len == 0:
    return

  arena.settle()
  for rec in arena.tracking.accesses:
    case rec.kind
    of akRead:
      if (rec.nodeId, rec.edge) in edgeWrites:
        result.incl(rec.consumerId)
    of akIterate:
      if rec.nodeId in containersWritten:
        result.incl(rec.consumerId)
    of akWrite:
      discard

proc invalidatedBy*(arena: Arena, writerId: uint32): HashSet[uint32] =
  ## Return the consumers made stale by everything `writerId` has written
  ## since its records were last cleared. The writer itself is excluded.
  if arena.tracking == nil:
    return
  var writes: seq[AccessRecord] = @[]
  arena.settle()
  for rec in arena.tracking.accesses:
    if rec.consumerId == writerId and rec.kind == akWrite:
      writes.add(rec)
  result = arena.invalidatedBy(writes)
  result.excl(writerId)

type WrittenBy = object
  ## Who wrote one (node, edge) or one container's edge set, as far as the
  ## exclusion rule needs to know: a single writer, or more than one.
  writer: uint32
  many: bool

proc noteWriter(table: var Table[(NodeId, uint32), WrittenBy],
                key: (NodeId, uint32), writer: uint32) {.inline.} =
  table.withValue(key, found):
    if found.writer != writer:
      found.many = true
  do:
    table[key] = WrittenBy(writer: writer)

proc staleFor(by: WrittenBy, consumer: uint32): bool {.inline.} =
  ## A writer is excluded only from the effect of its own writes.
  by.many or by.writer != consumer

proc invalidatedBy*(arena: Arena, writerIds: HashSet[uint32]): HashSet[uint32] =
  ## Return the consumers made stale by everything any of `writerIds` has
  ## written since its records were last cleared: exactly the union of
  ## `invalidatedBy(arena, w)` over each `w` in the set. Each writer is
  ## excluded only from the effect of its own writes, so a writer in the set
  ## that read what another one wrote is reported.
  ##
  ## Two passes over the log however many writers there are, where one query
  ## per writer would take two each.
  if arena.tracking == nil or writerIds.len == 0:
    return
  arena.settle()

  # Edge writes are keyed by (container, NoEdge) in `containers`, so both
  # indexes share one key type.
  var nodeEdges = initTable[(NodeId, uint32), WrittenBy]()
  var containers = initTable[(NodeId, uint32), WrittenBy]()
  var consumer = InvalidConsumerId
  var isWriter = false
  var seen = false
  for rec in arena.tracking.accesses:
    if rec.kind != akWrite:
      continue
    # A consumer's records mostly follow each other.
    if not seen or rec.consumerId != consumer:
      seen = true
      consumer = rec.consumerId
      isWriter = consumer in writerIds
    if not isWriter:
      continue
    nodeEdges.noteWriter((rec.nodeId, rec.edge), consumer)
    if rec.edge != NoEdge:
      containers.noteWriter((rec.nodeId, NoEdge), consumer)
  if nodeEdges.len == 0:
    return

  for rec in arena.tracking.accesses:
    case rec.kind
    of akRead:
      nodeEdges.withValue((rec.nodeId, rec.edge), by):
        if by[].staleFor(rec.consumerId):
          result.incl(rec.consumerId)
    of akIterate:
      containers.withValue((rec.nodeId, NoEdge), by):
        if by[].staleFor(rec.consumerId):
          result.incl(rec.consumerId)
    of akWrite:
      discard
