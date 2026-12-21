## String heap operations for the arena context store.
##
## Strings are stored in a single append-only byte buffer.
## Each string occupies `strCap` bytes at its offset, with `strLen` bytes
## of actual content. Strings are null-terminated for C compatibility.

import std/algorithm
import types
import compat

proc allocString*(arena: var Arena, data: openArray[byte]): tuple[offset, len, cap: uint32]

proc copyInto(arena: var Arena, offset: uint32, data: openArray[byte]) =
  ## Bulk-copy data into the heap at offset and null-terminate it.
  if data.len > 0:
    copyMem(addr arena.strings[offset], unsafeAddr data[0], data.len)
  arena.strings[offset + uint32(data.len)] = 0

proc inHeap(arena: Arena, data: openArray[byte]): bool {.inline.} =
  ## Whether `data` lies in the string heap itself.
  if data.len == 0 or arena.strings.len == 0:
    return false
  let p = cast[uint](unsafeAddr data[0])
  let start = cast[uint](unsafeAddr arena.strings[0])
  p >= start and p < start + uint(arena.strings.len)

proc allocCopied(arena: var Arena, data: openArray[byte]): tuple[offset, len, cap: uint32] {.noinline.} =
  ## Allocate a string whose bytes lie in the heap itself, from a copy:
  ## growing the heap would move them before they are copied.
  let copied = @data
  arena.allocString(copied)

proc allocFromFreeList(arena: var Arena, data: openArray[byte], cap: uint32,
                       offset: var uint32): bool {.noinline.} =
  ## First fit from the free list. False if no free region is big enough.
  for i in 0 ..< arena.stringFreeList.len:
    let region = arena.stringFreeList[i]
    if region.size >= cap:
      offset = region.offset
      arena.copyInto(offset, data)
      # Shrink or remove free region
      if region.size > cap:
        arena.stringFreeList[i] = FreeRegion(offset: offset + cap, size: region.size - cap)
      else:
        arena.stringFreeList.delete(i)
      return true
  false

proc storeString(arena: var Arena, data: openArray[byte]): tuple[offset, len, cap: uint32] =
  ## `allocString` of bytes that do not lie in the heap itself. Tries the
  ## free list first (first-fit), then appends. Every byte of the capacity
  ## is written, the slack with zeroes, so the heap's contents depend only
  ## on what was stored in it.
  let dataLen = uint32(data.len)
  let needed = dataLen + 1  # +1 for null terminator
  let cap = max(needed, dataLen * 2 + 1)  # 2x slack

  if unlikely(arena.stringFreeList.len > 0):
    var offset: uint32
    if arena.allocFromFreeList(data, cap, offset):
      return (offset, dataLen, cap)

  # Append to end. One pass over the new bytes: the content, then zeroes.
  let offset = uint32(arena.strings.len)
  arena.strings.growUninit(arena.strings.len + int(cap))
  let dst = cast[ptr UncheckedArray[byte]](addr arena.strings[offset])
  if dataLen > 0:
    copyMem(dst, unsafeAddr data[0], int(dataLen))
  zeroMem(addr dst[dataLen], int(cap - dataLen))
  result = (offset, dataLen, cap)

proc allocString*(arena: var Arena, data: openArray[byte]): tuple[offset, len, cap: uint32] =
  ## Allocate a new string in the heap. Returns offset, length, capacity.
  ## Tries free list first (first-fit), then appends.
  ##
  ## `data` may lie in this arena's own heap (a slice of another string or
  ## key in it): such bytes are copied out first, since growing the heap
  ## moves it, so there is no precondition on the caller.
  if unlikely(arena.inHeap(data)):
    arena.allocCopied(data)
  else:
    arena.storeString(data)

proc allocString*(arena: var Arena, data: openArray[char]): tuple[offset, len, cap: uint32] {.inline.} =
  ## The bytes of `data`, as `allocString` of bytes allocates them.
  arena.allocString(data.toOpenArrayByte(0, data.high))

proc allocString*(arena: var Arena, s: string): tuple[offset, len, cap: uint32] {.inline.} =
  ## Convenience overload for string input.
  ## A `string` has a buffer of its own, never in the heap, so it skips the
  ## check the other overloads make.
  arena.storeString(s.toOpenArrayByte(0, s.high))

proc readString*(arena: Arena, offset, length: uint32): string =
  ## Read a string back from the heap. Copies the data out.
  if length == 0:
    return ""
  result = newString(length)
  copyMem(addr result[0], unsafeAddr arena.strings[offset], int(length))

proc readStringBytes*(arena: Arena, offset, length: uint32): seq[byte] =
  ## Read raw bytes from the string heap.
  if length == 0:
    return @[]
  result = newSeq[byte](length)
  copyMem(addr result[0], unsafeAddr arena.strings[offset], int(length))

proc updateString*(arena: var Arena, node: var Node, newData: openArray[byte]) =
  ## Mutate a string node's value. If the new data fits in the existing
  ## capacity, overwrites in place. Otherwise allocates new space and
  ## frees the old region.
  node.expectKind(nkString)
  let newLen = uint32(newData.len)
  let needed = newLen + 1  # +1 for null terminator

  if needed <= node.strCap:
    # Fits in place
    arena.copyInto(node.strOffset, newData)
    node.strLen = newLen
  else:
    # Must relocate — free old region, allocate new
    let oldOffset = node.strOffset
    let oldCap = node.strCap
    arena.stringFreeList.add(FreeRegion(offset: oldOffset, size: oldCap))
    # Sort free list by offset for potential coalescing
    arena.stringFreeList.sort(proc(a, b: FreeRegion): int = int(a.offset) - int(b.offset))
    let (newOffset, nl, nc) = arena.allocString(newData)
    node.strOffset = newOffset
    node.strLen = nl
    node.strCap = nc

proc freeString*(arena: var Arena, offset, cap: uint32) =
  ## Mark a string region as free.
  arena.stringFreeList.add(FreeRegion(offset: offset, size: cap))
  arena.stringFreeList.sort(proc(a, b: FreeRegion): int = int(a.offset) - int(b.offset))
