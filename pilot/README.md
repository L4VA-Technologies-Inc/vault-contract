# L4VA Catalyst pilot contracts

Separate Aiken project for the Catalyst Pilot (Pyth Pro + USDCx on Cardano).
Needs Aiken >= v1.1.21 (Pyth library requirement); the main `vault-contract` stays on v1.1.10.

- `lib/pilot/pyth_price.ak` — reads Pyth Pro prices verified in the tx (`pyth-network/pyth-lazer-cardano`),
  enforces freshness / feed id / market session, NAV maths (rounding down).
- Tests: `aiken check`.

Feeds: ADA/USD = 16, XAG/USD = 345. Pyth State policy: mainnet `c935c937…c154`, preprod `c7d51d89…7e45`.
Scope: ../../catalyst-pilot/00-scope.md

## validators/liquid_vault.ak (variant B, chosen 2026-11-30)

One validator, mint = VT policy + one-shot state NFT ("state"), spend = treasury UTxO. Parameter: seed OutputReference.

- Treasury UTxO holds: state NFT, silver NFTs (Toto Silver policy), USDCx, min-ADA. Datum `VaultState`.
- NAV (USD) = silver units x oz_num/oz_den x XAG/USD (Pyth, same tx) + USDCx held.
- `Buy`: USDCx in, mint exactly floor(deposit x supply / NAV) VT, fee_bps of deposit to fee_address.
- `Redeem`: burn VT, treasury releases exactly floor(vt x NAV / supply) USDCx (fee_bps of it to fee_address), only from USDCx held.
- `Admin` (admin sig): pause, fee (<= 5%), price rules (max age <= 120 s, validity <= 600 s), admin key. Pyth policy, feed,
  silver policy/oz, USDCx, VT name/supply and all assets are frozen. Admin can never move assets.
- Market session `Closed` (weekends) is rejected by default.
- Only one input and one output at the script address per tx (no double satisfaction); stray UTxOs only by admin.

Known limits: single treasury UTxO = one buy/redeem per block (contention under load);
redeem only up to USDCx held (silver is not sold on chain).

Exec units (library sample update, 3 feeds): buy ~3.5M mem / 1.1B cpu; trimmed updates (2 feeds, 3 properties) will be lower.
Script size 13.4 KB: deploy as reference script.
