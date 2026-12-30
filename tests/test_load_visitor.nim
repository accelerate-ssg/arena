import std/[unittest, json, strutils, tables]
import arena_context_store/types
import arena_context_store/string_heap
import arena_context_store/nodes
import arena_context_store/arrays
import arena_context_store/objects
import arena_context_store/loader_json

# ─── A visitor that logs every event as text ─────────────────────────

type EventLog = object
  events: seq[string]

proc enterKey(v: var EventLog, key: openArray[char]) =
  var s = newString(key.len)
  for i, c in key: s[i] = c
  v.events.add("key " & s)

proc enterIndex(v: var EventLog, index: int) =
  v.events.add("index " & $index)

proc leave(v: var EventLog) =
  v.events.add("leave")

proc scalar(v: var EventLog, arena: var Arena, node: NodeId) =
  let n = arena.nodes[uint32(node)]
  v.events.add(case n.kind
    of nkNull: "null"
    of nkBool: "bool " & $n.boolVal
    of nkInt: "int " & $n.intVal
    of nkFloat: "float " & $n.floatVal
    of nkString: "str " & arena.readString(n.strOffset, n.strLen)
    else: "container?")

# ─── A visitor that keeps the current path as text ───────────────────

type PathVisitor = object
  path: string
  marks: seq[int]
  found: Table[NodeId, string]
  scalars: int

proc enterKey(v: var PathVisitor, key: openArray[char]) =
  v.marks.add(v.path.len)
  v.path.add('.')
  for c in key: v.path.add(c)

proc enterIndex(v: var PathVisitor, index: int) =
  v.marks.add(v.path.len)
  v.path.add('[')
  v.path.add($index)
  v.path.add(']')

proc leave(v: var PathVisitor) =
  v.path.setLen(v.marks.pop())

proc scalar(v: var PathVisitor, arena: var Arena, node: NodeId) =
  inc v.scalars
  v.found[node] = v.path

proc treePaths(arena: var Arena, id: NodeId, path: string,
               into: var Table[NodeId, string]) =
  case arena.kind(id)
  of nkArray:
    for i in 0 ..< arena.arrLen(id):
      arena.treePaths(arena.arrGet(id, i), path & "[" & $i & "]", into)
  of nkObject:
    for (k, child) in arena.objPairs(id):
      arena.treePaths(child, path & "." & k, into)
  else:
    into[id] = path

proc sameTree(a: Arena, x: NodeId, b: Arena, y: NodeId): bool =
  let n = a.nodes[uint32(x)]
  let m = b.nodes[uint32(y)]
  if n.kind != m.kind: return false
  case n.kind
  of nkNull: true
  of nkBool: n.boolVal == m.boolVal
  of nkInt: n.intVal == m.intVal
  of nkFloat: cast[uint64](n.floatVal) == cast[uint64](m.floatVal)
  of nkString:
    a.readString(n.strOffset, n.strLen) == b.readString(m.strOffset, m.strLen)
  of nkArray:
    if n.childLen != m.childLen: return false
    for i in 0'u32 ..< n.childLen:
      if not sameTree(a, a.children[n.childOffset + i],
                      b, b.children[m.childOffset + i]):
        return false
    true
  of nkObject:
    if n.entryCount != m.entryCount: return false
    for i in 0'u32 ..< n.entryCount:
      let e = a.entries[n.entryOffset + i]
      let f = b.entries[m.entryOffset + i]
      if a.readString(e.keyOffset, e.keyLen) != b.readString(f.keyOffset, f.keyLen):
        return false
      if not sameTree(a, e.valueNode, b, f.valueNode): return false
    true

proc events(text: string): seq[string] =
  var arena = initArena()
  var v: EventLog
  discard arena.loadJson(text, v)
  v.events

suite "loadJson with a visitor":
  test "event sequence for a nested document":
    let text = """{"a": {"b": [1, 2.5, {"c": "x"}], "e": {}, "f": []},
                   "t": true, "n": null}"""
    check events(text) == @[
      "key a",
        "key b",
          "index 0", "int 1", "leave",
          "index 1", "float 2.5", "leave",
          "index 2",
            "key c", "str x", "leave",
          "leave",
        "leave",
        "key e", "leave",
        "key f", "leave",
      "leave",
      "key t", "bool true", "leave",
      "key n", "null", "leave"]

  test "top-level scalar has no enter around it":
    check events("42") == @["int 42"]
    check events("\"hi\"") == @["str hi"]

  test "top-level array":
    check events("[false, null]") == @[
      "index 0", "bool false", "leave", "index 1", "null", "leave"]

  test "empty top-level object":
    check events("{}").len == 0

  test "repeated key: both visited, tree holds the last":
    var arena = initArena()
    var v: EventLog
    let root = arena.loadJson("""{"k": 1, "k": 2}""", v)
    check v.events == @["key k", "int 1", "leave", "key k", "int 2", "leave"]
    check arena.objLen(root) == 1
    check arena.getInt(arena.objGet(root, "k")) == 2

  test "an integer too big for int64 is visited as its string node":
    var arena = initArena()
    var v: EventLog
    let root = arena.loadJson("""{"big": 123456789012345678901234567890}""", v)
    check v.events == @["key big", "str 123456789012345678901234567890", "leave"]
    check arena.kind(arena.objGet(root, "big")) == nkString

  test "path text matches the path in the finished tree":
    let text = """{"a": {"b": [0, 1, {"c": "deep"}]}, "list": [[1, 2], [3]],
                   "dup": 1, "dup": {"x": null}, "s": "top"}"""
    var arena = initArena()
    var v: PathVisitor
    let root = arena.loadJson(text, v)
    check v.path == "" and v.marks.len == 0
    var expected: Table[NodeId, string]
    arena.treePaths(root, "", expected)
    check expected.len > 0
    for id, path in expected:
      check v.found.hasKey(id)
      check v.found[id] == path
    check v.found.len == expected.len + 1  # the overwritten "dup": 1

  test "path .a.b[2].c":
    var arena = initArena()
    var v: PathVisitor
    let root = arena.loadJson("""{"a": {"b": [0, 1, {"c": 7}]}}""", v)
    let c = arena.objGet(arena.arrGet(arena.objGet(arena.objGet(root, "a"), "b"), 2), "c")
    check v.found[c] == ".a.b[2].c"

  test "parse error: earlier events delivered, same error":
    let text = """{"a": 1, "b": [true, }"""
    var plainMsg = ""
    try:
      var arena = initArena()
      discard arena.loadJson(text)
    except JsonParsingError as e:
      plainMsg = e.msg
    check plainMsg.len > 0
    var arena = initArena()
    var v: EventLog
    var visitMsg = ""
    try:
      discard arena.loadJson(text, v)
    except JsonParsingError as e:
      visitMsg = e.msg
    check visitMsg == plainMsg
    check v.events == @["key a", "int 1", "leave", "key b",
                        "index 0", "bool true", "leave", "index 1"]

  test "same tree and ids as the plain loadJson":
    let samples = [
      "null", "-0.0", "\"\"", "[]", "{}", "[[[]]]",
      """{"x": [1, -2, 3.25e10, "s", true, false, null, {}, []]}""",
      """{"k": 1, "k": [2], "j": {"k": 3, "k": 4}}""",
      """[{"a": 1e999}, 99999999999999999999, {"": ""}]""",
      """{"posts": [{"title": "One", "tags": ["a", "b"], "n": 1},
                    {"title": "Two", "tags": [], "n": 2}]}"""]
    for text in samples:
      var a = initArena()
      var b = initArena()
      discard a.newStr("pad")  # nonzero starting ids
      discard b.newStr("pad")
      var v: EventLog
      let x = a.loadJson(text)
      let y = b.loadJson(text, v)
      check x == y
      check a.nodes.len == b.nodes.len
      check sameTree(a, x, b, y)
