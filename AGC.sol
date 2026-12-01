// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPancakeFactory, IPancakePair, IPancakeRouter02} from "./interfaces/IPancake.sol";

/// @title Agentic Coin (AGC)
/// @notice Capped ERC20 (210B). Deploy mints 31.5B (pool, foundation, marketing); the rest is minted on demand by
///         AGCMinter. Before `openTrading` only lpAdder -> pair transfers succeed. After opening, buys and sells on the
///         PancakeSwap V2 pair pay 2% (1% swapped to BNB for opsWallet, 1% added back as liquidity to DEAD), and 99% in
///         the opening block (sent to opsWallet as AGC). No owner, no upgrade path, no parameter setters.
contract AGC is ERC20 {
    uint256 public constant MAX_SUPPLY = 210_000_000_000e18;
    uint256 public constant LP_AMOUNT = 21_000_000_000e18;
    uint256 public constant FOUNDATION_AMOUNT = 4_200_000_000e18;
    uint256 public constant MARKETING_AMOUNT = 6_300_000_000e18;

    uint256 public constant TAX_BPS = 200;
    uint256 public constant SNIPE_TAX_BPS = 9_900;
    uint256 private constant BPS = 10_000;

    uint256 public constant SWAP_THRESHOLD = 0.1 ether;
    uint256 public constant SWAP_MAX = 0.5 ether;
    /// @dev Per-swap value cap is min(SWAP_MAX, pair WBNB reserve * 2%).
    uint256 public constant SWAP_MAX_POOL_BPS = 200;

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    address public immutable minter;
    address public immutable lpAdder;
    address public immutable opsWallet;
    address public immutable foundation;
    address public immutable marketing;
    IPancakeRouter02 public immutable router;
    address public immutable WBNB;
    address public immutable pair;
    uint256 public immutable minWbnbReserve;
    bool private immutable agcIsToken0;

    /// @dev trading, inSwap, openBlock and openTime share one slot.
    bool public trading;
    bool private inSwap;
    uint64 public openBlock;
    uint64 public openTime;

    /// @dev Tax backlog in AGC held by this contract, pending swapBack.
    uint128 public opsOwed;
    uint128 public lpOwed;

    event TradingOpened(uint256 blockNumber, uint256 time);
    event SnipeTax(address indexed from, address indexed to, uint256 tax);
    event SwapBack(uint256 agcSold, uint256 bnbToOps, uint256 agcToLp, uint256 bnbToLp);
    event SwapBackFailed();

    error ZeroAddress();
    error ZeroReserve();
    error TradingNotOpen();
    error AlreadyOpen();
    error NotLpAdder();
    /// @param which 1 = AGC reserve short, 2 = WBNB reserve short, 3 = pair has no LP minted
    error OpenCheckFailed(uint8 which);
    error NotMinter();
    error CapExceeded();
    error OnlySelf();
    error BelowThreshold();
    error SwapBusy();
    error TransferFailed();

    constructor(
        address minter_,
        address lpAdder_,
        address opsWallet_,
        address foundation_,
        address marketing_,
        address router_,
        uint256 minWbnbReserve_
    ) ERC20("Agentic Coin", "AGC") {
        if (
            minter_ == address(0) || lpAdder_ == address(0) || opsWallet_ == address(0) || foundation_ == address(0)
                || marketing_ == address(0) || router_ == address(0)
        ) revert ZeroAddress();
        if (minWbnbReserve_ == 0) revert ZeroReserve();

        minter = minter_;
        lpAdder = lpAdder_;
        opsWallet = opsWallet_;
        foundation = foundation_;
        marketing = marketing_;
        router = IPancakeRouter02(router_);
        minWbnbReserve = minWbnbReserve_;

        address wbnb = IPancakeRouter02(router_).WETH();
        IPancakeFactory factory = IPancakeFactory(IPancakeRouter02(router_).factory());
        // The pair may have been pre-created at the predicted address; reuse it.
        address p = factory.getPair(address(this), wbnb);
        if (p == address(0)) p = factory.createPair(address(this), wbnb);
        WBNB = wbnb;
        pair = p;
        agcIsToken0 = address(this) < wbnb;

        _mint(lpAdder_, LP_AMOUNT);
        _mint(foundation_, FOUNDATION_AMOUNT);
        _mint(marketing_, MARKETING_AMOUNT);

        _approve(address(this), router_, type(uint256).max);
    }

    receive() external payable {}

    /// @notice Minter-only issuance, bounded by MAX_SUPPLY.
    function mint(address to, uint256 amount) external {
        if (msg.sender != minter) revert NotMinter();
        if (totalSupply() + amount > MAX_SUPPLY) revert CapExceeded();
        _mint(to, amount);
    }

    /// @notice One-time opening by lpAdder. Requires the pool to hold at least LP_AMOUNT AGC and minWbnbReserve WBNB,
    ///         and LP to have been minted. LP need not be burned.
    /// @dev The totalSupply check rejects reserves written by sync() with no mint: otherwise the first pair.mint
    ///      after opening would receive nearly all LP.
    function openTrading() external {
        if (msg.sender != lpAdder) revert NotLpAdder();
        if (trading) revert AlreadyOpen();

        (uint256 rAgc, uint256 rWbnb) = _reserves();
        if (rAgc < LP_AMOUNT) revert OpenCheckFailed(1);
        if (rWbnb < minWbnbReserve) revert OpenCheckFailed(2);
        if (IPancakePair(pair).totalSupply() == 0) revert OpenCheckFailed(3);

        trading = true;
        openBlock = uint64(block.number);
        openTime = uint64(block.timestamp);
        emit TradingOpened(block.number, block.timestamp);
    }

    /// @dev Rules by from/to only, in order: mint; pre-open (lpAdder -> pair only); wallet transfer; minter/self exempt;
    ///      opening block 99%; otherwise 2%, and a sell first tries to swap the backlog.
    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0)) {
            super._update(from, to, value);
            return;
        }
        if (!trading) {
            if (from == lpAdder && to == pair) {
                super._update(from, to, value);
                return;
            }
            revert TradingNotOpen();
        }
        bool isSell = to == pair;
        if (from != pair && !isSell) {
            super._update(from, to, value);
            return;
        }
        if (from == minter || to == minter || from == address(this) || to == address(this)) {
            super._update(from, to, value);
            return;
        }
        if (block.number == openBlock) {
            uint256 snipe = value * SNIPE_TAX_BPS / BPS;
            super._update(from, opsWallet, snipe);
            super._update(from, to, value - snipe);
            emit SnipeTax(from, to, snipe);
            return;
        }
        if (isSell && !inSwap) _maybeSwapBack();
        uint256 tax = value * TAX_BPS / BPS;
        if (tax != 0) {
            super._update(from, address(this), tax);
            uint256 opsPart = tax / 2;
            opsOwed += uint128(opsPart);
            lpOwed += uint128(tax - opsPart);
        }
        super._update(from, to, value - tax);
    }

    /// @dev Called on sells. Any failure (including out-of-gas) emits SwapBackFailed and keeps the backlog.
    function _maybeSwapBack() private {
        if (!_aboveThreshold()) return;
        try this.swapBackSelf() {}
        catch {
            emit SwapBackFailed();
        }
    }

    /// @notice Public swap of the tax backlog. Reverts below SWAP_THRESHOLD, before opening, or while a swap is running.
    function swapBack() external {
        if (!trading) revert TradingNotOpen();
        if (inSwap) revert SwapBusy();
        if (!_aboveThreshold()) revert BelowThreshold();
        _swapBack();
    }

    /// @dev Self-call target for _maybeSwapBack's try/catch.
    function swapBackSelf() external {
        if (msg.sender != address(this)) revert OnlySelf();
        _swapBack();
    }

    function _aboveThreshold() private view returns (bool) {
        uint256 total = uint256(opsOwed) + lpOwed;
        if (total == 0) return false;
        (uint256 rAgc, uint256 rWbnb) = _reserves();
        return rAgc != 0 && total * rWbnb / rAgc >= SWAP_THRESHOLD;
    }

    /// @dev Sells the ops share plus half the LP share, adds the other LP half with its BNB to DEAD, and sends all BNB
    ///      left in this contract to opsWallet. amountOutMin is 0; impact is bounded by the per-swap cap.
    function _swapBack() private {
        inSwap = true;

        uint256 opsAmt = opsOwed;
        uint256 lpAmt = lpOwed;
        (uint256 rAgc, uint256 rWbnb) = _reserves();
        uint256 value = (opsAmt + lpAmt) * rWbnb / rAgc;
        uint256 cap = rWbnb * SWAP_MAX_POOL_BPS / BPS;
        if (cap > SWAP_MAX) cap = SWAP_MAX;
        if (value > cap) {
            opsAmt = opsAmt * cap / value;
            lpAmt = lpAmt * cap / value;
        }
        opsOwed -= uint128(opsAmt);
        lpOwed -= uint128(lpAmt);

        uint256 lpHalf = lpAmt / 2;
        uint256 lpKeep = lpAmt - lpHalf;
        uint256 sellAmt = opsAmt + lpHalf;

        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = WBNB;
        uint256 balBefore = address(this).balance;
        router.swapExactTokensForETHSupportingFeeOnTransferTokens(sellAmt, 0, path, address(this), block.timestamp);
        uint256 got = address(this).balance - balBefore;

        uint256 opsBnb = got * opsAmt / sellAmt;
        uint256 lpBnb = got - opsBnb;
        (uint256 agcToLp, uint256 bnbToLp,) =
            router.addLiquidityETH{value: lpBnb}(address(this), lpKeep, 0, 0, DEAD, block.timestamp);

        uint256 toOps = address(this).balance;
        (bool ok,) = opsWallet.call{value: toOps}("");
        if (!ok) revert TransferFailed();

        inSwap = false;
        emit SwapBack(sellAmt, toOps, agcToLp, bnbToLp);
    }

    function _reserves() private view returns (uint256 rAgc, uint256 rWbnb) {
        (uint112 r0, uint112 r1,) = IPancakePair(pair).getReserves();
        (rAgc, rWbnb) = agcIsToken0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }
}
