import std/[unittest, json, random, sets, strutils]
import arena_context_store/types
import arena_context_store/string_heap
import arena_context_store/nodes
import arena_context_store/arrays
import arena_context_store/objects
import arena_context_store/origins
import arena_context_store/tracking
import loader_registry
import arena_context_store/loader_json

proc sameTree(a: Arena, x: NodeId, b: Arena, y: NodeId): bool =
  ## Structural equality straight from the buffers: kinds, values (floats
  ## by bits, so -0.0 differs from 0.0), keys and their order.
  let n = a.nodes[uint32(x)]
  let m = b.nodes[uint32(y)]
  if n.kind != m.kind:
    return false
  case n.kind
  of nkNull: true
  of nkBool: n.boolVal == m.boolVal
  of nkInt: n.intVal == m.intVal
  of nkFloat: cast[uint64](n.floatVal) == cast[uint64](m.floatVal)
  of nkString:
    a.readString(n.strOffset, n.strLen) == b.readString(m.strOffset, m.strLen)
  of nkArray:
    if n.childLen != m.childLen:
      return false
    for i in 0'u32 ..< n.childLen:
      if not sameTree(a, a.children[n.childOffset + i],
                      b, b.children[m.childOffset + i]):
        return false
    true
  of nkObject:
    if n.entryCount != m.entryCount:
      return false
    for i in 0'u32 ..< n.entryCount:
      let e = a.entries[n.entryOffset + i]
      let f = b.entries[m.entryOffset + i]
      if a.readString(e.keyOffset, e.keyLen) != b.readString(f.keyOffset, f.keyLen):
        return false
      if not sameTree(a, e.valueNode, b, f.valueNode):
        return false
    true

type Outcome = object
  raised: bool
  msg: string
  text: string    ## `$toJson` of the result when it did not raise

proc viaParseJson(data: string, arena: var Arena, root: var NodeId): Outcome =
  try:
    let j = parseJson(data)
    root = arena.fromJson(j)
    result.text = $arena.toJson(root)
  except JsonParsingError as e:
    result = Outcome(raised: true, msg: e.msg)

proc viaLoadJson(data: string, arena: var Arena, root: var NodeId): Outcome =
  try:
    root = arena.loadJson(data)
    result.text = $arena.toJson(root)
  except JsonParsingError as e:
    result = Outcome(raised: true, msg: e.msg)

var accepted, rejected = 0

proc agrees(data: string): bool =
  ## Both builders accept or reject `data` alike; accepted, they build the
  ## same tree; rejected, with the same message.
  var a = initArena()
  var b = initArena()
  var ra, rb: NodeId
  let want = viaParseJson(data, a, ra)
  let got = viaLoadJson(data, b, rb)
  if want.raised != got.raised:
    checkpoint "outcome differs for " & escape(data) & ": " & want.msg & " / " & got.msg
    return false
  if want.raised:
    inc rejected
    if want.msg != got.msg:
      checkpoint "message differs for " & escape(data) & ": " & want.msg & " / " & got.msg
      return false
    return true
  inc accepted
  if want.text != got.text or not sameTree(a, ra, b, rb):
    checkpoint "tree differs for " & escape(data) & ": " & want.text & " / " & got.text
    return false
  true

const EdgeCases = [
  # scalars at the top level
  "null", "true", "false", "nul", "True", "NaN", "Infinity", "'single'",
  # numbers
  "0", "-0", "-0.0", "0.0", "1", "-1", "01", "-01", "-", "--1", "+1", "1e",
  "1e5", "1E+5", "1e-5", "1.5e3", ".5", "-.5", "1.", "1.e2", "0x10",
  "123456789012345678901234567890", "-123456789012345678901234567890",
  "9223372036854775807", "9223372036854775808",
  "-9223372036854775808", "-9223372036854775809",
  "1e400", "-1e400", "1e-400", "4.9e-324", "1.7976931348623157e308",
  "[1e400, 123456789012345678901234567890, -]",
  # strings, escapes and surrogates
  "\"\"", "\"a\\nb\\t\\\"\\\\\\/\\b\\f\\r\"", "\"\\u00e9\"", "\"\\u0000\"",
  "\"\\ud83d\\ude00\"", "\"\\ud83d\"", "\"\\ude00\"", "\"\\ud83dx\"",
  "\"\\ud83d\\u0041\"", "\"\\uZZZZ\"", "\"\\u12\"", "\"\\q\"", "\"ünï cødé\"",
  "\"tab\there\"", "\"line\nbreak\"", "\"unterminated", "\"a\\",
  # containers
  "[]", "{}", "[[]]", "[{}]", "{\"a\":{}}", " [ 1 , 2 ] ", "\n\r\t[\n1\n]\n",
  "[1,]", "{\"a\":1,}", "[,]", "[,1]", "{,}", "[1 2]", "[1,,2]",
  "{\"a\" 1}", "{1:2}", "{\"a\":}", "{\"a\"}", "{\"a\":1", "[1", "[", "{",
  "]", "}", ":", ",", "[1]]", "{}}", "{\"a\":1}}",
  # duplicate keys
  "{\"\":1,\"\":2}", "{\"a\":1,\"b\":2,\"a\":3}",
  "{\"a\":[1],\"b\":2,\"a\":{\"x\":1}}",
  "{\"o\":{\"x\":1,\"y\":2,\"x\":[3]},\"o\":{\"y\":4,\"y\":5}}",
  "[{\"k\":1,\"k\":2},{\"k\":3}]",
  # trailing content, empty input, comments, NUL
  "1 2", "[1] x", "{} {}", "", "   ", "/* c */ [1, // c\n 2]", "[1] // end",
  "/* open", "\x00", "[1]\x00 garbage", "\"a\x00b\"", "[\x00]",
]

suite "loadJson - Same Tree as fromJson(parseJson)":
  test "edge cases":
    for data in EdgeCases:
      check agrees(data)

  test "nesting depth limit":
    for depth in [1000, 1001, 1002, 1003]:
      check agrees("[".repeat(depth) & "]".repeat(depth))
      check agrees("{\"a\":".repeat(depth) & "1" & "}".repeat(depth))
      var mixed = ""
      for i in 0 ..< depth:
        mixed.add(if i mod 2 == 0: "[" else: "{\"k\":")
      for i in countdown(depth - 1, 0):
        mixed.add(if i mod 2 == 0: "]" else: "}")
      check agrees(mixed)
    var a = initArena()
    let deep = a.loadJson("[".repeat(1001) & "]".repeat(1001))
    check a.kind(deep) == nkArray
    expect JsonParsingError:
      discard a.loadJson("[".repeat(1002) & "]".repeat(1002))

  test "generated documents and mutations of them":
    var rng = initRand(4242)
    const Pieces = ["", "a", "k", "\\n", "\\u00e9", "\\ud83d\\ude00", "ü", " ",
                    "\\\"", "\\\\", "\\/"]
    proc ws(rng: var Rand): string =
      [" ", "", "", "\n", "\t ", "\r\n"][rng.rand(5)]
    proc str(rng: var Rand): string =
      result = "\""
      for i in 0 ..< rng.rand(3):
        result.add(Pieces[rng.rand(Pieces.high)])
      result.add("\"")
    proc num(rng: var Rand): string =
      ["0", "-0", "7", "-42", "3.25", "-0.5e-3", "1E10", "2e+2", "1e400",
       "99999999999999999999", "-9223372036854775808", "0.1"][rng.rand(11)]
    proc value(rng: var Rand, depth: int): string =
      let pick = if depth <= 0: rng.rand(5) else: rng.rand(8)
      case pick
      of 0: result = "null"
      of 1: result = ["true", "false"][rng.rand(1)]
      of 2, 3: result = num(rng)
      of 4, 5: result = str(rng)
      of 6, 7:
        result = "{" & ws(rng)
        for i in 0 ..< rng.rand(4):
          if i > 0: result.add("," & ws(rng))
          # Few distinct keys, so duplicates are common.
          let key = if rng.rand(1) == 0: "\"" & $rng.rand(2) & "\"" else: str(rng)
          result.add(key & ws(rng) & ":" & ws(rng) & value(rng, depth - 1))
        result.add(ws(rng) & "}")
      else:
        result = "[" & ws(rng)
        for i in 0 ..< rng.rand(4):
          if i > 0: result.add("," & ws(rng))
          result.add(value(rng, depth - 1))
        result.add(ws(rng) & "]")

    const Noise = "{}[],:\"\\0123456789.eE+-tfnul /*\x00"
    accepted = 0
    rejected = 0
    for round in 0 ..< 1500:
      let doc = ws(rng) & value(rng, 4) & ws(rng)
      check agrees(doc)
      var mutated = doc
      case rng.rand(2)
      of 0:
        if mutated.len > 0:
          mutated.delete(rng.rand(mutated.high) .. rng.rand(mutated.high))
      of 1:
        mutated.insert($Noise[rng.rand(Noise.high)], rng.rand(mutated.len))
      else:
        if mutated.len > 0:
          mutated[rng.rand(mutated.high)] = Noise[rng.rand(Noise.high)]
      check agrees(mutated)
    check accepted > 1000
    check rejected > 300

suite "loadJson - Errors":
  test "rejected input raises JsonParsingError":
    for bad in ["", "[1,", "{\"a\" 1}", "[1] 2", "tru", "\"open", "{1:2}"]:
      var arena = initArena()
      expect JsonParsingError:
        discard arena.loadJson(bad)

  test "the arena stays usable after an error":
    var arena = initArena()
    expect JsonParsingError:
      discard arena.loadJson("{\"a\": [1, 2, {\"b\": oops}]}")
    let root = arena.loadJson("{\"a\": 1}")
    check arena.getInt(arena.objGet(root, "a")) == 1

suite "loadJson - Origins and Records":
  test "every node created is tagged with the current origin":
    var arena = initArena()
    discard arena.newInt(0)
    let before = arena.nodeCount
    let oid = arena.registerOrigin(sfLiteral, "inline")
    arena.pushOrigin(oid)
    let root = arena.loadJson("""{"a": [1, {"b": "c"}, []], "a": null, "d": {}}""")
    arena.popOrigin()
    check arena.getNodeOrigin(root) == oid
    for i in before ..< arena.nodeCount:
      check arena.getNodeOrigin(NodeId(uint32(i))) == oid
    check arena.getNodeOrigin(NodeId(0)) == InvalidOriginId

  test "without an origin the nodes have none":
    var arena = initArena()
    let root = arena.loadJson("[1]")
    check arena.getNodeOrigin(root) == InvalidOriginId

  test "every node and every edge is written under the consumer":
    var arena = initArena()
    arena.pushConsumer(9)
    let root = arena.loadJson("""{"a": [1, {"b": "c"}, []], "d": {"e": true}}""")
    arena.popConsumer()
    var writes = initHashSet[(NodeId, uint32)]()
    for rec in arena.accesses:
      check rec.consumerId == 9
      check rec.kind == akWrite
      writes.incl((rec.nodeId, rec.edge))
    var stack = @[root]
    var expected = 0
    while stack.len > 0:
      let id = stack.pop()
      inc expected
      check (id, NoEdge) in writes
      let n = arena.nodes[uint32(id)]
      case n.kind
      of nkArray:
        for i in 0'u32 ..< n.childLen:
          inc expected
          check (id, i) in writes
          stack.add(arena.children[n.childOffset + i])
      of nkObject:
        for i in 0'u32 ..< n.entryCount:
          inc expected
          check (id, i) in writes
          stack.add(arena.entries[n.entryOffset + i].valueNode)
      else:
        discard
    # No duplicate keys here, so nothing more than one write per node and edge.
    check arena.accesses.len == expected

  test "the records, in order, repeated keys included":
    proc w(id: int, edge = NoEdge): AccessRecord =
      AccessRecord(kind: akWrite, nodeId: NodeId(uint32(id)), edge: edge,
                   consumerId: 3)
    block:
      # A repeated key rebinds its first slot: a second write of that edge.
      var arena = initArena()
      arena.pushConsumer(3)
      let root = arena.loadJson("""{"a":1,"b":2,"a":3}""")
      arena.popConsumer()
      check root == NodeId(3)
      check arena.accesses == @[w(0), w(1), w(2), w(3), w(3, 0), w(3, 1), w(3, 0)]
    block:
      var arena = initArena()
      arena.pushConsumer(3)
      let root = arena.loadJson("""{"o":{"x":1,"":2,"x":4},"y":[3],"":{}}""")
      arena.popConsumer()
      check root == NodeId(7)
      check arena.accesses == @[w(0), w(1), w(2), w(3), w(3, 0), w(3, 1), w(3, 0),
                                w(4), w(5), w(5, 0), w(6), w(7), w(7, 0), w(7, 1),
                                w(7, 2)]
    block:
      # Wider than KeyIndexThreshold, with a repeat once the index exists.
      var text = "{"
      for i in 0 ..< 20:
        text.add("\"k" & $i & "\":" & $i & ",")
      text.add("\"k3\":20}")
      var arena = initArena()
      arena.pushConsumer(3)
      let root = arena.loadJson(text)
      arena.popConsumer()
      var want: seq[AccessRecord]
      for i in 0 .. 21:
        want.add(w(i))
      for i in 0 ..< 20:
        want.add(w(21, uint32(i)))
      want.add(w(21, 3))
      check root == NodeId(21)
      check arena.accesses == want
      check arena.nodes[uint32(root)].indexOffset != 0
      check arena.getInt(arena.objGet(root, "k3")) == 20
      check arena.objGetKey(root, 3) == "k3"
      check arena.objLen(root) == 20

  test "jsonLoader pops its origin when parsing raises":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let outer = arena.registerOrigin(sfLiteral, "outer")
    arena.pushOrigin(outer)
    expect JsonParsingError:
      discard registry.load(arena, "broken.json", """{"a": [1, 2""")
    check arena.currentOrigin() == outer
    arena.popOrigin()
    check arena.currentOrigin() == InvalidOriginId

  test "jsonLoader builds the tree with loadJson":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let data = """{"x": 123456789012345678901234567890, "x": [1e400, -0.0]}"""
    let root = registry.load(arena, "data.json", data)
    var other = initArena()
    let j = parseJson(data)
    let want = other.fromJson(j)
    check sameTree(arena, root, other, want)
    check arena.getSourcePath(arena.getOrigin(arena.getNodeOrigin(root)).sourceId) ==
      "data.json"
