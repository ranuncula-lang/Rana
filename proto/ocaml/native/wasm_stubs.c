/* An engine through the standard C API of WebAssembly (wasm.h), which wasmi, wasmtime, wasmer and WAMR share.
   Imports call back into OCaml (Rana.Wasm_host.wasi_call). */
#include <caml/alloc.h>
#include <caml/callback.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "wasm.h"

typedef struct {
  wasm_store_t *store;
  wasm_module_t *mod;
  wasm_instance_t *inst;
  wasm_extern_vec_t exports;
  wasm_exporttype_vec_t types;
  value import, exn; /* global roots */
} inst;
typedef struct { inst *inst; char name[]; } import;
#define Inst(v) (*(inst **)Data_custom_val(v))

static wasm_engine_t *engine(void) { static wasm_engine_t *e; return e ? e : (e = wasm_engine_new()); }

static void finish(value v) {
  inst *i = Inst(v);
  if (!i) return;
  Inst(v) = NULL;
  caml_remove_generational_global_root(&i->import);
  caml_remove_generational_global_root(&i->exn);
  if (i->exports.data) wasm_extern_vec_delete(&i->exports);
  if (i->types.data) wasm_exporttype_vec_delete(&i->types);
  if (i->inst) wasm_instance_delete(i->inst);
  if (i->mod) wasm_module_delete(i->mod);
  wasm_store_delete(i->store);
  free(i);
}
static struct custom_operations ops = {"rana.capi", finish, custom_compare_default, custom_hash_default,
  custom_serialize_default, custom_deserialize_default, custom_compare_ext_default, custom_fixed_length_default};
value rana_c_close(value v) { finish(v); return Val_unit; }

static void check(inst *i, wasm_trap_t *t) {
  if (Is_block(i->exn)) {
    value x = i->exn;
    if (t) wasm_trap_delete(t);
    caml_modify_generational_global_root(&i->exn, Val_unit);
    caml_raise(x);
  }
  if (!t) return;
  wasm_message_t m;
  char buf[400];
  wasm_trap_message(t, &m);
  wasm_trap_delete(t);
  snprintf(buf, sizeof buf, "%.*s", (int)(m.size < 390 ? m.size : 390), m.data);
  wasm_byte_vec_delete(&m);
  caml_failwith(buf);
}

/* an int of OCaml has 63 bits: a number beyond them is the nearest one */
static value integer(int64_t n) { return Val_long(n > Max_long ? Max_long : n < Min_long ? Min_long : n); }

static wasm_trap_t *host(void *env, const wasm_val_vec_t *a, wasm_val_vec_t *r) {
  CAMLparam0();
  CAMLlocal3(name, args, res);
  import *im = env;
  name = caml_copy_string(im->name);
  args = caml_alloc(a->size, 0);
  for (size_t k = 0; k < a->size; k++) Store_field(args, k, integer(a->data[k].kind == WASM_I64 ? a->data[k].of.i64 : a->data[k].of.i32));
  res = caml_callback2_exn(im->inst->import, name, args);
  if (Is_exception_result(res)) {
    caml_modify_generational_global_root(&im->inst->exn, Extract_exception(res));
    wasm_message_t m;
    wasm_byte_vec_new(&m, 5, "host");
    wasm_trap_t *t = wasm_trap_new(im->inst->store, &m);
    wasm_byte_vec_delete(&m);
    CAMLreturnT(wasm_trap_t *, t);
  }
  if (r->size) { r->data[0].kind = WASM_I32; r->data[0].of.i32 = Long_val(res); }
  CAMLreturnT(wasm_trap_t *, NULL);
}

value rana_c_valid(value bytes) {
  CAMLparam1(bytes);
  wasm_store_t *store = wasm_store_new(engine());
  wasm_byte_vec_t b;
  wasm_byte_vec_new(&b, caml_string_length(bytes), String_val(bytes));
  bool valid = wasm_module_validate(store, &b);
  wasm_byte_vec_delete(&b);
  wasm_store_delete(store);
  CAMLreturn(Val_bool(valid));
}

value rana_c_new(value bytes, value import_) {
  CAMLparam2(bytes, import_);
  CAMLlocal1(v);
  inst *i = calloc(1, sizeof *i);
  i->store = wasm_store_new(engine());
  i->import = import_;
  i->exn = Val_unit;
  caml_register_generational_global_root(&i->import);
  caml_register_generational_global_root(&i->exn);
  v = caml_alloc_custom_mem(&ops, sizeof i, 1 << 12);
  Inst(v) = i;
  wasm_byte_vec_t b;
  wasm_byte_vec_new(&b, caml_string_length(bytes), String_val(bytes));
  i->mod = wasm_module_new(i->store, &b);
  wasm_byte_vec_delete(&b);
  if (!i->mod) caml_failwith("not a valid module");
  wasm_importtype_vec_t ims;
  wasm_module_imports(i->mod, &ims);
  wasm_extern_vec_t given;
  wasm_extern_vec_new_uninitialized(&given, ims.size);
  for (size_t k = 0; k < ims.size; k++) {
    const wasm_name_t *n = wasm_importtype_name(ims.data[k]);
    const wasm_functype_t *ft = wasm_externtype_as_functype_const(wasm_importtype_type(ims.data[k]));
    import *im = malloc(sizeof *im + n->size + 1);
    im->inst = i;
    memcpy(im->name, n->data, n->size);
    im->name[n->size] = 0;
    given.data[k] = ft ? wasm_func_as_extern(wasm_func_new_with_env(i->store, ft, host, im, free)) : NULL;
  }
  wasm_importtype_vec_delete(&ims);
  wasm_trap_t *t = NULL;
  i->inst = wasm_instance_new(i->store, i->mod, &given, &t);
  wasm_extern_vec_delete(&given);
  check(i, t);
  if (!i->inst) caml_failwith("cannot make an instance");
  wasm_instance_exports(i->inst, &i->exports);
  wasm_module_exports(i->mod, &i->types);
  CAMLreturn(v);
}

static wasm_extern_t *find(inst *i, const char *name, size_t len) {
  for (size_t k = 0; k < i->types.size; k++) {
    const wasm_name_t *n = wasm_exporttype_name(i->types.data[k]);
    if (n->size == len && !memcmp(n->data, name, len)) return i->exports.data[k];
  }
  return NULL;
}

value rana_c_call(value v, value name, value args) {
  CAMLparam3(v, name, args);
  inst *i = Inst(v);
  wasm_extern_t *x = find(i, String_val(name), caml_string_length(name));
  wasm_func_t *f = x ? wasm_extern_as_func(x) : NULL;
  if (!f) caml_failwith("the function is not exported");
  wasm_val_t a[4], r[1] = {{.kind = WASM_I32, .of = {.i32 = 0}}};
  size_t n = Wosize_val(args);
  for (size_t k = 0; k < n && k < 4; k++) { a[k].kind = WASM_I32; a[k].of.i32 = Long_val(Field(args, k)); }
  wasm_val_vec_t av = {n, a}, rv = {wasm_func_result_arity(f), r};
  check(i, wasm_func_call(f, &av, &rv));
  CAMLreturn(Val_long(rv.size ? r[0].of.i32 : 0));
}

static uint8_t *at(value v, value pos, uint64_t n) {
  wasm_extern_t *x = find(Inst(v), "memory", 6);
  wasm_memory_t *m = x ? wasm_extern_as_memory(x) : NULL;
  if (!m) caml_failwith("the module does not export memory");
  uint64_t p = (uint32_t)Long_val(pos);
  if (p + n > wasm_memory_data_size(m)) caml_invalid_argument("memory");
  return (uint8_t *)wasm_memory_data(m) + p;
}
value rana_c_read(value v, value pos, value n) {
  CAMLparam1(v);
  uint8_t *p = at(v, pos, Long_val(n));
  CAMLreturn(caml_alloc_initialized_string(Long_val(n), (char *)p));
}
value rana_c_write(value v, value pos, value s) {
  memcpy(at(v, pos, caml_string_length(s)), String_val(s), caml_string_length(s));
  return Val_unit;
}
