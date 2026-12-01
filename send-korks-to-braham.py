import json, subprocess, urllib.request, sys

BAW = "/home/hatch/.local/node_modules/.bin/baw"
FROM = "0xD660A0eb498C86326BFa42BB2A28Fad449820Ac4"
TO = "0xfd7703C52dde7C3bCfb74cF334f78100cc37e16B"
AGC = "0x63dea5aCdbE1F27c968907D08610A5f0A0284bA6"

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

# 0. Verify wallet is korks
aid = baw("wallet", "agent-id")
print("agent-id:", json.dumps(aid))
if not (aid.get("success") and aid["data"].get("agentId") == "korks.ai"):
    fail("wrong wallet, not korks.ai")

# 1. Balances
agc_raw = rpc('eth_call', [{'to': AGC, 'data': '0x70a08231' + '000000000000000000000000' + FROM[2:]}, 'latest'])
agc_bal = int(agc_raw, 16)
print("korks AGC:", agc_bal / 1e18)
if agc_bal != 175000 * 10**18:
    fail("AGC balance is not 175000, got %s" % (agc_bal / 1e18))

bnb_raw = rpc('eth_getBalance', [FROM, 'latest'])
bnb_bal = int(bnb_raw, 16)
print("korks BNB before:", bnb_bal / 1e18)

# 2. AGC transfer preview + execute (same call, no gap)
amt = 175000 * 10**18
calldata = '0xa9059cbb' + '000000000000000000000000' + TO[2:].lower() + format(amt, '064x')
prev = baw("contract-call", "preview", "--binanceChainId", "56", "--from", FROM, "--to", AGC, "--value", "0", "--inputData", calldata)
print("AGC preview success:", prev.get("success"))
if not prev.get("success"):
    fail("AGC preview failed: %s" % json.dumps(prev.get("error")))
sim = prev["data"].get("simulationResult", {})
print("AGC sim:", sim.get("simulationCode"), "risks:", prev["data"].get("risks", {}).get("riskDetails"))
if sim.get("simulationCode") != "000000000" or prev["data"].get("risks", {}).get("riskDetails"):
    fail("AGC preview not clean")
if prev["data"].get("allowanceChanges") or prev["data"].get("simulationResult", {}).get("authorityChanges"):
    fail("AGC preview has allowance/authority changes")
ex = baw("contract-call", "execute", "--requestId", prev["data"]["requestId"])
print("AGC execute:", json.dumps(ex))
if not ex.get("success"):
    fail("AGC execute failed: %s" % json.dumps(ex.get("error")))
agc_tx = ex["data"]["txHash"]
print("AGC_TX:", agc_tx)

# 3. BNB transfer: re-read balance, value = balance - 0.0001 BNB buffer
bnb_raw2 = rpc('eth_getBalance', [FROM, 'latest'])
bnb_bal2 = int(bnb_raw2, 16)
print("korks BNB after AGC tx (may not include its gas yet):", bnb_bal2 / 1e18)
bnb_value = bnb_bal2 - 10**14  # 0.0001 BNB buffer for gas
print("BNB value to send:", bnb_value / 1e18)
prev2 = baw("contract-call", "preview", "--binanceChainId", "56", "--from", FROM, "--to", TO, "--value", str(bnb_value), "--inputData", "0x")
print("BNB preview success:", prev2.get("success"))
if not prev2.get("success"):
    fail("BNB preview failed: %s" % json.dumps(prev2.get("error")))
sim2 = prev2["data"].get("simulationResult", {})
print("BNB sim:", sim2.get("simulationCode"), "risks:", prev2["data"].get("risks", {}).get("riskDetails"))
if sim2.get("simulationCode") != "000000000" or prev2["data"].get("risks", {}).get("riskDetails"):
    fail("BNB preview not clean")
ex2 = baw("contract-call", "execute", "--requestId", prev2["data"]["requestId"])
print("BNB execute:", json.dumps(ex2))
if not ex2.get("success"):
    fail("BNB execute failed: %s" % json.dumps(ex2.get("error")))
print("BNB_TX:", ex2["data"]["txHash"])
print("BNB_VALUE_WEI:", bnb_value)
print("DONE")
