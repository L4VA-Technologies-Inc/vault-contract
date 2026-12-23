//// Unit tests of basket_vault.ak (template V6). Basket: fGLD (1 token = 1 g,
//// feed XAU/USD) + ADA + USDCx. Expected amounts are computed with the same
//// library functions the validators use; boundary tests check one unit
//// either side.

use aiken/interval.{Finite, Interval, IntervalBound}
use aiken/math/rational.{Rational}
use basket/basket.{
  BasketAsset, BasketConfig, BasketState, Buy, Init, RebalanceAction, Redeem,
  RedeemInKind, Trade, UseAdmin, UseRebalance, UseTrade, state_name,
}
use basket/limits.{RebalanceRules, fee_of}
use basket_vault
use cardano/address.{Address, Script, VerificationKey}
use cardano/assets.{Value}
use cardano/certificate.{RegisterCredential, UnregisterCredential}
use cardano/transaction.{
  InlineDatum, Input, NoDatum, Output, OutputReference, Transaction, Withdraw,
}
use pilot/pyth_price
use pilot/testkit
use pyth.{Governance, Pyth}

// ---------------------------------------------------------------------------
// Fixtures

const own = #"0000000000000000000000000000000000000000000000000000000a"

const treasury_hash =
  #"0000000000000000000000000000000000000000000000000000000b"

const trade_hash = #"00000000000000000000000000000000000000000000000000000001"

const rebalance_hash =
  #"00000000000000000000000000000000000000000000000000000002"

const admin_hash = #"00000000000000000000000000000000000000000000000000000003"

const pyth_id = #"c935c937d0deda8975142c7b77aeef8f8cd48791e89a8ca7a0edc154"

const pyth_withdraw =
  #"00000000000000000000000000000000000000000000000000000009"

const gold_policy = #"8d9cd65c4555e4224ed276af47be7785ae8056b4436aac4ef69ef669"

const gold_name = "fGLD"

const usdcx = #"1f3aec8bfe7ea4fe14c5f121e2a92e301afe414147860d557cac7e34"

const usdcx_name = #"5553444378"

const admin_key = #"aaaa"

const approver_key = #"a22a"

const seed = OutputReference { transaction_id: #"5eed", output_index: 0 }

const treasury_ref = OutputReference { transaction_id: #"7e", output_index: 0 }

const ts = 1797868680000

// XAU/USD 3630.005 (exp -3), ADA/USD 0.12591105 (exp -8).
const xau_raw = 3_630_005

const ada_raw = 12_591_105

const supply = 1_000_000_000

// Holdings: 100 g gold, 50,000 ADA, 10,000 USDCx.
const gold_held = 100

const ada_held = 50_000_000_000

const usdcx_held = 10_000_000_000

fn gold() -> BasketAsset {
  BasketAsset {
    policy: gold_policy,
    name: gold_name,
    feed: 346,
    unit_num: 10_000,
    unit_den: 311_035,
    reject_closed_market: True,
  }
}

fn ada() -> BasketAsset {
  BasketAsset {
    policy: #"",
    name: #"",
    feed: 16,
    unit_num: 1,
    unit_den: 1_000_000,
    reject_closed_market: False,
  }
}

fn config() -> BasketConfig {
  BasketConfig {
    assets: [gold(), ada()],
    usdcx_policy: usdcx,
    usdcx_name,
    usdcx_feed: 7,
    pyth_id,
    vt_name: "TBSKT",
    trade: trade_hash,
    rebalance: rebalance_hash,
    admin_logic: admin_hash,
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

fn state(s: Int) -> BasketState {
  BasketState {
    config: config(),
    admin: admin_key,
    approver: approver_key,
    vt_supply: s,
    fee_bps: 100,
    fee_address: key_addr(#"fee0"),
    paused_until: 0,
    max_age_ms: 60_000,
    max_validity_ms: 300_000,
    rebalance: rb_rules(),
    max_weights: [6_000, 7_000],
    last_rebalance_ms: 0,
  }
}

fn script_addr() -> Address {
  Address { payment_credential: Script(treasury_hash), stake_credential: None }
}

fn key_addr(k: ByteArray) -> Address {
  Address { payment_credential: VerificationKey(k), stake_credential: None }
}

fn value(g: Int, lovelace: Int, u: Int) -> Value {
  assets.from_lovelace(lovelace)
    |> assets.add(own, state_name, 1)
    |> assets.add(gold_policy, gold_name, g)
    |> assets.add(usdcx, usdcx_name, u)
}

fn held() -> Value {
  value(gold_held, ada_held, usdcx_held)
}

fn treasury_in(s: BasketState, v: Value) -> Input {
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

fn treasury_out(s: BasketState, v: Value) -> Output {
  Output {
    address: script_addr(),
    value: v,
    datum: InlineDatum(s),
    reference_script: None,
  }
}

/// USDCx to an address, tagged as this vault's fee.
fn usdcx_out(addr: Address, q: Int) -> Output {
  let tag: Data = own
  Output {
    address: addr,
    value: assets.from_lovelace(1_500_000) |> assets.add(usdcx, usdcx_name, q),
    datum: InlineDatum(tag),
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

fn feeds(xau_conf: Int, ada_conf: Int, xau_session: Int) {
  [
    testkit.TestFeed {
      ..testkit.feed(346, xau_raw, -3, xau_conf, ts),
      session: xau_session,
    },
    testkit.feed(16, ada_raw, -8, ada_conf, ts),
    testkit.feed(7, 100_000_000, -8, 10_000, ts),
  ]
}

fn update(xau_conf: Int, ada_conf: Int, xau_session: Int) -> Data {
  let d: Data = [testkit.message(ts, feeds(xau_conf, ada_conf, xau_session))]
  d
}

/// A tx with the Pyth update and the zero withdrawal of `logic`.
fn tx_with(
  logic: ByteArray,
  inputs: List<Input>,
  outputs: List<Output>,
  mint: Value,
  signers: List<ByteArray>,
) -> Transaction {
  Transaction {
    ..transaction.placeholder,
    inputs,
    reference_inputs: [pyth_state_input()],
    outputs,
    mint,
    redeemers: [Pair(Withdraw(Script(pyth_withdraw)), update(1, 1, 0))],
    withdrawals: [Pair(Script(logic), 0), Pair(Script(pyth_withdraw), 0)],
    validity_range: window(ts - 10_000, ts + 10_000),
    extra_signatories: signers,
  }
}

fn with_band(tx: Transaction) -> Transaction {
  // 0.1% confidence on both feeds.
  Transaction {
    ..tx,
    redeemers: [Pair(Withdraw(Script(pyth_withdraw)), update(3_630, 12_591, 0))],
  }
}

fn px_xau(raw: Int) -> Rational {
  expect Some(p) = rational.new(raw, 1_000)
  p
}

fn px_ada(raw: Int) -> Rational {
  expect Some(p) = rational.new(raw, 100_000_000)
  p
}

fn nav_at(v: Value, xau: Rational, a: Rational) -> Rational {
  rational.add(
    basket.usd(basket.usdcx_of(v, config())),
    rational.add(
      basket.value_usd(basket.units_of(v, gold()), gold(), xau),
      basket.value_usd(basket.units_of(v, ada()), ada(), a),
    ),
  )
}

// The default update has the smallest band (confidence 1, zero is rejected).
fn nav_high() -> Rational {
  nav_at(held(), px_xau(xau_raw + 1), px_ada(ada_raw + 1))
}

fn nav_low() -> Rational {
  nav_at(held(), px_xau(xau_raw - 1), px_ada(ada_raw - 1))
}

fn trade(action, tx: Transaction) -> Bool {
  basket_vault.trade.withdraw(own, action, Script(trade_hash), tx)
}

fn rebalance(index: Int, tx: Transaction) -> Bool {
  basket_vault.rebalance.withdraw(
    own,
    RebalanceAction { index },
    Script(rebalance_hash),
    tx,
  )
}

fn admin(tx: Transaction) -> Bool {
  let d: Data = Void
  basket_vault.admin.withdraw(own, d, Script(admin_hash), tx)
}

fn treasury(action, tx: Transaction) -> Bool {
  expect Some(input) = transaction.find_input(tx.inputs, treasury_ref)
  expect InlineDatum(raw) = input.output.datum
  expect s: BasketState = raw
  basket_vault.treasury.spend(own, Some(s), action, treasury_ref, tx)
}

// ---------------------------------------------------------------------------
// Buy

fn expected_vt(deposit: Int) -> Int {
  pyth_price.vt_for_deposit(basket.usd(deposit), nav_high(), supply)
}

fn buy_tx(deposit: Int, minted: Int, fee: Int, s: BasketState) -> Transaction {
  tx_with(
    trade_hash,
    [treasury_in(s, held())],
    [
      treasury_out(
        BasketState { ..s, vt_supply: s.vt_supply + minted },
        value(gold_held, ada_held, usdcx_held + deposit),
      ),
      usdcx_out(s.fee_address, fee),
    ],
    assets.from_asset(own, s.config.vt_name, minted),
    [],
  )
}

test buy_mints_pro_rata_vt() {
  let deposit = 1_000_000_000
  let vt = expected_vt(deposit)
  vt > 0 && trade(Buy, buy_tx(deposit, vt, deposit / 100, state(supply)))
}

test buy_one_vt_too_many_fails() fail {
  let deposit = 1_000_000_000
  trade(
    Buy,
    buy_tx(deposit, expected_vt(deposit) + 1, deposit / 100, state(supply)),
  )
}

test buy_without_fee_fails() fail {
  let deposit = 1_000_000_000
  trade(Buy, buy_tx(deposit, expected_vt(deposit), 0, state(supply)))
}

test buy_when_paused_fails() fail {
  let deposit = 1_000_000_000
  let s = BasketState { ..state(supply), paused_until: ts + 3_600_000 }
  trade(Buy, buy_tx(deposit, expected_vt(deposit), deposit / 100, s))
}

test buy_priced_at_top_of_every_band() {
  let deposit = 1_000_000_000
  let nav_top = nav_at(
    held(),
    px_xau(xau_raw + 3_630),
    px_ada(ada_raw + 12_591),
  )
  let vt = pyth_price.vt_for_deposit(basket.usd(deposit), nav_top, supply)
  vt < expected_vt(deposit) && trade(
    Buy,
    with_band(buy_tx(deposit, vt, deposit / 100, state(supply))),
  )
}

test buy_at_mid_with_band_fails() fail {
  let deposit = 1_000_000_000
  trade(
    Buy,
    with_band(
      buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply)),
    ),
  )
}

test buy_with_gold_market_closed_fails() fail {
  let deposit = 1_000_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  trade(
    Buy,
    Transaction {
      ..tx,
      redeemers: [Pair(Withdraw(Script(pyth_withdraw)), update(1, 1, 4))],
    },
  )
}

test buy_with_one_feed_missing_fails() fail {
  let deposit = 1_000_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  let only_ada: Data = [
    testkit.message(
      ts,
      [
        testkit.feed(16, ada_raw, -8, 1, ts),
        testkit.feed(7, 100_000_000, -8, 10_000, ts),
      ],
    ),
  ]
  trade(
    Buy,
    Transaction {
      ..tx,
      redeemers: [Pair(Withdraw(Script(pyth_withdraw)), only_ada)],
    },
  )
}

test buy_taking_gold_out_fails() fail {
  let deposit = 1_000_000_000
  let vt = expected_vt(deposit)
  let s = state(supply)
  let tx = tx_with(
    trade_hash,
    [treasury_in(s, held())],
    [
      treasury_out(
        BasketState { ..s, vt_supply: supply + vt },
        value(gold_held - 1, ada_held, usdcx_held + deposit),
      ),
      usdcx_out(s.fee_address, deposit / 100),
    ],
    assets.from_asset(own, s.config.vt_name, vt),
    [],
  )
  trade(Buy, tx)
}

test buy_taking_ada_out_fails() fail {
  let deposit = 1_000_000_000
  let vt = expected_vt(deposit)
  let s = state(supply)
  let tx = tx_with(
    trade_hash,
    [treasury_in(s, held())],
    [
      treasury_out(
        BasketState { ..s, vt_supply: supply + vt },
        value(gold_held, ada_held - 1, usdcx_held + deposit),
      ),
      usdcx_out(s.fee_address, deposit / 100),
    ],
    assets.from_asset(own, s.config.vt_name, vt),
    [],
  )
  trade(Buy, tx)
}

test buy_changing_config_fails() fail {
  let deposit = 1_000_000_000
  let vt = expected_vt(deposit)
  let s = state(supply)
  let evil = BasketConfig { ..config(), trade: #"ee" }
  let tx = tx_with(
    trade_hash,
    [treasury_in(s, held())],
    [
      treasury_out(
        BasketState { ..s, vt_supply: supply + vt, config: evil },
        value(gold_held, ada_held, usdcx_held + deposit),
      ),
      usdcx_out(s.fee_address, deposit / 100),
    ],
    assets.from_asset(own, s.config.vt_name, vt),
    [],
  )
  trade(Buy, tx)
}

test buy_with_stray_input_at_treasury_fails() fail {
  let deposit = 1_000_000_000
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
  trade(Buy, Transaction { ..tx, inputs: [stray, ..tx.inputs] })
}

// ---------------------------------------------------------------------------
// Redeem

fn redeem_gross(burn: Int) -> Int {
  pyth_price.value_for_redeem(burn, nav_low(), supply)
    |> pyth_price.usd_to_stable_units(6)
}

fn redeem_tx(burn: Int, released: Int, fee: Int) -> Transaction {
  let s = state(supply)
  tx_with(
    trade_hash,
    [treasury_in(s, held())],
    [
      treasury_out(
        BasketState { ..s, vt_supply: supply - burn },
        value(gold_held, ada_held, usdcx_held - released),
      ),
      usdcx_out(s.fee_address, fee),
      usdcx_out(key_addr(#"05e7"), released - fee),
    ],
    assets.from_asset(own, s.config.vt_name, -burn),
    [],
  )
}

test redeem_pays_pro_rata() {
  let burn = 10_000_000
  let gross = redeem_gross(burn)
  gross > 0 && trade(Redeem, redeem_tx(burn, gross, fee_of(gross, 100)))
}

test redeem_one_unit_more_fails() fail {
  let burn = 10_000_000
  let gross = redeem_gross(burn)
  trade(Redeem, redeem_tx(burn, gross + 1, fee_of(gross + 1, 100)))
}

test redeem_beyond_usdcx_fails() fail {
  // 50% of supply is worth ~14k USD; the treasury holds 10k USDCx.
  let burn = 500_000_000
  let gross = redeem_gross(burn)
  trade(Redeem, redeem_tx(burn, gross, fee_of(gross, 100)))
}

test redeem_at_mid_with_band_fails() fail {
  let burn = 10_000_000
  let gross = redeem_gross(burn)
  trade(Redeem, with_band(redeem_tx(burn, gross, fee_of(gross, 100))))
}

test redeem_priced_at_bottom_of_band() {
  let burn = 10_000_000
  let nav_bottom = nav_at(
    held(),
    px_xau(xau_raw - 3_630),
    px_ada(ada_raw - 12_591),
  )
  let gross = pyth_price.value_for_redeem(burn, nav_bottom, supply)
    |> pyth_price.usd_to_stable_units(6)
  trade(Redeem, with_band(redeem_tx(burn, gross, fee_of(gross, 100))))
}

// ---------------------------------------------------------------------------
// Mint policy and treasury routing

test mint_trade_next_to_trade_script() {
  let deposit = 1_000_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  basket_vault.mint.mint(seed, Trade, own, tx)
}

test mint_trade_without_trade_script_fails() fail {
  let deposit = 1_000_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  basket_vault.mint.mint(
    seed,
    Trade,
    own,
    Transaction { ..tx, withdrawals: [Pair(Script(admin_hash), 0)] },
  )
}

test mint_trade_cannot_mint_state_nft() fail {
  let deposit = 1_000_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  basket_vault.mint.mint(
    seed,
    Trade,
    own,
    Transaction { ..tx, mint: assets.add(tx.mint, own, state_name, 1) },
  )
}

test treasury_moves_next_to_named_script() {
  let deposit = 1_000_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  treasury(UseTrade, tx)
}

test treasury_named_script_missing_fails() fail {
  // Redeemer names the rebalance script, the tx runs only trade.
  let deposit = 1_000_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  treasury(UseRebalance, tx)
}

test treasury_without_any_logic_fails() fail {
  let deposit = 1_000_000_000
  let tx = buy_tx(deposit, expected_vt(deposit), deposit / 100, state(supply))
  treasury(UseTrade, Transaction { ..tx, withdrawals: [] })
}

test stray_utxo_spendable_by_its_datum_key() {
  let stray_ref = OutputReference { transaction_id: #"99", output_index: 1 }
  let s = BasketState { ..state(supply), admin: #"5e4d" }
  let tx = Transaction {
    ..transaction.placeholder,
    inputs: [
      Input {
        output_reference: stray_ref,
        output: Output {
          address: script_addr(),
          value: assets.from_lovelace(2_000_000),
          datum: InlineDatum(s),
          reference_script: None,
        },
      },
    ],
    extra_signatories: [#"5e4d"],
  }
  basket_vault.treasury.spend(own, Some(s), UseAdmin, stray_ref, tx)
}

test logic_scripts_allow_only_registration() {
  let reg = RegisterCredential {
    credential: Script(trade_hash),
    deposit: Never,
  }
  basket_vault.trade.publish(own, Void, reg, transaction.placeholder)
}

test logic_scripts_refuse_deregistration() fail {
  let unreg = UnregisterCredential {
    credential: Script(trade_hash),
    refund: Never,
  }
  basket_vault.trade.publish(own, Void, unreg, transaction.placeholder)
}

// ---------------------------------------------------------------------------
// Init

fn init_tx(
  with_seed: Bool,
  initial: Int,
  s: BasketState,
  v: Value,
) -> Transaction {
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
        value: v,
        datum: InlineDatum(s),
        reference_script: None,
      },
    ],
    mint: assets.from_asset(own, state_name, 1)
      |> assets.add(own, s.config.vt_name, initial),
    extra_signatories: [admin_key, approver_key],
  }
}

fn init_with(s: BasketState) -> Bool {
  basket_vault.mint.mint(
    seed,
    Init { initial_vt: s.vt_supply },
    own,
    init_tx(True, s.vt_supply, s, held()),
  )
}

fn with_config(c: BasketConfig) -> BasketState {
  BasketState { ..state(supply), config: c }
}

test init_creates_the_basket() {
  init_with(state(supply))
}

test init_without_seed_fails() fail {
  basket_vault.mint.mint(
    seed,
    Init { initial_vt: supply },
    own,
    init_tx(False, supply, state(supply), held()),
  )
}

test init_supply_mismatch_fails() fail {
  basket_vault.mint.mint(
    seed,
    Init { initial_vt: supply },
    own,
    init_tx(True, supply, state(1), held()),
  )
}

test init_without_assets_fails() fail {
  init_with(with_config(BasketConfig { ..config(), assets: [] }))
}

test init_too_many_assets_fails() fail {
  let a = gold()
  let many = [
    a,
    BasketAsset { ..a, name: "a" },
    BasketAsset { ..a, name: "b" },
    BasketAsset { ..a, name: "c" },
    BasketAsset { ..a, name: "d" },
    BasketAsset { ..a, name: "e" },
  ]
  init_with(
    BasketState {
      ..with_config(BasketConfig { ..config(), assets: many }),
      max_weights: [1, 1, 1, 1, 1, 1],
    },
  )
}

test init_duplicate_asset_fails() fail {
  init_with(
    BasketState {
      ..with_config(BasketConfig { ..config(), assets: [gold(), gold()] }),
      max_weights: [5_000, 5_000],
    },
  )
}

test init_usdcx_as_asset_fails() fail {
  let fake = BasketAsset { ..gold(), policy: usdcx, name: usdcx_name }
  init_with(with_config(BasketConfig { ..config(), assets: [fake, ada()] }))
}

test init_ada_with_wrong_unit_fails() fail {
  let bad = BasketAsset { ..ada(), unit_den: 1 }
  init_with(with_config(BasketConfig { ..config(), assets: [gold(), bad] }))
}

test init_ada_with_name_fails() fail {
  let bad = BasketAsset { ..ada(), name: "x" }
  init_with(with_config(BasketConfig { ..config(), assets: [gold(), bad] }))
}

test init_same_logic_script_twice_fails() fail {
  init_with(with_config(BasketConfig { ..config(), rebalance: trade_hash }))
}

test init_weights_not_one_per_asset_fails() fail {
  init_with(BasketState { ..state(supply), max_weights: [5_000] })
}

test init_weight_above_100pct_fails() fail {
  init_with(BasketState { ..state(supply), max_weights: [5_000, 10_001] })
}

test init_fee_below_floor_fails() fail {
  init_with(BasketState { ..state(supply), fee_bps: 29 })
}

test init_fee_to_treasury_fails() fail {
  init_with(BasketState { ..state(supply), fee_address: script_addr() })
}

test init_with_loose_rebalance_rules_fails() fail {
  init_with(
    BasketState {
      ..state(supply),
      rebalance: RebalanceRules { ..rb_rules(), max_trade_bps: 6_000 },
    },
  )
}

test init_with_ada_below_floor_fails() fail {
  basket_vault.mint.mint(
    seed,
    Init { initial_vt: supply },
    own,
    init_tx(True, supply, state(supply), value(gold_held, 4_000_000, 0)),
  )
}

test init_with_clock_set_fails() fail {
  init_with(BasketState { ..state(supply), last_rebalance_ms: 5 })
}

test init_gold_only_basket() {
  let s = BasketState {
    ..with_config(BasketConfig { ..config(), assets: [gold()] }),
    max_weights: [9_000],
  }
  basket_vault.mint.mint(
    seed,
    Init { initial_vt: supply },
    own,
    init_tx(True, supply, s, value(gold_held, 2_000_000, 0)),
  )
}

// ---------------------------------------------------------------------------
// Rebalance

fn rb_state(last: Int, paused: Int) -> BasketState {
  BasketState { ..state(supply), last_rebalance_ms: last, paused_until: paused }
}

fn rb_tx_from(
  s: BasketState,
  v_in: Value,
  v_out: Value,
  signers: List<ByteArray>,
) -> Transaction {
  tx_with(
    rebalance_hash,
    [treasury_in(s, v_in)],
    [treasury_out(BasketState { ..s, last_rebalance_ms: ts - 10_000 }, v_out)],
    assets.zero,
    signers,
  )
}

fn rb_tx(v_out: Value) -> Transaction {
  rb_tx_from(rb_state(0, 0), held(), v_out, [admin_key, approver_key])
}

fn units_floor(r: Rational) -> Int {
  rational.mul(r, rational.from_int(1_000_000)) |> rational.floor
}

fn units_ceil(r: Rational) -> Int {
  rational.mul(r, rational.from_int(1_000_000)) |> rational.ceil
}

fn gold_usd(g: Int) -> Rational {
  basket.value_usd(g, gold(), px_xau(xau_raw))
}

fn ada_usd(lovelace: Int) -> Rational {
  basket.value_usd(lovelace, ada(), px_ada(ada_raw))
}

// Vault buys 10 g of gold: pays at most mid + 1%.
fn buy_gold_max() -> Int {
  units_floor(basket.times_bps(gold_usd(10), 10_100))
}

// Vault sells 10 g: receives at least mid - 1%.
fn sell_gold_min() -> Int {
  units_ceil(basket.times_bps(gold_usd(10), 9_900))
}

test rebalance_buys_gold_within_slippage() {
  rebalance(
    0,
    rb_tx(value(gold_held + 10, ada_held, usdcx_held - buy_gold_max())),
  )
}

test rebalance_buying_gold_above_slippage_fails() fail {
  rebalance(
    0,
    rb_tx(value(gold_held + 10, ada_held, usdcx_held - buy_gold_max() - 1)),
  )
}

test rebalance_sells_gold_within_slippage() {
  rebalance(
    0,
    rb_tx(value(gold_held - 10, ada_held, usdcx_held + sell_gold_min())),
  )
}

test rebalance_selling_gold_below_slippage_fails() fail {
  rebalance(
    0,
    rb_tx(value(gold_held - 10, ada_held, usdcx_held + sell_gold_min() - 1)),
  )
}

test rebalance_sells_ada_within_slippage() {
  let sold = 5_000_000_000
  let min = units_ceil(basket.times_bps(ada_usd(sold), 9_900))
  rebalance(1, rb_tx(value(gold_held, ada_held - sold, usdcx_held + min)))
}

test rebalance_buys_ada_within_slippage() {
  let bought = 5_000_000_000
  let max = units_floor(basket.times_bps(ada_usd(bought), 10_100))
  rebalance(1, rb_tx(value(gold_held, ada_held + bought, usdcx_held - max)))
}

test rebalance_with_wrong_index_fails() fail {
  // ADA trade under the gold index: gold does not move.
  let sold = 5_000_000_000
  let min = units_ceil(basket.times_bps(ada_usd(sold), 9_900))
  rebalance(0, rb_tx(value(gold_held, ada_held - sold, usdcx_held + min)))
}

test rebalance_moving_two_assets_fails() fail {
  // Sells gold, and ADA leaves too.
  rebalance(
    0,
    rb_tx(
      value(gold_held - 10, ada_held - 1_000_000, usdcx_held + sell_gold_min()),
    ),
  )
}

test rebalance_index_out_of_range_fails() fail {
  rebalance(
    2,
    rb_tx(value(gold_held - 10, ada_held, usdcx_held + sell_gold_min())),
  )
}

test rebalance_without_admin_fails() fail {
  rebalance(
    0,
    rb_tx_from(
      rb_state(0, 0),
      held(),
      value(gold_held - 10, ada_held, usdcx_held + sell_gold_min()),
      [],
    ),
  )
}

test rebalance_while_paused_fails() fail {
  rebalance(
    0,
    rb_tx_from(
      rb_state(0, ts + 86_400_000),
      held(),
      value(gold_held - 10, ada_held, usdcx_held + sell_gold_min()),
      [admin_key, approver_key],
    ),
  )
}

test rebalance_within_gap_fails() fail {
  rebalance(
    0,
    rb_tx_from(
      rb_state(ts - 3_600_000, 0),
      held(),
      value(gold_held - 10, ada_held, usdcx_held + sell_gold_min()),
      [admin_key, approver_key],
    ),
  )
}

test rebalance_above_size_cap_fails() fail {
  // 25% of ~28k USD NAV ~ 7k USD; 70 g of gold ~ 8.2k USD.
  let min = units_ceil(basket.times_bps(gold_usd(70), 9_900))
  rebalance(0, rb_tx(value(gold_held - 70, ada_held, usdcx_held + min)))
}

test rebalance_breaking_usdcx_reserve_fails() fail {
  // 3k USDCx: buying 10 g (~1.17k USD) leaves ~1.8k, below 10% of NAV (~2.1k).
  let v_in = value(gold_held, ada_held, 3_000_000_000)
  let v_out = value(gold_held + 10, ada_held, 3_000_000_000 - buy_gold_max())
  rebalance(
    0,
    rb_tx_from(rb_state(0, 0), v_in, v_out, [admin_key, approver_key]),
  )
}

test rebalance_above_weight_cap_fails() fail {
  // ADA cap 7000 bps -> lowered to 3000: buying more ADA from ~22.5% to ~31% fails.
  let s = BasketState { ..rb_state(0, 0), max_weights: [6_000, 3_000] }
  let bought = 20_000_000_000
  let max = units_floor(basket.times_bps(ada_usd(bought), 10_100))
  rebalance(
    1,
    rb_tx_from(
      s,
      held(),
      value(gold_held, ada_held + bought, usdcx_held - max),
      [admin_key, approver_key],
    ),
  )
}

test rebalance_within_weight_cap() {
  let s = BasketState { ..rb_state(0, 0), max_weights: [6_000, 3_500] }
  let bought = 20_000_000_000
  let max = units_floor(basket.times_bps(ada_usd(bought), 10_100))
  rebalance(
    1,
    rb_tx_from(
      s,
      held(),
      value(gold_held, ada_held + bought, usdcx_held - max),
      [admin_key, approver_key],
    ),
  )
}

test rebalance_selling_ada_below_floor_fails() fail {
  // 10 ADA in the treasury, sell 6: 4 ADA left < 5 ADA floor.
  let v_in = value(gold_held, 10_000_000, usdcx_held)
  let min = units_ceil(basket.times_bps(ada_usd(6_000_000), 9_900))
  let v_out = value(gold_held, 4_000_000, usdcx_held + min)
  rebalance(
    1,
    rb_tx_from(rb_state(0, 0), v_in, v_out, [admin_key, approver_key]),
  )
}

test rebalance_selling_ada_down_to_floor() {
  let v_in = value(gold_held, 10_000_000, usdcx_held)
  let min = units_ceil(basket.times_bps(ada_usd(5_000_000), 9_900))
  let v_out = value(gold_held, 5_000_000, usdcx_held + min)
  rebalance(
    1,
    rb_tx_from(rb_state(0, 0), v_in, v_out, [admin_key, approver_key]),
  )
}

test rebalance_gold_trade_taking_ada_fails() fail {
  // Gold trade, and 1 lovelace of the vault's ADA leaves.
  rebalance(
    0,
    rb_tx(value(gold_held - 10, ada_held - 1, usdcx_held + sell_gold_min())),
  )
}

test rebalance_with_foreign_token_fails() fail {
  let v_out = value(gold_held, ada_held, usdcx_held - buy_gold_max())
    |> assets.add(#"bad5", "Fake", 10)
  rebalance(0, rb_tx(v_out))
}

test rebalance_minting_vt_fails() fail {
  let tx = rb_tx(value(gold_held - 10, ada_held, usdcx_held + sell_gold_min()))
  rebalance(0, Transaction { ..tx, mint: assets.from_asset(own, "TBSKT", 1) })
}

test rebalance_changing_fee_fails() fail {
  let s = rb_state(0, 0)
  let tx = tx_with(
    rebalance_hash,
    [treasury_in(s, held())],
    [
      treasury_out(
        BasketState { ..s, last_rebalance_ms: ts - 10_000, fee_bps: 500 },
        value(gold_held - 10, ada_held, usdcx_held + sell_gold_min()),
      ),
    ],
    assets.zero,
    [admin_key, approver_key],
  )
  rebalance(0, tx)
}

test rebalance_with_gold_market_closed_fails() fail {
  let tx = rb_tx(value(gold_held - 10, ada_held, usdcx_held + sell_gold_min()))
  rebalance(
    0,
    Transaction {
      ..tx,
      redeemers: [Pair(Withdraw(Script(pyth_withdraw)), update(1, 1, 4))],
    },
  )
}

test rebalance_with_band_still_capped_at_mid() fail {
  rebalance(
    0,
    with_band(
      rb_tx(value(gold_held + 10, ada_held, usdcx_held - buy_gold_max() - 1)),
    ),
  )
}

// ---------------------------------------------------------------------------
// Admin

fn admin_tx(next: BasketState, v_out: Value, signers: List<ByteArray>) {
  let s = state(supply)
  Transaction {
    ..transaction.placeholder,
    validity_range: window(ts - 10_000, ts + 10_000),
    inputs: [treasury_in(s, held())],
    outputs: [treasury_out(next, v_out)],
    withdrawals: [Pair(Script(admin_hash), 0)],
    extra_signatories: signers,
  }
}

test admin_can_pause_and_change_fee() {
  let next = BasketState {
    ..state(supply),
    paused_until: ts + 3 * 86_400_000,
    fee_bps: 50,
  }
  admin(admin_tx(next, held(), [admin_key, approver_key]))
}

test admin_without_signature_fails() fail {
  let next = BasketState { ..state(supply), fee_bps: 50 }
  admin(admin_tx(next, held(), []))
}

test admin_can_lower_weight_caps() {
  let next = BasketState { ..state(supply), max_weights: [5_000, 7_000] }
  admin(admin_tx(next, held(), [admin_key, approver_key]))
}

test admin_can_raise_weight_caps() {
  let next = BasketState { ..state(supply), max_weights: [10_000, 9_000] }
  admin(admin_tx(next, held(), [admin_key, approver_key]))
}

test admin_weight_cap_above_100pct_fails() fail {
  let next = BasketState { ..state(supply), max_weights: [10_001, 7_000] }
  admin(admin_tx(next, held(), [admin_key, approver_key]))
}

test admin_cannot_add_a_weight() fail {
  let next = BasketState { ..state(supply), max_weights: [6_000, 7_000, 1] }
  admin(admin_tx(next, held(), [admin_key, approver_key]))
}

test admin_cannot_drop_a_weight() fail {
  let next = BasketState { ..state(supply), max_weights: [6_000] }
  admin(admin_tx(next, held(), [admin_key, approver_key]))
}

test admin_cannot_change_assets() fail {
  let next = with_config(BasketConfig { ..config(), assets: [ada(), gold()] })
  admin(admin_tx(next, held(), [admin_key, approver_key]))
}

test admin_cannot_swap_logic_script() fail {
  let next = with_config(BasketConfig { ..config(), rebalance: #"ee" })
  admin(admin_tx(next, held(), [admin_key, approver_key]))
}

test admin_cannot_take_gold() fail {
  admin(
    admin_tx(
      state(supply),
      value(gold_held - 1, ada_held, usdcx_held),
      [admin_key, approver_key],
    ),
  )
}

test admin_cannot_take_ada() fail {
  admin(
    admin_tx(
      state(supply),
      value(gold_held, ada_held - 1, usdcx_held),
      [admin_key, approver_key],
    ),
  )
}

test admin_cannot_loosen_rebalance_rules() fail {
  let next = BasketState {
    ..state(supply),
    rebalance: RebalanceRules { ..rb_rules(), max_slippage_bps: 200 },
  }
  admin(admin_tx(next, held(), [admin_key, approver_key]))
}

test admin_cannot_reset_rebalance_clock() fail {
  let next = BasketState { ..state(supply), last_rebalance_ms: 1 }
  admin(admin_tx(next, held(), [admin_key, approver_key]))
}

test admin_cannot_change_supply() fail {
  let next = BasketState { ..state(supply), vt_supply: supply + 1 }
  admin(admin_tx(next, held(), [admin_key, approver_key]))
}

test admin_with_backdated_window_fails() fail {
  let s = state(supply)
  let tx = Transaction {
    ..admin_tx(
      BasketState { ..s, fee_bps: 50 },
      held(),
      [admin_key, approver_key],
    ),
    validity_range: window(ts - 2 * 86_400_000, ts + 10_000),
  }
  admin(tx)
}

// ---------------------------------------------------------------------------
// Bounds, in-kind redeem, two keys, fee tag, USDC price

const both = [admin_key, approver_key]

fn admin_next(next: BasketState, signers: List<ByteArray>) -> Bool {
  admin(admin_tx(next, held(), signers))
}

fn with_update(tx: Transaction, d: Data) -> Transaction {
  Transaction { ..tx, redeemers: [Pair(Withdraw(Script(pyth_withdraw)), d)] }
}

// --- Settings that could stop the vault for good

test admin_time_settings_at_the_minimum() {
  admin_next(
    BasketState {
      ..state(supply),
      max_age_ms: 45_000,
      max_validity_ms: 240_000,
    },
    both,
  )
}

test admin_max_validity_in_seconds_fails() fail {
  // 300 typed instead of 300_000.
  admin_next(BasketState { ..state(supply), max_validity_ms: 300 }, both)
}

test admin_max_validity_below_minimum_fails() fail {
  admin_next(BasketState { ..state(supply), max_validity_ms: 239_999 }, both)
}

test admin_max_age_below_minimum_fails() fail {
  admin_next(BasketState { ..state(supply), max_age_ms: 44_999 }, both)
}

test admin_gap_at_the_maximum() {
  admin_next(
    BasketState {
      ..state(supply),
      rebalance: RebalanceRules { ..rb_rules(), min_gap_ms: 2_592_000_000 },
    },
    both,
  )
}

test admin_gap_above_maximum_fails() fail {
  admin_next(
    BasketState {
      ..state(supply),
      rebalance: RebalanceRules { ..rb_rules(), min_gap_ms: 2_592_000_001 },
    },
    both,
  )
}

test admin_trade_size_too_small_fails() fail {
  admin_next(
    BasketState {
      ..state(supply),
      rebalance: RebalanceRules { ..rb_rules(), max_trade_bps: 499 },
    },
    both,
  )
}

test admin_reserve_above_half_fails() fail {
  admin_next(
    BasketState {
      ..state(supply),
      rebalance: RebalanceRules { ..rb_rules(), min_reserve_bps: 5_001 },
    },
    both,
  )
}

test admin_script_ignores_the_window_setting() {
  // Even a datum with an impossible window can be repaired.
  let s = BasketState { ..state(supply), max_validity_ms: 300 }
  let tx = admin_tx(state(supply), held(), both)
  admin(Transaction { ..tx, inputs: [treasury_in(s, held())] })
}

test init_max_validity_in_seconds_fails() fail {
  init_with(BasketState { ..state(supply), max_validity_ms: 300 })
}

test init_trade_size_above_quarter_fails() fail {
  init_with(
    BasketState {
      ..state(supply),
      rebalance: RebalanceRules { ..rb_rules(), max_trade_bps: 2_501 },
    },
  )
}

test init_slippage_above_1pct_fails() fail {
  init_with(
    BasketState {
      ..state(supply),
      rebalance: RebalanceRules { ..rb_rules(), max_slippage_bps: 101 },
    },
  )
}

// --- Redeem in kind

/// Burns `burn`, leaving `left` in the treasury. No Pyth, no validity range,
/// no signer.
fn in_kind_tx(s: BasketState, before: Value, left: Value, burn: Int) {
  Transaction {
    ..transaction.placeholder,
    inputs: [treasury_in(s, before)],
    outputs: [
      treasury_out(BasketState { ..s, vt_supply: s.vt_supply - burn }, left),
    ],
    mint: assets.from_asset(own, "TBSKT", -burn),
    withdrawals: [Pair(Script(trade_hash), 0)],
  }
}

// 10% of supply, 1% fee kept by the vault: 9.9% of every asset.
const tenth = 100_000_000

const kind_gold = 9

const kind_ada = 4_949_505_000

const kind_usdcx = 990_000_000

fn kind_left(g: Int, a: Int, u: Int) -> Value {
  value(gold_held - g, ada_held - a, usdcx_held - u)
}

fn in_kind(left: Value) -> Bool {
  trade(RedeemInKind, in_kind_tx(state(supply), held(), left, tenth))
}

test in_kind_pays_a_share_of_everything() {
  in_kind(kind_left(kind_gold, kind_ada, kind_usdcx))
}

test in_kind_one_gold_more_fails() fail {
  in_kind(kind_left(kind_gold + 1, kind_ada, kind_usdcx))
}

test in_kind_one_lovelace_more_fails() fail {
  in_kind(kind_left(kind_gold, kind_ada + 1, kind_usdcx))
}

test in_kind_one_usdcx_unit_more_fails() fail {
  in_kind(kind_left(kind_gold, kind_ada, kind_usdcx + 1))
}

test in_kind_may_leave_an_asset_behind() {
  // A token that cannot move does not lock the rest.
  in_kind(kind_left(0, kind_ada, kind_usdcx))
}

test in_kind_adding_an_asset_fails() fail {
  in_kind(kind_left(-1, kind_ada, kind_usdcx))
}

test in_kind_adding_a_foreign_token_fails() fail {
  in_kind(
    kind_left(kind_gold, kind_ada, kind_usdcx) |> assets.add(#"bad5", "Fake", 1),
  )
}

test in_kind_works_while_paused() {
  let s = BasketState { ..state(supply), paused_until: ts + 86_400_000 }
  trade(
    RedeemInKind,
    in_kind_tx(s, held(), kind_left(kind_gold, kind_ada, kind_usdcx), tenth),
  )
}

test in_kind_changing_the_state_fails() fail {
  let s = state(supply)
  let left = kind_left(kind_gold, kind_ada, kind_usdcx)
  let next = BasketState { ..s, vt_supply: supply - tenth, fee_bps: 30 }
  trade(
    RedeemInKind,
    Transaction {
      ..in_kind_tx(s, held(), left, tenth),
      outputs: [treasury_out(next, left)],
    },
  )
}

test in_kind_supply_not_reduced_fails() fail {
  let s = state(supply)
  let left = kind_left(kind_gold, kind_ada, kind_usdcx)
  trade(
    RedeemInKind,
    Transaction {
      ..in_kind_tx(s, held(), left, tenth),
      outputs: [treasury_out(s, left)],
    },
  )
}

test in_kind_minting_fails() fail {
  trade(RedeemInKind, in_kind_tx(state(supply), held(), held(), -tenth))
}

test in_kind_dust_fails() fail {
  trade(RedeemInKind, in_kind_tx(state(supply), held(), held(), 999_999))
}

test in_kind_smallest() {
  trade(RedeemInKind, in_kind_tx(state(supply), held(), held(), 1_000_000))
}

test in_kind_last_holder_empties_the_vault() {
  // No fee for the last holder; 5 ADA stay with the state NFT.
  trade(
    RedeemInKind,
    in_kind_tx(state(supply), held(), value(0, 5_000_000, 0), supply),
  )
}

test in_kind_last_holder_cannot_take_the_ada_floor() fail {
  trade(
    RedeemInKind,
    in_kind_tx(state(supply), held(), value(0, 4_999_999, 0), supply),
  )
}

test in_kind_more_than_supply_fails() fail {
  // Nothing is taken, so only the supply rule can reject.
  trade(RedeemInKind, in_kind_tx(state(supply), held(), held(), supply + 1))
}

fn gold_only() -> BasketState {
  BasketState {
    ..with_config(BasketConfig { ..config(), assets: [gold()] }),
    max_weights: [9_000],
  }
}

test in_kind_without_ada_asset() {
  trade(
    RedeemInKind,
    in_kind_tx(
      gold_only(),
      value(gold_held, 6_000_000, usdcx_held),
      value(gold_held - kind_gold, 6_000_000, usdcx_held - kind_usdcx),
      tenth,
    ),
  )
}

test in_kind_without_ada_asset_taking_ada_fails() fail {
  trade(
    RedeemInKind,
    in_kind_tx(
      gold_only(),
      value(gold_held, 6_000_000, usdcx_held),
      value(gold_held - kind_gold, 5_999_999, usdcx_held - kind_usdcx),
      tenth,
    ),
  )
}

// --- Two keys

fn sell_10_gold(signers: List<ByteArray>) -> Bool {
  rebalance(
    0,
    rb_tx_from(
      rb_state(0, 0),
      held(),
      value(gold_held - 10, ada_held, usdcx_held + sell_gold_min()),
      signers,
    ),
  )
}

test rebalance_with_both_keys() {
  sell_10_gold(both)
}

test rebalance_with_admin_only_fails() fail {
  sell_10_gold([admin_key])
}

test rebalance_with_approver_only_fails() fail {
  sell_10_gold([approver_key])
}

test admin_alone_can_pause() {
  admin_next(
    BasketState { ..state(supply), paused_until: ts + 86_400_000 },
    [admin_key],
  )
}

test approver_alone_can_pause() {
  admin_next(
    BasketState { ..state(supply), paused_until: ts + 86_400_000 },
    [approver_key],
  )
}

test nobody_can_pause_without_a_key() fail {
  admin_next(BasketState { ..state(supply), paused_until: ts + 86_400_000 }, [])
}

test admin_alone_cannot_pause_and_change_fee() fail {
  admin_next(
    BasketState { ..state(supply), paused_until: ts + 86_400_000, fee_bps: 500 },
    [admin_key],
  )
}

test admin_alone_cannot_change_fee() fail {
  admin_next(BasketState { ..state(supply), fee_bps: 50 }, [admin_key])
}

test admin_alone_cannot_raise_weight_caps() fail {
  admin_next(
    BasketState { ..state(supply), max_weights: [10_000, 10_000] },
    [admin_key],
  )
}

fn unpause(signers: List<ByteArray>) -> Bool {
  let s = BasketState { ..state(supply), paused_until: ts + 86_400_000 }
  let next = BasketState { ..s, paused_until: ts - 10_000 }
  let tx = admin_tx(next, held(), signers)
  admin(Transaction { ..tx, inputs: [treasury_in(s, held())] })
}

test unpause_with_both_keys() {
  unpause(both)
}

test unpause_with_one_key_fails() fail {
  unpause([admin_key])
}

test rotate_admin_key() {
  admin_next(
    BasketState { ..state(supply), admin: #"0e01" },
    [admin_key, approver_key, #"0e01"],
  )
}

test rotate_admin_key_without_the_new_key_fails() fail {
  admin_next(BasketState { ..state(supply), admin: #"0e01" }, both)
}

test rotate_approver_without_the_new_key_fails() fail {
  admin_next(BasketState { ..state(supply), approver: #"" }, both)
}

test rotate_to_one_key_for_both_roles_fails() fail {
  admin_next(BasketState { ..state(supply), approver: admin_key }, both)
}

test admin_alone_cannot_replace_the_approver() fail {
  admin_next(
    BasketState { ..state(supply), approver: #"0e01" },
    [admin_key, #"0e01"],
  )
}

test init_with_one_key_for_both_roles_fails() fail {
  init_with(BasketState { ..state(supply), approver: admin_key })
}

test init_with_a_key_that_does_not_sign_fails() fail {
  init_with(BasketState { ..state(supply), approver: #"0e01" })
}

test init_with_dust_supply_fails() fail {
  init_with(state(999_999))
}

// --- One fee output per vault

fn hundred_usdcx_buy() -> Transaction {
  let dep = 100_000_000
  buy_tx(dep, expected_vt(dep), 1_000_000, state(supply))
}

fn with_fee_datum(tx: Transaction, datum) -> Transaction {
  expect [out, fee] = tx.outputs
  Transaction { ..tx, outputs: [out, Output { ..fee, datum }] }
}

test fee_tagged_with_this_vault() {
  trade(Buy, hundred_usdcx_buy())
}

test fee_without_tag_fails() fail {
  trade(Buy, with_fee_datum(hundred_usdcx_buy(), NoDatum))
}

test fee_tagged_with_another_vault_fails() fail {
  let other: Data = #"000000000000000000000000000000000000000000000000000000aa"
  trade(Buy, with_fee_datum(hundred_usdcx_buy(), InlineDatum(other)))
}

// --- Smallest trade, fee rounded up

fn buy_of(dep: Int, fee: Int) -> Bool {
  trade(Buy, buy_tx(dep, expected_vt(dep), fee, state(supply)))
}

test buy_smallest() {
  buy_of(1_000_000, 10_000)
}

test buy_below_smallest_fails() fail {
  buy_of(999_999, 10_000)
}

test buy_fee_rounds_up() {
  buy_of(1_000_001, 10_001)
}

test buy_fee_rounded_down_fails() fail {
  buy_of(1_000_001, 10_000)
}

test redeem_below_smallest_fails() fail {
  let burn = 30_000
  let gross = redeem_gross(burn)
  expect gross > 0 && gross < 1_000_000
  trade(Redeem, redeem_tx(burn, gross, fee_of(gross, 100)))
}

// --- USDCx at $1

fn usdc_at(raw: Int, conf: Int) -> Data {
  let d: Data = [
    testkit.message(
      ts,
      [
        testkit.feed(346, xau_raw, -3, 1, ts),
        testkit.feed(16, ada_raw, -8, 1, ts),
        testkit.feed(7, raw, -8, conf, ts),
      ],
    ),
  ]
  d
}

fn redeem_10_vt() -> Transaction {
  let gross = redeem_gross(10_000_000)
  redeem_tx(10_000_000, gross, fee_of(gross, 100))
}

fn gold_trade(units: Int, usdcx_delta: Int, d: Data) -> Bool {
  rebalance(
    0,
    with_update(
      rb_tx(value(gold_held + units, ada_held, usdcx_held + usdcx_delta)),
      d,
    ),
  )
}

// USDC at $0.99 on the low edge / one step below; $1.01 on the high edge / one
// step above.
fn low_ok() -> Data {
  usdc_at(99_010_000, 10_000)
}

fn low_bad() -> Data {
  usdc_at(99_009_999, 10_000)
}

fn high_ok() -> Data {
  usdc_at(100_990_000, 10_000)
}

fn high_bad() -> Data {
  usdc_at(100_990_001, 10_000)
}

test buy_with_usdc_at_99_cents() {
  trade(Buy, with_update(hundred_usdcx_buy(), low_ok()))
}

test buy_with_usdc_below_99_cents_fails() fail {
  trade(Buy, with_update(hundred_usdcx_buy(), low_bad()))
}

test redeem_stays_open_below_99_cents() {
  trade(Redeem, with_update(redeem_10_vt(), low_bad()))
}

test redeem_with_usdc_at_101_cents() {
  trade(Redeem, with_update(redeem_10_vt(), high_ok()))
}

test redeem_with_usdc_above_101_cents_fails() fail {
  trade(Redeem, with_update(redeem_10_vt(), high_bad()))
}

test rebalance_selling_gold_with_usdc_at_99_cents() {
  gold_trade(-10, sell_gold_min(), low_ok())
}

test rebalance_selling_gold_with_usdc_below_99_cents_fails() fail {
  gold_trade(-10, sell_gold_min(), low_bad())
}

test rebalance_buying_gold_with_usdc_below_99_cents() {
  gold_trade(10, -buy_gold_max(), low_bad())
}

test rebalance_buying_gold_with_usdc_above_101_cents_fails() fail {
  gold_trade(10, -buy_gold_max(), high_bad())
}

test buy_without_usdc_feed_fails() fail {
  let d: Data = [
    testkit.message(
      ts,
      [
        testkit.feed(346, xau_raw, -3, 1, ts),
        testkit.feed(16, ada_raw, -8, 1, ts),
      ],
    ),
  ]
  trade(Buy, with_update(hundred_usdcx_buy(), d))
}

// --- One update, confidence present

test buy_with_prices_from_two_updates_fails() fail {
  let d: Data = [
    testkit.message(
      ts - 40_000,
      [testkit.feed(346, xau_raw, -3, 1, ts - 40_000)],
    ),
    testkit.message(
      ts,
      [
        testkit.feed(16, ada_raw, -8, 1, ts),
        testkit.feed(7, 100_000_000, -8, 10_000, ts),
      ],
    ),
  ]
  trade(Buy, with_update(hundred_usdcx_buy(), d))
}

test buy_with_zero_confidence_fails() fail {
  // Deposit priced for confidence 0, so only the confidence rule can reject.
  let dep = 100_000_000
  let vt = pyth_price.vt_for_deposit(
    basket.usd(dep),
    nav_at(held(), px_xau(xau_raw), px_ada(ada_raw + 1)),
    supply,
  )
  trade(
    Buy,
    with_update(buy_tx(dep, vt, 1_000_000, state(supply)), update(0, 1, 0)),
  )
}

// --- Cost with the maximum of five assets (budget: 16.5M mem, 10B cpu per tx)

fn metal(n: ByteArray, feed: Int) -> BasketAsset {
  BasketAsset { ..gold(), name: n, feed }
}

fn five_state() -> BasketState {
  BasketState {
    ..with_config(
      BasketConfig {
        ..config(),
        assets: [
          metal("a", 1001),
          metal("b", 1002),
          metal("c", 1003),
          metal("d", 1004),
          ada(),
        ],
      },
    ),
    max_weights: [5_000, 5_000, 5_000, 5_000, 5_000],
  }
}

fn five_value(units: Int, lovelace: Int, u: Int) -> Value {
  assets.from_lovelace(lovelace)
    |> assets.add(own, state_name, 1)
    |> assets.add(gold_policy, "a", units)
    |> assets.add(gold_policy, "b", units)
    |> assets.add(gold_policy, "c", units)
    |> assets.add(gold_policy, "d", units)
    |> assets.add(usdcx, usdcx_name, u)
}

test five_assets_buy() {
  let s = five_state()
  let dep = 100_000_000
  let metal_usd = basket.value_usd(400, gold(), px_xau(xau_raw + 1))
  let nav = basket.usd(usdcx_held)
    |> rational.add(metal_usd)
    |> rational.add(basket.value_usd(ada_held, ada(), px_ada(ada_raw + 1)))
  let vt = pyth_price.vt_for_deposit(basket.usd(dep), nav, supply)
  let m = fn(id) { testkit.feed(id, xau_raw, -3, 1, ts) }
  let d: Data = [
    testkit.message(
      ts,
      [
        m(1001),
        m(1002),
        m(1003),
        m(1004),
        testkit.feed(16, ada_raw, -8, 1, ts),
        testkit.feed(7, 100_000_000, -8, 10_000, ts),
      ],
    ),
  ]
  let tx = tx_with(
    trade_hash,
    [treasury_in(s, five_value(100, ada_held, usdcx_held))],
    [
      treasury_out(
        BasketState { ..s, vt_supply: supply + vt },
        five_value(100, ada_held, usdcx_held + dep),
      ),
      usdcx_out(s.fee_address, 1_000_000),
    ],
    assets.from_asset(own, "TBSKT", vt),
    [],
  )
  trade(Buy, with_update(tx, d))
}

test five_assets_in_kind() {
  trade(
    RedeemInKind,
    in_kind_tx(
      five_state(),
      five_value(100, ada_held, usdcx_held),
      five_value(100 - kind_gold, ada_held - kind_ada, usdcx_held - kind_usdcx),
      tenth,
    ),
  )
}
