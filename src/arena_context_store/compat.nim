## What the library needs from the standard library that not every Nim it
## supports (`nim >= 2.0.0`) has. Internal: not exported by
## arena_context_store.nim.

when declared(system.setLenUninit):
  template growUninit*[T](s: var seq[T], newLen: int) =
    ## Set the length of `s` without initialising new elements: callers
    ## write every one of them.
    s.setLenUninit(newLen)
else:
  template growUninit*[T](s: var seq[T], newLen: int) =
    ## Nim 2.0.0 has no setLenUninit: the new elements are zeroed first,
    ## then written by the caller, which only costs time.
    s.setLen(newLen)
