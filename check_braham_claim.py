#!/usr/bin/env python3
"""Live AGCC state check for braham0x.ai before the day-2 claim.
Reads positions/pending/quota from the mint contract, AGC + BNB balances.
Builds claimFree([]) calldata programmatically. No signing, read-only."""
import json, urllib.request
from Crypto.Hash import keccak

RPCS = ["https://bsc-dataseed1.binance.org/", "https://bsc-dataseed.binance.org/"]
MINT = "0x6288DFe86f22B53eEB6886aE2D78941de7483743"
AGC = "0x63dea5aCdbE1F27c968907D08610A5f0A0284bA6"
WALLET = "0xfd7703C52dde7C3bCfb74cF334f78100cc37e16B"

def sel(sig):
    k = keccak.new(digest_bits=256)
    k.update(sig.encode())
    return k.hexdigest()[:8]

def enc_addr(a):
    return "0" * 24 + a[2:].lower()

def enc_uint(n):
    return format(n, "064x")

def rpc(method, params):
    payload = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    last_err = None
    for url in RPCS:
        try:
            req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=20) as r:
                out = json.load(r)
            if "error" in out:
                last_err = out["error"]
                continue
            return out["result"]
        except Exception as e:
            last_err = e
    raise RuntimeError(f"RPC failed: {last_err}")

def call(to, data, block="latest"):
    return rpc("eth_call", [{"to": to, "data": data}, block])

def u256(hexstr, off):
    return int(hexstr[2 + off * 64: 2 + (off + 1) * 64], 16)

s_count = sel("freePositionCount(address)")
s_positions = sel("freePositions(address,uint256,uint256)")
s_pending = sel("pending(address)")
s_quota = sel("quota(address,uint256)")
s_balance = sel("balanceOf(address)")
s_claim = sel("claimFree(uint256[])")

print("selectors:", s_count, s_positions, s_pending, s_quota, s_balance, s_claim)
assert s_claim == "73fc9ccc", "claimFree selector mismatch"

count = u256(call(MINT, "0x" + s_count + enc_addr(WALLET)), 0)
print("freePositionCount:", count)

raw = call(MINT, "0x" + s_positions + enc_addr(WALLET) + enc_uint(0) + enc_uint(10))
body = raw[2:]
length = int(body[64:128], 16)
print("freePositions length:", length)
for i in range(length):
    base = 128 + i * 5 * 64
    t = int(body[base:base + 64], 16)
    shares = int(body[base + 64:base + 128], 16)
    bnb = int(body[base + 128:base + 192], 16)
    agc = int(body[base + 192:base + 256], 16)
    claimed = int(body[base + 256:base + 320], 16)
    print(f"pos{i}: time={t} shares={shares} bnb={bnb / 1e18} agc={agc / 1e18} claimed={bool(claimed)}")

raw = call(MINT, "0x" + s_pending + enc_addr(WALLET))
print("pending freeBnb:", u256(raw, 0) / 1e18, "freeAgc:", u256(raw, 1) / 1e18,
      "rewardVested:", u256(raw, 2) / 1e18, "lpWithdrawable:", u256(raw, 3))

raw = call(AGC, "0x" + s_balance + enc_addr(WALLET))
print("AGC balance:", u256(raw, 0) / 1e18)
print("BNB balance:", int(rpc("eth_getBalance", [WALLET, "latest"]), 16) / 1e18)

# quota for a 1-share check (fields: refCount, aCap, aUsed, aLeft, bCap, bUsed, bLeft, ...)
raw = call(MINT, "0x" + s_quota + enc_addr(WALLET) + enc_uint(1))
print("quota refCount:", u256(raw, 0), "aCap:", u256(raw, 1), "aUsed:", u256(raw, 2),
      "aLeft:", u256(raw, 3), "bCap:", u256(raw, 4), "bUsed:", u256(raw, 5), "bLeft:", u256(raw, 6),
      "aAgcPerShare:", u256(raw, 8) / 1e18)

# claimFree([]) calldata, built programmatically
calldata = "0x" + s_claim + enc_uint(32) + enc_uint(0)
print("claimFree([]) calldata:", calldata)
assert len(calldata) == 2 + 8 + 64 + 64
