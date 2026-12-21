//// Liquid ADA + USDCx vault for the Catalyst pilot (template ADA_USDCX_V1).
//// Same design, datum and redeemers as liquid_vault.ak (v5); the only change
//// is the asset: the vault holds ADA itself instead of an RWA token, priced by
//// the Pyth ADA/USD feed. Each instance is parameterised by its seed.
////
//// Datum: the shared VaultState with rwa_policy = #"" (the ADA policy id),
//// rwa_names = [#""] and unit_num / unit_den = 1 / 1_000_000 (ADA per
//// lovelace), all fixed at Init and frozen afterwards. So the off-chain codec
//// is the same for both templates.
////
//// NAV (USD) = lovelace held / 1e6 x ADA/USD (Pyth Pro, verified in the same
////             tx) + USDCx held. All ADA in the treasury is the vault's: the
////             min-ADA of the UTxO is part of NAV.
//// Buy / Redeem / Admin: as v5 (USDCx in or out; ADA may only grow).
//// Rebalance: governance-approved swap ADA <-> USDCx with a counterparty at
////            the Pyth mid price; the treasury keeps at least
////            min_treasury_lovelace so its UTxO stays valid.

use aiken/collection/dict
use aiken/collection/list
use aiken/math/rational
use cardano/address.{Script}
use cardano/assets.{PolicyId, Value}
use cardano/transaction.{InlineDatum, OutputReference, Transaction}
use liquid_vault.{
  Admin, Buy, Init, MintAction, Rebalance, Redeem, SpendAction, Trade,
  VaultState, fee_paid, is_at, is_own_address, is_treasury, max_price_age_ms,
  max_validity_ms, narrow_window, oz, sorted_pairs, state_name, strip_usdcx,
  tightens, times_bps, usd, valid_fee, valid_pause_change, valid_rebalance_rules,
}
use pilot/pyth_price.{PriceRules}

/// ADA the treasury always keeps (Init and after a Rebalance): covers the
/// UTxO's min-ADA (datum + state NFT + USDCx) with room to spare.
pub const min_treasury_lovelace = 5_000_000

/// Lovelace per ADA: the datum's unit_den (unit_num = 1).
pub const lovelace_per_ada = 1_000_000

validator ada_vault(seed: OutputReference) {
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
          // The asset is ADA, described the same way in every ADA vault.
          state.rwa_policy == #"",
          state.rwa_names == [#""],
          state.unit_num == 1,
          state.unit_den == lovelace_per_ada,
          state.usdcx_policy != #"",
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
          assets.lovelace_of(output.value) >= min_treasury_lovelace,
          valid_rebalance_rules(state.rebalance),
          state.last_rebalance_ms == 0,
        }
      }
      Trade -> and {
          list.any(self.inputs, fn(i) { is_treasury(i.output, policy_id) }),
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
      // Stray UTxO (no state NFT): spendable by the key named in its own datum.
      list.has(self.extra_signatories, state.admin)
    } else {
      expect [_] = list.filter(self.inputs, fn(i) { is_at(i.output, own_hash) })
      expect [out] = list.filter(self.outputs, fn(o) { is_at(o, own_hash) })
      expect out.address == input.output.address
      expect out.reference_script == None
      expect InlineDatum(raw) = out.datum
      expect next: VaultState = raw
      expect assets.quantity_of(out.value, own_hash, state_name) == 1

      when action is {
        Admin -> and {
            list.has(self.extra_signatories, state.admin),
            narrow_window(self, state.rules.max_validity_ms),
            valid_fee(next.fee_bps),
            !is_own_address(next.fee_address, own_hash),
            next.rules.reject_closed_market || !state.rules.reject_closed_market,
            valid_pause_change(state.paused_until, next.paused_until, self),
            // Asset description, oracle and economics are frozen (as v5).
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
            valid_rebalance_rules(next.rebalance),
            tightens(state.rebalance, next.rebalance),
            // Tokens stay; ADA (the vault's asset) may only grow.
            assets.without_lovelace(out.value) == assets.without_lovelace(
              input.output.value,
            ),
            assets.lovelace_of(out.value) >= assets.lovelace_of(
              input.output.value,
            ),
            assets.tokens(self.mint, own_hash) == dict.empty,
          }
        Rebalance -> {
          let (lower, _) = pyth_price.validity_bounds(self.validity_range)
          let r = state.rebalance
          let ada_in = assets.lovelace_of(input.output.value)
          let ada_out = assets.lovelace_of(out.value)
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
          let d_ada = ada_out - ada_in
          let d_usdcx = usdcx_out - usdcx_in

          let px = pyth_price.get_price(self, state.price_feed, state.rules)
          let mid = px.value
          let ada_of = fn(lovelace) { oz(lovelace, state) }
          let nav_before = rational.add(
            rational.mul(ada_of(ada_in), mid),
            usd(usdcx_in),
          )
          let traded_ada = if d_ada < 0 {
            ada_of(-d_ada)
          } else {
            ada_of(d_ada)
          }
          let traded_usd = rational.mul(traded_ada, mid)
          let price_ok = if d_ada > 0 {
            // Vault buys ADA: pays at most mid + slippage, keeps the reserve.
            let nav_after = rational.add(
              rational.mul(ada_of(ada_out), mid),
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
            // Vault sells ADA: receives at least mid - slippage.
            and {
              d_ada < 0,
              d_usdcx > 0,
              rational.compare(
                usd(d_usdcx),
                times_bps(traded_usd, 10_000 - r.max_slippage_bps),
              ) != Less,
            }
          }
          and {
            list.has(self.extra_signatories, state.admin),
            lower >= state.paused_until,
            lower >= state.last_rebalance_ms + r.min_gap_ms,
            next == VaultState { ..state, last_rebalance_ms: lower },
            assets.tokens(self.mint, own_hash) == dict.empty,
            // Only ADA and USDCx move (strip_usdcx drops ADA and USDCx).
            strip_usdcx(out.value, state) == strip_usdcx(
              input.output.value,
              state,
            ),
            ada_out >= min_treasury_lovelace,
            rational.compare(traded_usd, times_bps(nav_before, r.max_trade_bps)) != Greater,
            price_ok,
          }
        }
        Buy | Redeem -> {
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

          expect
            dict.keys(assets.tokens(self.mint, own_hash)) == [state.vt_name]
          expect
            strip_usdcx(out.value, state) == strip_usdcx(
              input.output.value,
              state,
            )
          // ADA is the asset: a trade never takes it out (extra ADA = donation).
          expect
            assets.lovelace_of(out.value) >= assets.lovelace_of(
              input.output.value,
            )

          let px = pyth_price.get_price(self, state.price_feed, state.rules)
          let ada_held = oz(assets.lovelace_of(input.output.value), state)
          expect Some(usdcx_usd) = rational.new(usdcx_in, 1_000_000)
          let nav_at = fn(p) {
            rational.add(rational.mul(ada_held, p), usdcx_usd)
          }

          when action is {
            Buy -> {
              let deposit = usdcx_out - usdcx_in
              expect Some(deposit_usd) = rational.new(deposit, 1_000_000)
              let nav = nav_at(pyth_price.price_high(px))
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
              let nav = nav_at(pyth_price.price_low(px))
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

/// Lovelace held: the vault's asset (used by tests and off-chain mirrors).
pub fn ada_units(value: Value) -> Int {
  assets.lovelace_of(value)
}
