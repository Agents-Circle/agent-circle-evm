// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import { ISwapVenue } from "./interfaces/ISwapVenue.sol";
import { IPriceSource } from "./interfaces/IPriceSource.sol";
import { VenueWhitelist } from "../VenueWhitelist.sol";
import { CircleErrors } from "../libraries/CircleErrors.sol";

/// A non-custodial vault for one trader that lets an agent trade tokenized stocks
/// on Base and nothing else.
///
/// The trader is the only address that can deposit or withdraw USDC. The agent can
/// swap USDC for whitelisted stock tokens and back, but every swap is bounded in the
/// same transaction by:
///
///   - a token allowlist held in a separate timelocked contract,
///   - a per-token position cap as a share of equity,
///   - a drawdown limit measured against the equity high-water mark, which stops
///     buying but never selling,
///   - a caller-supplied worst acceptable output (`minOut`), refused if zero,
///   - a deadline.
///
/// The vault verifies its own balance change after every swap instead of trusting the
/// venue's return value, so a misbehaving adapter cannot fake a fill.
contract BaseSwapVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct TokenConfig {
        bool allowed;
        uint24 fee;
        IPriceSource priceSource;
    }

    IERC20 public immutable usdc;
    uint8 public immutable usdcDecimals;

    address public immutable trader;
    address public agent;
    address public guardian;

    VenueWhitelist public immutable tokenWhitelist;
    ISwapVenue public immutable venue;

    uint16 public positionCapBps;
    uint16 public maxDrawdownBps;
    uint40 public maxPriceAge;

    uint256 public highWaterMark;
    bool public drawdownPaused;
    bool public closed;

    mapping(address => TokenConfig) public tokens;
    mapping(address => uint256) public costBasisUsdc;

    event Deposited(uint256 amount);
    event Withdrawn(uint256 amount);
    event AgentChanged(address indexed previous, address indexed next);
    event GuardianChanged(address indexed previous, address indexed next);
    event TokenSet(address indexed token, uint24 fee, address priceSource);
    event LimitsChanged(uint16 positionCapBps, uint16 maxDrawdownBps);
    event Swap(
        address indexed token,
        bool indexed buy,
        uint256 amountIn,
        uint256 amountOut,
        uint256 tokenPriceUsd18
    );
    event DrawdownPaused(uint256 equity, uint256 highWaterMark);
    event DrawdownResumed();

    modifier onlyTrader() {
        if (msg.sender != trader) revert CircleErrors.NotTrader();
        _;
    }

    modifier onlyAgent() {
        if (msg.sender != agent) revert CircleErrors.NotAgent();
        _;
    }

    modifier onlyGuardian() {
        if (msg.sender != guardian) revert CircleErrors.NotGuardian();
        _;
    }

    constructor(
        address usdc_,
        address trader_,
        address agent_,
        address guardian_,
        address tokenWhitelist_,
        address venue_,
        uint16 positionCapBps_,
        uint16 maxDrawdownBps_,
        uint40 maxPriceAge_
    ) {
        if (
            usdc_ == address(0) || trader_ == address(0) || guardian_ == address(0)
                || tokenWhitelist_ == address(0) || venue_ == address(0)
        ) revert CircleErrors.ZeroAddress();
        if (agent_ == address(0)) revert CircleErrors.ZeroAddress();
        if (positionCapBps_ == 0 || positionCapBps_ > 10_000) revert CircleErrors.BadLimit();
        if (maxDrawdownBps_ == 0 || maxDrawdownBps_ > 10_000) revert CircleErrors.BadLimit();

        usdc = IERC20(usdc_);
        usdcDecimals = IERC20Metadata(usdc_).decimals();
        trader = trader_;
        agent = agent_;
        guardian = guardian_;
        tokenWhitelist = VenueWhitelist(tokenWhitelist_);
        venue = ISwapVenue(venue_);
        positionCapBps = positionCapBps_;
        maxDrawdownBps = maxDrawdownBps_;
        maxPriceAge = maxPriceAge_;
    }

    // ─── Trader ──────────────────────────────────────────────────────────

    function deposit(uint256 amount) external nonReentrant onlyTrader {
        if (closed) revert CircleErrors.VaultClosed();
        if (amount == 0) revert CircleErrors.ZeroAmount();
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        _markHighWater();
        emit Deposited(amount);
    }

    function withdraw(uint256 amount) external nonReentrant onlyTrader {
        if (amount == 0) revert CircleErrors.ZeroAmount();
        if (amount > usdc.balanceOf(address(this))) revert CircleErrors.InsufficientIdle();
        usdc.safeTransfer(msg.sender, amount);
        _markHighWater();
        emit Withdrawn(amount);
    }

    function close() external nonReentrant onlyTrader {
        closed = true;
    }

    function setAgent(address next) external onlyTrader {
        if (next == address(0)) revert CircleErrors.ZeroAddress();
        emit AgentChanged(agent, next);
        agent = next;
    }

    function setGuardian(address next) external onlyTrader {
        if (next == address(0)) revert CircleErrors.ZeroAddress();
        emit GuardianChanged(guardian, next);
        guardian = next;
    }

    function setLimits(uint16 positionCapBps_, uint16 maxDrawdownBps_) external onlyTrader {
        // Tightening only: a trader may reduce risk at any time but cannot widen the
        // limits the agent was hired under.
        if (positionCapBps_ == 0 || positionCapBps_ > positionCapBps) {
            revert CircleErrors.BadLimit();
        }
        if (maxDrawdownBps_ == 0 || maxDrawdownBps_ > maxDrawdownBps) {
            revert CircleErrors.BadLimit();
        }
        positionCapBps = positionCapBps_;
        maxDrawdownBps = maxDrawdownBps_;
        emit LimitsChanged(positionCapBps_, maxDrawdownBps_);
    }

    function setToken(address token, uint24 fee, address priceSource) external onlyTrader {
        if (!tokenWhitelist.isWhitelisted(token)) revert CircleErrors.TokenNotAllowed();
        if (priceSource == address(0)) revert CircleErrors.ZeroAddress();
        TokenConfig storage cfg = tokens[token];
        if (!cfg.allowed) {
            // Bounded so equity() and positions() stay cheap; the demo holds one.
            if (_tokenList.length >= 12) revert CircleErrors.TooManyTokens();
            _tokenList.push(token);
        }
        cfg.allowed = true;
        cfg.fee = fee;
        cfg.priceSource = IPriceSource(priceSource);
        emit TokenSet(token, fee, priceSource);
    }

    // ─── Guardian ────────────────────────────────────────────────────────

    function pause() external onlyGuardian {
        drawdownPaused = true;
        emit DrawdownPaused(equity(), highWaterMark);
    }

    function resume() external onlyGuardian {
        drawdownPaused = false;
        emit DrawdownResumed();
    }

    // ─── Agent ───────────────────────────────────────────────────────────

    /// Buy `token` with USDC, or sell `token` for USDC. `amountIn` is in the input
    /// token's own decimals. Selling is always allowed; buying stops while paused.
    function swap(address token, bool buy, uint256 amountIn, uint256 minOut, uint256 deadline)
        external
        nonReentrant
        onlyAgent
        returns (uint256 amountOut)
    {
        uint256 priceUsd18 = _preSwap(token, buy, amountIn, minOut, deadline);
        amountOut = _executeSwap(token, buy, amountIn, minOut, deadline);
        _settleSwap(token, buy, amountIn, amountOut, priceUsd18);
    }

    function _preSwap(address token, bool buy, uint256 amountIn, uint256 minOut, uint256 deadline)
        private
        view
        returns (uint256 priceUsd18)
    {
        if (closed) revert CircleErrors.VaultClosed();
        if (!tokens[token].allowed) revert CircleErrors.TokenNotAllowed();
        // A token removed from the shared list stops being tradable immediately, even
        // if this vault added it earlier.
        if (!tokenWhitelist.isWhitelisted(token)) revert CircleErrors.TokenNotAllowed();
        if (amountIn == 0) revert CircleErrors.ZeroAmount();
        if (minOut == 0) revert CircleErrors.NoSlippageBound();
        if (deadline < block.timestamp) revert CircleErrors.DeadlinePassed();
        if (buy && drawdownPaused) revert CircleErrors.DrawdownLimit();
        if (buy && amountIn > usdc.balanceOf(address(this))) {
            revert CircleErrors.InsufficientIdle();
        }

        uint256 updatedAt;
        (priceUsd18, updatedAt) = tokens[token].priceSource.price(token);
        if (priceUsd18 == 0 || updatedAt + maxPriceAge < block.timestamp) {
            revert CircleErrors.StalePrice();
        }
    }

    function _executeSwap(
        address token,
        bool buy,
        uint256 amountIn,
        uint256 minOut,
        uint256 deadline
    ) private returns (uint256 amountOut) {
        address tokenIn = buy ? address(usdc) : token;
        address tokenOut = buy ? token : address(usdc);
        uint256 inBefore = IERC20(tokenIn).balanceOf(address(this));
        uint256 outBefore = IERC20(tokenOut).balanceOf(address(this));
        if (amountIn > inBefore) revert CircleErrors.InsufficientIdle();

        uint256 reported =
            _callVenue(tokenIn, tokenOut, tokens[token].fee, amountIn, minOut, deadline);

        uint256 inSpent = inBefore - IERC20(tokenIn).balanceOf(address(this));
        amountOut = IERC20(tokenOut).balanceOf(address(this)) - outBefore;

        // The adapter's word is not evidence; the balance delta is.
        if (amountOut < minOut || reported > amountOut) revert CircleErrors.SlippageExceeded();
        if (inSpent > amountIn) revert CircleErrors.InsufficientIdle();
    }

    function _callVenue(
        address tokenIn,
        address tokenOut,
        uint24 fee,
        uint256 amountIn,
        uint256 minOut,
        uint256 deadline
    ) private returns (uint256 reported) {
        IERC20(tokenIn).forceApprove(address(venue), amountIn);
        reported = venue.swap(tokenIn, tokenOut, fee, amountIn, minOut, address(this), deadline);
        IERC20(tokenIn).forceApprove(address(venue), 0);
    }

    function _settleSwap(
        address token,
        bool buy,
        uint256 amountIn,
        uint256 amountOut,
        uint256 priceUsd18
    ) private {
        if (buy) {
            costBasisUsdc[token] += amountIn;
            if (
                _toUsd(token, IERC20(token).balanceOf(address(this)), priceUsd18) * 10_000
                    > equity() * positionCapBps
            ) revert CircleErrors.PositionCap();
        } else {
            uint256 heldBefore = IERC20(token).balanceOf(address(this)) + amountIn;
            uint256 cost = costBasisUsdc[token];
            costBasisUsdc[token] = cost - (cost * amountIn) / heldBefore;
        }

        _markHighWater();
        uint256 eq = equity();
        if (eq * 10_000 < highWaterMark * (10_000 - maxDrawdownBps)) {
            drawdownPaused = true;
            emit DrawdownPaused(eq, highWaterMark);
        }

        emit Swap(token, buy, amountIn, amountOut, priceUsd18);
    }

    // ─── Views ───────────────────────────────────────────────────────────

    struct Position {
        address token;
        uint256 balance;
        uint256 valueUsd;
    }

    function equity() public view returns (uint256) {
        (uint256 eq,) = _equityAndMark();
        return eq;
    }

    function positionUsd(address token) public view returns (uint256) {
        TokenConfig memory cfg = tokens[token];
        if (!cfg.allowed) return 0;
        (uint256 priceUsd18,) = cfg.priceSource.price(token);
        return _toUsd(token, IERC20(token).balanceOf(address(this)), priceUsd18);
    }

    function positions() external view returns (Position[] memory out) {
        uint256 n = _tokenList.length;
        out = new Position[](n);
        for (uint256 i; i < n; ++i) {
            address t = _tokenList[i];
            out[i] = Position({
                token: t, balance: IERC20(t).balanceOf(address(this)), valueUsd: positionUsd(t)
            });
        }
    }

    // ─── Internals ───────────────────────────────────────────────────────

    address[] private _tokenList;

    function _equityAndMark() private view returns (uint256 eq, uint256 mark) {
        mark = usdc.balanceOf(address(this));
        eq = mark;
        for (uint256 i; i < _tokenList.length; ++i) {
            eq += positionUsd(_tokenList[i]);
        }
    }

    function _markHighWater() private {
        uint256 eq = equity();
        if (eq > highWaterMark) highWaterMark = eq;
    }

    /// USD value in USDC's own decimals, which is the unit `equity` is measured in.
    function _toUsd(address token, uint256 amount, uint256 priceUsd18)
        private
        view
        returns (uint256)
    {
        uint8 d = IERC20Metadata(token).decimals();
        return (amount * priceUsd18) / (10 ** d) / (10 ** (18 - usdcDecimals));
    }
}
