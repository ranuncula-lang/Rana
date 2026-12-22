package rana.eval

import rana.Diag

/** inspect and display (spec "inspect and display"). Lists and nested values are walked with the machine's force. */
object Show:
  def kind(v: Value): String = v match
    case _: Num => "a number"
    case _: FloatV => "a Float"
    case _: Text => "a text"
    case k: Con => s"the value `${k.info.name}`"
    case _: Clo | _: PrimV => "a function"
    case _: Io => "a computation (Eff)"
    case _ => "a value"

  def display(m: Machine, v: Value): String = v match
    case t: Text => t.s
    case _ => inspect(m, v)

  def inspect(m: Machine, v: Value): String =
    val sb = new java.lang.StringBuilder
    write(m, v, sb, nested = false)
    sb.toString

  def quote(s: String, sb: java.lang.StringBuilder): Unit =
    sb.append('"')
    rana.Cp.foreach(s) { c =>
      c match
        case '"' => sb.append("\\\"")
        case '\\' => sb.append("\\\\")
        case '\n' => sb.append("\\n")
        case '\t' => sb.append("\\t")
        case '\r' => sb.append("\\r")
        case _ if c < 0x20 || (c >= 0x7f && c <= 0x9f) => sb.append("\\u{").append(Integer.toHexString(c).toUpperCase).append('}')
        case _ => sb.appendCodePoint(c)
    }
    sb.append('"')

  private def write(m: Machine, v: Value, sb: java.lang.StringBuilder, nested: Boolean): Unit =
    m.rt.checkAlloc(sb.length.toDouble)
    v match
    case n: Num => sb.append(Num.show(n))
    case t: Text => quote(t.s, sb)
    case r: RegexV => sb.append("#re("); quote(r.pat, sb); sb.append(')')
    case k: Con if k.info.typeName == "List" =>
      sb.append('[')
      var cur: Value = k
      var first = true
      while cur.asInstanceOf[Con].info.name == "Cons" do
        val cell = cur.asInstanceOf[Con]
        if !first then sb.append(' ')
        first = false
        write(m, m.force(cell.fields(0)), sb, nested = true)
        cur = m.force(cell.fields(1))
      sb.append(']')
    case f: FloatV => sb.append(FloatV.show(f.v))
    // constructors with named fields: #record(C (f value) ...); those of the prelude (short display names) keep the
    // positional form (N138)
    case k: Con if k.fields.length > 0 && k.info.fields.isDefined && k.info.name.contains('.') =>
      sb.append("#record(").append(k.info.name)
      k.info.fields.get.zip(k.fields).foreach { (n, f) =>
        sb.append(" (").append(n).append(' ')
        write(m, m.force(f), sb, nested = false)
        sb.append(')')
      }
      sb.append(')')
    case k: Con =>
      if k.fields.length == 0 then sb.append(k.info.name)
      else
        if nested then sb.append('(')
        sb.append(k.info.name)
        k.fields.foreach { f => sb.append(' '); write(m, m.force(f), sb, nested = true) }
        if nested then sb.append(')')
    case other => Diag.runtime(s"${kind(other)} has no `inspect`")
