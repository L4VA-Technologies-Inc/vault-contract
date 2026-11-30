use aiken/collection/dict
use aiken/interval.{Finite, Interval, IntervalBound}
use aiken/math/rational
use cardano/address.{Address, Script, VerificationKey}
use cardano/assets.{Value}
use cardano/transaction.{
  InlineDatum, Input, NoDatum, Output, OutputReference, Transaction, Withdraw,
}
use liquid_vault.{Admin, Buy, Init, Redeem, Trade, VaultState, state_name}
use pilot/pyth_price.{PriceRules}
use pilot/testkit
use pyth.{Governance, Pyth}

// ---------------------------------------------------------------------------
// Fixtures

const own = #"0000000000000000000000000000000000000000000000000000000a"

const pyth_id = #"c935c937d0deda8975142c7b77aeef8f8cd48791e89a8ca7a0edc154"

const pyth_withdraw = #"00000000000000000000000000000000000000000000000000000001"

const silver = #"8d9cd65c4555e4224ed276af47be7785ae8056b4436aac4ef69ef669"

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
    silver_policy: silver,
    oz_num: 1,
    oz_den: 1,
    usdcx_policy: usdcx,
    usdcx_name,
    xag_feed: 1,
    rules: rules(),
    fee_bps: 100,
    fee_address: key_addr(#"fee0"),
    paused_until: 0,
  }
}

fn treasury_value(silver_units: Int, usdcx_units: Int) -> Value {
  assets.from_lovelace(5_000_000)
    |> assets.add(own, state_name, 1)
    |> assets.add(silver, "TotoSilver1", silver_units)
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
  let st =
    Pyth {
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
    inputs: inputs,
    reference_inputs: [pyth_state_input()],
    outputs: outputs,
    mint: mint,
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
      treasury_out(VaultState { ..s_in, vt_supply: s_in.vt_supply + minted }, v_out),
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
  liquid_vault.liquid_vault.spend(seed, Some(s), action, treasury_ref, tx)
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
  liquid_vault.liquid_vault.mint(seed, Trade, own, tx)
}

test buy_minting_one_extra_vt_fails() fail {
  let deposit = 100_000_000
  spend(Buy, buy_tx(deposit, expected_vt(deposit) + 1, deposit / 100, state(supply)))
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
  let tx =
    Transaction {
      ..buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply)),
      validity_range: window(ts + 200_000, ts + 210_000),
    }
  spend(Buy, tx)
}

test buy_without_pyth_fails() fail {
  let deposit = 100_000_000
  let tx =
    Transaction {
      ..buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply)),
      redeemers: [],
    }
  spend(Buy, tx)
}

test buy_taking_silver_out_fails() fail {
  let deposit = 100_000_000
  let vt = expected_vt(deposit)
  let s = state(supply)
  let tx =
    trade_tx(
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
  let tx =
    trade_tx(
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
  let stray =
    Input {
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

fn admin_tx(next: VaultState, v_out: Value, signers: List<ByteArray>) -> Transaction {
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
  let next =
    VaultState { ..state(supply), paused_until: ts + 3 * 86_400_000, fee_bps: 50 }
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
  let next =
    VaultState {
      ..state(supply),
      rules: PriceRules { ..rules(), pyth_id: #"bad0" },
    }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

test admin_cannot_loosen_price_age_beyond_cap() fail {
  let next =
    VaultState {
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
  let tx =
    Transaction {
      ..transaction.placeholder,
      mint: assets.from_asset(own, "TSLVRL", 10),
    }
  liquid_vault.liquid_vault.mint(seed, Trade, own, tx)
}

test trade_cannot_mint_state_nft() fail {
  let deposit = 100_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  liquid_vault.liquid_vault.mint(
    seed,
    Trade,
    own,
    Transaction { ..tx, mint: assets.add(tx.mint, own, state_name, 1) },
  )
}

fn init_tx(with_seed: Bool, initial: Int, s: VaultState) -> Transaction {
  let seed_input =
    Input {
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
        value: assets.from_lovelace(5_000_000)
          |> assets.add(own, state_name, 1)
          |> assets.add(silver, "TotoSilver1", 28),
        datum: InlineDatum(s),
        reference_script: None,
      },
    ],
    mint: assets.from_asset(own, state_name, 1)
      |> assets.add(own, s.vt_name, initial),
  }
}

test init_mints_state_and_initial_vt() {
  liquid_vault.liquid_vault.mint(
    seed,
    Init { initial_vt: 28_000_000 },
    own,
    init_tx(True, 28_000_000, state(28_000_000)),
  )
}

test init_without_seed_fails() fail {
  liquid_vault.liquid_vault.mint(
    seed,
    Init { initial_vt: 28_000_000 },
    own,
    init_tx(False, 28_000_000, state(28_000_000)),
  )
}

test init_supply_mismatch_fails() fail {
  liquid_vault.liquid_vault.mint(
    seed,
    Init { initial_vt: 28_000_000 },
    own,
    init_tx(True, 28_000_000, state(1)),
  )
}

test init_with_loose_price_rules_fails() fail {
  let s =
    VaultState {
      ..state(28_000_000),
      rules: PriceRules { ..rules(), max_validity_ms: 86_400_000 },
    }
  liquid_vault.liquid_vault.mint(
    seed,
    Init { initial_vt: 28_000_000 },
    own,
    init_tx(True, 28_000_000, s),
  )
}

test silver_units_counts_all_names() {
  let v =
    assets.from_asset(silver, "a", 2)
      |> assets.add(silver, "b", 3)
      |> assets.add(usdcx, usdcx_name, 9)
  liquid_vault.silver_units(v, silver) == 5 && dict.size(
    assets.tokens(v, silver),
  ) == 2
}

// ---------------------------------------------------------------------------
// Hardening (review 2026-11-30)

fn init_with(s: VaultState) -> Bool {
  liquid_vault.liquid_vault.mint(
    seed,
    Init { initial_vt: s.vt_supply },
    own,
    init_tx(True, s.vt_supply, s),
  )
}

test init_shared_silver_and_usdcx_policy_fails() fail {
  init_with(VaultState { ..state(28_000_000), usdcx_policy: silver })
}

test init_ada_as_silver_fails() fail {
  init_with(VaultState { ..state(28_000_000), silver_policy: #"" })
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
  let next =
    VaultState {
      ..state(supply),
      rules: PriceRules { ..rules(), reject_closed_market: False },
    }
  spend(Admin, admin_tx(next, treasury_value(2, usdcx_held), [admin_key]))
}

test admin_can_switch_on_closed_market_guard() {
  let loose =
    VaultState {
      ..state(supply),
      rules: PriceRules { ..rules(), reject_closed_market: False },
    }
  let tx =
    Transaction {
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
  let redeemer: Data = [testkit.message(ts, [testkit.feed(1, btc_raw, -8, band_conf, ts)])]
  Transaction { ..tx, redeemers: [Pair(Withdraw(Script(pyth_withdraw)), redeemer)] }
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
  spend(Buy, banded_tx(buy_tx(deposit, vt_at_raw(deposit, btc_raw), deposit / 100, state(supply))))
}

test redeem_is_priced_at_bottom_of_band() {
  let burn = 1_000_000
  let gross =
    pyth_price.value_for_redeem(burn, nav_at_raw(btc_raw - band_conf), supply)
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
      treasury_out(VaultState { ..s, paused_until: next }, treasury_value(2, usdcx_held)),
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
