/* wasm3 for OCaml: one runtime for each instance. Imports from WASI call back into OCaml (Rana.Wasm_host.wasi_call). */
#include <caml/alloc.h>
#include <caml/callback.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <string.h>
#define code_t m3_code_t /* caml/mlvalues.h has a code_t too */
#include "m3_env.h"
#include "wasm3.h"

typedef struct {
  IM3Environment env;
  IM3Runtime rt;
  IM3Module mod;
  uint8_t *bytes;
  value wasi; /* string -> int array -> int, a global root */
  value exn;  /* the exception a callback left, or unit */
} inst;

#define Inst(v) (*(inst **)Data_custom_val(v))

static void finish(value v) {
  inst *i = Inst(v);
  if (!i) return;
  Inst(v) = NULL;
  if (i->rt) m3_FreeRuntime(i->rt);
  if (i->env) m3_FreeEnvironment(i->env);
  caml_remove_generational_global_root(&i->wasi);
  caml_remove_generational_global_root(&i->exn);
  free(i->bytes);
  free(i);
}
static struct custom_operations ops = {"rana.wasm3", finish, custom_compare_default, custom_hash_default,
  custom_serialize_default, custom_deserialize_default, custom_compare_ext_default, custom_fixed_length_default};

value rana_m3_close(value v) { finish(v); return Val_unit; }

static const char callback_failed[] = "a host function failed";

static const void *host(IM3Runtime rt, IM3ImportContext ctx, uint64_t *sp, void *mem) {
  CAMLparam0();
  CAMLlocal3(name, args, r);
  inst *i = ctx->userdata;
  int nr = m3_GetRetCount(ctx->function), na = m3_GetArgCount(ctx->function);
  name = caml_copy_string(ctx->function->import.fieldUtf8);
  args = caml_alloc(na, 0);
  for (int k = 0; k < na; k++)
    Store_field(args, k, Val_long(m3_GetArgType(ctx->function, k) == c_m3Type_i64 ? (int64_t)sp[nr + k] : *(int32_t *)&sp[nr + k]));
  r = caml_callback2_exn(i->wasi, name, args);
  if (Is_exception_result(r)) {
    caml_modify_generational_global_root(&i->exn, Extract_exception(r));
    CAMLreturnT(const void *, callback_failed);
  }
  if (nr) *(int32_t *)&sp[0] = Long_val(r);
  CAMLreturnT(const void *, m3Err_none);
}

static void check(M3Result r) { if (r) caml_failwith(r); }

value rana_m3_new(value bytes, value wasi) {
  CAMLparam2(bytes, wasi);
  CAMLlocal1(v);
  inst *i = calloc(1, sizeof *i);
  i->wasi = wasi;
  i->exn = Val_unit;
  caml_register_generational_global_root(&i->wasi);
  caml_register_generational_global_root(&i->exn);
  v = caml_alloc_custom_mem(&ops, sizeof i, 1 << 12);
  Inst(v) = i;
  size_t n = caml_string_length(bytes);
  i->bytes = malloc(n); /* wasm3 keeps pointers into the module */
  memcpy(i->bytes, String_val(bytes), n);
  i->env = m3_NewEnvironment();
  i->rt = m3_NewRuntime(i->env, 1 << 20, NULL);
  IM3Module m;
  check(m3_ParseModule(i->env, &m, i->bytes, n));
  M3Result r = m3_LoadModule(i->rt, m);
  if (r) { m3_FreeModule(m); caml_failwith(r); }
  i->mod = m;
  for (uint32_t k = 0; k < m->numFuncImports; k++) {
    M3ImportInfo *im = &m->functions[k].import;
    r = m3_LinkRawFunctionEx(m, im->moduleUtf8, im->fieldUtf8, NULL, host, i);
    if (r && r != m3Err_functionLookupFailed) check(r);
  }
  CAMLreturn(v);
}

value rana_m3_call(value v, value name, value args) {
  CAMLparam3(v, name, args);
  CAMLlocal1(e);
  inst *i = Inst(v);
  IM3Function f;
  check(m3_FindFunction(&f, i->rt, String_val(name)));
  int32_t a[4], out = 0;
  const void *p[4];
  int n = Wosize_val(args);
  for (int k = 0; k < n && k < 4; k++) { a[k] = Long_val(Field(args, k)); p[k] = &a[k]; }
  M3Result r = m3_Call(f, n, p);
  if (r) {
    e = i->exn;
    if (Is_block(e)) { caml_modify_generational_global_root(&i->exn, Val_unit); caml_raise(e); }
    caml_failwith(r);
  }
  if (m3_GetRetCount(f)) { const void *o[1] = {&out}; check(m3_GetResults(f, 1, o)); }
  CAMLreturn(Val_long(out));
}

static uint8_t *at(value v, value pos, uint64_t n) {
  uint32_t size;
  uint8_t *m = m3_GetMemory(Inst(v)->rt, &size, 0);
  uint64_t p = (uint32_t)Long_val(pos);
  if (!m || p + n > size) caml_invalid_argument("memory");
  return m + p;
}
value rana_m3_read(value v, value pos, value n) {
  CAMLparam1(v);
  uint8_t *p = at(v, pos, Long_val(n));
  CAMLreturn(caml_alloc_initialized_string(Long_val(n), (char *)p));
}
value rana_m3_write(value v, value pos, value s) {
  memcpy(at(v, pos, caml_string_length(s)), String_val(s), caml_string_length(s));
  return Val_unit;
}
