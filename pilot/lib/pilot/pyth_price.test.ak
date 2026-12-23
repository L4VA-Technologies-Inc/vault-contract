use aiken/collection/list
use aiken/interval.{Finite, Interval, IntervalBound}
use aiken/math/rational
use cardano/address.{Address, Script}
use cardano/assets
use cardano/transaction.{
  InlineDatum, Input, Output, OutputReference, Transaction, Withdraw,
}
use pilot/testkit
use pilot/pyth_price.{
  PriceRules, feed_price, find_feed, get_price, is_fresh, price_from_updates,
  silver_usd, usd_to_lovelace, usd_to_stable_units, value_for_redeem,
  vt_for_deposit,
}
use pyth.{Closed, Feed, Governance, PriceUpdate, Pyth, Regular}
use types/u32
use types/u64
use types/u8

const pyth_id = #"c935c937d0deda8975142c7b77aeef8f8cd48791e89a8ca7a0edc154"

const withdraw_hash = #"00000000000000000000000000000000000000000000000000000001"

const rules =
  PriceRules {
    pyth_id,
    max_age_ms: 60_000,
    max_validity_ms: 300_000,
    reject_closed_market: True,
  }

fn range(lower: Int, upper: Int) {
  Interval {
    lower_bound: IntervalBound { bound_type: Finite(lower), is_inclusive: True },
    upper_bound: IntervalBound { bound_type: Finite(upper), is_inclusive: True },
  }
}

fn feed(id: Int, price: Int, exponent: Int) -> Feed {
  Feed {
    feed_id: u32.from_int(id),
    price: Some(Some(price)),
    best_bid_price: None,
    best_ask_price: None,
    publisher_count: None,
    exponent: Some(exponent),
    confidence: Some(Some(1000)),
    funding_rate: None,
    funding_timestamp: None,
    funding_rate_interval: None,
    market_session: Some(Regular),
    ema_price: None,
    ema_confidence: None,
    feed_update_timestamp: Some(Some(u64.from_int(1_000_000 * 1000))),
  }
}

fn update(ts_ms: Int, feeds: List<Feed>) -> PriceUpdate {
  PriceUpdate {
    timestamp_us: u64.from_int(ts_ms * 1000),
    channel_id: u8.from_int(3),
    feeds,
  }
}

// XAG/USD 31.25 (exp -5), ADA/USD 0.5 (exp -8)
fn sample_updates(ts_ms: Int) {
  [update(ts_ms, [feed(345, 3_125_000, -5), feed(16, 50_000_000, -8)])]
}

// --- freshness ------------------------------------------------------------

test fresh_inside_window() {
  is_fresh(1_000_000, range(990_000, 1_010_000), rules)
}

test stale_update_rejected() {
  !is_fresh(900_000, range(990_000, 1_010_000), rules)
}

test future_update_rejected() {
  !is_fresh(1_020_000, range(990_000, 1_010_000), rules)
}

test too_wide_validity_rejected() {
  !is_fresh(1_000_000, range(0, 1_010_000), rules)
}

test open_validity_range_fails() fail {
  is_fresh(1_000_000, interval.after(0), rules)
}

// --- feed lookup ----------------------------------------------------------

test finds_newest_update_for_feed() {
  let updates =
    [
      update(1_000, [feed(345, 1, 0)]),
      update(3_000, [feed(345, 3, 0)]),
      update(2_000, [feed(345, 2, 0)]),
    ]
  expect Some((f, ts)) = find_feed(updates, 345)
  and {
    ts == 3_000,
    f.price == Some(Some(3)),
  }
}

test missing_feed_fails() fail {
  price_from_updates(
    sample_updates(1_000_000),
    999,
    range(990_000, 1_010_000),
    rules,
  ).feed_id == 999
}

test price_scaled_by_exponent() {
  let p =
    price_from_updates(
      sample_updates(1_000_000),
      345,
      range(990_000, 1_010_000),
      rules,
    )
  expect Some(expected) = rational.new(125, 4)
  rational.compare(p.value, expected) == Equal
}

test closed_market_rejected() fail {
  let f = Feed { ..feed(345, 3_125_000, -5), market_session: Some(Closed) }
  feed_price(f, 0, rules).feed_id == 345
}

test closed_market_allowed_when_configured() {
  let f = Feed { ..feed(345, 3_125_000, -5), market_session: Some(Closed) }
  feed_price(f, 0, PriceRules { ..rules, reject_closed_market: False }).feed_id == 345
}

test missing_session_rejected() fail {
  let f = Feed { ..feed(345, 3_125_000, -5), market_session: None }
  feed_price(f, 0, rules).feed_id == 345
}

test missing_session_allowed_when_not_required() {
  let f = Feed { ..feed(345, 3_125_000, -5), market_session: None }
  feed_price(f, 0, PriceRules { ..rules, reject_closed_market: False }).feed_id == 345
}

test missing_feed_update_timestamp_fails() fail {
  let f = Feed { ..feed(345, 3_125_000, -5), feed_update_timestamp: Some(None) }
  price_from_updates([update(1_000_000, [f])], 345, range(990_000, 1_010_000), rules).feed_id == 345
}

test stale_feed_in_fresh_message_fails() fail {
  let f =
    Feed {
      ..feed(345, 3_125_000, -5),
      feed_update_timestamp: Some(Some(u64.from_int(900_000 * 1000))),
    }
  price_from_updates([update(1_000_000, [f])], 345, range(990_000, 1_010_000), rules).feed_id == 345
}

test non_positive_price_rejected() fail {
  feed_price(feed(345, 0, -5), 0, rules).feed_id == 345
}

test missing_price_rejected() fail {
  let f = Feed { ..feed(345, 1, -5), price: Some(None) }
  feed_price(f, 0, rules).feed_id == 345
}

// --- NAV maths ------------------------------------------------------------

test nav_conversions() {
  let r = range(990_000, 1_010_000)
  let xag = price_from_updates(sample_updates(1_000_000), 345, r, rules)
  let ada = price_from_updates(sample_updates(1_000_000), 16, r, rules)
  // 28 oz * 31.25 = 875 USD
  let nav_usd = silver_usd(rational.from_int(28), xag)
  and {
    usd_to_stable_units(nav_usd, 6) == 875_000_000,
    // 875 USD / 0.5 = 1750 ADA
    usd_to_lovelace(nav_usd, ada) == 1_750_000_000,
  }
}

test deposit_mints_pro_rata_rounded_down() {
  // NAV 875 USD, supply 1_000_000 VT, deposit 100 USD -> 114285.71 -> 114285
  vt_for_deposit(rational.from_int(100), rational.from_int(875), 1_000_000) == 114_285
}

test deposit_into_empty_vault_fails() fail {
  vt_for_deposit(rational.from_int(100), rational.from_int(875), 0) == 0
}

test redeem_pays_pro_rata() {
  // burn 10% of supply of a 875 USD vault -> 87.5 USD -> 87_500_000 USDCx units
  usd_to_stable_units(value_for_redeem(100_000, rational.from_int(875), 1_000_000), 6) == 87_500_000
}

test redeem_more_than_supply_fails() fail {
  rational.compare(value_for_redeem(2, rational.from_int(1), 1), rational.zero) == Greater
}

test deposit_then_redeem_never_profits() {
  // Round trip at the same NAV must not return more than was put in.
  let nav = rational.from_int(875_000_000)
  let supply = 1_000_000_000
  list.all(
    [1, 7, 999, 123_457, 1_000_000, 87_499_999, 875_000_001],
    fn(deposit) {
      let vt = vt_for_deposit(rational.from_int(deposit), nav, supply)
      if vt == 0 {
        True
      } else {
        let back =
          value_for_redeem(
            vt,
            rational.add(nav, rational.from_int(deposit)),
            supply + vt,
          )
            |> rational.floor
        back <= deposit
      }
    },
  )
}

// --- end to end with the real Pyth parser ---------------------------------

// Signed update from the pyth-lazer-cardano test suite:
// feeds 1 (BTC/USD) and 2 (ETH/USD), timestamp 1772613309000 ms.
const signed_update =
  #"b9011a82db446efb9cf488be308398477ab37d650aeb3e06ad7e2424c31a97b4e318026486f544c2bbe17f85a3a158a4c8b628fa078066d7880b6bfbff8278139bf8e40380efc1f480c5615af3fb673d42287e993da9fbc3506b6e41dfa32950820c2e6cfe0075d3c79340699bb22e4c06000303010000000b00529a23605206000001b10d6c5e520600000280ba0b635206000004f8ff0600070008000900000a0008aa99440600000b20e4d495440600000c0140699bb22e4c0600020000000b00644c6fde2e0000000188a660de2e000000028a17ddde2e00000004f8ff0600070008000900000ae01c1a742e0000000b8898ec732e0000000c0140699bb22e4c0600700000000b00593e2c755106000001000000000000000002000000000000000004f4ff0601d809000000000000070129229ab22e4c0600080100209db4060000000900000a00000000000000000b00000000000000000c0140699bb22e4c0600"

const signed_ts_ms = 1772613309000

fn pyth_state_input() -> Input {
  let state =
    Pyth {
      governance: Governance {
        wormhole: #"",
        emitter_chain: 0,
        emitter_address: #"",
        seen_sequence: 0,
      },
      trusted_signers: [],
      deprecated_withdraw_scripts: [],
      withdraw_script: withdraw_hash,
    }
  Input {
    output_reference: OutputReference { transaction_id: #"aa", output_index: 0 },
    output: Output {
      address: Address {
        payment_credential: Script(#"bb"),
        stake_credential: None,
      },
      value: assets.from_asset(pyth_id, "Pyth State", 1),
      datum: InlineDatum(state),
      reference_script: None,
    },
  }
}

fn pyth_tx(with_state: Bool, with_withdraw: Bool, lower: Int, upper: Int) {
  let redeemer: Data = [signed_update]
  Transaction {
    ..transaction.placeholder,
    reference_inputs: if with_state {
      [pyth_state_input()]
    } else {
      []
    },
    redeemers: if with_withdraw {
      [Pair(Withdraw(Script(withdraw_hash)), redeemer)]
    } else {
      []
    },
    validity_range: range(lower, upper),
  }
}

test library_sample_without_confidence_is_rejected() fail {
  let tx = pyth_tx(True, True, signed_ts_ms - 10_000, signed_ts_ms + 10_000)
  // The library sample has no confidence property: refused.
  get_price(tx, 1, rules).feed_id == 1
}

fn crafted_tx(msg: ByteArray, lower: Int, upper: Int) {
  let redeemer: Data = [msg]
  Transaction {
    ..transaction.placeholder,
    reference_inputs: [pyth_state_input()],
    redeemers: [Pair(Withdraw(Script(withdraw_hash)), redeemer)],
    validity_range: range(lower, upper),
  }
}

test reads_crafted_update_with_band() {
  let msg = testkit.message(signed_ts_ms, [testkit.feed(345, 3_125_000, -5, 31_250, signed_ts_ms)])
  let p = get_price(crafted_tx(msg, signed_ts_ms - 10_000, signed_ts_ms + 10_000), 345, rules)
  expect Some(v) = rational.new(125, 4)
  expect Some(c) = rational.new(3125, 10_000)
  and {
    rational.compare(p.value, v) == Equal,
    rational.compare(p.confidence, c) == Equal,
    rational.compare(pyth_price.price_high(p), rational.add(v, c)) == Equal,
    rational.compare(pyth_price.price_low(p), rational.sub(v, c)) == Equal,
  }
}

test zero_confidence_is_accepted() {
  let msg = testkit.message(signed_ts_ms, [testkit.feed(345, 3_125_000, -5, 0, signed_ts_ms)])
  let p = get_price(crafted_tx(msg, signed_ts_ms - 10_000, signed_ts_ms + 10_000), 345, rules)
  rational.compare(p.confidence, rational.zero) == Equal
}

test too_wide_confidence_fails() fail {
  // 3% of the price, above the 2% cap
  let msg = testkit.message(signed_ts_ms, [testkit.feed(345, 3_125_000, -5, 93_750, signed_ts_ms)])
  get_price(crafted_tx(msg, signed_ts_ms - 10_000, signed_ts_ms + 10_000), 345, rules).feed_id == 345
}

test omitted_confidence_fails() fail {
  let f = testkit.TestFeed { ..testkit.feed(345, 3_125_000, -5, 0, signed_ts_ms), with_conf: False }
  let msg = testkit.message(signed_ts_ms, [f])
  get_price(crafted_tx(msg, signed_ts_ms - 10_000, signed_ts_ms + 10_000), 345, rules).feed_id == 345
}

test crafted_closed_session_fails() fail {
  let f = testkit.TestFeed { ..testkit.feed(345, 3_125_000, -5, 0, signed_ts_ms), session: 4 }
  let msg = testkit.message(signed_ts_ms, [f])
  get_price(crafted_tx(msg, signed_ts_ms - 10_000, signed_ts_ms + 10_000), 345, rules).feed_id == 345
}

test real_update_too_old_fails() fail {
  let tx = pyth_tx(True, True, signed_ts_ms + 100_000, signed_ts_ms + 200_000)
  get_price(tx, 1, rules).feed_id == 1
}

test no_pyth_state_reference_fails() fail {
  let tx = pyth_tx(False, True, signed_ts_ms - 10_000, signed_ts_ms + 10_000)
  get_price(tx, 1, rules).feed_id == 1
}

test no_pyth_withdrawal_fails() fail {
  let tx = pyth_tx(True, False, signed_ts_ms - 10_000, signed_ts_ms + 10_000)
  get_price(tx, 1, rules).feed_id == 1
}

test foreign_pyth_policy_fails() fail {
  let tx = pyth_tx(True, True, signed_ts_ms - 10_000, signed_ts_ms + 10_000)
  get_price(tx, 1, PriceRules { ..rules, pyth_id: #"deadbeef" }).feed_id == 1
}
