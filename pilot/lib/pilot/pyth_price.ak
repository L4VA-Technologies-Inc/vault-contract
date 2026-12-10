//// Reads Pyth Pro prices verified in the current transaction and turns them
//// into exact rationals and NAV figures for the pilot vault.
////
//// The Pyth withdraw script only checks signatures. It does NOT check that an
//// update is fresh and does NOT stop the same update from being reused, so
//// every check below that is about time or feed identity is ours.

use aiken/collection/list
use aiken/interval.{Finite, Interval, IntervalBound}
use aiken/math/rational.{Rational}
use cardano/assets.{PolicyId}
use cardano/transaction.{Transaction, ValidityRange}
use pyth.{Closed, Feed, PriceUpdate}
use types/u32
use types/u64

/// Pyth Pro feed ids (pyth_lazer_id) used by the pilot.
pub const feed_ada_usd = 16

pub const feed_xag_usd = 345

/// Freshness rules, all in milliseconds (POSIX, like the tx validity range).
pub type PriceRules {
  /// Policy id of the Pyth State NFT (mainnet / preprod differ).
  pyth_id: PolicyId,
  /// Oldest acceptable update, measured back from the upper bound of the
  /// tx validity range.
  max_age_ms: Int,
  /// Widest acceptable tx validity range. Together with max_age_ms this caps
  /// how stale a price can be at the moment the tx lands.
  max_validity_ms: Int,
  /// Require the market session in the update and reject Closed
  /// (metals stop trading at weekends). The session must be present:
  /// the property set of an update is chosen by whoever requests it.
  reject_closed_market: Bool,
}

/// Widest confidence interval accepted, relative to the price (2%).
/// Wider means a dislocated market: no trading on such a price.
pub const max_conf_bps = 200

/// One verified price: value = price * 10^exponent, in quote currency (USD).
/// `confidence` is Pyth's confidence interval in the same unit.
pub type Price {
  feed_id: Int,
  value: Rational,
  confidence: Rational,
  timestamp_ms: Int,
}

/// Upper edge of the confidence band: used when a user buys VT.
pub fn price_high(p: Price) -> Rational {
  rational.add(p.value, p.confidence)
}

/// Lower edge of the confidence band: used when a user redeems VT.
pub fn price_low(p: Price) -> Rational {
  let low = rational.sub(p.value, p.confidence)
  expect rational.compare(low, rational.zero) == Greater
  low
}

/// Returns the finite (lower, upper) bounds of the validity range in ms.
/// Fails when either bound is open: a price check needs a bounded "now".
pub fn validity_bounds(range: ValidityRange) -> (Int, Int) {
  expect Interval {
    lower_bound: IntervalBound { bound_type: Finite(lower), .. },
    upper_bound: IntervalBound { bound_type: Finite(upper), .. },
  } = range
  (lower, upper)
}

/// Checks the update time against the tx validity range.
///
/// Accepted when:
///   upper - lower <= max_validity_ms
///   upper - max_age_ms <= update_ms <= upper
pub fn is_fresh(update_ms: Int, range: ValidityRange, rules: PriceRules) -> Bool {
  let (lower, upper) = validity_bounds(range)
  and {
    upper - lower <= rules.max_validity_ms,
    update_ms >= upper - rules.max_age_ms,
    update_ms <= upper,
  }
}

/// Finds a feed inside the verified updates.
/// When several updates carry the same feed, the newest one wins.
pub fn find_feed(
  updates: List<PriceUpdate>,
  feed_id: Int,
) -> Option<(Feed, Int)> {
  list.foldl(
    updates,
    None,
    fn(update, best) {
      let ts_ms = u64.as_int(update.timestamp_us) / 1000
      when list.find(update.feeds, fn(f) { u32.as_int(f.feed_id) == feed_id }) is {
        None -> best
        Some(feed) ->
          when best is {
            Some((_, best_ts)) ->
              if best_ts >= ts_ms {
                best
              } else {
                Some((feed, ts_ms))
              }
            None -> Some((feed, ts_ms))
          }
      }
    },
  )
}

/// Converts a feed to a positive rational price. Fails when the price or
/// exponent is missing, the price is not positive, or the market is closed
/// and the rules reject that.
pub fn feed_price(feed: Feed, ts_ms: Int, rules: PriceRules) -> Price {
  expect Some(Some(raw)) = feed.price
  expect raw > 0
  expect Some(exponent) = feed.exponent
  expect
    if rules.reject_closed_market {
      when feed.market_session is {
        Some(Closed) | None -> False
        _ -> True
      }
    } else {
      True
    }
  // The confidence property must be present (the requester picks properties,
  // so an absent one would silently remove the band). Zero is encoded as None.
  expect Some(conf_opt) = feed.confidence
  let conf =
    when conf_opt is {
      Some(c) ->
        if c < 0 {
          -c
        } else {
          c
        }
      None -> 0
    }
  expect conf * 10_000 <= raw * max_conf_bps
  expect Some(scale) = rational.from_int(10) |> rational.pow(exponent)
  Price {
    feed_id: u32.as_int(feed.feed_id),
    value: rational.from_int(raw) |> rational.mul(scale),
    confidence: rational.from_int(conf) |> rational.mul(scale),
    timestamp_ms: ts_ms,
  }
}

/// Verified, fresh price of one feed from a list of updates.
pub fn price_from_updates(
  updates: List<PriceUpdate>,
  feed_id: Int,
  range: ValidityRange,
  rules: PriceRules,
) -> Price {
  expect Some((feed, ts_ms)) = find_feed(updates, feed_id)
  expect is_fresh(ts_ms, range, rules)
  // A fresh message can still carry a stale price (publishers stopped):
  // the feed's own update time must be present and fresh too.
  expect Some(Some(feed_ts_us)) = feed.feed_update_timestamp
  expect is_fresh(u64.as_int(feed_ts_us) / 1000, range, rules)
  feed_price(feed, ts_ms, rules)
}

/// Verified, fresh price of one feed from the current transaction.
/// Requires the Pyth State reference input and the zero withdrawal from the
/// Pyth withdraw script in the same transaction (pyth.get_updates fails
/// otherwise).
pub fn get_price(self: Transaction, feed_id: Int, rules: PriceRules) -> Price {
  price_from_updates(
    pyth.get_updates(rules.pyth_id, self),
    feed_id,
    self.validity_range,
    rules,
  )
}

// ---------------------------------------------------------------------------
// NAV maths. All amounts are integer base units; results round DOWN so the
// vault never pays out more than it holds.

/// USD value of `ounces` troy ounces at `xag_usd` (USD per ounce).
pub fn silver_usd(ounces: Rational, xag_usd: Price) -> Rational {
  rational.mul(ounces, xag_usd.value)
}

/// Converts a USD amount to base units of a USD stablecoin with `decimals`
/// (USDCx: 6), assuming a 1:1 peg.
pub fn usd_to_stable_units(usd: Rational, decimals: Int) -> Int {
  rational.mul(usd, rational.from_int(pow10(decimals))) |> rational.floor
}

/// USD -> lovelace at `ada_usd` (USD per ADA).
pub fn usd_to_lovelace(usd: Rational, ada_usd: Price) -> Int {
  expect Some(ada) = rational.div(usd, ada_usd.value)
  rational.mul(ada, rational.from_int(1_000_000)) |> rational.floor
}

/// VT minted for a deposit, pro rata to NAV:
///   vt_out = deposit_value * vt_supply / nav
/// `deposit_value` and `nav` must be in the same unit. Fails on empty vault
/// (supply or nav <= 0): the first mint is priced by the vault's own rule.
pub fn vt_for_deposit(deposit_value: Rational, nav: Rational, vt_supply: Int) -> Int {
  expect vt_supply > 0
  expect rational.compare(nav, rational.zero) == Greater
  expect Some(share) = rational.div(deposit_value, nav)
  rational.mul(share, rational.from_int(vt_supply)) |> rational.floor
}

/// Value paid out for burning `vt_in` VT, pro rata to NAV:
///   value_out = vt_in * nav / vt_supply
pub fn value_for_redeem(vt_in: Int, nav: Rational, vt_supply: Int) -> Rational {
  expect vt_supply > 0
  expect vt_in > 0 && vt_in <= vt_supply
  expect Some(share) = rational.new(vt_in, vt_supply)
  rational.mul(share, nav)
}

fn pow10(n: Int) -> Int {
  if n <= 0 {
    1
  } else {
    10 * pow10(n - 1)
  }
}
