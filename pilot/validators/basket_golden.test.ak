//// Golden CBOR vectors of the basket vault (V6) for the off-chain codec
//// (l4va-api catalyst-pilot/basket/basket.codec.spec.ts).

use aiken/cbor
use basket/basket.{
  BasketAsset, BasketConfig, BasketState, Buy, Init, RebalanceAction, Redeem,
  RedeemInKind, Trade, UseAdmin, UseRebalance, UseTrade,
}
use basket/limits.{RebalanceRules}
use cardano/address.{Address, Inline, VerificationKey}

fn golden_state() -> BasketState {
  BasketState {
    config: BasketConfig {
      assets: [
        BasketAsset {
          policy: #"8d9cd65c4555e4224ed276af47be7785ae8056b4436aac4ef69ef669",
          name: "fGLD",
          feed: 346,
          unit_num: 10000,
          unit_den: 311035,
          reject_closed_market: True,
        },
        BasketAsset {
          policy: #"",
          name: #"",
          feed: 16,
          unit_num: 1,
          unit_den: 1000000,
          reject_closed_market: False,
        },
      ],
      usdcx_policy: #"1f3aec8bfe7ea4fe14c5f121e2a92e301afe414147860d557cac7e34",
      usdcx_name: #"5553444378",
      usdcx_feed: 7,
      pyth_id: #"c935c937d0deda8975142c7b77aeef8f8cd48791e89a8ca7a0edc154",
      vt_name: "TBSKT",
      trade: #"11111111111111111111111111111111111111111111111111111111",
      rebalance: #"22222222222222222222222222222222222222222222222222222222",
      admin_logic: #"33333333333333333333333333333333333333333333333333333333",
    },
    admin: #"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    approver: #"dddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
    vt_supply: 1000000000,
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
    max_age_ms: 55000,
    max_validity_ms: 300000,
    rebalance: RebalanceRules {
      max_trade_bps: 2500,
      max_slippage_bps: 100,
      min_gap_ms: 86400000,
      min_reserve_bps: 1000,
    },
    max_weights: [6000, 7000],
    last_rebalance_ms: 0,
  }
}

test basket_golden_vectors() {
  trace @"state": cbor.serialise(golden_state())
  trace @"init": cbor.serialise(Init { initial_vt: 1000000000 })
  trace @"trade": cbor.serialise(Trade)
  trace @"use_trade": cbor.serialise(UseTrade)
  trace @"use_rebalance": cbor.serialise(UseRebalance)
  trace @"use_admin": cbor.serialise(UseAdmin)
  trace @"buy": cbor.serialise(Buy)
  trace @"redeem": cbor.serialise(Redeem)
  trace @"redeem_in_kind": cbor.serialise(RedeemInKind)
  trace @"rebalance_1": cbor.serialise(RebalanceAction { index: 1 })
  True
}
