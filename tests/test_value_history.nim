import std/[unittest, streams]
import arena_context_store

proc roundTrip(arena: Arena): Arena =
  var s = newStringStream()
  arena.saveArena(s)
  s.setPosition(0)
  loadArena(s)

proc history(arena: Arena, id: NodeId): seq[NodeId] =
  for n in arena.valueHistory(id): result.add(n)

proc tagged(arena: var Arena, val: string, path: string): NodeId =
  result = arena.newStr(val)
  arena.setNodeOrigin(result, arena.registerOrigin(sfYaml, path))

suite "Value history - Links":
  test "an object key rebound to a value with another origin":
    var arena = initArena()
    let obj = arena.newObj()
    let md = arena.tagged("# Hello", "content/hello.md")
    arena.objSet(obj, "body", md)
    let html = arena.tagged("<h1>Hello</h1>", "steps/markdown")
    arena.objSet(obj, "body", html)
    check arena.objGet(obj, "body") == html
    check arena.replacedNode(html) == md
    check arena.getStr(md) == "# Hello"
    check arena.history(html) == @[html, md]
    check arena.replacedNode(md) == InvalidNodeId

  test "an array index rebound with arrSet":
    var arena = initArena()
    let arr = arena.newArr()
    let a = arena.tagged("first", "content/a.yaml")
    arena.arrPush(arr, a)
    let b = arena.tagged("second", "content/b.yaml")
    arena.arrSet(arr, 0, b)
    check arena.replacedNode(b) == a
    check arena.getStr(a) == "first"
    check arena.history(b) == @[b, a]

  test "three values in turn at one key":
    var arena = initArena()
    let obj = arena.newObj()
    let v1 = arena.tagged("one", "content/1.yaml")
    let v2 = arena.tagged("two", "content/2.yaml")
    let v3 = arena.tagged("three", "content/3.yaml")
    arena.objSet(obj, "k", v1)
    arena.objSet(obj, "k", v2)
    arena.objSet(obj, "k", v3)
    check arena.history(v3) == @[v3, v2, v1]
    check arena.getStr(v1) == "one"
    check arena.getStr(v2) == "two"
    check arena.getStr(v3) == "three"

  test "reading history records no access":
    var arena = initArena()
    let obj = arena.newObj()
    let a = arena.tagged("a", "content/a.yaml")
    arena.objSet(obj, "k", a)
    let b = arena.tagged("b", "content/b.yaml")
    arena.objSet(obj, "k", b)
    let before = arena.accesses.len
    arena.pushConsumer(7)
    discard arena.replacedNode(b)
    discard arena.history(b)
    arena.popConsumer()
    check arena.accesses.len == before

suite "Value history - No link":
  test "the old value has no origin":
    var arena = initArena()
    let obj = arena.newObj()
    let a = arena.newStr("a")
    arena.objSet(obj, "k", a)
    let b = arena.tagged("b", "content/b.yaml")
    arena.objSet(obj, "k", b)
    check arena.replacedNode(b) == InvalidNodeId
    check arena.history(b) == @[b]

  test "the new value has no origin":
    var arena = initArena()
    let obj = arena.newObj()
    let a = arena.tagged("a", "content/a.yaml")
    arena.objSet(obj, "k", a)
    let b = arena.newStr("b")
    arena.objSet(obj, "k", b)
    check arena.replacedNode(b) == InvalidNodeId
    check arena.history(b) == @[b]

  test "both have the same origin":
    var arena = initArena()
    let oid = arena.registerOrigin(sfYaml, "content/a.yaml")
    arena.pushOrigin(oid)
    let obj = arena.newObj()
    let a = arena.newStr("a")
    arena.objSet(obj, "k", a)
    let b = arena.newStr("b")
    arena.objSet(obj, "k", b)
    arena.popOrigin()
    check arena.replacedNode(b) == InvalidNodeId
    check arena.history(b) == @[b]

  test "a key set for the first time":
    var arena = initArena()
    let obj = arena.newObj()
    let a = arena.tagged("a", "content/a.yaml")
    arena.objSet(obj, "k", a)
    check arena.replacedNode(a) == InvalidNodeId
    check arena.history(a) == @[a]

  test "a value appended with arrPush":
    var arena = initArena()
    let arr = arena.newArr()
    arena.arrPush(arr, arena.tagged("a", "content/a.yaml"))
    let b = arena.tagged("b", "content/b.yaml")
    arena.arrPush(arr, b)
    check arena.replacedNode(b) == InvalidNodeId
    check arena.history(b) == @[b]

  test "a node with no origin at all":
    var arena = initArena()
    let a = arena.newInt(1)
    check arena.replacedNode(a) == InvalidNodeId
    check arena.history(a) == @[a]

suite "Value history - Other operations":
  test "setStr keeps the replaced node":
    var arena = initArena()
    let obj = arena.newObj()
    let a = arena.tagged("a", "content/a.yaml")
    arena.objSet(obj, "k", a)
    let b = arena.tagged("b", "content/b.yaml")
    arena.objSet(obj, "k", b)
    arena.setStr(b, "a much longer string that cannot fit in place at all")
    check arena.replacedNode(b) == a
    check arena.getStr(a) == "a"

  test "copySubtree: the copy has no history":
    ## The copy's nodes are new nodes, tagged with the destination's current
    ## origin; no link is carried over, so a copied value starts fresh.
    var src = initArena()
    let obj = src.newObj()
    src.objSet(obj, "k", src.tagged("a", "content/a.yaml"))
    let b = src.tagged("b", "content/b.yaml")
    src.objSet(obj, "k", b)
    var dst = initArena()
    let copy = dst.copySubtree(src, obj)
    let cb = dst.objGet(copy, "k")
    check dst.getStr(cb) == "b"
    check dst.replacedNode(cb) == InvalidNodeId
    check dst.history(cb) == @[cb]
    check src.replacedNode(b) != InvalidNodeId

suite "Value history - Persistence":
  test "save and load keep the history":
    var arena = initArena()
    let obj = arena.newObj()
    let v1 = arena.tagged("one", "content/1.yaml")
    let v2 = arena.tagged("two", "content/2.yaml")
    let v3 = arena.tagged("three", "content/3.yaml")
    arena.objSet(obj, "k", v1)
    arena.objSet(obj, "k", v2)
    arena.objSet(obj, "k", v3)
    let back = roundTrip(arena)
    check back.history(v3) == @[v3, v2, v1]
    check back.getStr(v1) == "one"
    check back.getStr(v2) == "two"
    check back.originHistory(v3) == arena.originHistory(v3)

  test "an arena saved with the previous version is rejected":
    var s = newStringStream()
    initArena().saveArena(s)
    s.setPosition(4)
    s.write(ArenaCacheVersion - 1)
    s.setPosition(0)
    expect ArenaCacheError:
      discard loadArena(s)

  test "a replaced string survives many later allocations and rebinds":
    var arena = initArena()
    let obj = arena.newObj()
    let first = arena.tagged("the original markdown text", "content/0.md")
    arena.objSet(obj, "k", first)
    var last = first
    for i in 1 .. 2000:
      let v = arena.tagged("value number " & $i & " with some padding", "content/" & $i & ".md")
      arena.objSet(obj, "k", v)
      discard arena.newStr("filler " & $i)
      last = v
    check arena.getStr(first) == "the original markdown text"
    let h = arena.history(last)
    check h.len == 2001
    check h[^1] == first
