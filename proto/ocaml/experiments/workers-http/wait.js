//Provides: rana_fetch_js
function rana_fetch_js(method, url, headers, body) {
  return globalThis.__ranaFetch(method, url, headers, body);
}
