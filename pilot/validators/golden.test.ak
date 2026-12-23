use aiken/cbor
use cardano/address.{Address, Inline, Script, VerificationKey}
use liquid_vault.{
  Admin, Buy, Init, Rebalance, RebalanceRules, Redeem, Trade, VaultState,
}
use pilot/pyth_price.{PriceRules}

// Golden CBOR vectors for the off-chain codec (l4va-api catalyst-pilot/vault/liquid-vault.codec.spec.ts).
fn golden_state() -> VaultState {
  VaultState {
    admin: #"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    vt_name: "TSLVRL",
    vt_supply: 28000000,
    rwa_policy: #"8d9cd65c4555e4224ed276af47be7785ae8056b4436aac4ef69ef669",
    rwa_names: ["TotoSilver1"],
    unit_num: 1,
    unit_den: 1,
    usdcx_policy: #"1f3aec8bfe7ea4fe14c5f121e2a92e301afe414147860d557cac7e34",
    usdcx_name: #"5553444378",
    price_feed: 345,
    rules: PriceRules {
      pyth_id: #"c935c937d0deda8975142c7b77aeef8f8cd48791e89a8ca7a0edc154",
      max_age_ms: 120000,
      max_validity_ms: 300000,
      reject_closed_market: True,
    },
    fee_bps: 100,
    fee_address: Address {
      payment_credential: VerificationKey(
        #"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      ),
      stake_credential: Some(
        Inline(
          VerificationKey(
            #"cccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
          ),
        ),
      ),
    },
    paused_until: 0,
    rebalance: RebalanceRules {
      max_trade_bps: 2500,
      max_slippage_bps: 100,
      min_gap_ms: 86400000,
      min_reserve_bps: 1000,
    },
    last_rebalance_ms: 0,
  }
}

test golden_vectors() {
  trace @"state": cbor.serialise(golden_state())
  trace @"buy": cbor.serialise(Buy)
  trace @"redeem": cbor.serialise(Redeem)
  trace @"admin": cbor.serialise(Admin)
  trace @"rebalance": cbor.serialise(Rebalance)
  trace @"init": cbor.serialise(Init { initial_vt: 28000000 })
  trace @"trade": cbor.serialise(Trade)
  trace @"script_addr": cbor.serialise(
    Address { payment_credential: Script(#"01"), stake_credential: None },
  )
  True
}
