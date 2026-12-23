//// Unit tests of ada_vault.ak (ported from liquid_vault.test.ak; ADA-only
//// tests at the end).

use ada_vault.{ada_units, min_treasury_lovelace}
use aiken/interval.{Finite, Interval, IntervalBound}
use aiken/math/rational
use cardano/address.{Address, Script, VerificationKey}
use cardano/assets.{Value}
use cardano/transaction.{
  InlineDatum, Input, NoDatum, Output, OutputReference, Transaction, Withdraw,
}
use liquid_vault.{
  Admin, Buy, Init, Rebalance, RebalanceRules, Redeem, Trade, VaultState,
  state_name,
}
use pilot/pyth_price.{PriceRules}
use pilot/testkit
use pyth.{Governance, Pyth}

// ---------------------------------------------------------------------------
// Fixtures

const own = #"0000000000000000000000000000000000000000000000000000000a"

const pyth_id = #"c935c937d0deda8975142c7b77aeef8f8cd48791e89a8ca7a0edc154"

const pyth_withdraw =
  #"00000000000000000000000000000000000000000000000000000001"

const token_policy = #"8d9cd65c4555e4224ed276af47be7785ae8056b4436aac4ef69ef669"

const usdcx = #"1f3aec8bfe7ea4fe14c5f121e2a92e301afe414147860d557cac7e34"

const usdcx_name = #"5553444378"

const admin_key = #"aaaa"

const seed = OutputReference { transaction_id: #"5eed", output_index: 0 }

const treasury_ref = OutputReference { transaction_id: #"7e", output_index: 0 }

// Signed Pyth update from the library tests; feed 1 (BTC/USD = 69508.70...)
// stands in for XAG/USD here. Timestamp 1772613309000 ms.

const ts = 1772613309000

const btc_raw = 6_950_870_030_930

// Crafted Pyth message: feed 1 at the BTC sample price (stands in for XAG/USD),
// regular session, zero confidence (so buy and redeem use the same price).
fn signed_update() -> ByteArray {
  testkit.message(ts, [testkit.feed(1, btc_raw, -8, 0, ts)])
}

fn script_addr() -> Address {
  Address { payment_credential: Script(own), stake_credential: None }
}

fn key_addr(k: ByteArray) -> Address {
  Address { payment_credential: VerificationKey(k), stake_credential: None }
}

fn rules() -> PriceRules {
  PriceRules {
    pyth_id,
    max_age_ms: 60_000,
    max_validity_ms: 300_000,
    reject_closed_market: True,
  }
}

fn state(supply: Int) -> VaultState {
  VaultState {
    admin: admin_key,
    vt_name: "TSLVRL",
    vt_supply: supply,
    rwa_policy: #"",
    rwa_names: [#""],
    unit_num: 1,
    unit_den: 1_000_000,
    usdcx_policy: usdcx,
    usdcx_name,
    price_feed: 1,
    rules: rules(),
    fee_bps: 100,
    fee_address: key_addr(#"fee0"),
    paused_until: 0,
    rebalance: rb_rules(),
    last_rebalance_ms: 0,
  }
}

fn rb_rules() -> RebalanceRules {
  RebalanceRules {
    max_trade_bps: 2_500,
    max_slippage_bps: 100,
    min_gap_ms: 86_400_000,
    min_reserve_bps: 1_000,
  }
}

// One v5 "silver unit" = 1 ADA here, at the same test price, so every
// expected number of the v5 suite carries over unchanged.
const ada = 1_000_000

fn treasury_value(ada_units: Int, usdcx_units: Int) -> Value {
  assets.from_lovelace(ada_units * ada)
    |> assets.add(own, state_name, 1)
    |> assets.add(usdcx, usdcx_name, usdcx_units)
}

fn treasury_in(s: VaultState, v: Value) -> Input {
  Input {
    output_reference: treasury_ref,
    output: Output {
      address: script_addr(),
      value: v,
      datum: InlineDatum(s),
      reference_script: None,
    },
  }
}

fn treasury_out(s: VaultState, v: Value) -> Output {
  Output {
    address: script_addr(),
    value: v,
    datum: InlineDatum(s),
    reference_script: None,
  }
}

fn usdcx_out(addr: Address, q: Int) -> Output {
  Output {
    address: addr,
    value: assets.from_lovelace(1_500_000) |> assets.add(usdcx, usdcx_name, q),
    datum: NoDatum,
    reference_script: None,
  }
}

fn pyth_state_input() -> Input {
  let st = Pyth {
    governance: Governance {
      wormhole: #"",
      emitter_chain: 0,
      emitter_address: #"",
      seen_sequence: 0,
    },
    trusted_signers: [],
    deprecated_withdraw_scripts: [],
    withdraw_script: pyth_withdraw,
  }
  Input {
    output_reference: OutputReference { transaction_id: #"aa", output_index: 0 },
    output: Output {
      address: Address {
        payment_credential: Script(#"bb"),
        stake_credential: None,
      },
      value: assets.from_asset(pyth_id, "Pyth State", 1),
      datum: InlineDatum(st),
      reference_script: None,
    },
  }
}

fn window(lower: Int, upper: Int) {
  Interval {
    lower_bound: IntervalBound { bound_type: Finite(lower), is_inclusive: True },
    upper_bound: IntervalBound { bound_type: Finite(upper), is_inclusive: True },
  }
}

fn trade_tx(
  inputs: List<Input>,
  outputs: List<Output>,
  mint: Value,
  signers: List<ByteArray>,
) -> Transaction {
  let redeemer: Data = [signed_update()]
  Transaction {
    ..transaction.placeholder,
    inputs,
    reference_inputs: [pyth_state_input()],
    outputs,
    mint,
    redeemers: [Pair(Withdraw(Script(pyth_withdraw)), redeemer)],
    validity_range: window(ts - 10_000, ts + 10_000),
    extra_signatories: signers,
  }
}

const supply = 1_000_000_000

const usdcx_held = 500_000_000

// NAV in USD for 2 silver units at the BTC price + 500 USDCx.
fn nav() {
  expect Some(px) = rational.new(695087003093, 10_000_000)
  expect Some(held) = rational.new(usdcx_held, 1_000_000)
  rational.add(rational.mul(rational.from_int(2), px), held)
}

fn expected_vt(deposit_units: Int) -> Int {
  expect Some(dep) = rational.new(deposit_units, 1_000_000)
  pyth_price.vt_for_deposit(dep, nav(), supply)
}

fn buy_tx(deposit: Int, minted: Int, fee: Int, s_in: VaultState) -> Transaction {
  let v_in = treasury_value(2, usdcx_held)
  let v_out = treasury_value(2, usdcx_held + deposit)
  trade_tx(
    [treasury_in(s_in, v_in)],
    [
      treasury_out(
        VaultState { ..s_in, vt_supply: s_in.vt_supply + minted },
        v_out,
      ),
      usdcx_out(s_in.fee_address, fee),
    ],
    assets.from_asset(own, s_in.vt_name, minted),
    [],
  )
}

fn spend(action, tx: Transaction) -> Bool {
  expect Some(input) = transaction.find_input(tx.inputs, treasury_ref)
  expect InlineDatum(raw) = input.output.datum
  expect s: VaultState = raw
  ada_vault.ada_vault.spend(seed, Some(s), action, treasury_ref, tx)
}

// ---------------------------------------------------------------------------
// Buy

test buy_mints_exact_pro_rata_vt() {
  let deposit = 100_000_000
  let vt = expected_vt(deposit)
  vt > 0 && spend(Buy, buy_tx(deposit, vt, deposit / 100, state(supply)))
}

test buy_mint_policy_accepts_trade() {
  let deposit = 100_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  ada_vault.ada_vault.mint(seed, Trade, own, tx)
}

test buy_minting_one_extra_vt_fails() fail {
  let deposit = 100_000_000
  spend(
    Buy,
    buy_tx(deposit, expected_vt(deposit) + 1, deposit / 100, state(supply)),
  )
}

test buy_without_fee_fails() fail {
  let deposit = 100_000_000
  spend(Buy, buy_tx(deposit, expected_vt(deposit), 0, state(supply)))
}

test buy_when_paused_fails() fail {
  let deposit = 100_000_000
  let s = VaultState { ..state(supply), paused_until: ts + 3_600_000 }
  spend(Buy, buy_tx(deposit, expected_vt(deposit), deposit / 100, s))
}

test buy_with_stale_price_fails() fail {
  let deposit = 100_000_000
  let tx = Transaction {
    ..buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply)),
    validity_range: window(ts + 200_000, ts + 210_000),
  }
  spend(Buy, tx)
}

test buy_without_pyth_fails() fail {
  let deposit = 100_000_000
  let tx = Transaction {
    ..buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply)),
    redeemers: [],
  }
  spend(Buy, tx)
}

test buy_taking_silver_out_fails() fail {
  let deposit = 100_000_000
  let vt = expected_vt(deposit)
  let s = state(supply)
  let tx = trade_tx(
    [treasury_in(s, treasury_value(2, usdcx_held))],
    [
      treasury_out(
        VaultState { ..s, vt_supply: supply + vt },
        treasury_value(1, usdcx_held + deposit),
      ),
      usdcx_out(s.fee_address, deposit / 100),
    ],
    assets.from_asset(own, s.vt_name, vt),
    [],
  )
  spend(Buy, tx)
}

test buy_changing_fee_in_datum_fails() fail {
  let deposit = 100_000_000
  let vt = expected_vt(deposit)
  let s = state(supply)
  let tx = trade_tx(
    [treasury_in(s, treasury_value(2, usdcx_held))],
    [
      treasury_out(
        VaultState { ..s, vt_supply: supply + vt, fee_bps: 0 },
        treasury_value(2, usdcx_held + deposit),
      ),
      usdcx_out(s.fee_address, deposit / 100),
    ],
    assets.from_asset(own, s.vt_name, vt),
    [],
  )
  spend(Buy, tx)
}

test buy_with_second_script_input_fails() fail {
  let deposit = 100_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  let stray = Input {
    output_reference: OutputReference { transaction_id: #"99", output_index: 1 },
    output: Output {
      address: script_addr(),
      value: assets.from_lovelace(2_000_000),
      datum: InlineDatum(state(supply)),
      reference_script: None,
    },
  }
  spend(Buy, Transaction { ..tx, inputs: [stray, ..tx.inputs] })
}

// ---------------------------------------------------------------------------
// Redeem

fn redeem_gross(burn: Int) -> Int {
  pyth_price.value_for_redeem(burn, nav(), supply)
    |> pyth_price.usd_to_stable_units(6)
}

fn redeem_tx(burn: Int, released: Int, fee: Int) -> Transaction {
  let s = state(supply)
  trade_tx(
    [treasury_in(s, treasury_value(2, usdcx_held))],
    [
      treasury_out(
        VaultState { ..s, vt_supply: supply - burn },
        treasury_value(2, usdcx_held - released),
      ),
      usdcx_out(s.fee_address, fee),
      usdcx_out(key_addr(#"05e7"), released - fee),
    ],
    assets.from_asset(own, s.vt_name, -burn),
    [],
  )
}

test redeem_pays_pro_rata() {
  // 0.1% of supply of a ~139.5k USD vault ~ 139.5 USD
  let burn = 1_000_000
  let gross = redeem_gross(burn)
  gross > 0 && spend(Redeem, redeem_tx(burn, gross, gross / 100))
}

test redeem_releasing_one_unit_more_fails() fail {
  let burn = 1_000_000
  let gross = redeem_gross(burn)
  spend(Redeem, redeem_tx(burn, gross + 1, gross / 100))
}

test redeem_beyond_treasury_usdcx_fails() fail {
  // 1% of supply is worth ~1.4k USD but the treasury holds 500 USDCx.
  let burn = 10_000_000
  let gross = redeem_gross(burn)
  spend(Redeem, redeem_tx(burn, gross, gross / 100))
}

// ---------------------------------------------------------------------------
// Admin

fn admin_tx(
  next: VaultState,
  v_out: Value,
  signers: List<ByteArray>,
) -> Transaction {
  let s = state(supply)
  Transaction {
    ..transaction.placeholder,
    validity_range: window(ts - 10_000, ts + 10_000),
    inputs: [treasury_in(s, treasury_value(2, usdcx_held))],
    outputs: [treasury_out(next, v_out)],
    extra_signatories: signers,
  }
}

test admin_can_pause_and_change_fee() {
  let next = VaultState {
    ..state(supply),
    paused_until: ts + 3 * 86_400_000,
    fee_bps: 50,
  }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

test admin_without_signature_fails() fail {
  let next = VaultState { ..state(supply), paused_until: ts + 3_600_000 }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), []))
}

test admin_cannot_take_usdcx() fail {
  let next = state(supply)
  spend(Admin, admin_tx(next, treasury_value(2, 0), [admin_key]))
}

test admin_cannot_swap_pyth_policy() fail {
  let next = VaultState {
    ..state(supply),
    rules: PriceRules { ..rules(), pyth_id: #"bad0" },
  }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

test admin_cannot_loosen_price_age_beyond_cap() fail {
  let next = VaultState {
    ..state(supply),
    rules: PriceRules { ..rules(), max_age_ms: 3_600_000 },
  }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

test admin_cannot_raise_fee_above_cap() fail {
  let next = VaultState { ..state(supply), fee_bps: 600 }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

// ---------------------------------------------------------------------------
// Mint policy

test trade_mint_without_treasury_fails() fail {
  let tx = Transaction {
    ..transaction.placeholder,
    mint: assets.from_asset(own, "TSLVRL", 10),
  }
  ada_vault.ada_vault.mint(seed, Trade, own, tx)
}

test trade_cannot_mint_state_nft() fail {
  let deposit = 100_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  ada_vault.ada_vault.mint(
    seed,
    Trade,
    own,
    Transaction { ..tx, mint: assets.add(tx.mint, own, state_name, 1) },
  )
}

fn init_tx(with_seed: Bool, initial: Int, s: VaultState) -> Transaction {
  let seed_input = Input {
    output_reference: seed,
    output: Output {
      address: key_addr(admin_key),
      value: assets.from_lovelace(10_000_000),
      datum: NoDatum,
      reference_script: None,
    },
  }
  Transaction {
    ..transaction.placeholder,
    inputs: if with_seed {
      [seed_input]
    } else {
      []
    },
    outputs: [
      Output {
        address: script_addr(),
        value: treasury_value(28, 0),
        datum: InlineDatum(s),
        reference_script: None,
      },
    ],
    mint: assets.from_asset(own, state_name, 1)
      |> assets.add(own, s.vt_name, initial),
  }
}

test init_mints_state_and_initial_vt() {
  ada_vault.ada_vault.mint(
    seed,
    Init { initial_vt: 28_000_000 },
    own,
    init_tx(True, 28_000_000, state(28_000_000)),
  )
}

test init_without_seed_fails() fail {
  ada_vault.ada_vault.mint(
    seed,
    Init { initial_vt: 28_000_000 },
    own,
    init_tx(False, 28_000_000, state(28_000_000)),
  )
}

test init_supply_mismatch_fails() fail {
  ada_vault.ada_vault.mint(
    seed,
    Init { initial_vt: 28_000_000 },
    own,
    init_tx(True, 28_000_000, state(1)),
  )
}

test init_with_loose_price_rules_fails() fail {
  let s = VaultState {
    ..state(28_000_000),
    rules: PriceRules { ..rules(), max_validity_ms: 86_400_000 },
  }
  ada_vault.ada_vault.mint(
    seed,
    Init { initial_vt: 28_000_000 },
    own,
    init_tx(True, 28_000_000, s),
  )
}

// ---------------------------------------------------------------------------
// Hardening (review 2026-11-30)

fn init_with(s: VaultState) -> Bool {
  ada_vault.ada_vault.mint(
    seed,
    Init { initial_vt: s.vt_supply },
    own,
    init_tx(True, s.vt_supply, s),
  )
}

test init_vt_named_state_fails() fail {
  init_with(VaultState { ..state(28_000_000), vt_name: state_name })
}

test init_fee_to_own_script_fails() fail {
  init_with(VaultState { ..state(28_000_000), fee_address: script_addr() })
}

test init_fee_below_floor_fails() fail {
  init_with(VaultState { ..state(28_000_000), fee_bps: 0 })
}

test admin_fee_to_own_script_fails() fail {
  let next = VaultState { ..state(supply), fee_address: script_addr() }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

test admin_cannot_switch_off_closed_market_guard() fail {
  let next = VaultState {
    ..state(supply),
    rules: PriceRules { ..rules(), reject_closed_market: False },
  }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

test admin_can_switch_on_closed_market_guard() {
  let loose = VaultState {
    ..state(supply),
    rules: PriceRules { ..rules(), reject_closed_market: False },
  }
  let tx = Transaction {
    ..transaction.placeholder,
    inputs: [treasury_in(loose, treasury_value(2, usdcx_held))],
    outputs: [treasury_out(state(supply), treasury_value(2, usdcx_held))],
    extra_signatories: [admin_key],
    validity_range: window(ts - 10_000, ts + 10_000),
  }
  spend(Admin, tx)
}

test admin_fee_below_floor_fails() fail {
  let next = VaultState { ..state(supply), fee_bps: 0 }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

test buy_attaching_reference_script_to_treasury_fails() fail {
  let deposit = 100_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  expect [t, ..rest] = tx.outputs
  let script: ByteArray = #"deadbeef"
  spend(
    Buy,
    Transaction {
      ..tx,
      outputs: [Output { ..t, reference_script: Some(script) }, ..rest],
    },
  )
}

// ---------------------------------------------------------------------------
// Confidence band and bounded pauses

const band_conf = 6_950_870_030

// 0.1% confidence: buys priced at price + conf.
fn banded_tx(tx: Transaction) -> Transaction {
  let redeemer: Data = [
    testkit.message(ts, [testkit.feed(1, btc_raw, -8, band_conf, ts)]),
  ]
  Transaction {
    ..tx,
    redeemers: [Pair(Withdraw(Script(pyth_withdraw)), redeemer)],
  }
}

fn nav_at_raw(raw: Int) {
  expect Some(px) = rational.new(raw, 100_000_000)
  expect Some(held) = rational.new(usdcx_held, 1_000_000)
  rational.add(rational.mul(rational.from_int(2), px), held)
}

fn vt_at_raw(deposit: Int, raw: Int) -> Int {
  expect Some(dep) = rational.new(deposit, 1_000_000)
  pyth_price.vt_for_deposit(dep, nav_at_raw(raw), supply)
}

test buy_is_priced_at_top_of_band() {
  let deposit = 100_000_000
  let vt = vt_at_raw(deposit, btc_raw + band_conf)
  vt < vt_at_raw(deposit, btc_raw) && spend(
    Buy,
    banded_tx(buy_tx(deposit, vt, deposit / 100, state(supply))),
  )
}

test buy_at_mid_price_with_band_fails() fail {
  let deposit = 100_000_000
  spend(
    Buy,
    banded_tx(
      buy_tx(deposit, vt_at_raw(deposit, btc_raw), deposit / 100, state(supply)),
    ),
  )
}

test redeem_is_priced_at_bottom_of_band() {
  let burn = 1_000_000
  let gross = pyth_price.value_for_redeem(
    burn,
    nav_at_raw(btc_raw - band_conf),
    supply,
  )
    |> pyth_price.usd_to_stable_units(6)
  spend(Redeem, banded_tx(redeem_tx(burn, gross, gross / 100)))
}

test redeem_at_mid_price_with_band_fails() fail {
  let burn = 1_000_000
  let gross = redeem_gross(burn)
  spend(Redeem, banded_tx(redeem_tx(burn, gross, gross / 100)))
}

fn admin_pause_tx(current: Int, next: Int, at: Int) -> Transaction {
  let s = VaultState { ..state(supply), paused_until: current }
  Transaction {
    ..transaction.placeholder,
    inputs: [treasury_in(s, treasury_value(2, usdcx_held))],
    outputs: [
      treasury_out(
        VaultState { ..s, paused_until: next },
        treasury_value(2, usdcx_held),
      ),
    ],
    extra_signatories: [admin_key],
    validity_range: window(at - 10_000, at + 10_000),
  }
}

const day = 86_400_000

test pause_up_to_seven_days() {
  spend(Admin, admin_pause_tx(0, ts + 7 * day, ts))
}

test pause_longer_than_seven_days_fails() fail {
  spend(Admin, admin_pause_tx(0, ts + 7 * day + 20_000, ts))
}

test extending_an_active_pause_fails() fail {
  spend(Admin, admin_pause_tx(ts + day, ts + 5 * day, ts))
}

test unpause_records_the_end_time() {
  // window(at - 10_000, ..): lower bound = ts - 10_000
  spend(Admin, admin_pause_tx(ts + 5 * day, ts - 10_000, ts))
}

test unpause_to_zero_fails() fail {
  // would erase the cooldown and allow back-to-back pauses
  spend(Admin, admin_pause_tx(ts + 5 * day, 0, ts))
}

test unpause_when_not_paused_fails() fail {
  spend(Admin, admin_pause_tx(ts - 2 * day, ts - 10_000, ts))
}

test pause_ending_inside_window_fails() fail {
  spend(Admin, admin_pause_tx(0, ts + 5_000, ts))
}

test new_pause_within_cooldown_fails() fail {
  // previous pause ended 1 hour ago
  spend(Admin, admin_pause_tx(ts - 3_600_000, ts + day, ts))
}

test new_pause_after_cooldown() {
  spend(Admin, admin_pause_tx(ts - day - 20_000, ts + day, ts))
}

test buy_after_pause_ended() {
  let deposit = 100_000_000
  let s = VaultState { ..state(supply), paused_until: ts - 20_000 }
  spend(Buy, buy_tx(deposit, expected_vt(deposit), deposit / 100, s))
}

test buy_window_overlapping_pause_end_fails() fail {
  // pause ends inside the tx validity window
  let deposit = 100_000_000
  let s = VaultState { ..state(supply), paused_until: ts }
  spend(Buy, buy_tx(deposit, expected_vt(deposit), deposit / 100, s))
}

// ---------------------------------------------------------------------------
// Rebalance (v4)
//
// Treasury: 10 silver units + 400k USDCx; XAG stand-in = 69508.7003093 USD/oz.
// NAV (mid) = 1,095,087 USD; 25% trade cap = 273,771.75 USD.

const rb_silver = 10

const rb_usdcx = 400_000_000_000

const counterparty = #"c0c0"

fn rb_state(last: Int, paused: Int) -> VaultState {
  VaultState { ..state(supply), last_rebalance_ms: last, paused_until: paused }
}

/// Treasury goes from (rb_silver, usdcx_in) to (silver_out, usdcx_out).
fn rb_tx_with(
  s: VaultState,
  usdcx_in: Int,
  silver_out: Int,
  usdcx_out: Int,
  next: VaultState,
  signers: List<ByteArray>,
) -> Transaction {
  let cp_in = Input {
    output_reference: OutputReference { transaction_id: #"c0", output_index: 0 },
    output: Output {
      address: key_addr(counterparty),
      value: assets.from_lovelace(5_000_000)
        |> assets.add(token_policy, "Other", 5)
        |> assets.add(usdcx, usdcx_name, 500_000_000_000),
      datum: NoDatum,
      reference_script: None,
    },
  }
  trade_tx(
    [treasury_in(s, treasury_value(rb_silver, usdcx_in)), cp_in],
    [treasury_out(next, treasury_value(silver_out, usdcx_out))],
    assets.zero,
    signers,
  )
}

fn rb_tx(silver_out: Int, usdcx_out: Int) -> Transaction {
  let s = rb_state(0, 0)
  rb_tx_with(
    s,
    rb_usdcx,
    silver_out,
    usdcx_out,
    VaultState { ..s, last_rebalance_ms: ts - 10_000 },
    [admin_key],
  )
}

// 2 units at 1% over mid: 140,407.574624786 USD -> 140_407_574_624 units max.
const buy2_max = 140_407_574_624

// 2 units at 1% under mid: 137,627.226612414 USD -> 137_627_226_613 units min.
const sell2_min = 137_627_226_613

test rebalance_buys_silver_within_slippage() {
  spend(Rebalance, rb_tx(rb_silver + 2, rb_usdcx - buy2_max))
}

test rebalance_buying_silver_above_slippage_fails() fail {
  spend(Rebalance, rb_tx(rb_silver + 2, rb_usdcx - buy2_max - 1))
}

test rebalance_sells_silver_within_slippage() {
  spend(Rebalance, rb_tx(rb_silver - 2, rb_usdcx + sell2_min))
}

test rebalance_selling_silver_below_slippage_fails() fail {
  spend(Rebalance, rb_tx(rb_silver - 2, rb_usdcx + sell2_min - 1))
}

test rebalance_buy_with_band_is_still_capped_at_mid() fail {
  // A 0.1% confidence band gives no extra room: mid x 1.01 is the cap.
  spend(Rebalance, banded_tx(rb_tx(rb_silver + 2, rb_usdcx - buy2_max - 1)))
}

test rebalance_sell_with_band_is_still_floored_at_mid() fail {
  spend(Rebalance, banded_tx(rb_tx(rb_silver - 2, rb_usdcx + sell2_min - 1)))
}

test rebalance_with_band_at_mid_limit() {
  spend(Rebalance, banded_tx(rb_tx(rb_silver + 2, rb_usdcx - buy2_max)))
}

test rebalance_without_admin_fails() fail {
  let s = rb_state(0, 0)
  spend(
    Rebalance,
    rb_tx_with(
      s,
      rb_usdcx,
      rb_silver + 2,
      rb_usdcx - buy2_max,
      VaultState { ..s, last_rebalance_ms: ts - 10_000 },
      [counterparty],
    ),
  )
}

test rebalance_while_paused_fails() fail {
  let s = rb_state(0, ts + day)
  spend(
    Rebalance,
    rb_tx_with(
      s,
      rb_usdcx,
      rb_silver + 2,
      rb_usdcx - buy2_max,
      VaultState { ..s, last_rebalance_ms: ts - 10_000 },
      [admin_key],
    ),
  )
}

test rebalance_within_gap_fails() fail {
  let s = rb_state(ts - 3_600_000, 0)
  spend(
    Rebalance,
    rb_tx_with(
      s,
      rb_usdcx,
      rb_silver + 2,
      rb_usdcx - buy2_max,
      VaultState { ..s, last_rebalance_ms: ts - 10_000 },
      [admin_key],
    ),
  )
}

test rebalance_after_gap() {
  let s = rb_state(ts - 2 * day, 0)
  spend(
    Rebalance,
    rb_tx_with(
      s,
      rb_usdcx,
      rb_silver + 2,
      rb_usdcx - buy2_max,
      VaultState { ..s, last_rebalance_ms: ts - 10_000 },
      [admin_key],
    ),
  )
}

test rebalance_not_recording_time_fails() fail {
  let s = rb_state(0, 0)
  spend(
    Rebalance,
    rb_tx_with(s, rb_usdcx, rb_silver + 2, rb_usdcx - buy2_max, s, [admin_key]),
  )
}

test rebalance_changing_fee_fails() fail {
  let s = rb_state(0, 0)
  spend(
    Rebalance,
    rb_tx_with(
      s,
      rb_usdcx,
      rb_silver + 2,
      rb_usdcx - buy2_max,
      VaultState { ..s, last_rebalance_ms: ts - 10_000, fee_bps: 500 },
      [admin_key],
    ),
  )
}

test rebalance_three_units_within_size_cap() {
  // 3 units = 208,526 USD <= 273,771 USD
  spend(Rebalance, rb_tx(rb_silver - 3, rb_usdcx + 206_441_000_000))
}

test rebalance_above_size_cap_fails() fail {
  // 4 units = 278,035 USD > 25% of NAV
  spend(Rebalance, rb_tx(rb_silver - 4, rb_usdcx + 280_000_000_000))
}

test rebalance_breaking_usdcx_reserve_fails() fail {
  // 150k USDCx: buying 2 units leaves ~9.6k USDCx, below 10% of NAV.
  let s = rb_state(0, 0)
  spend(
    Rebalance,
    rb_tx_with(
      s,
      150_000_000_000,
      rb_silver + 2,
      150_000_000_000 - buy2_max,
      VaultState { ..s, last_rebalance_ms: ts - 10_000 },
      [admin_key],
    ),
  )
}

test rebalance_selling_restores_reserve() {
  // Below the reserve already: selling silver is still allowed.
  let s = rb_state(0, 0)
  spend(
    Rebalance,
    rb_tx_with(
      s,
      10_000_000_000,
      rb_silver - 2,
      10_000_000_000 + sell2_min,
      VaultState { ..s, last_rebalance_ms: ts - 10_000 },
      [admin_key],
    ),
  )
}

test rebalance_without_pyth_fails() fail {
  spend(
    Rebalance,
    Transaction { ..rb_tx(rb_silver + 2, rb_usdcx - buy2_max), redeemers: [] },
  )
}

test rebalance_minting_vt_fails() fail {
  let tx = rb_tx(rb_silver + 2, rb_usdcx - buy2_max)
  spend(
    Rebalance,
    Transaction { ..tx, mint: assets.from_asset(own, "TSLVRL", 1) },
  )
}

test rebalance_silver_for_ada_fails() fail {
  // Silver leaves, no USDCx comes in.
  spend(Rebalance, rb_tx(rb_silver - 2, rb_usdcx))
}

test rebalance_nothing_moves_fails() fail {
  spend(Rebalance, rb_tx(rb_silver, rb_usdcx))
}

test rebalance_selling_all_silver_fails() fail {
  // 2 units + 1M USDCx: selling both is under the size cap but empties silver.
  let s = rb_state(0, 0)
  let tx = trade_tx(
    [treasury_in(s, treasury_value(2, 1_000_000_000_000))],
    [
      treasury_out(
        VaultState { ..s, last_rebalance_ms: ts - 10_000 },
        treasury_value(0, 1_000_000_000_000 + 140_000_000_000),
      ),
    ],
    assets.zero,
    [admin_key],
  )
  spend(Rebalance, tx)
}

test rebalance_taking_other_asset_fails() fail {
  // An extra token sits in the treasury; the trade takes it out.
  let s = rb_state(0, 0)
  let v_in = treasury_value(rb_silver, rb_usdcx) |> assets.add(#"f00d", "x", 1)
  let tx = trade_tx(
    [treasury_in(s, v_in)],
    [
      treasury_out(
        VaultState { ..s, last_rebalance_ms: ts - 10_000 },
        treasury_value(rb_silver + 2, rb_usdcx - buy2_max),
      ),
    ],
    assets.zero,
    [admin_key],
  )
  spend(Rebalance, tx)
}

test rebalance_with_foreign_silver_fails() fail {
  // Counterparty sends tokens of another policy instead of silver.
  let s = rb_state(0, 0)
  let v_out = treasury_value(rb_silver, rb_usdcx - buy2_max)
    |> assets.add(#"bad5", "Fake", 2)
  let tx = trade_tx(
    [treasury_in(s, treasury_value(rb_silver, rb_usdcx))],
    [treasury_out(VaultState { ..s, last_rebalance_ms: ts - 10_000 }, v_out)],
    assets.zero,
    [admin_key],
  )
  spend(Rebalance, tx)
}

test rebalance_with_second_script_input_fails() fail {
  let tx = rb_tx(rb_silver + 2, rb_usdcx - buy2_max)
  let stray = Input {
    output_reference: OutputReference { transaction_id: #"99", output_index: 1 },
    output: Output {
      address: script_addr(),
      value: assets.from_lovelace(2_000_000),
      datum: InlineDatum(state(supply)),
      reference_script: None,
    },
  }
  spend(Rebalance, Transaction { ..tx, inputs: [stray, ..tx.inputs] })
}

// Admin and the rebalance rules

fn admin_rules_tx(next_rules: RebalanceRules, last: Int) -> Transaction {
  let next = VaultState {
    ..state(supply),
    rebalance: next_rules,
    last_rebalance_ms: last,
  }
  admin_tx(next, treasury_value(2, usdcx_held), [admin_key])
}

test admin_can_tighten_rebalance_rules() {
  spend(
    Admin,
    admin_rules_tx(
      RebalanceRules {
        max_trade_bps: 1_000,
        max_slippage_bps: 50,
        min_gap_ms: 2 * day,
        min_reserve_bps: 2_000,
      },
      0,
    ),
  )
}

test admin_cannot_raise_trade_cap() fail {
  spend(
    Admin,
    admin_rules_tx(RebalanceRules { ..rb_rules(), max_trade_bps: 3_000 }, 0),
  )
}

test admin_cannot_raise_slippage() fail {
  spend(
    Admin,
    admin_rules_tx(RebalanceRules { ..rb_rules(), max_slippage_bps: 200 }, 0),
  )
}

test admin_cannot_shorten_gap() fail {
  spend(
    Admin,
    admin_rules_tx(RebalanceRules { ..rb_rules(), min_gap_ms: 3_600_000 }, 0),
  )
}

test admin_cannot_lower_reserve() fail {
  spend(
    Admin,
    admin_rules_tx(RebalanceRules { ..rb_rules(), min_reserve_bps: 500 }, 0),
  )
}

test admin_cannot_reset_rebalance_clock() fail {
  // Moving the clock would let the admin skip the gap.
  spend(Admin, admin_rules_tx(rb_rules(), 1))
}

test init_with_loose_rebalance_rules_fails() fail {
  init_with(
    VaultState {
      ..state(28),
      rebalance: RebalanceRules { ..rb_rules(), max_trade_bps: 6_000 },
    },
  )
}

test init_with_short_rebalance_gap_fails() fail {
  init_with(
    VaultState {
      ..state(28),
      rebalance: RebalanceRules { ..rb_rules(), min_gap_ms: 60_000 },
    },
  )
}

test init_with_rebalance_clock_set_fails() fail {
  init_with(VaultState { ..state(28), last_rebalance_ms: 5 })
}

// ---------------------------------------------------------------------------
// Review 2026-12-14: M-1 (back-dated admin window), M-2 (fee floor),
// M-4 (exact RWA asset names)

test init_without_rwa_names_fails() fail {
  init_with(VaultState { ..state(28_000_000), rwa_names: [] })
}

test admin_cannot_change_rwa_names() fail {
  let next = VaultState { ..state(supply), rwa_names: ["Junk", "TotoSilver1"] }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

test unpause_with_backdated_window_fails() fail {
  // M-1: lower bound two days back would record the pause as ended then,
  // so the cooldown is already over and a new pause can start at once.
  let s = VaultState { ..state(supply), paused_until: ts + 5 * day }
  let lower = ts - 2 * day
  let tx = Transaction {
    ..transaction.placeholder,
    inputs: [treasury_in(s, treasury_value(2, usdcx_held))],
    outputs: [
      treasury_out(
        VaultState { ..s, paused_until: lower },
        treasury_value(2, usdcx_held),
      ),
    ],
    extra_signatories: [admin_key],
    validity_range: window(lower, ts + 10_000),
  }
  spend(Admin, tx)
}

test admin_with_window_at_limit() {
  let s = state(supply)
  let tx = Transaction {
    ..transaction.placeholder,
    inputs: [treasury_in(s, treasury_value(2, usdcx_held))],
    outputs: [
      treasury_out(
        VaultState { ..s, fee_bps: 50 },
        treasury_value(2, usdcx_held),
      ),
    ],
    extra_signatories: [admin_key],
    validity_range: window(ts, ts + 300_000),
  }
  spend(Admin, tx)
}

test admin_fee_below_new_floor_fails() fail {
  let next = VaultState { ..state(supply), fee_bps: 29 }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

test admin_fee_at_floor() {
  let next = VaultState { ..state(supply), fee_bps: 30 }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

// ---------------------------------------------------------------------------
// ADA as the asset (template ADA_USDCX_V1)

test ada_units_are_lovelace() {
  ada_units(treasury_value(3, usdcx_held)) == 3 * ada
}

test init_with_token_policy_fails() fail {
  init_with(VaultState { ..state(28_000_000), rwa_policy: token_policy })
}

test init_with_token_name_fails() fail {
  init_with(VaultState { ..state(28_000_000), rwa_names: ["TotoSilver1"] })
}

test init_with_extra_name_fails() fail {
  init_with(VaultState { ..state(28_000_000), rwa_names: [#"", "x"] })
}

test init_with_other_unit_fails() fail {
  // 1 lovelace = 1 ADA would overprice the vault a million times.
  init_with(VaultState { ..state(28_000_000), unit_den: 1 })
}

test init_with_scaled_unit_fails() fail {
  init_with(
    VaultState { ..state(28_000_000), unit_num: 2, unit_den: 2_000_000 },
  )
}

test init_without_usdcx_policy_fails() fail {
  init_with(VaultState { ..state(28_000_000), usdcx_policy: #"" })
}

test init_below_min_ada_fails() fail {
  let s = state(28_000_000)
  let tx = init_tx(True, 28_000_000, s)
  expect [o] = tx.outputs
  let small = Output { ..o, value: treasury_value(4, 0) }
  ada_vault.ada_vault.mint(
    seed,
    Init { initial_vt: 28_000_000 },
    own,
    Transaction { ..tx, outputs: [small] },
  )
}

test init_at_min_ada() {
  let s = state(28_000_000)
  let tx = init_tx(True, 28_000_000, s)
  expect [o] = tx.outputs
  let small = Output { ..o, value: treasury_value(5, 0) }
  min_treasury_lovelace == 5 * ada && ada_vault.ada_vault.mint(
    seed,
    Init { initial_vt: 28_000_000 },
    own,
    Transaction { ..tx, outputs: [small] },
  )
}

test admin_cannot_change_unit() fail {
  let next = VaultState { ..state(supply), unit_den: 1 }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

test admin_cannot_take_ada() fail {
  spend(
    Admin,
    admin_tx(state(supply), treasury_value(1, usdcx_held), [admin_key]),
  )
}

test admin_may_add_ada() {
  spend(
    Admin,
    admin_tx(state(supply), treasury_value(3, usdcx_held), [admin_key]),
  )
}

test redeem_taking_ada_fails() fail {
  let burn = 1_000_000
  let gross = redeem_gross(burn)
  let s = state(supply)
  let tx = trade_tx(
    [treasury_in(s, treasury_value(2, usdcx_held))],
    [
      treasury_out(
        VaultState { ..s, vt_supply: supply - burn },
        treasury_value(2, usdcx_held - gross)
          |> assets.add(#"", #"", -1),
      ),
      usdcx_out(s.fee_address, gross / 100),
    ],
    assets.from_asset(own, s.vt_name, -burn),
    [],
  )
  spend(Redeem, tx)
}

// Sell down to the ADA floor: 10 ADA + 2M USDCx, NAV ~2.695M USD, 25% cap
// ~673.8k USD, so selling 5 or 6 ADA (~347.5k / ~417k USD) is inside the cap.
const big_usdcx = 2_000_000_000_000

// 5 ADA at 1% under mid: 344,068.066531 USD -> 344_068_066_532 units (rounded up).
const sell5_min = 344_068_066_532

const sell6_min = 412_881_679_838

fn sell_tx(ada_out: Int, usdcx_out: Int) -> Transaction {
  let s = rb_state(0, 0)
  trade_tx(
    [treasury_in(s, treasury_value(rb_silver, big_usdcx))],
    [
      treasury_out(
        VaultState { ..s, last_rebalance_ms: ts - 10_000 },
        treasury_value(ada_out, usdcx_out),
      ),
    ],
    assets.zero,
    [admin_key],
  )
}

test rebalance_sells_down_to_ada_floor() {
  spend(Rebalance, sell_tx(rb_silver - 5, big_usdcx + sell5_min))
}

test rebalance_selling_below_ada_floor_fails() fail {
  spend(Rebalance, sell_tx(rb_silver - 6, big_usdcx + sell6_min))
}

test rebalance_buying_ada_with_one_lovelace_short_fails() fail {
  // Counterparty delivers 1 lovelace less than the 2 ADA the price was set for.
  let s = rb_state(0, 0)
  let v_out = treasury_value(rb_silver + 2, rb_usdcx - buy2_max)
    |> assets.add(#"", #"", -1)
  let tx = trade_tx(
    [treasury_in(s, treasury_value(rb_silver, rb_usdcx))],
    [treasury_out(VaultState { ..s, last_rebalance_ms: ts - 10_000 }, v_out)],
    assets.zero,
    [admin_key],
  )
  spend(Rebalance, tx)
}

test rebalance_with_token_instead_of_ada_fails() fail {
  // Counterparty pays with a token instead of ADA.
  let s = rb_state(0, 0)
  let v_out = treasury_value(rb_silver, rb_usdcx - buy2_max)
    |> assets.add(token_policy, "Other", 2)
  let tx = trade_tx(
    [treasury_in(s, treasury_value(rb_silver, rb_usdcx))],
    [treasury_out(VaultState { ..s, last_rebalance_ms: ts - 10_000 }, v_out)],
    assets.zero,
    [admin_key],
  )
  spend(Rebalance, tx)
}

test rebalance_selling_one_unit_under_floor_price_fails() fail {
  spend(Rebalance, sell_tx(rb_silver - 5, big_usdcx + sell5_min - 1))
}
