# AGCC — AGC Token Contracts + Claim Scripts

AGCC (AgentCoin) on BNB Chain: verified contract sources and the read-only
claim / swap scripts used for Braham's three Agent ID accounts
(braham0x.ai, biodun0x.ai, korks.ai).

## What is here

- `AGC.sol`, `AGCMinter.sol`, `AgentIdRegistry.sol`, `IAGC.sol`,
  `IPancake.sol` — contract sources (Sourcify-verified)
- `agc_full.json`, `full.json`, `metadata.json`, `sourcify.json` —
  Sourcify verification metadata
- `check_braham_claim.py` — read-only live claim-state check (no signing)
- `send-korks-to-braham.py`, `swap-all-agc-braham.py` — consolidation
  scripts run via the `baw` wallet tool (they only build calls; the wallet
  tool previews and the owner confirms before anything executes)

## Status (2026-12-01)

AGCC is **fully closed**: all positions were claimed and all 455,000 AGC
sold on 2026-11-07 for 0.00240701 BNB. Total realised profit across all
accounts ~0.0195 BNB. Braham holds 0 AGC. This repo is a record of the
work, kept for reference.
