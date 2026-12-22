//// Basket vault (template V6): several Pyth-priced assets + USDCx in one
//// vault. Types and shared checks: lib/basket/basket.ak.
////
//// NAV (USD) = sum over assets of units x unit_num/unit_den x Pyth price
////             + USDCx held.
//// Buy:       user adds USDCx, receives floor(deposit x supply / NAV) VT;
////            every asset priced at the top of its Pyth band.
//// Redeem:    user burns VT, receives USDCx at the bottom of the bands.
//// Rebalance: one asset <-> USDCx with a counterparty at the Pyth mid price;
////            size, slippage, frequency, USDCx reserve and the asset's
////            weight cap are checked.
//// Admin:     pause, fee, price rules, admin key, weight caps (any 0..100%);
////            rebalance limits only tighter.
//// Admin can never move assets.

use aiken/collection/dict
use aiken/collection/list
use aiken/math/rational
use basket/basket.{
  BasketState, Buy, Init, MintAction, RebalanceAction, Redeem, Trade,
  TradeAction, TreasuryAction, UseAdmin, UseRebalance, UseTrade, fee_paid,
  has_state, holds_ada, is_ada, mid, min_treasury_lovelace, nav, no_mint, prices,
  runs, state_name, strip_traded, strip_usdcx, times_bps, treasury_io,
  treasury_state, units_of, usd, usdcx_of, valid_config, valid_weights,
  value_usd,
}
use basket/limits.{
  max_price_age_ms, max_validity_ms, narrow_window, sorted_pairs, tightens,
  valid_fee, valid_pause_change, valid_rebalance_rules,
}
use cardano/address.{Credential, Script}
use cardano/assets.{PolicyId}
use cardano/certificate.{Certificate, RegisterCredential}
use cardano/transaction.{InlineDatum, OutputReference, Transaction}
use pilot/pyth_price

/// Mint policy of the vault: state NFT (Init) and VT (buy / redeem).
validator mint(seed: OutputReference) {
  mint(action: MintAction, policy_id: PolicyId, self: Transaction) {
    let own_tokens = assets.tokens(self.mint, policy_id)
    when action is {
      Init { initial_vt } -> {
        expect Some(_) = transaction.find_input(self.inputs, seed)
        expect [output] = list.filter(
          self.outputs,
          fn(o) { has_state(o.value, policy_id) },
        )
        expect Script(treasury_hash) = output.address.payment_credential
        expect InlineDatum(raw) = output.datum
        expect s: BasketState = raw
        let c = s.config
        and {
          initial_vt > 0,
          valid_config(c, policy_id),
          treasury_hash != policy_id,
          s.vt_supply == initial_vt,
          s.paused_until == 0,
          s.last_rebalance_ms == 0,
          valid_fee(s.fee_bps),
          s.fee_address.payment_credential != output.address.payment_credential,
          s.max_age_ms > 0,
          s.max_age_ms <= max_price_age_ms,
          s.max_validity_ms > 0,
          s.max_validity_ms <= max_validity_ms,
          valid_rebalance_rules(s.rebalance),
          valid_weights(s.max_weights, c),
          output.reference_script == None,
          dict.to_pairs(own_tokens) == sorted_pairs(
            state_name,
            1,
            c.vt_name,
            initial_vt,
          ),
          // Something to price the first VT against.
          usdcx_of(output.value, c) > 0 || list.any(
            c.assets,
            fn(a) { !is_ada(a) && units_of(output.value, a) > 0 },
          ) || holds_ada(c),
          !holds_ada(c) || assets.lovelace_of(output.value) >= min_treasury_lovelace,
        }
      }
      // Buy / redeem: the trade script checks the amounts.
      Trade -> {
        let s = treasury_state(self.inputs, policy_id)
        and {
          runs(self, s.config.trade),
          dict.get(own_tokens, state_name) == None,
        }
      }
    }
  }

  else(_) {
    fail
  }
}

/// Treasury: moves only next to the logic script its redeemer names. A UTxO
/// without the state NFT sent here is spendable by the admin key in its own
/// datum, i.e. whoever sent it.
validator treasury(policy: PolicyId) {
  spend(
    datum: Option<BasketState>,
    action: TreasuryAction,
    own_ref: OutputReference,
    self: Transaction,
  ) {
    expect Some(input) = transaction.find_input(self.inputs, own_ref)
    expect Some(s) = datum
    if has_state(input.output.value, policy) {
      let logic = when action is {
        UseTrade -> s.config.trade
        UseRebalance -> s.config.rebalance
        UseAdmin -> s.config.admin_logic
      }
      runs(self, logic)
    } else {
      list.has(self.extra_signatories, s.admin)
    }
  }

  else(_) {
    fail
  }
}

/// Buy / redeem against NAV (withdraw-zero next to the treasury).
validator trade(policy: PolicyId) {
  withdraw(action: TradeAction, _account: Credential, self: Transaction) {
    let (input, out, s, next) = treasury_io(self, policy)
    let c = s.config
    let (lower, _) = pyth_price.validity_bounds(self.validity_range)
    expect lower >= s.paused_until
    // Only USDCx moves (extra ADA is a donation); only VT is minted or burned.
    expect strip_usdcx(out.value, c) == strip_usdcx(input.value, c)
    expect assets.lovelace_of(out.value) >= assets.lovelace_of(input.value)
    expect dict.keys(assets.tokens(self.mint, policy)) == [c.vt_name]
    let minted = assets.quantity_of(self.mint, policy, c.vt_name)
    let usdcx_in = usdcx_of(input.value, c)
    let usdcx_out = usdcx_of(out.value, c)
    let px = prices(self, s)
    when action is {
      Buy -> {
        let deposit = usdcx_out - usdcx_in
        let vt_out = pyth_price.vt_for_deposit(
          usd(deposit),
          nav(input.value, c, px, pyth_price.price_high),
          s.vt_supply,
        )
        let fee = deposit * s.fee_bps / 10_000
        and {
          deposit > 0,
          vt_out > 0,
          minted == vt_out,
          next == BasketState { ..s, vt_supply: s.vt_supply + vt_out },
          fee_paid(self.outputs, s, fee),
        }
      }
      Redeem -> {
        let burned = -minted
        expect burned > 0
        let gross = pyth_price.value_for_redeem(
          burned,
          nav(input.value, c, px, pyth_price.price_low),
          s.vt_supply,
        )
          |> pyth_price.usd_to_stable_units(6)
        let fee = gross * s.fee_bps / 10_000
        and {
          gross > 0,
          usdcx_out >= 0,
          usdcx_in - usdcx_out == gross,
          next == BasketState { ..s, vt_supply: s.vt_supply - burned },
          fee_paid(self.outputs, s, fee),
        }
      }
    }
  }

  publish(_r: Data, certificate: Certificate, _self: Transaction) {
    only_registration(certificate)
  }

  else(_) {
    fail
  }
}

/// One asset <-> USDCx with a counterparty at the Pyth mid price.
validator rebalance(policy: PolicyId) {
  withdraw(action: RebalanceAction, _account: Credential, self: Transaction) {
    let (input, out, s, next) = treasury_io(self, policy)
    let c = s.config
    let r = s.rebalance
    let (lower, _) = pyth_price.validity_bounds(self.validity_range)
    expect Some(a) = list.at(c.assets, action.index)
    expect Some(cap_bps) = list.at(s.max_weights, action.index)
    let px = prices(self, s)
    expect Some(p) = list.at(px, action.index)
    let units_in = units_of(input.value, a)
    let units_out = units_of(out.value, a)
    let d_units = units_out - units_in
    let usdcx_in = usdcx_of(input.value, c)
    let usdcx_out = usdcx_of(out.value, c)
    let d_usdcx = usdcx_out - usdcx_in
    let traded_usd = value_usd(
      if d_units < 0 {
        -d_units
      } else {
        d_units
      },
      a,
      p.value,
    )
    let nav_before = nav(input.value, c, px, mid)
    let price_ok = if d_units > 0 {
      // Vault buys the asset: pays at most mid + slippage, keeps the USDCx
      // reserve and the asset's weight cap.
      let nav_after = nav(out.value, c, px, mid)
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
        rational.compare(
          value_usd(units_out, a, p.value),
          times_bps(nav_after, cap_bps),
        ) != Greater,
      }
    } else {
      // Vault sells the asset: receives at least mid - slippage.
      and {
        d_units < 0,
        d_usdcx > 0,
        rational.compare(
          usd(d_usdcx),
          times_bps(traded_usd, 10_000 - r.max_slippage_bps),
        ) != Less,
      }
    }
    and {
      // TODO(H-1): approver / multisig model instead of the admin key alone.
      list.has(self.extra_signatories, s.admin),
      lower >= s.paused_until,
      lower >= s.last_rebalance_ms + r.min_gap_ms,
      next == BasketState { ..s, last_rebalance_ms: lower },
      no_mint(self, policy),
      // Only this asset and USDCx move.
      strip_traded(out.value, c, a) == strip_traded(input.value, c, a),
      if is_ada(a) {
        units_out >= min_treasury_lovelace
      } else {
        assets.lovelace_of(out.value) >= assets.lovelace_of(input.value)
      },
      rational.compare(traded_usd, times_bps(nav_before, r.max_trade_bps)) != Greater,
      price_ok,
    }
  }

  publish(_r: Data, certificate: Certificate, _self: Transaction) {
    only_registration(certificate)
  }

  else(_) {
    fail
  }
}

/// Pause, fee, fee address, price rules, rebalance limits (only tighter),
/// weight caps (any value) and the admin key. Config, supply and the rebalance clock are frozen; assets
/// stay (ADA may grow).
validator admin(policy: PolicyId) {
  withdraw(_action: Data, _account: Credential, self: Transaction) {
    let (input, out, s, next) = treasury_io(self, policy)
    and {
      list.has(self.extra_signatories, s.admin),
      narrow_window(self, s.max_validity_ms),
      valid_fee(next.fee_bps),
      next.fee_address.payment_credential != out.address.payment_credential,
      valid_pause_change(s.paused_until, next.paused_until, self),
      next == BasketState {
        ..s,
        admin: next.admin,
        fee_bps: next.fee_bps,
        fee_address: next.fee_address,
        paused_until: next.paused_until,
        max_age_ms: next.max_age_ms,
        max_validity_ms: next.max_validity_ms,
        rebalance: next.rebalance,
        max_weights: next.max_weights,
      },
      next.max_age_ms > 0,
      next.max_age_ms <= max_price_age_ms,
      next.max_validity_ms > 0,
      next.max_validity_ms <= max_validity_ms,
      valid_rebalance_rules(next.rebalance),
      tightens(s.rebalance, next.rebalance),
      // Weight caps are configuration (as on the RH vaults): any value 0..100%,
      // one per asset. Trades stay priced by Pyth within the rebalance limits.
      valid_weights(next.max_weights, s.config),
      assets.without_lovelace(out.value) == assets.without_lovelace(input.value),
      assets.lovelace_of(out.value) >= assets.lovelace_of(input.value),
      no_mint(self, policy),
    }
  }

  publish(_r: Data, certificate: Certificate, _self: Transaction) {
    only_registration(certificate)
  }

  else(_) {
    fail
  }
}

/// Logic scripts are stake credentials only so the treasury can require
/// their zero withdrawal: registering is allowed, anything else (delegation,
/// deregistration) is not.
fn only_registration(certificate: Certificate) -> Bool {
  when certificate is {
    RegisterCredential { .. } -> True
    _ -> False
  }
}
