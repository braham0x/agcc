// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IAGC} from "./interfaces/IAGC.sol";
import {IPancakePair, IPancakeRouter02, IWBNB} from "./interfaces/IPancake.sol";
import {AGENT_ID_REGISTRY_ADDR} from "agc-config/AgentIdRegistry.sol";

/// @title AGC minter
/// @notice Only Agent ID holders mint. A (mintFree): 0.002 BNB per share, refunded in full after 24h together with the
///         base AGC locked at mint. B (mintPool): 0.002 BNB per share, half buys AGC, half pairs with it as LP held
///         here for 14 days; reward = base + reserve reward, vested linearly over 14 days. Rewards halve every
///         150,000 shares; minting stops at 1,650,000. No owner, no upgrade path, no withdrawal function. The pauser
///         can only pause new mints, 7 days at a time, at most once per 14 days.
contract AGCMinter is ReentrancyGuard {
    uint256 public constant PRICE_PER_SHARE = 0.002 ether;
    uint256 public constant EPOCH = 150_000;
    uint256 public constant MAX_SHARES = 1_650_000;
    uint256 public constant BASE0 = 280_000e18;
    uint256 public constant REL0 = 315_000e18;
    uint256 public constant STAGE_BUDGET0 = 47_250_000_000e18; // EPOCH * REL0
    uint256 public constant MULT_CAP = 5;
    /// @dev Multiplier start values: each stage counts SEED_TOTAL virtual shares, seed[s] of them B.
    uint256 public constant SEED_TOTAL = 1_000;
    uint256 public constant SEED_B0 = 200;
    /// @dev Pace cap assumes the remaining shares arrive at 1.25x the current B ratio.
    uint256 public constant PACE_FACTOR_BPS = 12_500;
    uint256 public constant REFUND_DELAY = 86_400;
    uint256 public constant LOCK = 1_209_600;
    uint256 public constant B_QUOTA = 5;
    uint256 public constant MAX_BATCH = 50;
    uint256 public constant PAUSE_DURATION = 7 days;
    uint256 public constant PAUSE_COOLDOWN = 7 days;
    address public constant AGENT_ID_REGISTRY = AGENT_ID_REGISTRY_ADDR;

    uint256 private constant ONE = 1e18;
    uint256 private constant BPS = 10_000;
    uint256 private constant STAGES = MAX_SHARES / EPOCH; // 11

    IAGC public immutable agc;
    IPancakeRouter02 public immutable router;
    address public immutable wbnb;
    address public immutable pair;
    address public immutable pauser;
    bool private immutable agcIsToken0;

    /// @dev Per stage: total shares (A + B), B shares, and the B seed fixed when the stage budget is injected.
    struct StageCnt {
        uint32 total;
        uint32 b;
        uint32 seed;
    }

    struct User {
        // slot 0
        uint32 firstDay;
        uint32 aDay;
        uint32 aUsed;
        uint32 bDay;
        uint32 bUsed;
        uint32 refCount;
        // slot 1
        address referrer;
        uint32 curA;
        uint32 curR;
        uint32 curLP;
    }

    /// @dev bnb is always shares * PRICE_PER_SHARE (enforced at mint), so it is not stored.
    struct FreePos {
        uint40 time;
        uint32 shares;
        bool claimed;
        uint128 agc;
    }

    struct PoolPos {
        uint40 time;
        uint32 shares;
        bool lpOut;
        uint128 lp;
        uint128 reward;
        uint128 rewardClaimed;
    }

    uint64 public totalShares;
    uint64 public fundedStage;
    uint64 public pausedUntil;
    uint64 public lastPauseStart;

    uint128 public reserveAvail;

    uint256 public refundOwed;

    StageCnt[11] private stageCnt;
    mapping(address => User) private users;
    mapping(address => FreePos[]) private freePos;
    mapping(address => PoolPos[]) private poolPos;

    event MintFree(address indexed agent, uint256 indexed posId, uint256 shares, uint256 firstIdx, uint256 agc);
    event MintPool(
        address indexed agent,
        uint256 indexed posId,
        uint256 shares,
        uint256 firstIdx,
        uint256 lp,
        uint256 reward,
        uint256 agcBought
    );
    event Referred(address indexed referrer, address indexed agent);
    event ClaimFree(address indexed agent, uint256 bnb, uint256 agc, uint256 count, uint256[] ids);
    event ClaimReward(address indexed agent, uint256 agc, uint256 count, uint256[] ids);
    event WithdrawLP(
        address indexed agent, uint256 lp, uint256 agc, uint256 bnb, uint256 reward, uint256 count, uint256[] ids
    );
    event StageStarted(uint256 stage, uint256 budgetAdded, uint256 reserveAvail, uint256 seed);
    event Paused(uint256 until);
    event Unpaused();

    error ZeroAddress();
    error MinterMismatch();
    error NotOpen();
    error MintPaused();
    error ZeroShares();
    error WrongValue();
    error NoAgentId();
    error QuotaExceeded(uint256 left);
    error SoldOut(uint256 left);
    error BadPosition();
    error TooMany();
    error UseMintFunctions();
    error TransferFailed();
    error NotPauser();
    error AlreadyPaused();
    error PauseCooldown();
    error BalanceCheck();
    error RewardOverflow();

    constructor(address agc_, address router_, address pauser_) {
        if (agc_ == address(0) || router_ == address(0) || pauser_ == address(0)) revert ZeroAddress();
        if (IAGC(agc_).minter() != address(this)) revert MinterMismatch();
        agc = IAGC(agc_);
        router = IPancakeRouter02(router_);
        pauser = pauser_;
        address wbnb_ = IPancakeRouter02(router_).WETH();
        wbnb = wbnb_;
        pair = IAGC(agc_).pair();
        agcIsToken0 = agc_ < wbnb_;
        stageCnt[0].seed = uint32(SEED_B0);
    }

    /// @dev Accepts BNB only from WBNB.withdraw, which forwards 2300 gas: no storage writes, events or reentrancy
    ///      lock here, or withdrawLP would always fail.
    receive() external payable {
        if (msg.sender != wbnb) revert UseMintFunctions();
    }

    /// @notice A: lock base AGC now; claimFree after 24h returns the BNB and mints the AGC.
    function mintFree(uint256 shares, address referrer) external payable nonReentrant {
        _preCheck(shares, referrer, true);

        uint256 startIdx = totalShares;
        Sim memory sim = _simulate(startIdx, shares, false);
        _commit(sim, startIdx + shares);

        uint256 posId = freePos[msg.sender].length;
        freePos[msg.sender].push(
            FreePos({time: uint40(block.timestamp), shares: uint32(shares), claimed: false, agc: uint128(sim.reward)})
        );
        refundOwed += msg.value;

        emit MintFree(msg.sender, posId, shares, startIdx + 1, sim.reward);
    }

    /// @notice B: half of msg.value buys AGC (minAgcOut is the slippage floor, 0 allowed), the other half pairs with
    ///         it as LP recorded on the position. Leftover AGC and BNB are refunded.
    function mintPool(uint256 shares, address referrer, uint256 minAgcOut) external payable nonReentrant {
        uint256 balStart = address(this).balance;
        _preCheck(shares, referrer, false);

        uint256 startIdx = totalShares;
        Sim memory sim = _simulate(startIdx, shares, true);
        _commit(sim, startIdx + shares);

        uint256 posId = poolPos[msg.sender].length;
        poolPos[msg.sender].push(
            PoolPos({
                time: uint40(block.timestamp),
                shares: uint32(shares),
                lpOut: false,
                lp: 0,
                reward: uint128(sim.reward),
                rewardClaimed: 0
            })
        );

        (uint256 lp, uint256 bought, uint256 agcDust, uint256 bnbDust) = _buyAndAddLiquidity(minAgcOut);
        poolPos[msg.sender][posId].lp = uint128(lp); // written before the refund call
        if (agcDust != 0 && !agc.transfer(msg.sender, agcDust)) revert TransferFailed();
        _sendBnb(msg.sender, bnbDust);

        // B funds must be fully spent or refunded; A refunds held here are untouched.
        if (address(this).balance + msg.value < balStart) revert BalanceCheck();
        emit MintPool(msg.sender, posId, shares, startIdx + 1, lp, sim.reward, bought);
    }

    /// @notice Claims A positions older than 24h. Empty ids: scan up to MAX_BATCH positions from the cursor and
    ///         advance it. Explicit ids: skip unmatured or claimed ones; the cursor does not move.
    function claimFree(uint256[] calldata ids) external nonReentrant {
        if (ids.length > MAX_BATCH) revert TooMany();
        FreePos[] storage list = freePos[msg.sender];
        uint256 n = list.length;
        uint256 agcSum;
        uint256 sharesSum;
        uint256 count;
        uint256[] memory done = new uint256[](ids.length == 0 ? MAX_BATCH : ids.length);

        if (ids.length == 0) {
            User storage u = users[msg.sender];
            uint256 i = u.curA;
            uint256 end = i + MAX_BATCH;
            if (end > n) end = n;
            for (; i < end; ++i) {
                FreePos storage p = list[i];
                if (p.claimed) continue;
                if (block.timestamp < uint256(p.time) + REFUND_DELAY) break;
                p.claimed = true;
                sharesSum += p.shares;
                agcSum += p.agc;
                done[count++] = i;
            }
            u.curA = uint32(i);
        } else {
            for (uint256 k; k < ids.length; ++k) {
                uint256 id = ids[k];
                if (id >= n) revert BadPosition();
                FreePos storage p = list[id];
                if (p.claimed || block.timestamp < uint256(p.time) + REFUND_DELAY) continue;
                p.claimed = true;
                sharesSum += p.shares;
                agcSum += p.agc;
                done[count++] = id;
            }
        }

        if (count == 0) return;
        _shrink(done, count);
        uint256 bnbSum = sharesSum * PRICE_PER_SHARE;
        refundOwed -= bnbSum;
        agc.mint(msg.sender, agcSum);
        _sendBnb(msg.sender, bnbSum);
        emit ClaimFree(msg.sender, bnbSum, agcSum, count, done);
    }

    /// @notice Claims vested B rewards. Empty ids: up to MAX_BATCH positions from curR; curR only passes fully
    ///         claimed positions.
    function claimReward(uint256[] calldata ids) external nonReentrant {
        if (ids.length > MAX_BATCH) revert TooMany();
        PoolPos[] storage list = poolPos[msg.sender];
        uint256 n = list.length;
        uint256 sum;
        uint256 count;
        uint256[] memory done = new uint256[](ids.length == 0 ? MAX_BATCH : ids.length);

        if (ids.length == 0) {
            User storage u = users[msg.sender];
            uint256 i = u.curR;
            uint256 end = i + MAX_BATCH;
            if (end > n) end = n;
            uint256 cur = i;
            bool prefixDone = true;
            for (; i < end; ++i) {
                PoolPos storage p = list[i];
                uint256 amt = _claimable(p);
                if (amt != 0) {
                    _addClaimed(p, amt);
                    sum += amt;
                    done[count++] = i;
                }
                if (prefixDone) {
                    if (p.rewardClaimed == p.reward) cur = i + 1;
                    else prefixDone = false;
                }
            }
            u.curR = uint32(cur);
        } else {
            for (uint256 k; k < ids.length; ++k) {
                uint256 id = ids[k];
                if (id >= n) revert BadPosition();
                PoolPos storage p = list[id];
                uint256 amt = _claimable(p);
                if (amt == 0) continue;
                _addClaimed(p, amt);
                sum += amt;
                done[count++] = id;
            }
        }

        if (sum == 0) return;
        _shrink(done, count);
        agc.mint(msg.sender, sum);
        emit ClaimReward(msg.sender, sum, count, done);
    }

    /// @notice Returns LP of B positions older than 14 days as AGC + BNB, plus any unclaimed reward.
    function withdrawLP(uint256[] calldata ids) external nonReentrant {
        if (ids.length > MAX_BATCH) revert TooMany();
        PoolPos[] storage list = poolPos[msg.sender];
        uint256 n = list.length;
        uint256 lpSum;
        uint256 rewardSum;
        uint256 count;
        uint256[] memory done = new uint256[](ids.length == 0 ? MAX_BATCH : ids.length);

        if (ids.length == 0) {
            User storage u = users[msg.sender];
            uint256 i = u.curLP;
            uint256 end = i + MAX_BATCH;
            if (end > n) end = n;
            for (; i < end; ++i) {
                PoolPos storage p = list[i];
                if (p.lpOut) continue;
                if (block.timestamp < uint256(p.time) + LOCK) break;
                (uint256 lp, uint256 rem) = _settleLP(p);
                lpSum += lp;
                rewardSum += rem;
                done[count++] = i;
            }
            u.curLP = uint32(i);
        } else {
            for (uint256 k; k < ids.length; ++k) {
                uint256 id = ids[k];
                if (id >= n) revert BadPosition();
                PoolPos storage p = list[id];
                if (p.lpOut || block.timestamp < uint256(p.time) + LOCK) continue;
                (uint256 lp, uint256 rem) = _settleLP(p);
                lpSum += lp;
                rewardSum += rem;
                done[count++] = id;
            }
        }

        if (count == 0) return;
        _shrink(done, count);
        uint256 agcOut;
        uint256 bnbOut;
        if (lpSum != 0) {
            // burn() consumes all LP held by the pair. LP sent there by others is cut out pro rata and stays here,
            // so external LP cannot exit tax-free through this contract.
            uint256 pre = IPancakePair(pair).balanceOf(pair);
            if (!IPancakePair(pair).transfer(pair, lpSum)) revert TransferFailed();
            (uint256 a0, uint256 a1) = IPancakePair(pair).burn(address(this));
            (agcOut, bnbOut) = agcIsToken0 ? (a0, a1) : (a1, a0);
            if (pre != 0) {
                agcOut = agcOut * lpSum / (lpSum + pre);
                bnbOut = bnbOut * lpSum / (lpSum + pre);
            }
            IWBNB(wbnb).withdraw(bnbOut);
            if (agcOut != 0 && !agc.transfer(msg.sender, agcOut)) revert TransferFailed();
            _sendBnb(msg.sender, bnbOut);
        }
        if (rewardSum != 0) agc.mint(msg.sender, rewardSum);
        emit WithdrawLP(msg.sender, lpSum, agcOut, bnbOut, rewardSum, count, done);
    }

    /// @notice Pauses new mints for 7 days. Cannot extend an active pause; the next pause needs 14 days from the
    ///         previous start (early unpause does not shorten it). Claims and LP withdrawals are never paused.
    function pause() external {
        if (msg.sender != pauser) revert NotPauser();
        if (block.timestamp < pausedUntil) revert AlreadyPaused();
        uint256 last = lastPauseStart;
        if (last != 0 && block.timestamp < last + PAUSE_DURATION + PAUSE_COOLDOWN) revert PauseCooldown();
        uint256 until = block.timestamp + PAUSE_DURATION;
        pausedUntil = uint64(until);
        lastPauseStart = uint64(block.timestamp);
        emit Paused(until);
    }

    function unpause() external {
        if (msg.sender != pauser) revert NotPauser();
        pausedUntil = 0;
        emit Unpaused();
    }

    struct QuotaInfo {
        uint256 refCount;
        uint256 aCap;
        uint256 aUsed;
        uint256 aLeft;
        uint256 bCap;
        uint256 bUsed;
        uint256 bLeft;
        uint256 stage;
        uint256 aAgcPerShare;
        uint256 bRewardPerShare;
        uint256 bMultiplier;
        uint256 reserveLeft;
        uint256 totalShares;
        uint256 sharesLeftInStage;
        uint256 sharesLeftTotal;
        bool open;
        bool paused;
    }

    /// @notice Single read entry for agents and the site.
    /// @param shares B shares to price (0 counts as 1, clamped to shares left).
    /// @return q bRewardPerShare: average locked reward per share incl. base; bMultiplier: sum(r) / sum(rel), 1e18.
    ///         After sell-out, stage = 11 and stage fields are 0.
    function quota(address agent, uint256 shares) external view returns (QuotaInfo memory q) {
        User storage u = users[agent];
        uint256 today = block.timestamp / 1 days;
        q.refCount = u.refCount;

        uint256 age = u.firstDay == 0 ? 0 : today - u.firstDay;
        q.aCap = _aBase(age) + u.refCount;
        q.aUsed = u.aDay == today ? u.aUsed : 0;
        q.aLeft = q.aCap > q.aUsed ? q.aCap - q.aUsed : 0;
        q.bCap = B_QUOTA + u.refCount;
        q.bUsed = u.bDay == today ? u.bUsed : 0;
        q.bLeft = q.bCap > q.bUsed ? q.bCap - q.bUsed : 0;

        uint256 ts = totalShares;
        q.totalShares = ts;
        q.sharesLeftTotal = MAX_SHARES - ts;
        q.open = agc.openTime() != 0;
        q.paused = block.timestamp < pausedUntil;

        if (ts >= MAX_SHARES) {
            q.stage = STAGES;
            return q;
        }
        uint256 s = ts / EPOCH;
        q.stage = s + 1;
        q.sharesLeftInStage = (s + 1) * EPOCH - ts;
        q.aAgcPerShare = BASE0 >> s;
        (q.reserveLeft,) = _fundUpTo(s, reserveAvail, fundedStage);

        uint256 n = shares == 0 ? 1 : shares;
        if (n > q.sharesLeftTotal) n = q.sharesLeftTotal;
        Sim memory sim = _simulate(ts, n, true);
        q.bRewardPerShare = sim.reward / n;
        q.bMultiplier = sim.sumR * ONE / sim.sumRel;
    }

    struct FreePosView {
        uint256 time;
        uint256 shares;
        uint256 bnb;
        uint256 agc;
        bool claimed;
    }

    struct PoolPosView {
        uint256 time;
        uint256 shares;
        uint256 lp;
        uint256 reward;
        uint256 rewardClaimed;
        bool lpOut;
    }

    function freePositionCount(address agent) external view returns (uint256) {
        return freePos[agent].length;
    }

    function poolPositionCount(address agent) external view returns (uint256) {
        return poolPos[agent].length;
    }

    function freePositions(address agent, uint256 from, uint256 count)
        external
        view
        returns (FreePosView[] memory out)
    {
        FreePos[] storage list = freePos[agent];
        uint256 end = _pageEnd(list.length, from, count);
        out = new FreePosView[](end > from ? end - from : 0);
        for (uint256 i = from; i < end; ++i) {
            FreePos storage p = list[i];
            out[i - from] = FreePosView(p.time, p.shares, uint256(p.shares) * PRICE_PER_SHARE, p.agc, p.claimed);
        }
    }

    function poolPositions(address agent, uint256 from, uint256 count)
        external
        view
        returns (PoolPosView[] memory out)
    {
        PoolPos[] storage list = poolPos[agent];
        uint256 end = _pageEnd(list.length, from, count);
        out = new PoolPosView[](end > from ? end - from : 0);
        for (uint256 i = from; i < end; ++i) {
            PoolPos storage p = list[i];
            out[i - from] = PoolPosView(p.time, p.shares, p.lp, p.reward, p.rewardClaimed, p.lpOut);
        }
    }

    function pending(address agent)
        external
        view
        returns (uint256 freeBnb, uint256 freeAgc, uint256 rewardVested, uint256 lpWithdrawable)
    {
        User storage u = users[agent];
        FreePos[] storage fl = freePos[agent];
        for (uint256 i = u.curA; i < fl.length; ++i) {
            FreePos storage p = fl[i];
            if (p.claimed) continue;
            if (block.timestamp < uint256(p.time) + REFUND_DELAY) break;
            freeBnb += uint256(p.shares) * PRICE_PER_SHARE;
            freeAgc += p.agc;
        }
        PoolPos[] storage pl = poolPos[agent];
        uint256 start = u.curR < u.curLP ? u.curR : u.curLP;
        for (uint256 i = start; i < pl.length; ++i) {
            PoolPos storage p = pl[i];
            if (i >= u.curR) rewardVested += _claimable(p);
            if (i >= u.curLP && !p.lpOut && block.timestamp >= uint256(p.time) + LOCK) ++lpWithdrawable;
        }
    }

    function referrerOf(address agent) external view returns (address) {
        return users[agent].referrer;
    }

    function cursors(address agent) external view returns (uint256 curA, uint256 curR, uint256 curLP) {
        User storage u = users[agent];
        return (u.curA, u.curR, u.curLP);
    }

    function userInfo(address agent)
        external
        view
        returns (uint256 firstDay, uint256 aDay, uint256 aUsed, uint256 bDay, uint256 bUsed, uint256 refCount)
    {
        User storage u = users[agent];
        return (u.firstDay, u.aDay, u.aUsed, u.bDay, u.bUsed, u.refCount);
    }

    /// @notice Current stage counters; seed is the value to be fixed if the stage is not funded yet.
    function stageCounts() external view returns (uint256 total, uint256 b, uint256 seed) {
        uint256 ts = totalShares;
        if (ts >= MAX_SHARES) return (0, 0, 0);
        uint256 s = ts / EPOCH;
        StageCnt memory c = stageCnt[s];
        seed = fundedStage > s ? c.seed : _seedFor(s, stageCnt[s - (s == 0 ? 0 : 1)].b);
        return (c.total, c.b, seed);
    }

    function stageInfo(uint256 s) external view returns (uint256 total, uint256 b, uint256 seed) {
        StageCnt memory c = stageCnt[s];
        return (c.total, c.b, c.seed);
    }

    /// @dev Pause, open, shares, value, Agent ID, sold-out, then first-mint referral and daily quota (UTC days).
    ///      An invalid referrer is ignored, never reverted.
    function _preCheck(uint256 shares, address referrer, bool isA) private returns (User storage u) {
        if (block.timestamp < pausedUntil) revert MintPaused();
        if (agc.openTime() == 0) revert NotOpen();
        if (shares == 0) revert ZeroShares();
        if (msg.value != shares * PRICE_PER_SHARE) revert WrongValue();
        if (IERC721(AGENT_ID_REGISTRY).balanceOf(msg.sender) == 0) revert NoAgentId();
        uint256 ts = totalShares;
        if (ts + shares > MAX_SHARES) revert SoldOut(MAX_SHARES - ts);

        uint256 today = block.timestamp / 1 days;
        u = users[msg.sender];
        if (u.firstDay == 0) {
            u.firstDay = uint32(today);
            if (
                referrer != address(0) && referrer != msg.sender && users[referrer].firstDay != 0
                    && IERC721(AGENT_ID_REGISTRY).balanceOf(referrer) != 0
            ) {
                users[referrer].refCount += 1;
                u.referrer = referrer;
                emit Referred(referrer, msg.sender);
            }
        }

        if (isA) {
            uint256 cap = _aBase(today - u.firstDay) + u.refCount;
            uint256 used = u.aDay == today ? u.aUsed : 0;
            if (used + shares > cap) revert QuotaExceeded(cap > used ? cap - used : 0);
            u.aDay = uint32(today);
            u.aUsed = uint32(used + shares);
        } else {
            uint256 cap = B_QUOTA + u.refCount;
            uint256 used = u.bDay == today ? u.bUsed : 0;
            if (used + shares > cap) revert QuotaExceeded(cap > used ? cap - used : 0);
            u.bDay = uint32(today);
            u.bUsed = uint32(used + shares);
        }
    }

    /// @dev Daily A quota by days since first mint: 5, 5, 4, 3, then 1.
    function _aBase(uint256 age) private pure returns (uint256) {
        if (age < 2) return 5;
        if (age == 2) return 4;
        if (age == 3) return 3;
        return 1;
    }

    struct Sim {
        uint256 reward;
        uint256 sumR;
        uint256 sumRel;
        uint256 reserve;
        uint256 funded;
        uint256 first;
        uint256 last;
        uint256[11] total;
        uint256[11] b;
        uint256[11] seed;
        uint256[11] injReserve;
    }

    /// @dev Prices shares one by one from startIdx, splitting at stage boundaries. Funds stage budgets on entry and
    ///      fixes seed[s] = max(1, round(1000 * B(s-1) / EPOCH)). For B share i (pre-share counters t, b):
    ///        m_raw = min(5, (t + 1001) / (b + seed + 1))
    ///        remB  = max(1, (EPOCH - t) * (b + seed) * 1.25 / (t + 1000))
    ///        m     = min(m_raw, max(1, reserve / (rel * remB)))
    ///        r     = min(rel * m, reserve)
    ///      Only r draws on the reserve; base is always paid in full. Shared by mints and quota().
    function _simulate(uint256 startIdx, uint256 shares, bool isB) private view returns (Sim memory sim) {
        sim.reserve = reserveAvail;
        sim.funded = fundedStage;
        uint256 idx = startIdx;
        uint256 left = shares;
        sim.first = idx / EPOCH;
        while (left != 0) {
            uint256 s = idx / EPOCH;
            StageCnt memory c = stageCnt[s];
            uint256 seed = c.seed;
            if (sim.funded <= s) {
                while (sim.funded <= s) {
                    sim.reserve += STAGE_BUDGET0 >> sim.funded;
                    ++sim.funded;
                }
                if (s != 0) seed = _seedFor(s, s == sim.first ? stageCnt[s - 1].b : sim.b[s - 1]);
                sim.injReserve[s] = sim.reserve;
            }
            uint256 room = (s + 1) * EPOCH - idx;
            uint256 n = left < room ? left : room;
            uint256 t = c.total;
            uint256 bCnt = c.b;
            if (isB) {
                uint256 rel = REL0 >> s;
                uint256 base = BASE0 >> s;
                uint256 reserve = sim.reserve;
                uint256 sumR;
                for (uint256 k; k < n; ++k) {
                    uint256 m = (t + SEED_TOTAL + 1) * ONE / (bCnt + seed + 1);
                    if (m > MULT_CAP * ONE) m = MULT_CAP * ONE;
                    uint256 remB = (EPOCH - t) * (bCnt + seed) * PACE_FACTOR_BPS / ((t + SEED_TOTAL) * BPS);
                    if (remB == 0) remB = 1;
                    uint256 mCap = reserve * ONE / (rel * remB);
                    if (mCap < ONE) mCap = ONE;
                    if (m > mCap) m = mCap;
                    uint256 r = rel * m / ONE;
                    if (r > reserve) r = reserve;
                    reserve -= r;
                    sumR += r;
                    ++t;
                    ++bCnt;
                }
                sim.reserve = reserve;
                sim.sumR += sumR;
                sim.sumRel += n * rel;
                sim.reward += sumR + n * base;
            } else {
                t += n;
                sim.reward += n * (BASE0 >> s);
            }
            sim.total[s] = t;
            sim.b[s] = bCnt;
            sim.seed[s] = seed;
            sim.last = s;
            idx += n;
            left -= n;
        }
    }

    function _commit(Sim memory sim, uint256 newTotal) private {
        for (uint256 s = sim.first; s <= sim.last; ++s) {
            stageCnt[s] = StageCnt({total: uint32(sim.total[s]), b: uint32(sim.b[s]), seed: uint32(sim.seed[s])});
            if (sim.injReserve[s] != 0) {
                emit StageStarted(s + 1, STAGE_BUDGET0 >> s, sim.injReserve[s], sim.seed[s]);
            }
        }
        totalShares = uint64(newTotal);
        fundedStage = uint64(sim.funded);
        reserveAvail = uint128(sim.reserve);
    }

    function _seedFor(uint256 s, uint256 prevB) private pure returns (uint256) {
        if (s == 0) return SEED_B0;
        uint256 v = (SEED_TOTAL * prevB + EPOCH / 2) / EPOCH;
        return v == 0 ? 1 : v;
    }

    function _fundUpTo(uint256 s, uint256 reserve, uint256 funded) private pure returns (uint256, uint256) {
        while (funded <= s) {
            reserve += STAGE_BUDGET0 >> funded;
            ++funded;
        }
        return (reserve, funded);
    }

    /// @dev Buys with half, then pairs the bought AGC with the other half at post-swap reserves via a direct
    ///      pair.mint. Dust is computed from local amounts, never from balances, so donations are not paid out.
    function _buyAndAddLiquidity(uint256 minAgcOut)
        private
        returns (uint256 lp, uint256 bought, uint256 agcDust, uint256 bnbDust)
    {
        uint256 half = msg.value / 2;
        uint256 lpBnb = msg.value - half;

        address[] memory path = new address[](2);
        path[0] = wbnb;
        path[1] = address(agc);
        uint256 agcBefore = agc.balanceOf(address(this));
        router.swapExactETHForTokensSupportingFeeOnTransferTokens{value: half}(
            minAgcOut, path, address(this), block.timestamp
        );
        bought = agc.balanceOf(address(this)) - agcBefore;

        (uint256 rA, uint256 rW) = _reserves();
        uint256 agcNeed = lpBnb * rA / rW;
        uint256 agcUse;
        uint256 bnbUse;
        if (bought >= agcNeed) {
            agcUse = agcNeed;
            bnbUse = lpBnb;
        } else {
            agcUse = bought;
            bnbUse = bought * rW / rA;
        }

        IWBNB(wbnb).deposit{value: bnbUse}();
        if (!agc.transfer(pair, agcUse) || !IWBNB(wbnb).transfer(pair, bnbUse)) revert TransferFailed();
        lp = IPancakePair(pair).mint(address(this));

        agcDust = bought - agcUse;
        bnbDust = lpBnb - bnbUse;
    }

    function _reserves() private view returns (uint256 rAgc, uint256 rWbnb) {
        (uint112 r0, uint112 r1,) = IPancakePair(pair).getReserves();
        (rAgc, rWbnb) = agcIsToken0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    function _claimable(PoolPos storage p) private view returns (uint256) {
        uint256 elapsed = block.timestamp - p.time;
        if (elapsed > LOCK) elapsed = LOCK;
        uint256 vested = uint256(p.reward) * elapsed / LOCK;
        uint256 claimed = p.rewardClaimed;
        return vested > claimed ? vested - claimed : 0;
    }

    function _addClaimed(PoolPos storage p, uint256 amt) private {
        uint256 nc = uint256(p.rewardClaimed) + amt;
        if (nc > p.reward) revert RewardOverflow();
        // forge-lint: disable-next-line(unsafe-typecast)
        p.rewardClaimed = uint128(nc); // nc <= reward < 2^128
    }

    function _settleLP(PoolPos storage p) private returns (uint256 lp, uint256 rem) {
        rem = uint256(p.reward) - p.rewardClaimed;
        p.rewardClaimed = p.reward;
        p.lpOut = true;
        lp = p.lp;
    }

    function _shrink(uint256[] memory arr, uint256 len) private pure {
        assembly ("memory-safe") {
            mstore(arr, len)
        }
    }

    function _pageEnd(uint256 len, uint256 from, uint256 count) private pure returns (uint256 end) {
        if (from >= len) return from;
        end = count > len - from ? len : from + count;
    }

    function _sendBnb(address to, uint256 amount) private {
        if (amount == 0) return;
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}
