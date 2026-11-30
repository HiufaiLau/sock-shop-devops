#!/usr/bin/env bash
# User-journey smoke test: walks the front-end API the way a shopper does.
#
#   1. GET    /catalogue  -> items come back
#   2. GET    /login      -> demo user (user / password) gets a session cookie
#   3. DELETE /cart       -> start from an empty cart
#   4. POST   /cart       -> add the cheapest item
#   5. GET    /cart       -> the item is in the cart
#   6. POST   /orders     -> checkout creates an order
#
# It touches catalogue, user, carts (+ carts-db), orders (+ orders-db),
# payment and shipping, so a broken backend fails here even when the front
# page still loads (e.g. the carts-db mongo version bug).
#
# Usage: tests/smoke/user-journey.sh <base-url>
#   e.g. tests/smoke/user-journey.sh http://127.0.0.1:30080
#        tests/smoke/user-journey.sh https://sockshop-staging.link
#
# Env: SMOKE_USER / SMOKE_PASSWORD (default: user / password, the demo user
#      shipped in user-db), SMOKE_RETRIES (default 20), SMOKE_DELAY (default 6s).
# Needs: bash, curl, jq.
set -euo pipefail

BASE_URL="${1:?usage: user-journey.sh <base-url>}"
BASE_URL="${BASE_URL%/}"
USER_NAME="${SMOKE_USER:-user}"
USER_PASS="${SMOKE_PASSWORD:-password}"
RETRIES="${SMOKE_RETRIES:-20}"
DELAY="${SMOKE_DELAY:-6}"

for bin in curl jq; do
  command -v "$bin" >/dev/null || { echo "smoke: '$bin' is required" >&2; exit 1; }
done

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
JAR="$TMP/cookies"
BODY="$TMP/body"

# req <method> <path> [curl args...]: sets CODE, writes the response to $BODY.
req() {
  local method="$1" path="$2"
  shift 2
  CODE=$(curl -sS -o "$BODY" -w '%{http_code}' --max-time 20 \
    -b "$JAR" -c "$JAR" -X "$method" "$@" "$BASE_URL$path") || CODE=000
}

fail() {
  echo "FAIL: $1" >&2
  echo "  last HTTP status: ${CODE:-none}" >&2
  echo "  last response: $(head -c 500 "$BODY" 2>/dev/null)" >&2
  exit 1
}

# step <name> <function>: retries a step while services are still warming up
# (the Java services can take a minute after their rollout reports ready).
step() {
  local name="$1" fn="$2" i
  for i in $(seq 1 "$RETRIES"); do
    if "$fn"; then
      echo "ok   $name"
      return 0
    fi
    echo "..   $name not ready (HTTP $CODE), retry $i/$RETRIES" >&2
    sleep "$DELAY"
  done
  fail "$name"
}

get_catalogue() {
  req GET "/catalogue?size=100"
  [ "$CODE" = 200 ] || return 1
  # Cheapest item keeps the order total well under payment's decline limit.
  ITEM_ID=$(jq -r 'sort_by(.price) | .[0].id // empty' "$BODY" 2>/dev/null) || return 1
  ITEM_COUNT=$(jq 'length' "$BODY")
  [ -n "$ITEM_ID" ]
}

login() {
  req GET /login -u "$USER_NAME:$USER_PASS"
  [ "$CODE" = 200 ] && grep -q 'logged_in' "$JAR"
}

empty_cart() {
  req DELETE /cart
  [ "$CODE" = 202 ] || [ "$CODE" = 200 ]
}

add_to_cart() {
  req POST /cart -H 'Content-Type: application/json' -d "{\"id\":\"$ITEM_ID\"}"
  [ "$CODE" = 201 ]
}

cart_has_item() {
  req GET /cart
  [ "$CODE" = 200 ] || return 1
  jq -e --arg id "$ITEM_ID" 'any(.[]; .itemId == $id)' "$BODY" >/dev/null 2>&1
}

place_order() {
  req POST /orders
  [ "$CODE" = 201 ] || return 1
  ORDER_ID=$(jq -r '.id // ._links.self.href // empty' "$BODY" 2>/dev/null)
  [ -n "$ORDER_ID" ]
}

echo "=== User-journey smoke test against $BASE_URL ==="
step "GET /catalogue returns items" get_catalogue
echo "     $ITEM_COUNT items, using $ITEM_ID"
step "GET /login as '$USER_NAME' sets a session" login
step "DELETE /cart empties the cart" empty_cart
step "POST /cart adds the item" add_to_cart
step "GET /cart contains the item" cart_has_item
# Few retries: every successful POST creates an order.
RETRIES=5 step "POST /orders creates an order" place_order
echo "     order: $ORDER_ID"
echo "=== User journey OK ==="
