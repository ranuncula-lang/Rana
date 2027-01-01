/* A TLS client without input and output of its own, with the C API of rustls (Rana_host.Http_client.tls), and the search
   for the addresses of a host with a time limit. */
#include <errno.h>
#include <netdb.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#define CAML_NAME_SPACE
#include <caml/alloc.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/signals.h>
#define DEFINE_AWS_LC_RS
#include "rustls.h"

#define Conn(v) (*(struct rustls_connection **)Data_custom_val(v))

static void finalize(value v) { rustls_connection_free(Conn(v)); }
static struct custom_operations ops = {"rana.tls", finalize, custom_compare_default, custom_hash_default,
  custom_serialize_default, custom_deserialize_default, custom_compare_ext_default, custom_fixed_length_default};

static void check(rustls_result r) {
  char msg[512];
  size_t n;
  if (r == RUSTLS_RESULT_OK) return;
  rustls_error(r, msg, sizeof msg, &n);
  caml_failwith_value(caml_alloc_initialized_string(n, msg));
}

/* one for all connections: it reads the certificates of the system and remembers sessions */
static const struct rustls_client_config *client_config(void) {
  static const struct rustls_client_config *config;
  if (config) return config;
  struct rustls_client_config_builder *b = NULL;
  struct rustls_server_cert_verifier *v = NULL;
  const struct rustls_crypto_provider *p = rustls_aws_lc_rs_crypto_provider();
  rustls_result r =
    rustls_client_config_builder_new_custom(p, RUSTLS_DEFAULT_VERSIONS, RUSTLS_DEFAULT_VERSIONS_LEN, &b);
  if (r == RUSTLS_RESULT_OK) r = rustls_platform_server_cert_verifier_try_with_provider(p, &v);
  rustls_crypto_provider_free(p);
  if (r != RUSTLS_RESULT_OK) { rustls_client_config_builder_free(b); check(r); }
  rustls_client_config_builder_set_server_verifier(b, v);
  rustls_server_cert_verifier_free(v);
  check(rustls_client_config_builder_build(b, &config));
  return config;
}

CAMLprim value rana_tls_new(value host) {
  CAMLparam1(host);
  CAMLlocal1(res);
  res = caml_alloc_custom(&ops, sizeof(struct rustls_connection *), 0, 1);
  Conn(res) = NULL;
  check(rustls_client_connection_new(client_config(), String_val(host), &Conn(res)));
  CAMLreturn(res);
}

CAMLprim value rana_tls_handshaking(value v) { return Val_bool(rustls_connection_is_handshaking(Conn(v))); }

typedef struct { uint8_t *data; size_t len, cap; } buffer;
static int append(void *p, const uint8_t *data, size_t len, size_t *n) {
  buffer *b = p;
  if (b->len + len > b->cap) {
    size_t cap = (b->len + len) * 2;
    uint8_t *d = realloc(b->data, cap);
    if (!d) return ENOMEM;
    b->data = d;
    b->cap = cap;
  }
  memcpy(b->data + b->len, data, len);
  b->len += len;
  *n = len;
  return 0;
}

CAMLprim value rana_tls_output(value v) {
  CAMLparam1(v);
  buffer b = {NULL, 0, 0};
  size_t n;
  int e = 0;
  while (!e && rustls_connection_wants_write(Conn(v))) e = rustls_connection_write_tls(Conn(v), append, &b, &n);
  value s = e ? Val_unit : caml_alloc_initialized_string(b.len, (char *)b.data);
  free(b.data);
  if (e) caml_raise_out_of_memory();
  CAMLreturn(s);
}

static int supply(void *p, uint8_t *buf, size_t len, size_t *n) {
  buffer *b = p;
  *n = len < b->len ? len : b->len;
  memcpy(buf, b->data, *n);
  b->data += *n;
  b->len -= *n;
  return 0;
}

/* rustls takes a few kB at a time; with no bytes it learns of the end */
CAMLprim value rana_tls_input(value v, value data, value len) {
  buffer b = {Bytes_val(data), Long_val(len), 0};
  size_t n;
  do {
    if (rustls_connection_read_tls(Conn(v), supply, &b, &n)) check(RUSTLS_RESULT_IO);
    check(rustls_connection_process_new_packets(Conn(v)));
  } while (b.len > 0);
  return Val_unit;
}

CAMLprim value rana_tls_write(value v, value s, value from) {
  size_t n;
  check(rustls_connection_write(Conn(v), (const uint8_t *)String_val(s) + Long_val(from),
                                caml_string_length(s) - Long_val(from), &n));
  return Val_long(n);
}

/* 0 after the close_notify of the server; an end without it is an error */
CAMLprim value rana_tls_read(value v, value buf) {
  size_t n = 0;
  rustls_result r = rustls_connection_read(Conn(v), Bytes_val(buf), caml_string_length(buf), &n);
  if (r == RUSTLS_RESULT_PLAINTEXT_EMPTY) return Val_long(-1);
  check(r);
  return Val_long(n);
}

/* getaddrinfo has no time limit of its own: it runs in a thread, which is left alone when the time is over */
typedef struct {
  pthread_mutex_t lock;
  pthread_cond_t done;
  int finished, abandoned;
  struct addrinfo *found;
  char host[];
} search;

static void drop(search *s) {
  if (s->found) freeaddrinfo(s->found);
  pthread_mutex_destroy(&s->lock);
  pthread_cond_destroy(&s->done);
  free(s);
}

static void *search_thread(void *p) {
  search *s = p;
  struct addrinfo hints = {.ai_socktype = SOCK_STREAM}, *found = NULL;
  if (getaddrinfo(s->host, NULL, &hints, &found)) found = NULL;
  pthread_mutex_lock(&s->lock);
  s->found = found;
  s->finished = 1;
  int abandoned = s->abandoned;
  pthread_cond_signal(&s->done);
  pthread_mutex_unlock(&s->lock);
  if (abandoned) drop(s);
  return NULL;
}

/* the addresses as the bytes of Unix.inet_addr; None if the time (in seconds since 1970) is over */
CAMLprim value rana_addresses(value host, value deadline) {
  CAMLparam2(host, deadline);
  CAMLlocal3(list, cell, addr);
  double until = Double_val(deadline);
  struct timespec t = {(time_t)until, (long)((until - (time_t)until) * 1e9)};
  size_t n = caml_string_length(host) + 1;
  search *s = calloc(1, sizeof *s + n);
  pthread_t thread;
  if (!s) caml_raise_out_of_memory();
  memcpy(s->host, String_val(host), n);
  pthread_mutex_init(&s->lock, NULL);
  pthread_cond_init(&s->done, NULL);
  if (pthread_create(&thread, NULL, search_thread, s)) { drop(s); caml_failwith("no thread can be started"); }
  pthread_detach(thread);
  caml_enter_blocking_section();
  pthread_mutex_lock(&s->lock);
  int e = 0;
  while (!s->finished && e != ETIMEDOUT) e = pthread_cond_timedwait(&s->done, &s->lock, &t);
  int finished = s->finished;
  s->abandoned = !finished;
  pthread_mutex_unlock(&s->lock);
  caml_leave_blocking_section();
  if (!finished) CAMLreturn(Val_none);
  list = Val_emptylist;
  for (struct addrinfo *a = s->found; a; a = a->ai_next) {
    if (a->ai_family == AF_INET)
      addr = caml_alloc_initialized_string(4, (char *)&((struct sockaddr_in *)a->ai_addr)->sin_addr);
    else if (a->ai_family == AF_INET6)
      addr = caml_alloc_initialized_string(16, (char *)&((struct sockaddr_in6 *)a->ai_addr)->sin6_addr);
    else continue;
    cell = caml_alloc_small(2, Tag_cons);
    Field(cell, 0) = addr;
    Field(cell, 1) = list;
    list = cell;
  }
  drop(s);
  CAMLreturn(caml_alloc_some(list));
}
