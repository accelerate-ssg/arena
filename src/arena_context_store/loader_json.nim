## JSON loading for the arena context store.
##
## Parses JSON data and builds an arena tree. Created nodes are tagged with
## the current origin, if the caller pushed one.
##
## `loadJson` builds the tree straight from the `std/parsejson` tokens;
## `fromJson` converts a `JsonNode` tree that already exists.

import std/[json, parsejson, streams, strutils, tables]
import types
import string_heap
import tracking
import nodes
import arrays
import objects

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

const JsonDepthLimit = 1000
  ## std/json's DepthLimit, which it does not export: the deepest container
  ## parseJson accepts is at depth 1000, counting the top level as 0.

type NoVisitor = object
  ## The visitor the plain `loadJson` passes: every event is an empty
  ## inline proc, so the calls compile away.

proc enterKey(v: var NoVisitor, key: openArray[char]) {.inline.} = discard
proc enterIndex(v: var NoVisitor, index: int) {.inline.} = discard
proc leave(v: var NoVisitor) {.inline.} = discard
proc scalar(v: var NoVisitor, arena: var Arena, node: NodeId) {.inline.} =
  discard

type JsonScratch = object
  ## The values and keys of the containers still open, innermost last. Each
  ## container is created when it closes, at its exact size. The keys are
  ## kept as one text with the offset each starts at, rather than a string
  ## each: key `i` runs to where key `i + 1` starts, or to the end.
  values: seq[NodeId]
  keyText: string
  keyStarts: seq[int]

proc parseValue[V](arena: var Arena, p: var JsonParser, s: var JsonScratch,
                   depth: int, v: var V): NodeId =
  ## std/json's private parseJson, token for token, building arena nodes
  ## instead of JsonNodes, so it accepts, rejects and converts alike. Tells
  ## `v` about each value as it goes; see the visitor `loadJson`.
  mixin enterKey, enterIndex, leave, scalar
  case p.tok
  of tkString:
    result = arena.newStr(p.a)
    scalar(v, arena, result)
    discard getTok(p)
  of tkInt:
    # An integer that does not fit an int64 becomes a string of its digits,
    # as parseJson's raw number does through fromJson.
    var value: BiggestInt
    var fits = true
    try:
      value = parseBiggestInt(p.a)
    except ValueError:
      fits = false
    result = if fits: arena.newInt(value) else: arena.newStr(p.a)
    scalar(v, arena, result)
    discard getTok(p)
  of tkFloat:
    var value: float
    var fits = true
    try:
      value = parseFloat(p.a)
    except ValueError:
      fits = false
    result = if fits: arena.newFloat(value) else: arena.newStr(p.a)
    scalar(v, arena, result)
    discard getTok(p)
  of tkTrue:
    result = arena.newBool(true)
    scalar(v, arena, result)
    discard getTok(p)
  of tkFalse:
    result = arena.newBool(false)
    scalar(v, arena, result)
    discard getTok(p)
  of tkNull:
    result = arena.newNull()
    scalar(v, arena, result)
    discard getTok(p)
  of tkCurlyLe:
    if depth > JsonDepthLimit:
      raiseParseErr(p, "}")
    discard getTok(p)
    let first = s.values.len
    let firstKey = s.keyStarts.len
    let firstText = s.keyText.len
    while p.tok != tkCurlyRi:
      if p.tok != tkString:
        raiseParseErr(p, "string literal as key")
      # getTok reuses p.a, so the key is taken first.
      s.keyStarts.add(s.keyText.len)
      s.keyText.add(p.a)
      discard getTok(p)
      eat(p, tkColon)
      enterKey(v, s.keyText.toOpenArray(s.keyStarts[^1], s.keyText.len - 1))
      let value = arena.parseValue(p, s, depth + 1, v)
      leave(v)
      s.values.add(value)
      if p.tok != tkComma: break
      discard getTok(p)
    eat(p, tkCurlyRi)
    let count = s.values.len - first
    result = arena.newObj(initialCap = count)
    template keyStart(i: int): int = s.keyStarts[firstKey + i]
    template keyEnd(i: int): int =
      (if i + 1 < count: s.keyStarts[firstKey + i + 1] else: s.keyText.len)
    # A small object whose keys are all distinct, which is nearly every one,
    # is built with objSetNew, which writes what objSet would for a new key
    # without searching the entries. Otherwise objSet keeps a repeated key at
    # its first position with its last value, as parseJson's table does, and
    # rebinding it writes that edge again. Wider objects go through objSet
    # too: its index makes the search cheap, while this check would not be.
    var allNew = count <= KeyIndexThreshold
    if allNew:
      block search:
        for i in 1 ..< count:
          let a = keyStart(i)
          let len = keyEnd(i) - a
          for j in 0 ..< i:
            let b = keyStart(j)
            if keyEnd(j) - b == len and
                (len == 0 or equalMem(addr s.keyText[a], addr s.keyText[b], len)):
              allNew = false
              break search
    template key(i: int): untyped =
      s.keyText.toOpenArray(keyStart(i), keyEnd(i) - 1)
    for i in 0 ..< count:
      if allNew:
        arena.objSetNew(result, key(i), s.values[first + i])
      else:
        arena.objSet(result, key(i), s.values[first + i])
    s.values.setLen(first)
    s.keyStarts.setLen(firstKey)
    s.keyText.setLen(firstText)
  of tkBracketLe:
    if depth > JsonDepthLimit:
      raiseParseErr(p, "]")
    discard getTok(p)
    let first = s.values.len
    while p.tok != tkBracketRi:
      enterIndex(v, s.values.len - first)
      let value = arena.parseValue(p, s, depth + 1, v)
      leave(v)
      s.values.add(value)
      if p.tok != tkComma: break
      discard getTok(p)
    eat(p, tkBracketRi)
    let count = s.values.len - first
    result = arena.newArr(initialCap = count)
    for i in 0 ..< count:
      arena.arrPush(result, s.values[first + i])
    s.values.setLen(first)
  of tkError, tkCurlyRi, tkBracketRi, tkColon, tkComma, tkEof:
    raiseParseErr(p, "{")

proc loadJson*[V](arena: var Arena, data: string, visitor: var V): NodeId =
  ## `loadJson(arena, data)`, telling `visitor` about each value while the
  ## text is parsed; the tree and node ids are the same. `V` provides, found
  ## at compile time where this is called:
  ##
  ## - `enterKey(v: var V, key: openArray[char])`, before the value of an
  ##   object key is parsed;
  ## - `enterIndex(v: var V, index: int)`, before an array element is parsed;
  ## - `leave(v: var V)`, once the value entered last is complete, scalar or
  ##   container;
  ## - `scalar(v: var V, arena: var Arena, node: NodeId)`, right after a
  ##   string, int, float, bool or null node is created, between its
  ##   `enter…` and its `leave`. A top-level scalar gets `scalar` alone.
  ##   A number that does not fit is the string node it becomes.
  ##
  ## Values come in document order. For a repeated key the visitor sees
  ## each value, between its own `enterKey` and `leave`, though only the
  ## last ends up in the tree. A container's node does not exist yet while
  ## its children are visited: it is created when it closes.
  ##
  ## If the text fails to parse, the visitor has already had the events
  ## before the error, and JsonParsingError is raised as by the plain
  ## `loadJson`. A caller that needs all or nothing buffers what it collects.
  var p: JsonParser
  p.open(newStringStream(data), "input")
  try:
    discard getTok(p)
    var scratch: JsonScratch
    result = arena.parseValue(p, scratch, 0, visitor)
    eat(p, tkEof)
  finally:
    p.close()

proc loadJson*(arena: var Arena, data: string): NodeId =
  ## Parse JSON text into a new subtree and return its root. Nodes are
  ## tagged with the current origin, if one is pushed.
  ##
  ## The tree is the one `arena.fromJson(parseJson(data))` builds — same
  ## kinds, values and key order, a repeated key keeping its first position
  ## and last value, an integer too big for int64 becoming a string — but
  ## without the intermediate JsonNode tree. A container's node is created
  ## when it closes, so its children have lower ids than it does.
  ##
  ## Input that parseJson rejects raises JsonParsingError, with the same
  ## message. The nodes created before the error stay in the arena,
  ## unreachable; a caller that needs all or nothing parses into a scratch
  ## arena first.
  var none: NoVisitor
  arena.loadJson(data, none)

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
