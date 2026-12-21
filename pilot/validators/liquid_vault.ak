//// Liquid single-RWA vault for the Catalyst pilot (template: one RWA + USDCx,
//// priced by one Pyth Pro feed). Each instance is parameterised by its seed,
//// so every vault from the factory has its own script hash and VT policy.
////
//// One validator, two purposes, same hash:
////   * mint  - policy of the vault token (VT) and of the one-shot state NFT
////   * spend - the treasury UTxO at this script's address
////
//// The treasury holds the state NFT, the RWA (exact policy + listed asset
//// names), USDCx and min-ADA.
//// NAV (USD) = RWA units held x feed units per RWA unit x feed price (Pyth Pro,
////             verified in the same tx) + USDCx held.
//// Buy:    user adds USDCx, receives floor(deposit x supply / NAV) VT, pays fee.
//// Redeem: user burns VT, receives floor(vt x NAV / supply) USDCx minus fee,
////         limited to the USDCx the treasury holds.
//// Admin:  pause, fee, price rules, admin key. Admin can never move assets.
//// Rebalance (v4): governance-approved swap of RWA <-> USDCx with a
////         counterparty, priced against the Pyth mid price inside the tx. Size, slippage,
////         frequency and the USDCx redeem reserve are capped by the datum.

use aiken/collection/dict.{Dict}
use aiken/collection/list
use aiken/crypto.{VerificationKeyHash}
use aiken/math/rational.{Rational}
use cardano/address.{Address, Script}
use cardano/assets.{AssetName, PolicyId, Value}
use cardano/transaction.{
  InlineDatum, Input, Output, OutputReference, Transaction,
}
use pilot/pyth_price.{PriceRules}

/// Asset name of the state NFT ("state").
pub const state_name: AssetName = "state"

/// Bounds for the protocol fee: 0.3% .. 5%. The floor keeps short-window
/// price picking (see max_price_age_ms) unprofitable: within the freshness
/// window a user may choose among signed prices, and the fee plus the
/// confidence band must exceed what that choice can earn (M-2).
pub const max_fee_bps = 500

pub const min_fee_bps = 30

/// Most asset names one vault may hold under its RWA policy (M-4).
pub const max_rwa_names = 8

/// A pause lasts at most 7 days, and a new pause can only start 24 hours
/// after the previous one ended: the admin (or governance) cannot freeze
/// redeems indefinitely.
pub const max_pause_ms = 604_800_000

pub const pause_cooldown_ms = 86_400_000

/// Hard limits on price freshness rules (also enforced at Init).
/// Kept short: within this window a buyer can pick among signed prices.
pub const max_price_age_ms = 60_000

pub const max_validity_ms = 600_000

const usdcx_unit = 1_000_000

/// Hard bounds on the rebalance rules (Init and Admin): one trade is at most
/// half of NAV, slippage at most 5%, trades at least one hour apart.
pub const max_trade_bps_cap = 5_000

pub const max_slippage_bps_cap = 500

pub const min_rebalance_gap_floor_ms = 3_600_000

/// Limits of the Rebalance action. Admin may only tighten them.
pub type RebalanceRules {
  /// Max value of one trade, bps of NAV (mid price, before the trade).
  max_trade_bps: Int,
  /// Max distance from the Pyth band edge, bps.
  max_slippage_bps: Int,
  /// Min time between two rebalances, ms.
  min_gap_ms: Int,
  /// After a silver purchase, USDCx held must stay >= this share of NAV, bps.
  min_reserve_bps: Int,
}

pub type VaultState {
  admin: VerificationKeyHash,
  vt_name: AssetName,
  vt_supply: Int,
  rwa_policy: PolicyId,
  /// Exact asset names of rwa_policy that are the vault's asset (1 to
  /// max_rwa_names). Fungible RWA: one name; NFT bars: a few.
  rwa_names: List<AssetName>,
  /// Feed quote units (e.g. troy ounces for XAU/USD) per RWA unit, as a fraction (e.g. 1/1).
  unit_num: Int,
  unit_den: Int,
  usdcx_policy: PolicyId,
  usdcx_name: AssetName,
  price_feed: Int,
  rules: PriceRules,
  fee_bps: Int,
  fee_address: Address,
  /// Trading is paused until this POSIX time (ms); 0 or any past time = open.
  paused_until: Int,
  rebalance: RebalanceRules,
  /// Lower validity bound of the last Rebalance tx (0 = never).
  last_rebalance_ms: Int,
}

pub type MintAction {
  /// One-shot creation: spends `seed`, mints the state NFT + initial VT.
  Init { initial_vt: Int }
  /// Buy / redeem: the treasury input carries the checks.
  Trade
}

pub type SpendAction {
  Buy
  Redeem
  Admin
  Rebalance
}

validator liquid_vault(seed: OutputReference) {
  mint(action: MintAction, policy_id: PolicyId, self: Transaction) {
    let own_tokens = assets.tokens(self.mint, policy_id)
    when action is {
      Init { initial_vt } -> {
        expect Some(_) = transaction.find_input(self.inputs, seed)
        expect [output] = list.filter(
          self.outputs,
          fn(o) { is_at(o, policy_id) },
        )
        expect InlineDatum(raw) = output.datum
        expect state: VaultState = raw
        and {
          initial_vt > 0,
          state.vt_supply == initial_vt,
          state.paused_until == 0,
          valid_fee(state.fee_bps),
          state.unit_num > 0,
          state.unit_den > 0,
          // Silver and USDCx must be distinct, real policies: NAV counts
          // every unit of rwa_policy as silver.
          state.rwa_policy != state.usdcx_policy,
          state.rwa_policy != #"",
          valid_rwa_names(state.rwa_names),
          state.usdcx_policy != #"",
          state.rwa_policy != policy_id,
          state.usdcx_policy != policy_id,
          state.vt_name != state_name,
          !is_own_address(state.fee_address, policy_id),
          output.reference_script == None,
          state.rules.max_age_ms > 0,
          state.rules.max_age_ms <= max_price_age_ms,
          state.rules.max_validity_ms > 0,
          state.rules.max_validity_ms <= max_validity_ms,
          dict.to_pairs(own_tokens) == sorted_pairs(
            state_name,
            1,
            state.vt_name,
            initial_vt,
          ),
          assets.quantity_of(output.value, policy_id, state_name) == 1,
          rwa_units(output.value, state) > 0,
          valid_rebalance_rules(state.rebalance),
          state.last_rebalance_ms == 0,
        }
      }
      Trade -> and {
          // The treasury (state NFT at own address) must be spent in this tx.
          list.any(self.inputs, fn(i) { is_treasury(i.output, policy_id) }),
          // The state NFT can never be minted or burned outside Init.
          dict.get(own_tokens, state_name) == None,
        }
    }
  }

  spend(
    datum: Option<VaultState>,
    action: SpendAction,
    own_ref: OutputReference,
    self: Transaction,
  ) {
    expect Some(input) = transaction.find_input(self.inputs, own_ref)
    expect Script(own_hash) = input.output.address.payment_credential
    expect Some(state) = datum

    if !is_treasury(input.output, own_hash) {
      // Stray UTxO (no state NFT) sent to the script: spendable by the key named
      // in its own datum, i.e. whoever sent it. Not the vault admin, and it can
      // never sit next to the treasury (one script input per treasury tx).
      list.has(self.extra_signatories, state.admin)
    } else {
      // Exactly one input and one output at our address.
      expect [_] = list.filter(self.inputs, fn(i) { is_at(i.output, own_hash) })
      expect [out] = list.filter(self.outputs, fn(o) { is_at(o, own_hash) })
      expect out.address == input.output.address
      // No reference script on the treasury: it would raise the next tx's fee.
      expect out.reference_script == None
      expect InlineDatum(raw) = out.datum
      expect next: VaultState = raw
      expect assets.quantity_of(out.value, own_hash, state_name) == 1

      when action is {
        Admin -> and {
            list.has(self.extra_signatories, state.admin),
            // M-1: a bounded validity window, so `lower` is close to "now" and
            // a pause end / cooldown can not be back-dated.
            narrow_window(self, state.rules.max_validity_ms),
            valid_fee(next.fee_bps),
            !is_own_address(next.fee_address, own_hash),
            // The closed-market guard can be switched on, never off.
            next.rules.reject_closed_market || !state.rules.reject_closed_market,
            valid_pause_change(state.paused_until, next.paused_until, self),
            // Only admin, fee, fee address, pause, price rules (not the Pyth
            // policy) and rebalance limits may change: economic fields, the
            // oracle and the rebalance counter are frozen. A swapped Pyth policy
            // would let the admin feed any price and drain the treasury.
            next == VaultState {
              ..state,
              admin: next.admin,
              fee_bps: next.fee_bps,
              fee_address: next.fee_address,
              paused_until: next.paused_until,
              rules: PriceRules { ..next.rules, pyth_id: state.rules.pyth_id },
              rebalance: next.rebalance,
            },
            next.rules.max_age_ms > 0,
            next.rules.max_age_ms <= max_price_age_ms,
            next.rules.max_validity_ms > 0,
            next.rules.max_validity_ms <= max_validity_ms,
            // Rebalance limits can only get stricter; the counter is not admin's.
            valid_rebalance_rules(next.rebalance),
            tightens(state.rebalance, next.rebalance),
            // Assets stay; extra ADA is fine.
            assets.without_lovelace(out.value) == assets.without_lovelace(
              input.output.value,
            ),
            assets.lovelace_of(out.value) >= assets.lovelace_of(
              input.output.value,
            ),
            // No VT minted or burned.
            assets.tokens(self.mint, own_hash) == dict.empty,
          }
        Rebalance -> {
          let (lower, _) = pyth_price.validity_bounds(self.validity_range)
          let r = state.rebalance
          let silver_in = rwa_units(input.output.value, state)
          let silver_out = rwa_units(out.value, state)
          let usdcx_in = assets.quantity_of(
            input.output.value,
            state.usdcx_policy,
            state.usdcx_name,
          )
          let usdcx_out = assets.quantity_of(
            out.value,
            state.usdcx_policy,
            state.usdcx_name,
          )
          let d_silver = silver_out - silver_in
          let d_usdcx = usdcx_out - usdcx_in

          let xag = pyth_price.get_price(self, state.price_feed, state.rules)
          let mid = xag.value
          let oz_of = fn(units) { oz(units, state) }
          let nav_before = rational.add(
            rational.mul(oz_of(silver_in), mid),
            usd(usdcx_in),
          )
          let traded_oz = if d_silver < 0 {
            oz_of(-d_silver)
          } else {
            oz_of(d_silver)
          }
          // Trade value at the Pyth mid price.
          let traded_usd = rational.mul(traded_oz, mid)
          let price_ok = if d_silver > 0 {
            // Vault buys silver: pays at most mid + slippage, and keeps
            // the redeem reserve. Mid, not the band edge: a wide band
            // must never give the counterparty extra room.
            let nav_after = rational.add(
              rational.mul(oz_of(silver_out), mid),
              usd(usdcx_out),
            )
            and {
              d_usdcx < 0,
              rational.compare(
                usd(-d_usdcx),
                times_bps(traded_usd, 10_000 + r.max_slippage_bps),
              ) != Greater,
              rational.compare(
                usd(usdcx_out),
                times_bps(nav_after, r.min_reserve_bps),
              ) != Less,
            }
          } else {
            // Vault sells silver: receives at least mid - slippage.
            and {
              d_silver < 0,
              d_usdcx > 0,
              rational.compare(
                usd(d_usdcx),
                times_bps(traded_usd, 10_000 - r.max_slippage_bps),
              ) != Less,
            }
          }
          and {
            list.has(self.extra_signatories, state.admin),
            // No rebalancing while the vault is paused.
            lower >= state.paused_until,
            lower >= state.last_rebalance_ms + r.min_gap_ms,
            next == VaultState { ..state, last_rebalance_ms: lower },
            // Only silver and USDCx move; no VT minted or burned.
            assets.tokens(self.mint, own_hash) == dict.empty,
            strip_traded(out.value, state) == strip_traded(
              input.output.value,
              state,
            ),
            assets.lovelace_of(out.value) >= assets.lovelace_of(
              input.output.value,
            ),
            silver_out >= 1,
            only_listed_rwa(out.value, state),
            // Size cap at mid price, against NAV before the trade.
            rational.compare(traded_usd, times_bps(nav_before, r.max_trade_bps)) != Greater,
            price_ok,
          }
        }
        Buy | Redeem -> {
          // The whole validity window must be after the pause.
          let (lower, _) = pyth_price.validity_bounds(self.validity_range)
          expect lower >= state.paused_until
          let usdcx_in = assets.quantity_of(
            input.output.value,
            state.usdcx_policy,
            state.usdcx_name,
          )
          let usdcx_out = assets.quantity_of(
            out.value,
            state.usdcx_policy,
            state.usdcx_name,
          )
          let minted = assets.quantity_of(self.mint, own_hash, state.vt_name)

          // Only VT moves under our policy; only USDCx (and extra ADA) moves in the treasury.
          expect
            dict.keys(assets.tokens(self.mint, own_hash)) == [state.vt_name]
          expect
            strip_usdcx(out.value, state) == strip_usdcx(
              input.output.value,
              state,
            )
          expect
            assets.lovelace_of(out.value) >= assets.lovelace_of(
              input.output.value,
            )

          let xag = pyth_price.get_price(self, state.price_feed, state.rules)
          expect Some(oz_per_unit) = rational.new(
            state.unit_num,
            state.unit_den,
          )
          let silver_oz = rational.mul(
            rational.from_int(rwa_units(input.output.value, state)),
            oz_per_unit,
          )
          expect Some(usdcx_usd) = rational.new(usdcx_in, usdcx_unit)
          // Confidence band: buys are priced at the top of Pyth's interval,
          // redeems at the bottom, so price uncertainty never favours the user.
          let nav_at = fn(px) {
            rational.add(rational.mul(silver_oz, px), usdcx_usd)
          }

          when action is {
            Buy -> {
              let deposit = usdcx_out - usdcx_in
              expect Some(deposit_usd) = rational.new(deposit, usdcx_unit)
              let nav = nav_at(pyth_price.price_high(xag))
              let vt_out = pyth_price.vt_for_deposit(
                deposit_usd,
                nav,
                state.vt_supply,
              )
              let fee = deposit * state.fee_bps / 10_000
              and {
                deposit > 0,
                vt_out > 0,
                minted == vt_out,
                next == VaultState {
                  ..state,
                  vt_supply: state.vt_supply + vt_out,
                },
                fee_paid(self.outputs, state, fee),
              }
            }
            _ -> {
              let burned = -minted
              expect burned > 0
              let nav = nav_at(pyth_price.price_low(xag))
              let gross = pyth_price.value_for_redeem(
                burned,
                nav,
                state.vt_supply,
              )
                |> pyth_price.usd_to_stable_units(6)
              let fee = gross * state.fee_bps / 10_000
              and {
                gross > 0,
                usdcx_out >= 0,
                // Treasury releases exactly the gross amount; the user gets
                // gross - fee, the fee address gets fee.
                usdcx_in - usdcx_out == gross,
                next == VaultState {
                  ..state,
                  vt_supply: state.vt_supply - burned,
                },
                fee_paid(self.outputs, state, fee),
              }
            }
          }
        }
      }
    }
  }

  else(_) {
    fail
  }
}

pub fn is_at(output: Output, hash: ByteArray) -> Bool {
  output.address.payment_credential == Script(hash)
}

pub fn is_treasury(output: Output, hash: PolicyId) -> Bool {
  is_at(output, hash) && assets.quantity_of(output.value, hash, state_name) == 1
}

pub fn narrow_window(self: Transaction, width_ms: Int) -> Bool {
  let (lower, upper) = pyth_price.validity_bounds(self.validity_range)
  upper - lower <= width_ms
}

pub fn valid_fee(bps: Int) -> Bool {
  bps >= min_fee_bps && bps <= max_fee_bps
}

/// Pause rules (lower/upper = tx validity bounds):
///  * keep the value unchanged: always;
///  * end an active pause early: only by setting it to `lower`, so the end of
///    the pause (and the cooldown after it) is recorded, never erased;
///  * start a new pause: it ends within max_pause_ms of the tx and starts at
///    least pause_cooldown_ms after the previous pause ended.
pub fn valid_pause_change(current: Int, next: Int, self: Transaction) -> Bool {
  let (lower, upper) = pyth_price.validity_bounds(self.validity_range)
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

/// Ounces held in `units` of silver.
pub fn oz(units: Int, state: VaultState) -> Rational {
  expect Some(per_unit) = rational.new(state.unit_num, state.unit_den)
  rational.mul(rational.from_int(units), per_unit)
}

/// USD value of USDCx base units (1:1 peg).
pub fn usd(units: Int) -> Rational {
  expect Some(u) = rational.new(units, usdcx_unit)
  u
}

pub fn times_bps(x: Rational, bps: Int) -> Rational {
  expect Some(f) = rational.new(bps, 10_000)
  rational.mul(x, f)
}

/// The value without ADA, the RWA policy and USDCx: must not change in a rebalance.
/// Which RWA names may sit in the treasury is checked by only_listed_rwa.
fn strip_traded(
  value: Value,
  state: VaultState,
) -> Dict<PolicyId, Dict<AssetName, Int>> {
  strip_usdcx(value, state)
    |> assets.to_dict
    |> dict.delete(state.rwa_policy)
}

/// M-4: under the RWA policy the treasury holds only the listed names, so a
/// counterparty can not pay with another (cheap) name or bloat the value.
fn only_listed_rwa(value: Value, state: VaultState) -> Bool {
  list.all(
    dict.keys(assets.tokens(value, state.rwa_policy)),
    fn(name) { list.has(state.rwa_names, name) },
  )
}

pub fn is_own_address(address: Address, hash: ByteArray) -> Bool {
  address.payment_credential == Script(hash)
}

/// Units of the vault's RWA held: only the listed asset names of rwa_policy
/// count (each unit = unit_num/unit_den feed units). Other names under the
/// same policy are not the vault's asset and can never enter the treasury
/// through a trade (M-4: no unbounded name growth, no foreign NFTs in NAV).
pub fn rwa_units(value: Value, state: VaultState) -> Int {
  // Iterates the value's own names, so a duplicate in rwa_names never counts twice.
  dict.foldl(
    assets.tokens(value, state.rwa_policy),
    0,
    fn(name, q, acc) {
      if list.has(state.rwa_names, name) {
        acc + q
      } else {
        acc
      }
    },
  )
}

/// 1..max_rwa_names names (duplicates are harmless: see rwa_units).
fn valid_rwa_names(names: List<AssetName>) -> Bool {
  let n = list.length(names)
  n >= 1 && n <= max_rwa_names
}

pub fn strip_usdcx(value: Value, state: VaultState) -> Value {
  value
    |> assets.without_lovelace
    |> assets.merge(
        assets.from_asset(
          state.usdcx_policy,
          state.usdcx_name,
          -assets.quantity_of(value, state.usdcx_policy, state.usdcx_name),
        ),
      )
}

/// The fee address receives at least `fee` USDCx in this tx (no-op when fee is 0).
pub fn fee_paid(outputs: List<Output>, state: VaultState, fee: Int) -> Bool {
  if fee <= 0 {
    True
  } else {
    let paid = list.foldl(
      outputs,
      0,
      fn(o, acc) {
        if o.address == state.fee_address {
          acc + assets.quantity_of(
            o.value,
            state.usdcx_policy,
            state.usdcx_name,
          )
        } else {
          acc
        }
      },
    )
    paid >= fee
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
