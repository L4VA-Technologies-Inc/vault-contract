//// Test helpers: builds Pyth Pro "solana"-format messages with chosen
//// properties. The signature is a dummy: signatures are checked by Pyth's
//// withdraw script, which our validators never re-check (they only read
//// what `pyth.get_updates` parses). Used by unit tests only.

use aiken/collection/list
use aiken/primitive/bytearray

pub type TestFeed {
  id: Int,
  price: Int,
  exponent: Int,
  /// 0 encodes "confidence present, zero"; use `with_conf: False` to omit it.
  confidence: Int,
  with_conf: Bool,
  /// 0 regular, 4 closed; -1 omits the property.
  session: Int,
  /// ms; -1 omits the property.
  feed_ts_ms: Int,
}

fn le(n: Int, size: Int) -> ByteArray {
  let v =
    if n < 0 {
      n + pow2(size * 8)
    } else {
      n
    }
  bytearray.from_int_little_endian(v, size)
}

fn pow2(n: Int) -> Int {
  if n <= 0 {
    1
  } else {
    2 * pow2(n - 1)
  }
}

fn feed_bytes(f: TestFeed) -> ByteArray {
  let props =
    [
      Some(bytearray.concat(#"00", le(f.price, 8))),
      Some(bytearray.concat(#"04", le(f.exponent, 2))),
      if f.with_conf {
        Some(bytearray.concat(#"05", le(f.confidence, 8)))
      } else {
        None
      },
      if f.session >= 0 {
        Some(bytearray.concat(#"09", le(f.session, 2)))
      } else {
        None
      },
      if f.feed_ts_ms >= 0 {
        Some(bytearray.concat(#"0c01", le(f.feed_ts_ms * 1000, 8)))
      } else {
        None
      },
    ]
      |> list.filter_map(fn(x) { x })
  le(f.id, 4)
    |> bytearray.concat(le(list.length(props), 1))
    |> bytearray.concat(list.foldl(props, #"", fn(p, acc) { bytearray.concat(acc, p) }))
}

/// Full signed-format message (dummy signature and key) for `ts_ms`.
pub fn message(ts_ms: Int, feeds: List<TestFeed>) -> ByteArray {
  let payload =
    #"75d3c793"
      |> bytearray.concat(le(ts_ms * 1000, 8))
      |> bytearray.concat(#"03")
      |> bytearray.concat(le(list.length(feeds), 1))
      |> bytearray.concat(
          list.foldl(feeds, #"", fn(f, acc) { bytearray.concat(acc, feed_bytes(f)) }),
        )
  #"b9011a82"
    |> bytearray.concat(bytearray.from_int_big_endian(0, 64))
    |> bytearray.concat(bytearray.from_int_big_endian(0, 32))
    |> bytearray.concat(le(bytearray.length(payload), 2))
    |> bytearray.concat(payload)
}

/// A regular-session feed with confidence and a feed timestamp equal to `ts_ms`.
pub fn feed(id: Int, price: Int, exponent: Int, confidence: Int, ts_ms: Int) -> TestFeed {
  TestFeed { id, price, exponent, confidence, with_conf: True, session: 0, feed_ts_ms: ts_ms }
}
