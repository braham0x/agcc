import json, subprocess, urllib.request, sys, time
from decimal import Decimal

BAW = "/home/hatch/.local/node_modules/.bin/baw"
FROM = "0xfd7703C52dde7C3bCfb74cF334f78100cc37e16B"
AGC = "0x63dea5aCdbE1F27c968907D08610A5f0A0284bA6"
ROUTER = "0x10ED43C718714eb63d5aA57B78B54704E256024E"
WBNB = "0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c"

def baw(*args):
    r = subprocess.run([BAW, *args, "--json"], capture_output=True, text=True, timeout=120)
    try:
        return json.loads(r.stdout)
    except Exception:
        return {"success": False, "error": r.stdout + r.stderr}

def rpc(method, params):
    payload = json.dumps({'jsonrpc':'2.0','method':method,'params':params,'id':1}).encode()
    for url in ['https://bsc-dataseed.bnbchain.org','https://bsc-dataseed1.binance.org']:
        try:
            req = urllib.request.Request(url, data=payload, headers={'Content-Type':'application/json'})
            return json.loads(urllib.request.urlopen(req, timeout=15).read()).get('result')
        except Exception:
            continue
    return None

def fail(msg):
    print("FAIL:", msg)
    sys.exit(1)

def wait_receipt(tx, tries=12):
    for _ in range(tries):
        r = rpc('eth_getTransactionReceipt', [tx])
        if r:
            return r
        time.sleep(5)
    return None

# 0. Verify wallet is braham
aid = baw("wallet", "agent-id")
print("agent-id:", json.dumps(aid))
if not (aid.get("success") and aid["data"].get("agentId") == "braham0x.ai"):
    fail("wrong wallet, not braham0x.ai")

# 1. Balances
agc_raw = rpc('eth_call', [{'to': AGC, 'data': '0x70a08231' + '000000000000000000000000' + FROM[2:]}, 'latest'])
agc_bal = int(agc_raw, 16)
print("braham AGC:", agc_bal / 1e18)
if agc_bal != 455000 * 10**18:
    fail("AGC balance is not 455000, got %s" % (agc_bal / 1e18))
bnb_raw = rpc('eth_getBalance', [FROM, 'latest'])
print("braham BNB before:", int(bnb_raw, 16) / 1e18)

AMT = 455000 * 10**18

# 2. Fresh quote for the full 455,000 AGC
q = baw("market-order", "quote", "--fromTokenQty", "455000", "--fromToken", AGC, "--toToken", "0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE", "--binanceChainId", "56", "--slippage", "5")
print("quote:", json.dumps(q))
if not q.get("success"):
    fail("quote failed: %s" % json.dumps(q.get("error")))
quote_bnb = Decimal(q["data"]["toCoinAmount"])
quote_wei = int(quote_bnb * Decimal(10**18))
print("quote BNB out:", quote_bnb, "=", quote_wei, "wei")

# 3. Router allowance
allow_raw = rpc('eth_call', [{'to': AGC, 'data': '0xdd62ed3e' + '000000000000000000000000' + FROM[2:].lower() + '000000000000000000000000' + ROUTER[2:].lower()}, 'latest'])
allow = int(allow_raw, 16) if allow_raw else 0
print("router allowance:", allow / 1e18, "AGC")

# 4. Approve exactly 455,000 AGC if needed
if allow < AMT:
    approve_data = '0x095ea7b3' + '000000000000000000000000' + ROUTER[2:].lower() + format(AMT, '064x')
    prev = baw("contract-call", "preview", "--binanceChainId", "56", "--from", FROM, "--to", AGC, "--value", "0", "--inputData", approve_data)
    print("approve preview success:", prev.get("success"))
    if not prev.get("success"):
        fail("approve preview failed: %s" % json.dumps(prev.get("error")))
    sim = prev["data"].get("simulationResult", {})
    print("approve sim:", sim.get("simulationCode"), "risks:", prev["data"].get("risks", {}).get("riskDetails"))
    if sim.get("simulationCode") != "000000000" or prev["data"].get("risks", {}).get("riskDetails"):
        fail("approve preview not clean")
    ex = baw("contract-call", "execute", "--requestId", prev["data"]["requestId"])
    print("approve execute:", json.dumps(ex))
    if not ex.get("success"):
        fail("approve execute failed: %s" % json.dumps(ex.get("error")))
    atx = ex["data"]["txHash"]
    print("APPROVE_TX:", atx)
    rc = wait_receipt(atx)
    if not rc or rc.get("status") != "0x1":
        fail("approve receipt missing or failed: %s" % json.dumps(rc))
    print("approve confirmed, block:", int(rc["blockNumber"], 16))
else:
    print("allowance already sufficient, no approval needed")

# 5. Build swap calldata: swapExactTokensForETHSupportingFeeOnTransferTokens
# amountOutMin = quote * 0.95 (5% slippage)
out_min = quote_wei * 95 // 100
print("amountOutMin (5% slip):", out_min, "wei =", out_min / 1e18, "BNB")
latest = rpc('eth_getBlockByNumber', ['latest', False])
ts = int(latest["timestamp"], 16)
deadline = ts + 900
print("deadline:", deadline)

def enc_u256(v):
    return format(v, '064x')
def enc_addr(a):
    return '000000000000000000000000' + a[2:].lower()

# head: amountIn, amountOutMin, path offset (0xa0), to, deadline
calldata = ('0x791ac947'
    + enc_u256(AMT)
    + enc_u256(out_min)
    + enc_u256(0xa0)
    + enc_addr(FROM)
    + enc_u256(deadline)
    + enc_u256(2)          # path length
    + enc_addr(AGC)
    + enc_addr(WBNB))
print("swap calldata len:", len(calldata))

# 6. Preview swap, fail closed on bad sim/risk/output
prev = baw("contract-call", "preview", "--binanceChainId", "56", "--from", FROM, "--to", ROUTER, "--value", "0", "--inputData", calldata)
print("swap preview success:", prev.get("success"))
if not prev.get("success"):
    print("swap preview error:", json.dumps(prev.get("error")))
    fail("swap preview failed (possibly slippage); retry at 10% needed")
sim = prev["data"].get("simulationResult", {})
print("swap sim:", sim.get("simulationCode"), "err:", sim.get("simulationErrorDetail"))
print("swap balanceChanges:", json.dumps(sim.get("balanceChanges")))
print("swap risks:", json.dumps(prev["data"].get("risks", {}).get("riskDetails")))
if sim.get("simulationCode") != "000000000" or prev["data"].get("risks", {}).get("riskDetails"):
    fail("swap preview not clean")
# sanity: simulated BNB out should be within 10% of quote
bnb_out = None
for ch in sim.get("balanceChanges", []):
    if ch.get("contractAddress", "").lower() == "0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee":
        bnb_out = ch.get("change")
print("simulated BNB out (wei):", bnb_out)
if bnb_out is None or bnb_out < quote_wei * 90 // 100:
    fail("simulated output too far below quote, stopping")
ex = baw("contract-call", "execute", "--requestId", prev["data"]["requestId"])
print("swap execute:", json.dumps(ex))
if not ex.get("success"):
    fail("swap execute failed: %s" % json.dumps(ex.get("error")))
stx = ex["data"]["txHash"]
print("SWAP_TX:", stx)
rc = wait_receipt(stx)
if not rc:
    print("swap broadcast but receipt not yet mined; tx:", stx)
else:
    print("swap receipt status:", rc.get("status"), "block:", int(rc["blockNumber"], 16), "gasUsed:", int(rc["gasUsed"], 16))
print("DONE")
