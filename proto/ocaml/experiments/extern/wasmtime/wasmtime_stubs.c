/* wasmtime's C API for OCaml: a compiled module, and a store with one instance. Imports call
   back into OCaml (Rana.Wasm_host.wasi_call), so libwasmtime can be built without its WASI. */
#include <caml/alloc.h>
#include <caml/callback.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wasmtime.h>

static wasm_engine_t *engine(void) {
  static wasm_engine_t *e;
  if (!e) {
    wasm_config_t *c = wasm_config_new();
    const char *how = getenv("RANA_WASMTIME_COMPILER");
    if (how && !strcmp(how, "winch")) wasmtime_config_strategy_set(c, WASMTIME_STRATEGY_WINCH);
    e = wasm_engine_new_with_config(c);
  }
  return e;
}

typedef struct { wasmtime_store_t *store; wasmtime_linker_t *linker; wasmtime_instance_t inst;
  value wasi; /* string -> int array -> int, a global root */
  value exn;  /* the exception a callback left, or unit */
} inst;
typedef struct { inst *inst; char name[]; } import;
#define Mod(v) (*(wasmtime_module_t **)Data_custom_val(v))
#define Inst(v) (*(inst **)Data_custom_val(v))

static void finish_mod(value v) { wasmtime_module_delete(Mod(v)); }
static void finish_inst(value v) {
  inst *i = Inst(v);
  if (!i) return;
  Inst(v) = NULL;
  caml_remove_generational_global_root(&i->wasi);
  caml_remove_generational_global_root(&i->exn);
  wasmtime_linker_delete(i->linker);
  wasmtime_store_delete(i->store);
  free(i);
}
value rana_wt_close(value v) { finish_inst(v); return Val_unit; }
#define OPS(name, fin) {name, fin, custom_compare_default, custom_hash_default, custom_serialize_default, \
  custom_deserialize_default, custom_compare_ext_default, custom_fixed_length_default}
static struct custom_operations mod_ops = OPS("rana.wasmtime.module", finish_mod);
static struct custom_operations inst_ops = OPS("rana.wasmtime.instance", finish_inst);

/* the exception of a callback, or Failure with the reason */
static void check(inst *i, wasmtime_error_t *e, wasm_trap_t *t) {
  char buf[400];
  wasm_byte_vec_t m;
  if (i && Is_block(i->exn)) {
    value x = i->exn;
    if (e) wasmtime_error_delete(e);
    if (t) wasm_trap_delete(t);
    caml_modify_generational_global_root(&i->exn, Val_unit);
    caml_raise(x);
  }
  if (e) {
    wasmtime_error_message(e, &m);
    wasmtime_error_delete(e);
  } else if (t) {
    wasm_trap_message(t, &m);
    wasm_trap_delete(t);
  } else return;
  snprintf(buf, sizeof buf, "%.*s", (int)(m.size < 390 ? m.size : 390), m.data);
  wasm_byte_vec_delete(&m);
  caml_failwith(buf);
}

value rana_wt_module(value bytes) {
  CAMLparam1(bytes);
  CAMLlocal1(v);
  wasmtime_module_t *m;
  check(NULL, wasmtime_module_new(engine(), (const uint8_t *)String_val(bytes), caml_string_length(bytes), &m), NULL);
  v = caml_alloc_custom_mem(&mod_ops, sizeof m, 1 << 16);
  Mod(v) = m;
  CAMLreturn(v);
}

/* an import: calls Rana.Wasm_host.wasi_call, or the function that says that there is none */
static wasm_trap_t *host(void *env, wasmtime_caller_t *caller, const wasmtime_val_t *a, size_t na, wasmtime_val_t *r, size_t nr) {
  CAMLparam0();
  CAMLlocal3(name, args, res);
  import *im = env;
  name = caml_copy_string(im->name);
  args = caml_alloc(na, 0);
  for (size_t k = 0; k < na; k++) Store_field(args, k, Val_long(a[k].kind == WASMTIME_I64 ? a[k].of.i64 : a[k].of.i32));
  res = caml_callback2_exn(im->inst->wasi, name, args);
  if (Is_exception_result(res)) {
    caml_modify_generational_global_root(&im->inst->exn, Extract_exception(res));
    CAMLreturnT(wasm_trap_t *, wasmtime_trap_new("a host function failed", 22));
  }
  if (nr) { r[0].kind = WASMTIME_I32; r[0].of.i32 = Long_val(res); }
  CAMLreturnT(wasm_trap_t *, NULL);
}

value rana_wt_new(value mod, value wasi) {
  CAMLparam2(mod, wasi);
  CAMLlocal1(v);
  inst *i = calloc(1, sizeof *i);
  i->store = wasmtime_store_new(engine(), NULL, NULL);
  i->linker = wasmtime_linker_new(engine());
  i->wasi = wasi;
  i->exn = Val_unit;
  caml_register_generational_global_root(&i->wasi);
  caml_register_generational_global_root(&i->exn);
  v = caml_alloc_custom_mem(&inst_ops, sizeof i, 1 << 12);
  Inst(v) = i;
  wasm_importtype_vec_t ims;
  wasmtime_module_imports(Mod(mod), &ims);
  for (size_t k = 0; k < ims.size; k++) {
    const wasm_name_t *m = wasm_importtype_module(ims.data[k]), *n = wasm_importtype_name(ims.data[k]);
    const wasm_functype_t *ft = wasm_externtype_as_functype_const(wasm_importtype_type(ims.data[k]));
    if (!ft) continue;
    import *im = malloc(sizeof *im + n->size + 1);
    im->inst = i;
    memcpy(im->name, n->data, n->size);
    im->name[n->size] = 0;
    wasmtime_error_t *e = wasmtime_linker_define_func(i->linker, m->data, m->size, n->data, n->size, ft, host, im, free);
    if (e) wasmtime_error_delete(e); /* imported twice */
  }
  wasm_importtype_vec_delete(&ims);
  wasm_trap_t *t = NULL;
  wasmtime_error_t *e = wasmtime_linker_instantiate(i->linker, wasmtime_store_context(i->store), Mod(mod), &i->inst, &t);
  check(i, e, t);
  CAMLreturn(v);
}

value rana_wt_call(value v, value name, value args) {
  CAMLparam3(v, name, args);
  inst *i = Inst(v);
  wasmtime_context_t *cx = wasmtime_store_context(i->store);
  wasmtime_extern_t x;
  if (!wasmtime_instance_export_get(cx, &i->inst, String_val(name), caml_string_length(name), &x) || x.kind != WASMTIME_EXTERN_FUNC)
    caml_failwith("the function is not exported");
  wasmtime_val_t a[4], r[1];
  int n = Wosize_val(args);
  for (int k = 0; k < n && k < 4; k++) { a[k].kind = WASMTIME_I32; a[k].of.i32 = Long_val(Field(args, k)); }
  wasm_functype_t *ty = wasmtime_func_type(cx, &x.of.func);
  size_t nr = wasm_functype_results(ty)->size;
  wasm_functype_delete(ty);
  r[0].of.i32 = 0;
  wasm_trap_t *t = NULL;
  wasmtime_error_t *e = wasmtime_func_call(cx, &x.of.func, a, n, r, nr, &t);
  check(i, e, t);
  CAMLreturn(Val_long(nr ? r[0].of.i32 : 0));
}

static uint8_t *at(value v, value pos, uint64_t n) {
  inst *i = Inst(v);
  wasmtime_context_t *cx = wasmtime_store_context(i->store);
  wasmtime_extern_t x;
  if (!wasmtime_instance_export_get(cx, &i->inst, "memory", 6, &x) || x.kind != WASMTIME_EXTERN_MEMORY) caml_failwith("the module does not export memory");
  uint64_t p = (uint32_t)Long_val(pos);
  if (p + n > wasmtime_memory_data_size(cx, &x.of.memory)) caml_invalid_argument("memory");
  return wasmtime_memory_data(cx, &x.of.memory) + p;
}
value rana_wt_read(value v, value pos, value n) {
  CAMLparam1(v);
  uint8_t *p = at(v, pos, Long_val(n));
  CAMLreturn(caml_alloc_initialized_string(Long_val(n), (char *)p));
}
value rana_wt_write(value v, value pos, value s) {
  memcpy(at(v, pos, caml_string_length(s)), String_val(s), caml_string_length(s));
  return Val_unit;
}
