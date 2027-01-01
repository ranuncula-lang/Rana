#!/bin/sh
# test.sh CLIENT...: runs HTTPS clients (CLIENT URL CA.pem) against local servers: TLS 1.2 and 1.3 with an RSA and an
# ECDSA certificate must work; certificates that are expired, for another name or not signed by a trusted root must be
# refused, and so must a server with TLS 1.1 only. Needs OpenSSL.
dir=$(mktemp -d) && here=$PWD && cd "$dir" || exit 1
unset HTTPS_PROXY
trap 'kill $(cat pids); cd /; rm -rf "$dir"' EXIT
{
  for ca in ca other; do
    openssl req -x509 -newkey rsa:2048 -nodes -subj "/CN=$ca" -days 2 -keyout $ca.key -out $ca.pem \
      -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign
  done
  # cert NAME CA DNS-NAME DAYS KEY-OPTIONS...
  cert() {
    name=$1 ca=$2 dns=$3 days=$4 && shift 4
    openssl req -newkey "$@" -nodes -subj "/CN=$dns" -keyout $name.key -out $name.csr
    printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' $dns > ext
    openssl x509 -req -in $name.csr -CA $ca.pem -CAkey $ca.key -CAcreateserial -days $days -extfile ext -out $name.pem
  }
  cert rsa ca localhost 2 rsa:2048
  cert rsa4096 ca localhost 2 rsa:4096
  cert ec ca localhost 2 ec -pkeyopt ec_paramgen_curve:P-256
  cert name ca example.com 2 rsa:2048
  cert untrusted other localhost 2 rsa:2048
  cert expired ca localhost -1 rsa:2048
} 2> log || { cat log; exit 1; }
port=18500
serve() { # CERT OPTIONS...
  port=$((port + 1)) && c=$1 && shift
  openssl s_server -quiet -accept $port -cert $c.pem -key $c.key -www "$@" > server.log 2>&1 & echo $! >> pids
}
serve rsa -tls1_2; serve ec -tls1_2; serve rsa -tls1_3; serve ec -tls1_3; serve rsa4096
serve name; serve untrusted; serve expired; serve rsa -tls1_1 -cipher DEFAULT@SECLEVEL=0
sleep 1
status=0
for client; do
  case $client in /*) ;; *) client=$here/$client ;; esac
  echo "== $client"
  for n in 1 2 3 4 5 6 7 8 9; do
    what=$(echo "TLS 1.2 RSA,TLS 1.2 ECDSA,TLS 1.3 RSA,TLS 1.3 ECDSA,RSA 4096,another name,untrusted root,expired,TLS 1.1" | cut -d, -f$n)
    out=$(timeout 20 "$client" https://localhost:$((18500 + n))/ ca.pem 2>&1); code=$?
    # a client that does not run at all has refused nothing: it must say so
    case "$((n <= 5)) $code $out" in "1 0 TLS "*|"0 1 refused"*) r=ok ;; *) r=FAIL; status=1 ;; esac
    echo "$r $what: $(echo "$out" | tr '\n' ' ')"
  done
  # without the option for the roots, those of the system are used
  out=$(timeout 20 "$client" https://localhost:18501/ 2>&1); code=$?
  case "$code $out" in "1 refused"*) r=ok ;; *) r=FAIL; status=1 ;; esac
  echo "$r root not of the system: $out"
done
exit $status
