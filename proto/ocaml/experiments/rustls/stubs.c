/* A blocking TLS client on a connected socket, with the C API of rustls. */
#include <errno.h>
#include <stdlib.h>
#include <sys/types.h>
#include <unistd.h>
#define CAML_NAME_SPACE
#include <caml/alloc.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#ifdef RING
#define DEFINE_RING
#include "rustls.h"
#define provider rustls_ring_crypto_provider /* deprecated by rustls-ffi: no post-quantum key exchange */
#else
#define DEFINE_AWS_LC_RS
#include "rustls.h"
#define provider rustls_aws_lc_rs_crypto_provider
#endif

typedef struct { struct rustls_connection *conn; int fd; } tls;
#define Tls(v) (*(tls **)Data_custom_val(v))

static void finalize(value v) {
  tls *t = Tls(v);
  if (t) { rustls_connection_free(t->conn); free(t); }
}
static struct custom_operations ops = {"rana.tls", finalize, custom_compare_default, custom_hash_default,
  custom_serialize_default, custom_deserialize_default, custom_compare_ext_default, custom_fixed_length_default};

static void fail(rustls_result r) {
  char msg[256];
  size_t n;
  rustls_error(r, msg, sizeof msg, &n);
  caml_failwith_value(caml_alloc_initialized_string(n, msg));
}

static int from_socket(void *fd, uint8_t *buf, size_t len, size_t *n) {
  ssize_t r;
  do r = read(*(int *)fd, buf, len); while (r < 0 && errno == EINTR);
  if (r < 0) return errno;
  *n = r;
  return 0;
}
static int to_socket(void *fd, const uint8_t *buf, size_t len, size_t *n) {
  ssize_t r;
  do r = write(*(int *)fd, buf, len); while (r < 0 && errno == EINTR);
  if (r < 0) return errno;
  *n = r;
  return 0;
}

static rustls_result flush(tls *t) {
  size_t n;
  while (rustls_connection_wants_write(t->conn))
    if (rustls_connection_write_tls(t->conn, to_socket, &t->fd, &n)) return RUSTLS_RESULT_IO;
  return RUSTLS_RESULT_OK;
}

/* one read from the socket; *n is 0 at its end */
static rustls_result receive(tls *t, size_t *n) {
  if (rustls_connection_read_tls(t->conn, from_socket, &t->fd, n)) return RUSTLS_RESULT_IO;
  rustls_result r = rustls_connection_process_new_packets(t->conn);
  rustls_result w = flush(t); /* the alert that says why */
  return r != RUSTLS_RESULT_OK ? r : w;
}

/* the verifier for the certificates in a file, or for those of the system */
static rustls_result verifier(const char *ca, struct rustls_server_cert_verifier **out) {
  const struct rustls_crypto_provider *p = provider();
  if (!*ca) {
    rustls_result r = rustls_platform_server_cert_verifier_try_with_provider(p, out);
    rustls_crypto_provider_free(p);
    return r;
  }
  struct rustls_root_cert_store_builder *b = rustls_root_cert_store_builder_new();
  const struct rustls_root_cert_store *store = NULL;
  rustls_result r = rustls_root_cert_store_builder_load_roots_from_file(b, ca, true);
  if (r == RUSTLS_RESULT_OK) r = rustls_root_cert_store_builder_build(b, &store);
  rustls_root_cert_store_builder_free(b);
  if (r == RUSTLS_RESULT_OK) {
    struct rustls_web_pki_server_cert_verifier_builder *w =
      rustls_web_pki_server_cert_verifier_builder_new_with_provider(p, store);
    r = rustls_web_pki_server_cert_verifier_builder_build(w, out);
    rustls_web_pki_server_cert_verifier_builder_free(w);
    rustls_root_cert_store_free(store);
  }
  rustls_crypto_provider_free(p);
  return r;
}

CAMLprim value rana_tls_connect(value fd, value host, value ca) {
  CAMLparam3(fd, host, ca);
  CAMLlocal1(res);
  struct rustls_client_config_builder *b = NULL;
  struct rustls_server_cert_verifier *v = NULL;
  const struct rustls_client_config *config = NULL;
  struct rustls_connection *conn = NULL;
  const struct rustls_crypto_provider *p = provider();
  rustls_result r =
    rustls_client_config_builder_new_custom(p, RUSTLS_DEFAULT_VERSIONS, RUSTLS_DEFAULT_VERSIONS_LEN, &b);
  rustls_crypto_provider_free(p);
  if (r != RUSTLS_RESULT_OK) fail(r);
  r = verifier(String_val(ca), &v);
  if (r != RUSTLS_RESULT_OK) { rustls_client_config_builder_free(b); fail(r); }
  rustls_client_config_builder_set_server_verifier(b, v);
  rustls_server_cert_verifier_free(v);
  r = rustls_client_config_builder_build(b, &config);
  if (r == RUSTLS_RESULT_OK) {
    r = rustls_client_connection_new(config, String_val(host), &conn);
    rustls_client_config_free(config);
  }
  if (r != RUSTLS_RESULT_OK) fail(r);
  res = caml_alloc_custom(&ops, sizeof(tls *), 0, 1);
  Tls(res) = NULL;
  tls *t = malloc(sizeof *t);
  t->conn = conn;
  t->fd = Int_val(fd);
  Tls(res) = t;
  r = flush(t);
  while (r == RUSTLS_RESULT_OK && rustls_connection_is_handshaking(conn)) {
    size_t n;
    r = receive(t, &n);
    if (r == RUSTLS_RESULT_OK && n == 0) r = RUSTLS_RESULT_UNEXPECTED_EOF;
  }
  if (r != RUSTLS_RESULT_OK) fail(r);
  CAMLreturn(res);
}

CAMLprim value rana_tls_version(value v) { return Val_int(rustls_connection_get_protocol_version(Tls(v)->conn)); }

CAMLprim value rana_tls_write(value v, value s) {
  CAMLparam2(v, s);
  tls *t = Tls(v);
  for (size_t done = 0, n; done < caml_string_length(s); done += n) {
    rustls_result r = rustls_connection_write(t->conn, (const uint8_t *)String_val(s) + done,
                                              caml_string_length(s) - done, &n);
    if (r == RUSTLS_RESULT_OK) r = flush(t);
    if (r != RUSTLS_RESULT_OK) fail(r);
  }
  CAMLreturn(Val_unit);
}

/* 0 after the close_notify of the server; an end without it is an error */
CAMLprim value rana_tls_read(value v, value buf) {
  CAMLparam2(v, buf);
  tls *t = Tls(v);
  size_t n = 0;
  rustls_result r;
  while ((r = rustls_connection_read(t->conn, Bytes_val(buf), caml_string_length(buf), &n)) ==
         RUSTLS_RESULT_PLAINTEXT_EMPTY) {
    r = receive(t, &n);
    if (r != RUSTLS_RESULT_OK) break;
  }
  if (r != RUSTLS_RESULT_OK) fail(r);
  CAMLreturn(Val_long(n));
}
