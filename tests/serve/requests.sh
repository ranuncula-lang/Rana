# The requests of tools/test-serve.sh and tools/test-workers.sh to the server at $1: one line for each (status,
# headers that matter, body).
base=$1
req() { # METHOD PATH [curl options]: "METHOD PATH -> STATUS [x-made-by] BODY"
  m=$1; p=$2; shift 2
  out=$(curl -s -D "$tmp/h" -X "$m" "$@" "$base$p")
  made=$(grep -i '^x-made-by:' "$tmp/h" | tr -d '\r' | sed 's/^[^:]*: //' | paste -sd, -)
  st=$(head -1 "$tmp/h" | cut -d' ' -f2)
  printf '%s %s -> %s%s %s\n' "$m" "$p" "$st" "${made:+ [$made]}" "$(printf '%s' "$out" | tr '\n' '|')"
}
tmp=$(mktemp -d)
req GET /
req POST "/echo?q=1" -H "X-A: 1" --data-binary "posted"
req GET /proxy
req GET /fail
req GET /exit
req GET /bad-status
req GET /stdin
req GET /file
req GET /re
req GET /no-content
req GET /created
req GET /missing
req GET "/items?page=2&page=3"
req GET /items/caf%C3%A9/
req GET /items/1/2
req GET /offset
req HEAD /
rm -rf "$tmp"
