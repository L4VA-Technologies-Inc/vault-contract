//// Bounds shared by the basket vault scripts (same values and rules as the
//// single-asset template liquid_vault.ak v5, which keeps its own copy so its
//// compiled code never changes).

use aiken/collection/dict
use aiken/interval.{Finite, Interval, IntervalBound}
use cardano/assets.{AssetName}
use cardano/transaction.{Transaction, ValidityRange}

/// Protocol fee bounds: 0.3% .. 5%.
pub const max_fee_bps = 500

pub const min_fee_bps = 30

/// A pause lasts at most 7 days; a new one starts at least 24 h after the
/// previous one ended.
pub const max_pause_ms = 604_800_000

pub const pause_cooldown_ms = 86_400_000

/// Hard limits on price freshness rules.
pub const max_price_age_ms = 60_000

pub const max_validity_ms = 600_000

/// Rebalance bounds: one trade at most half of NAV, slippage at most 5%,
/// trades at least one hour apart.
pub const max_trade_bps_cap = 5_000

pub const max_slippage_bps_cap = 500

pub const min_rebalance_gap_floor_ms = 3_600_000

/// Limits of the Rebalance action. Admin may only tighten them.
pub type RebalanceRules {
  /// Max value of one trade, bps of NAV (mid price, before the trade).
  max_trade_bps: Int,
  /// Max distance from the Pyth mid price, bps.
  max_slippage_bps: Int,
  /// Min time between two rebalances, ms.
  min_gap_ms: Int,
  /// After a purchase, USDCx held must stay >= this share of NAV, bps.
  min_reserve_bps: Int,
}

/// Finite (lower, upper) bounds of the validity range, ms.
pub fn bounds(range: ValidityRange) -> (Int, Int) {
  expect  
      Interval {
        lower_bound: IntervalBound { bound_type: Finite(lower), .. },
        upper_bound: IntervalBound { bound_type: Finite(upper), .. },
      }
    = range
  (lower, upper)
}

pub fn narrow_window(self: Transaction, width_ms: Int) -> Bool {
  let (lower, upper) = bounds(self.validity_range)
  upper - lower <= width_ms
}

pub fn valid_fee(bps: Int) -> Bool {
  bps >= min_fee_bps && bps <= max_fee_bps
}

/// Pause rules (lower/upper = tx validity bounds):
///  * keep the value unchanged: always;
///  * end an active pause early: only by setting it to `lower`;
///  * start a new pause: it ends within max_pause_ms of the tx and starts at
///    least pause_cooldown_ms after the previous pause ended.
pub fn valid_pause_change(current: Int, next: Int, self: Transaction) -> Bool {
  let (lower, upper) = bounds(self.validity_range)
  or {
    next == current,
    and {
      current > lower,
      next == lower,
    },
    and {
      next > upper,
      next <= upper + max_pause_ms,
      lower >= current + pause_cooldown_ms,
    },
  }
}

pub fn valid_rebalance_rules(r: RebalanceRules) -> Bool {
  and {
    r.max_trade_bps > 0,
    r.max_trade_bps <= max_trade_bps_cap,
    r.max_slippage_bps >= 0,
    r.max_slippage_bps <= max_slippage_bps_cap,
    r.min_gap_ms >= min_rebalance_gap_floor_ms,
    r.min_reserve_bps >= 0,
    r.min_reserve_bps <= 10_000,
  }
}

/// `next` is at least as strict as `current` on every limit.
pub fn tightens(current: RebalanceRules, next: RebalanceRules) -> Bool {
  and {
    next.max_trade_bps <= current.max_trade_bps,
    next.max_slippage_bps <= current.max_slippage_bps,
    next.min_gap_ms >= current.min_gap_ms,
    next.min_reserve_bps >= current.min_reserve_bps,
  }
}

/// Pairs of the two Init tokens in the order dict.to_pairs returns them.
pub fn sorted_pairs(
  a: AssetName,
  qa: Int,
  b: AssetName,
  qb: Int,
) -> Pairs<AssetName, Int> {
  dict.empty
    |> dict.insert(a, qa)
    |> dict.insert(b, qb)
    |> dict.to_pairs
}
