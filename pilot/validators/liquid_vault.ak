//// Liquid silver vault for the Catalyst pilot.
////
//// One validator, two purposes, same hash:
////   * mint  - policy of the vault token (VT) and of the one-shot state NFT
////   * spend - the treasury UTxO at this script's address
////
//// The treasury holds the state NFT, the silver NFTs, USDCx and min-ADA.
//// NAV (USD) = silver units held x ounces per unit x XAG/USD (Pyth Pro, verified
////             in the same tx) + USDCx held.
//// Buy:    user adds USDCx, receives floor(deposit x supply / NAV) VT, pays fee.
//// Redeem: user burns VT, receives floor(vt x NAV / supply) USDCx minus fee,
////         limited to the USDCx the treasury holds.
//// Admin:  pause, fee, price rules, admin key. Admin can never move assets.

use aiken/collection/dict
use aiken/collection/list
use aiken/crypto.{VerificationKeyHash}
use aiken/math/rational
use cardano/address.{Address, Script}
use cardano/assets.{AssetName, PolicyId, Value}
use cardano/transaction.{InlineDatum, Input, Output, OutputReference, Transaction}
use pilot/pyth_price.{PriceRules}

/// Asset name of the state NFT ("state").
pub const state_name: AssetName = "state"

/// Bounds for the protocol fee: 0.1% .. 5%. The floor keeps short-window
/// price picking (see max_price_age_ms) unprofitable.
pub const max_fee_bps = 500

pub const min_fee_bps = 10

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

pub type VaultState {
  admin: VerificationKeyHash,
  vt_name: AssetName,
  vt_supply: Int,
  silver_policy: PolicyId,
  /// Ounces per silver NFT unit, as a fraction (e.g. 1/1).
  oz_num: Int,
  oz_den: Int,
  usdcx_policy: PolicyId,
  usdcx_name: AssetName,
  xag_feed: Int,
  rules: PriceRules,
  fee_bps: Int,
  fee_address: Address,
  /// Trading is paused until this POSIX time (ms); 0 or any past time = open.
  paused_until: Int,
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
}

validator liquid_vault(seed: OutputReference) {
  mint(action: MintAction, policy_id: PolicyId, self: Transaction) {
    let own_tokens = assets.tokens(self.mint, policy_id)
    when action is {
      Init { initial_vt } -> {
        expect Some(_) = transaction.find_input(self.inputs, seed)
        expect [output] =
          list.filter(self.outputs, fn(o) { is_at(o, policy_id) })
        expect InlineDatum(raw) = output.datum
        expect state: VaultState = raw
        and {
          initial_vt > 0,
          state.vt_supply == initial_vt,
          state.paused_until == 0,
          valid_fee(state.fee_bps),
          state.oz_num > 0,
          state.oz_den > 0,
          // Silver and USDCx must be distinct, real policies: NAV counts
          // every unit of silver_policy as silver.
          state.silver_policy != state.usdcx_policy,
          state.silver_policy != #"",
          state.usdcx_policy != #"",
          state.silver_policy != policy_id,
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
          silver_units(output.value, state.silver_policy) > 0,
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
            valid_fee(next.fee_bps),
            !is_own_address(next.fee_address, own_hash),
            // The closed-market guard can be switched on, never off.
            next.rules.reject_closed_market || !state.rules.reject_closed_market,
            valid_pause_change(state.paused_until, next.paused_until, self),
            // Economic fields are frozen.
            next.vt_name == state.vt_name,
            next.vt_supply == state.vt_supply,
            next.silver_policy == state.silver_policy,
            next.oz_num == state.oz_num,
            next.oz_den == state.oz_den,
            next.usdcx_policy == state.usdcx_policy,
            next.usdcx_name == state.usdcx_name,
            next.xag_feed == state.xag_feed,
            // The oracle itself is frozen: a swapped Pyth policy would let the
            // admin feed any price and drain the treasury through Redeem.
            next.rules.pyth_id == state.rules.pyth_id,
            next.rules.max_age_ms > 0,
            next.rules.max_age_ms <= max_price_age_ms,
            next.rules.max_validity_ms > 0,
            next.rules.max_validity_ms <= max_validity_ms,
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
        Buy | Redeem -> {
          // The whole validity window must be after the pause.
          let (lower, _) = pyth_price.validity_bounds(self.validity_range)
          expect lower >= state.paused_until
          let usdcx_in =
            assets.quantity_of(
              input.output.value,
              state.usdcx_policy,
              state.usdcx_name,
            )
          let usdcx_out =
            assets.quantity_of(out.value, state.usdcx_policy, state.usdcx_name)
          let minted = assets.quantity_of(self.mint, own_hash, state.vt_name)

          // Only VT moves under our policy; only USDCx (and extra ADA) moves in the treasury.
          expect
            dict.keys(assets.tokens(self.mint, own_hash)) == [state.vt_name]
          expect
            strip_usdcx(out.value, state) == strip_usdcx(input.output.value, state)
          expect
            assets.lovelace_of(out.value) >= assets.lovelace_of(
              input.output.value,
            )

          let xag = pyth_price.get_price(self, state.xag_feed, state.rules)
          expect Some(oz_per_unit) = rational.new(state.oz_num, state.oz_den)
          let silver_oz =
            rational.mul(
              rational.from_int(silver_units(input.output.value, state.silver_policy)),
              oz_per_unit,
            )
          expect Some(usdcx_usd) = rational.new(usdcx_in, usdcx_unit)
          // Confidence band: buys are priced at the top of Pyth's interval,
          // redeems at the bottom, so price uncertainty never favours the user.
          let nav_at =
            fn(px) { rational.add(rational.mul(silver_oz, px), usdcx_usd) }

          when action is {
            Buy -> {
              let deposit = usdcx_out - usdcx_in
              expect Some(deposit_usd) = rational.new(deposit, usdcx_unit)
              let nav = nav_at(pyth_price.price_high(xag))
              let vt_out = pyth_price.vt_for_deposit(deposit_usd, nav, state.vt_supply)
              let fee = deposit * state.fee_bps / 10_000
              and {
                deposit > 0,
                vt_out > 0,
                minted == vt_out,
                next == VaultState { ..state, vt_supply: state.vt_supply + vt_out },
                fee_paid(self.outputs, state, fee),
              }
            }
            _ -> {
              let burned = -minted
              expect burned > 0
              let nav = nav_at(pyth_price.price_low(xag))
              let gross =
                pyth_price.value_for_redeem(burned, nav, state.vt_supply)
                  |> pyth_price.usd_to_stable_units(6)
              let fee = gross * state.fee_bps / 10_000
              and {
                gross > 0,
                usdcx_out >= 0,
                // Treasury releases exactly the gross amount; the user gets
                // gross - fee, the fee address gets fee.
                usdcx_in - usdcx_out == gross,
                next == VaultState { ..state, vt_supply: state.vt_supply - burned },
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

fn is_at(output: Output, hash: ByteArray) -> Bool {
  output.address.payment_credential == Script(hash)
}

fn is_treasury(output: Output, hash: PolicyId) -> Bool {
  is_at(output, hash) && assets.quantity_of(output.value, hash, state_name) == 1
}

fn valid_fee(bps: Int) -> Bool {
  bps >= min_fee_bps && bps <= max_fee_bps
}

/// Pause rules (lower/upper = tx validity bounds):
///  * keep the value unchanged: always;
///  * end an active pause early: only by setting it to `lower`, so the end of
///    the pause (and the cooldown after it) is recorded, never erased;
///  * start a new pause: it ends within max_pause_ms of the tx and starts at
///    least pause_cooldown_ms after the previous pause ended.
fn valid_pause_change(current: Int, next: Int, self: Transaction) -> Bool {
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

fn is_own_address(address: Address, hash: ByteArray) -> Bool {
  address.payment_credential == Script(hash)
}

/// Total units of the silver policy held (each unit = oz_num/oz_den ounces).
pub fn silver_units(value: Value, policy: PolicyId) -> Int {
  dict.foldl(assets.tokens(value, policy), 0, fn(_, q, acc) { acc + q })
}

fn strip_usdcx(value: Value, state: VaultState) -> Value {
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
fn fee_paid(outputs: List<Output>, state: VaultState, fee: Int) -> Bool {
  if fee <= 0 {
    True
  } else {
    let paid =
      list.foldl(
        outputs,
        0,
        fn(o, acc) {
          if o.address == state.fee_address {
            acc + assets.quantity_of(o.value, state.usdcx_policy, state.usdcx_name)
          } else {
            acc
          }
        },
      )
    paid >= fee
  }
}

/// Pairs of the two Init tokens in the order dict.to_pairs returns them.
fn sorted_pairs(a: AssetName, qa: Int, b: AssetName, qb: Int) -> Pairs<AssetName, Int> {
  dict.empty
    |> dict.insert(a, qa)
    |> dict.insert(b, qb)
    |> dict.to_pairs
}
