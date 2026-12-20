package rana.core

import rana.platform.WasmInstance

/** The type of a value passed to a wasm extension (reference "Passing format"). Sum types are recursive, so their
  * constructor field types are filled in after the sum itself is made. */
enum XTy:
  case XNum, XFloat, XText, XBytes
  case XSum(s: XSumT)

/** a sum type: its constructors' field types and run-time constructors (in constructor order) */
final class XSumT(val name: String):
  var ctors: Array[List[XTy]] = Array()
  var infos: Array[CtorInfo] = Array()

/** a function declared with `extern`, checked and its module loaded: the program's built-in `#extern:k` */
final case class ExternSpec(module: WasmInstance, shown: String, what: String, fname: String, args: List[XTy], ret: XTy,
                            io: Boolean, path: String = "")
