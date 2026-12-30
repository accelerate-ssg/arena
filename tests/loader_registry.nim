## A loader registry for the tests: dispatch to a loader by file extension
## or by format name. It was part of the library until 0.3.0; the tests
## that exercised it through the arena keep it here, with its own registry
## in place of the removed `Arena.loaders`.

import std/strutils
import arena_context_store/[types, origins, loader_json]

type
  LoadProc* = proc(arena: var Arena, data: string, path: string): NodeId {.nimcall.}
    ## A loader takes raw file content + path, returns root NodeId.

  LoaderEntry* = object
    format*: string
    extensions*: seq[string]
    load*: LoadProc

  LoaderRegistry* = object
    loaders*: seq[LoaderEntry]

proc registerLoader*(registry: var LoaderRegistry, format: string,
                     extensions: seq[string], loader: LoadProc) =
  ## Register a loader for the given format and file extensions.
  registry.loaders.add(LoaderEntry(format: format, extensions: extensions,
                                   load: loader))

proc load*(registry: LoaderRegistry, arena: var Arena, path: string,
           data: string): NodeId =
  ## Load data by dispatching on the file extension of `path`.
  let pathLower = path.toLowerAscii()
  for entry in registry.loaders:
    for ext in entry.extensions:
      if pathLower.endsWith(ext.toLowerAscii()):
        return entry.load(arena, data, path)
  raise newException(ValueError, "No loader registered for extension of: " & path)

proc loadFormat*(registry: LoaderRegistry, arena: var Arena, path: string,
                 data: string, format: string): NodeId =
  ## Load data using an explicit format name.
  for entry in registry.loaders:
    if entry.format == format:
      return entry.load(arena, data, path)
  raise newException(ValueError, "No loader registered for format: " & format)

proc jsonLoader*(arena: var Arena, data: string, path: string): NodeId =
  ## Parse JSON with `loadJson` under a fresh origin for `path`, popped
  ## again even when parsing raises JsonParsingError.
  let oid = arena.registerOrigin(sfJson, path)
  arena.pushOrigin(oid)
  try:
    result = arena.loadJson(data)
  finally:
    arena.popOrigin()

proc registerJsonLoader*(registry: var LoaderRegistry) =
  ## Register the JSON loader for .json files.
  registry.registerLoader("json", @[".json"], jsonLoader)
