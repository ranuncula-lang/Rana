package rana.check

import rana.core.Program

/** The type checking stage. Not written yet (prototype, stage 1): type errors are runtime failures.
  *
  * Its place in the pipeline is fixed so that it can be added without moving the other stages:
  * it receives the core program and returns it, possibly annotated (later: the chosen per-type
  * implementations for `then`, `pure`, `map`, ..., which the prelude now selects at run time). */
object Checker:
  def check(p: Program): Program = p
