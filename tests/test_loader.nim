import std/[unittest, json]
import arena_context_store/types
import arena_context_store/nodes
import arena_context_store/origins
import arena_context_store/api
import arena_context_store/arrays
import arena_context_store/objects
import loader_registry
import arena_context_store/loader_json

suite "Loader - Registration":
  test "register a loader by format and extensions":
    var registry = LoaderRegistry()
    registry.registerLoader("json", @[".json"], jsonLoader)
    check registry.loaders.len == 1
    check registry.loaders[0].format == "json"
    check registry.loaders[0].extensions == @[".json"]

  test "register multiple loaders":
    var registry = LoaderRegistry()
    registry.registerLoader("json", @[".json"], jsonLoader)
    registry.registerLoader("json5", @[".json5"], jsonLoader)
    check registry.loaders.len == 2

  test "registerJsonLoader registers .json extension":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    check registry.loaders.len == 1
    check registry.loaders[0].extensions == @[".json"]

suite "Loader - Dispatch by Extension":
  test "load dispatches to correct loader by extension":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "data/config.json", """{"title": "hello"}""")
    check arena.kind(root) == nkObject
    check arena.getStr(arena[root, "title"]) == "hello"

  test "load with nested path":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "/some/deep/path/data.json", """{"x": 1}""")
    check arena.getInt(arena[root, "x"]) == 1

  test "load unknown extension raises":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    expect(ValueError):
      discard registry.load(arena, "data.yaml", "{}")

  test "extension matching is case-insensitive":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "data.JSON", """{"ok": true}""")
    check arena.getBool(arena[root, "ok"]) == true

suite "Loader - Dispatch by Format":
  test "load by explicit format name":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.loadFormat(arena, "data.txt", """{"x": 42}""", "json")
    check arena.getInt(arena[root, "x"]) == 42

  test "load by unknown format raises":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    expect(ValueError):
      discard registry.loadFormat(arena, "data.json", "{}", "yaml")

suite "Loader - JSON Round-Trip":
  test "simple object":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "test.json", """{"name": "Alice", "age": 30, "active": true}""")
    check arena.kind(root) == nkObject
    check arena.getStr(arena[root, "name"]) == "Alice"
    check arena.getInt(arena[root, "age"]) == 30
    check arena.getBool(arena[root, "active"]) == true

  test "nested objects":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "test.json",
      """{"site": {"title": "Blog", "author": {"name": "Bob"}}}""")
    let site = arena[root, "site"]
    check arena.getStr(arena[site, "title"]) == "Blog"
    check arena.getStr(arena[arena[site, "author"], "name"]) == "Bob"

  test "array of values":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "test.json", """[1, 2, 3, "four", true, null]""")
    check arena.kind(root) == nkArray
    check arena.len(root) == 6
    check arena.getInt(arena[root, 0]) == 1
    check arena.getStr(arena[root, 3]) == "four"
    check arena.getBool(arena[root, 4]) == true
    check arena.isNull(arena[root, 5]) == true

  test "empty structures":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "test.json", """{"obj": {}, "arr": [], "str": ""}""")
    check arena.len(arena[root, "obj"]) == 0
    check arena.len(arena[root, "arr"]) == 0
    check arena.getStr(arena[root, "str"]) == ""

  test "float values":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "test.json", """{"pi": 3.14, "neg": -0.5}""")
    check abs(arena.getFloat(arena[root, "pi"]) - 3.14) < 0.001
    check abs(arena.getFloat(arena[root, "neg"]) - (-0.5)) < 0.001

  test "null value":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "test.json", """{"nothing": null}""")
    check arena.isNull(arena[root, "nothing"]) == true

suite "Loader - JSON toJson Round-Trip":
  test "arena to JsonNode round-trip":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let input = """{"title": "Test", "count": 42, "items": [1, "two", true]}"""
    let root = registry.load(arena, "test.json", input)
    let output = arena.toJson(root)
    let expected = parseJson(input)
    check output == expected

  test "complex structure round-trip":
    let input = %*{
      "site": {"title": "My Blog", "url": "https://example.com"},
      "pages": [
        {"title": "First", "tags": ["nim", "web"], "draft": false},
        {"title": "Second", "tags": [], "draft": true}
      ],
      "config": {"postsPerPage": 10, "version": 2.5}
    }
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "site.json", $input)
    let output = arena.toJson(root)
    check output == input

suite "Loader - Origin Integration":
  test "all loaded nodes are tagged with correct origin":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "config.json", """{"title": "Hello", "count": 42}""")
    let rootOrigin = arena.getNodeOrigin(root)
    check rootOrigin != InvalidOriginId
    let origin = arena.getOrigin(rootOrigin)
    check origin.format == sfJson
    check arena.getSourcePath(origin.sourceId) == "config.json"
    # Nested nodes also tagged
    let titleNode = arena[root, "title"]
    check arena.getNodeOrigin(titleNode) != InvalidOriginId

  test "two files get distinct origins":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let r1 = registry.load(arena, "a.json", """{"x": 1}""")
    let r2 = registry.load(arena, "b.json", """{"y": 2}""")
    let o1 = arena.getNodeOrigin(r1)
    let o2 = arena.getNodeOrigin(r2)
    check o1 != o2
    check arena.getSourcePath(arena.getOrigin(o1).sourceId) == "a.json"
    check arena.getSourcePath(arena.getOrigin(o2).sourceId) == "b.json"

  test "nested nodes share same origin as root":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    let root = registry.load(arena, "data.json",
      """{"nested": {"deep": {"value": 42}}}""")
    let rootOrigin = arena.getNodeOrigin(root)
    let nested = arena[root, "nested"]
    let deep = arena[nested, "deep"]
    let value = arena[deep, "value"]
    check arena.getNodeOrigin(nested) == rootOrigin
    check arena.getNodeOrigin(deep) == rootOrigin
    check arena.getNodeOrigin(value) == rootOrigin

  test "origin stack is clean after load":
    var arena = initArena()
    var registry = LoaderRegistry()
    registry.registerJsonLoader()
    discard registry.load(arena, "test.json", """{"x": 1}""")
    check arena.currentOrigin() == InvalidOriginId

suite "Loader - fromJson":
  test "fromJson builds an arena tree from a JsonNode":
    var arena = initArena()
    let root = arena.fromJson(%*{"title": "hi", "tags": [1, 2]})
    check arena.kind(root) == nkObject
    check arena.getStr(arena.objGet(root, "title")) == "hi"
    check arena.arrLen(arena.objGet(root, "tags")) == 2

  test "fromJson tags nodes with the pushed origin":
    var arena = initArena()
    let oid = arena.registerOrigin(sfLiteral, "inline")
    arena.pushOrigin(oid)
    let root = arena.fromJson(%*{"a": 1})
    arena.popOrigin()
    check arena.getNodeOrigin(root) == oid
    check arena.getNodeOrigin(arena.objGet(root, "a")) == oid

  test "fromJson round-trips through toJson":
    var arena = initArena()
    let j = %*{"s": "x", "n": 3, "f": 1.5, "b": true, "z": nil, "arr": [{"k": "v"}]}
    # Two statements on purpose: nesting the calls would let Nim copy the
    # still-empty arena for toJson's immutable param before fromJson runs.
    let root = arena.fromJson(j)
    check arena.toJson(root) == j
