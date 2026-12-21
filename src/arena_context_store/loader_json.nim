## JSON loader for the arena context store.
##
## Parses JSON data and builds an arena tree. Uses pushOrigin/popOrigin
## to auto-tag all created nodes with the source file origin.

import std/[json, tables]
import types
import string_heap
import tracking
import nodes
import arrays
import objects
import origins
import loader

proc fromJson*(arena: var Arena, j: JsonNode): NodeId =
  ## Recursively convert a JsonNode tree into arena nodes. Nodes are
  ## tagged with the current origin, if one is pushed.
  case j.kind
  of JNull:
    arena.newNull()
  of JBool:
    arena.newBool(j.getBool())
  of JInt:
    arena.newInt(j.getInt())
  of JFloat:
    arena.newFloat(j.getFloat())
  of JString:
    arena.newStr(j.getStr())
  of JArray:
    let arr = arena.newArr(initialCap = j.len)
    for child in j:
      arrPush(arena, arr, arena.fromJson(child))
    arr
  of JObject:
    let obj = arena.newObj(initialCap = j.len)
    for key, val in j:
      objSet(arena, obj, key, arena.fromJson(val))
    obj

proc jsonLoader*(arena: var Arena, data: string, path: string): NodeId =
  ## Parse JSON string and load into arena with origin tracking.
  let oid = arena.registerOrigin(sfJson, path)
  arena.pushOrigin(oid)
  let parsed = parseJson(data)
  result = arena.fromJson(parsed)
  arena.popOrigin()

proc registerJsonLoader*(arena: var Arena) =
  ## Register the JSON loader for .json files.
  arena.registerLoader("json", @[".json"], jsonLoader)

proc toJson*(arena: Arena, id: NodeId): JsonNode =
  ## Convert an arena node tree back to a JsonNode.
  ##
  ## Reads each node record once, straight from the buffers, and sizes each
  ## container up front. Records one `(akRead, id)` per node and, for each
  ## array or object, one `(akIterate, id)` as well: the read is what lets a
  ## consumer holding an empty container by handle be invalidated when the
  ## container is retired.
  arena.recordAccess(akRead, id)
  let n = arena.nodes[uint32(id)]
  case n.kind
  of nkNull:
    result = newJNull()
  of nkBool:
    result = newJBool(n.boolVal)
  of nkInt:
    result = newJInt(n.intVal)
  of nkFloat:
    result = newJFloat(n.floatVal)
  of nkString:
    result = newJString(arena.readString(n.strOffset, n.strLen))
  of nkArray:
    arena.recordAccess(akIterate, id)
    result = JsonNode(kind: JArray, elems: newSeq[JsonNode](n.childLen))
    for i in 0'u32 ..< n.childLen:
      result.elems[i] = arena.toJson(arena.children[n.childOffset + i])
  of nkObject:
    arena.recordAccess(akIterate, id)
    result = JsonNode(kind: JObject,
      fields: initOrderedTable[string, JsonNode](int(n.entryCount)))
    for i in 0'u32 ..< n.entryCount:
      let e = arena.entries[n.entryOffset + i]
      result.fields[arena.readString(e.keyOffset, e.keyLen)] =
        arena.toJson(e.valueNode)
