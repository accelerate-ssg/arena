## Save and load an arena as a flat binary stream.
##
## The buffers are flat lists of plain values without pointers, so each is
## written as the one block of memory it is. That ties the file to the layout
## the compiler gave those types, which the header describes: a program that
## lays them out differently rejects the file. It is a machine-local cache,
## regenerable, versioned, and rejected loudly on mismatch rather than
## migrated.
##
## Runtime-only state does not persist: the loader registry re-registers
## at startup, and the origin/consumer stacks must be empty between
## builds. The access log DOES persist — it is the point: a cold process
## that loads a cached arena can answer invalidation queries about the
## previous build.

import std/[streams, typetraits]
import types
import tracking

const ArenaCacheVersion* = 3'u32
  ## Bump it when what a block means changes, including objects.keyHash,
  ## which the persisted key index depends on.
  ## 3: adds the key index of wide objects (Arena.keyIndex).
const ArenaCacheMagic = 0x41435458'u32  # "ACTX"

type
  ArenaCacheError* = object of ValueError
    ## The stream is not a compatible arena cache.

const layout = [uint32(sizeof(Node)), uint32(offsetOf(Node, intVal)),
  uint32(offsetOf(Node, strOffset)), uint32(offsetOf(Node, entryOffset)),
  uint32(offsetOf(Node, indexOffset)),
  uint32(sizeof(Entry)), uint32(sizeof(FreeRegion)), uint32(sizeof(Origin)),
  uint32(sizeof(AccessRecord)), uint32(offsetOf(AccessRecord, nodeId))]
  ## What has to be the same in the program that reads the blocks.

# ─── Writing ─────────────────────────────────────────────────────────

proc writeStr(s: Stream, v: string) =
  s.write(uint32(v.len))
  if v.len > 0:
    s.writeData(unsafeAddr v[0], v.len)

proc writeBlock[T](s: Stream, values: seq[T]) =
  static: doAssert supportsCopyMem(T), $T & " holds a pointer"
  s.write(uint32(values.len))
  if values.len > 0:
    s.writeData(unsafeAddr values[0], values.len * sizeof(T))

proc saveArena*(arena: Arena, s: Stream) =
  assert arena.originStack.len == 0, "Origin stack must be empty between builds"

  s.write(ArenaCacheMagic)
  s.write(ArenaCacheVersion)

  for value in layout: s.write(value)

  s.writeBlock(arena.nodes)
  s.writeBlock(arena.strings)
  s.writeBlock(arena.stringFreeList)
  s.writeBlock(arena.entries)
  s.writeBlock(arena.children)
  s.writeBlock(arena.keyIndex)

  s.write(uint32(arena.sources.len))
  for source in arena.sources:
    s.writeStr(source)

  s.writeBlock(arena.origins)
  s.writeBlock(arena.nodeOrigins)

  # The access log.
  if arena.tracking == nil:
    s.write(0'u32)
  else:
    arena.settle()
    s.writeBlock(arena.tracking.accesses)

# ─── Reading ─────────────────────────────────────────────────────────

proc readStr(s: Stream): string =
  let len = int(s.readUint32())
  result = newString(len)
  if len > 0:
    if s.readData(addr result[0], len) != len:
      raise newException(ArenaCacheError, "Truncated arena cache")

proc readBlock[T](s: Stream, values: var seq[T]) =
  static: doAssert supportsCopyMem(T), $T & " holds a pointer"
  let len = int(s.readUint32())
  values = newSeq[T](len)
  if len > 0:
    let size = len * sizeof(T)
    if s.readData(addr values[0], size) != size:
      raise newException(ArenaCacheError, "Truncated arena cache")

proc loadArena*(s: Stream): Arena =
  if s.readUint32() != ArenaCacheMagic:
    raise newException(ArenaCacheError, "Not an arena cache")
  let version = s.readUint32()
  if version != ArenaCacheVersion:
    raise newException(ArenaCacheError,
      "Arena cache version " & $version & ", expected " & $ArenaCacheVersion)

  for expected in layout:
    if s.readUint32() != expected:
      raise newException(ArenaCacheError,
        "Arena cache written with another memory layout")

  result = initArena()
  s.readBlock(result.nodes)
  s.readBlock(result.strings)
  s.readBlock(result.stringFreeList)
  s.readBlock(result.entries)
  s.readBlock(result.children)
  s.readBlock(result.keyIndex)

  let sourceCount = int(s.readUint32())
  for i in 0 ..< sourceCount:
    result.sources.add(s.readStr())

  s.readBlock(result.origins)
  s.readBlock(result.nodeOrigins)
  s.readBlock(result.tracking.accesses)
  result.tracking.settledLen = result.tracking.accesses.len
