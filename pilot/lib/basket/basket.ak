//// Basket vault (template V6): shared types and checks.
////
//// One vault holds up to max_assets assets plus USDCx. An asset is an exact
//// token (policy + name) or ADA itself (policy #"", name #""). Each asset is
//// priced by its own Pyth Pro feed; NAV is the sum of all of them plus USDCx.
////
//// Scripts (validators/basket_vault.ak), all parameterised by the vault's
//// mint policy except the mint policy itself (by its seed):
////   mint      - state NFT + VT; Init; buy/redeem only next to `trade`
////   treasury  - spend: lets the treasury move only next to the logic script
////               its redeemer names
////   trade     - withdraw-zero: buy / redeem against NAV
////   rebalance - withdraw-zero: one asset <-> USDCx at the Pyth mid price
////   admin     - withdraw-zero: pause, fee, limits (only tighter)
//// The logic script hashes are part of the frozen config in the datum (set
//// at Init, checked off chain at registration), which avoids a cycle between
//// script parameters.

use aiken/collection/dict
use aiken/collection/list
use aiken/collection/pairs
use aiken/crypto.{ScriptHash, VerificationKeyHash}
use aiken/math/rational.{Rational}
use basket/limits.{RebalanceRules}
use cardano/address.{Address, Script}
use cardano/assets.{AssetName, PolicyId, Value}
use cardano/transaction.{InlineDatum, Input, Output, Transaction}
use pilot/pyth_price.{Price, PriceRules}
use pyth

/// Asset name of the state NFT ("state").
pub const state_name: AssetName = "state"

/// Most assets one basket may hold (besides USDCx).
pub const max_assets = 5

/// ADA the treasury always keeps when ADA is a basket asset (UTxO min-ADA).
pub const min_treasury_lovelace = 5_000_000

pub const lovelace_per_ada = 1_000_000

const usdcx_unit = 1_000_000

pub type BasketAsset {
  /// #"" = ADA (then name is #"" and the unit is 1 / 1_000_000).
  policy: PolicyId,
  name: AssetName,
  /// Pyth Pro feed id (pyth_lazer_id) quoting the asset in USD.
  feed: Int,
  /// Feed units per asset base unit: unit_num / unit_den.
  unit_num: Int,
  unit_den: Int,
  /// Reject this asset's price while its market is closed (metals at
  /// weekends). Every trade needs every asset's price, so a closed market
  /// pauses buy / redeem / rebalance of the whole basket.
  reject_closed_market: Bool,
}

/// Fixed at Init, never changed.
pub type BasketConfig {
  assets: List<BasketAsset>,
  usdcx_policy: PolicyId,
  usdcx_name: AssetName,
  /// Policy id of the Pyth State NFT.
  pyth_id: PolicyId,
  vt_name: AssetName,
  /// Logic scripts (stake credentials) the treasury defers to.
  trade: ScriptHash,
  rebalance: ScriptHash,
  admin_logic: ScriptHash,
}

pub type BasketState {
  config: BasketConfig,
  admin: VerificationKeyHash,
  vt_supply: Int,
  fee_bps: Int,
  fee_address: Address,
  /// Trading is paused until this POSIX time (ms).
  paused_until: Int,
  max_age_ms: Int,
  max_validity_ms: Int,
  rebalance: RebalanceRules,
  /// Max share of NAV per asset after a rebalance purchase, bps; same order
  /// as config.assets. Admin may only lower them.
  max_weights: List<Int>,
  /// Lower validity bound of the last rebalance tx (0 = never).
  last_rebalance_ms: Int,
}

/// Mint policy redeemer.
pub type MintAction {
  Init { initial_vt: Int }
  Trade
}

/// Treasury spend redeemer: which logic script must run in the same tx.
pub type TreasuryAction {
  UseTrade
  UseRebalance
  UseAdmin
}

/// Trade (withdraw-zero) redeemer.
pub type TradeAction {
  Buy
  Redeem
}

/// Rebalance (withdraw-zero) redeemer: position of the traded asset in
/// config.assets.
pub type RebalanceAction {
  index: Int,
}

// ---------------------------------------------------------------------------
// Treasury

pub fn has_state(value: Value, policy: PolicyId) -> Bool {
  assets.quantity_of(value, policy, state_name) == 1
}

/// The treasury input and output of this tx and their datums. Exactly one
/// input and one output at the treasury's payment credential (no stray UTxO
/// next to it), same address, state NFT kept, no reference script.
pub fn treasury_io(
  self: Transaction,
  policy: PolicyId,
) -> (Output, Output, BasketState, BasketState) {
  expect [input] = list.filter(
    self.inputs,
    fn(i) { has_state(i.output.value, policy) },
  )
  let addr = input.output.address
  expect Script(_) = addr.payment_credential
  expect [_] = list.filter(
    self.inputs,
    fn(i) { i.output.address.payment_credential == addr.payment_credential },
  )
  expect [out] = list.filter(
    self.outputs,
    fn(o) { o.address.payment_credential == addr.payment_credential },
  )
  expect out.address == addr
  expect out.reference_script == None
  expect has_state(out.value, policy)
  expect InlineDatum(raw_in) = input.output.datum
  expect state: BasketState = raw_in
  expect InlineDatum(raw_out) = out.datum
  expect next: BasketState = raw_out
  (input.output, out, state, next)
}

/// The treasury's datum, read from the input that holds the state NFT.
pub fn treasury_state(inputs: List<Input>, policy: PolicyId) -> BasketState {
  expect Some(input) = list.find(
    inputs,
    fn(i) { has_state(i.output.value, policy) },
  )
  expect InlineDatum(raw) = input.output.datum
  expect state: BasketState = raw
  state
}

/// A zero (or any) withdrawal of this script runs in the tx.
pub fn runs(self: Transaction, script: ScriptHash) -> Bool {
  pairs.has_key(self.withdrawals, Script(script))
}

// ---------------------------------------------------------------------------
// Holdings and prices

pub fn is_ada(a: BasketAsset) -> Bool {
  a.policy == #""
}

/// Base units of the asset held: lovelace for ADA, else the exact token.
pub fn units_of(value: Value, a: BasketAsset) -> Int {
  if is_ada(a) {
    assets.lovelace_of(value)
  } else {
    assets.quantity_of(value, a.policy, a.name)
  }
}

pub fn usdcx_of(value: Value, c: BasketConfig) -> Int {
  assets.quantity_of(value, c.usdcx_policy, c.usdcx_name)
}

/// Verified, fresh prices of every asset, in config order. Pyth's updates are
/// parsed once.
pub fn prices(self: Transaction, s: BasketState) -> List<Price> {
  let updates = pyth.get_updates(s.config.pyth_id, self)
  list.map(
    s.config.assets,
    fn(a) {
      pyth_price.price_from_updates(
        updates,
        a.feed,
        self.validity_range,
        PriceRules {
          pyth_id: s.config.pyth_id,
          max_age_ms: s.max_age_ms,
          max_validity_ms: s.max_validity_ms,
          reject_closed_market: a.reject_closed_market,
        },
      )
    },
  )
}

/// USD value of `units` base units of asset `a` at price `px` (USD per feed unit).
pub fn value_usd(units: Int, a: BasketAsset, px: Rational) -> Rational {
  expect Some(per_unit) = rational.new(a.unit_num, a.unit_den)
  rational.from_int(units) |> rational.mul(per_unit) |> rational.mul(px)
}

/// USD value of USDCx base units (1:1 peg).
pub fn usd(units: Int) -> Rational {
  expect Some(u) = rational.new(units, usdcx_unit)
  u
}

/// NAV in USD: every asset at `pick(price)` plus USDCx.
pub fn nav(
  value: Value,
  c: BasketConfig,
  px: List<Price>,
  pick: fn(Price) -> Rational,
) -> Rational {
  assets_usd(value, c.assets, px, pick, usd(usdcx_of(value, c)))
}

fn assets_usd(
  value: Value,
  xs: List<BasketAsset>,
  px: List<Price>,
  pick: fn(Price) -> Rational,
  acc: Rational,
) -> Rational {
  when (xs, px) is {
    ([], []) -> acc
    ([a, ..rest], [p, ..ps]) ->
      assets_usd(
        value,
        rest,
        ps,
        pick,
        rational.add(acc, value_usd(units_of(value, a), a, pick(p))),
      )
    // One price per asset, always (prices() maps config.assets).
    _ -> fail
  }
}

pub fn mid(p: Price) -> Rational {
  p.value
}

pub fn times_bps(x: Rational, bps: Int) -> Rational {
  expect Some(f) = rational.new(bps, 10_000)
  rational.mul(x, f)
}

/// Value without ADA and USDCx.
pub fn strip_usdcx(value: Value, c: BasketConfig) -> Value {
  value
    |> assets.without_lovelace
    |> assets.merge(
        assets.from_asset(c.usdcx_policy, c.usdcx_name, -usdcx_of(value, c)),
      )
}

/// Value without ADA, USDCx and asset `a`.
pub fn strip_traded(value: Value, c: BasketConfig, a: BasketAsset) -> Value {
  let v = strip_usdcx(value, c)
  if is_ada(a) {
    v
  } else {
    assets.merge(v, assets.from_asset(a.policy, a.name, -units_of(value, a)))
  }
}

/// The fee address receives at least `fee` USDCx in this tx.
pub fn fee_paid(outputs: List<Output>, s: BasketState, fee: Int) -> Bool {
  if fee <= 0 {
    True
  } else {
    let paid = list.foldl(
      outputs,
      0,
      fn(o, acc) {
        if o.address == s.fee_address {
          acc + usdcx_of(o.value, s.config)
        } else {
          acc
        }
      },
    )
    paid >= fee
  }
}

// ---------------------------------------------------------------------------
// Config and limits

fn valid_asset(a: BasketAsset, c: BasketConfig, own: PolicyId) -> Bool {
  and {
    a.feed >= 0,
    if is_ada(a) {
      and {
        a.name == #"",
        a.unit_num == 1,
        a.unit_den == lovelace_per_ada,
      }
    } else {
      and {
        a.unit_num > 0,
        a.unit_den > 0,
        a.policy != own,
        !(a.policy == c.usdcx_policy && a.name == c.usdcx_name),
      }
    },
  }
}

/// 1..max_assets distinct assets, real USDCx, three distinct logic scripts.
pub fn valid_config(c: BasketConfig, own: PolicyId) -> Bool {
  let n = list.length(c.assets)
  and {
    n >= 1,
    n <= max_assets,
    list.all(c.assets, fn(a) { valid_asset(a, c, own) }),
    distinct(c.assets),
    c.usdcx_policy != #"",
    c.usdcx_policy != own,
    c.vt_name != state_name,
    c.trade != c.rebalance,
    c.trade != c.admin_logic,
    c.rebalance != c.admin_logic,
  }
}

fn distinct(xs: List<BasketAsset>) -> Bool {
  when xs is {
    [] -> True
    [a, ..rest] ->
      !list.any(rest, fn(b) { a.policy == b.policy && a.name == b.name }) && distinct(
        rest,
      )
  }
}

/// One weight per asset, each 0..10000 bps.
pub fn valid_weights(ws: List<Int>, c: BasketConfig) -> Bool {
  list.length(ws) == list.length(c.assets) && list.all(
    ws,
    fn(w) { w >= 0 && w <= 10_000 },
  )
}

/// Every new weight cap is at most the old one.
pub fn lowers(current: List<Int>, next: List<Int>) -> Bool {
  when (current, next) is {
    ([], []) -> True
    ([c, ..cs], [n, ..ns]) -> n <= c && lowers(cs, ns)
    _ -> False
  }
}

pub fn holds_ada(c: BasketConfig) -> Bool {
  list.any(c.assets, is_ada)
}

/// No tokens of this vault's policy minted or burned.
pub fn no_mint(self: Transaction, policy: PolicyId) -> Bool {
  assets.tokens(self.mint, policy) == dict.empty
}
