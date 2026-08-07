// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "./interfaces/IERC20.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";

/**
 * @title LendingMarket
 * @notice Single-collateral money market. Suppliers deposit the base asset and earn interest;
 *         borrowers post collateral and draw the base asset against it. Balances are tracked as
 *         principal and scaled by a pair of global indices that advance with accrued interest.
 *
 * @dev This contract is deployed behind a TransparentUpgradeableProxy. Live markets hold real
 *      user balances in the storage layout below.
 *
 *      Scaling: all values are 1e18-fixed-point unless stated otherwise. Collateral prices are
 *      quoted by the oracle in base-asset terms, also 1e18.
 */
contract LendingMarket {
    // -------------------------------------------------------------------------------------------
    // Constants
    // -------------------------------------------------------------------------------------------

    uint256 internal constant FACTOR = 1e18;
    uint256 public constant MAX_BORROW_RATE_PER_SECOND = uint256(1e18) / 365 days; // ~100% APR
    uint256 public constant MAX_ORACLE_STALENESS = 1 days;

    // -------------------------------------------------------------------------------------------
    // Storage
    // -------------------------------------------------------------------------------------------

    // --- roles and wiring ---
    address public admin;
    address public pauseGuardian;
    IPriceOracle public oracle;
    IERC20 public baseToken;
    IERC20 public collateralToken;

    // --- accrual state ---
    uint256 public baseBorrowIndex;
    uint256 public baseSupplyIndex;
    uint256 public lastAccrualTime;

    // --- market totals (principal terms) ---
    uint256 public totalSupplyPrincipal;
    uint256 public totalBorrowPrincipal;
    uint256 public totalCollateral;

    // --- risk parameters ---
    uint256 public collateralFactor;
    uint256 public liquidationIncentive;
    uint256 public borrowRatePerSecond;

    // --- per-account state ---
    mapping(address => uint256) public supplyPrincipal;
    mapping(address => uint256) public borrowPrincipal;
    mapping(address => uint256) public collateralBalance;

    // --- circuit breaker ---
    bool public paused;

    bool private _initialized;

    // --- protocol reserves ---
    uint256 public reserveFactor;
    uint256 public reserves;

    // -------------------------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------------------------

    event Supply(address indexed account, uint256 amount);
    event Withdraw(address indexed account, uint256 amount);
    event SupplyCollateral(address indexed account, uint256 amount);
    event WithdrawCollateral(address indexed account, uint256 amount);
    event Borrow(address indexed account, uint256 amount);
    event Repay(address indexed account, uint256 amount);
    event Liquidate(address indexed liquidator, address indexed borrower, uint256 repaid, uint256 seized);
    event OracleUpdated(address indexed newOracle);
    event ParametersUpdated(uint256 collateralFactor, uint256 liquidationIncentive, uint256 borrowRate);
    event PausedSet(bool paused);
    event ReserveFactorUpdated(uint256 reserveFactor);
    event ReservesWithdrawn(address indexed to, uint256 amount);

    // -------------------------------------------------------------------------------------------
    // Modifiers
    // -------------------------------------------------------------------------------------------

    modifier onlyAdmin() {
        require(msg.sender == admin, "not admin");
        _;
    }

    modifier onlyGuardian() {
        require(msg.sender == pauseGuardian || msg.sender == admin, "not guardian");
        _;
    }

    modifier whenNotPaused() {
        require(!paused, "paused");
        _;
    }

    // -------------------------------------------------------------------------------------------
    // Initialization
    // -------------------------------------------------------------------------------------------

    function initialize(
        address admin_,
        address pauseGuardian_,
        address oracle_,
        address baseToken_,
        address collateralToken_,
        uint256 collateralFactor_,
        uint256 liquidationIncentive_,
        uint256 borrowRatePerSecond_
    ) external {
        require(!_initialized, "already initialized");
        require(admin_ != address(0), "zero admin");
        require(pauseGuardian_ != address(0), "zero guardian");
        require(oracle_ != address(0), "zero oracle");
        require(baseToken_ != address(0), "zero base token");
        require(collateralToken_ != address(0), "zero collateral token");
        require(collateralFactor_ <= FACTOR, "cf too high");
        require(liquidationIncentive_ >= FACTOR, "incentive below par");
        require(borrowRatePerSecond_ <= MAX_BORROW_RATE_PER_SECOND, "borrow rate too high");
        require(IERC20(baseToken_).decimals() == 18, "invalid base decimals");
        require(IERC20(collateralToken_).decimals() == 18, "invalid collateral decimals");
        require(IPriceOracle(oracle_).decimals() == 18, "invalid oracle decimals");
        _initialized = true;

        admin = admin_;
        pauseGuardian = pauseGuardian_;
        oracle = IPriceOracle(oracle_);
        baseToken = IERC20(baseToken_);
        collateralToken = IERC20(collateralToken_);

        collateralFactor = collateralFactor_;
        liquidationIncentive = liquidationIncentive_;
        borrowRatePerSecond = borrowRatePerSecond_;

        baseBorrowIndex = FACTOR;
        baseSupplyIndex = FACTOR;
        lastAccrualTime = block.timestamp;
    }

    // -------------------------------------------------------------------------------------------
    // Interest accrual
    // -------------------------------------------------------------------------------------------

    /// @notice Advances both indices to the current block timestamp.
    function accrueInterest() public {
        uint256 elapsed = block.timestamp - lastAccrualTime;
        if (elapsed == 0) return;

        uint256 interest = borrowRatePerSecond * elapsed;

        uint256 borrowsBefore = presentValueBorrow(totalBorrowPrincipal);
        uint256 suppliesBefore = presentValueSupply(totalSupplyPrincipal);

        baseBorrowIndex += (baseBorrowIndex * interest) / FACTOR;

        uint256 accruedInterest = (borrowsBefore * interest) / FACTOR;
        uint256 accruedToReserves = (accruedInterest * reserveFactor) / FACTOR;
        uint256 accruedToSuppliers = accruedInterest - accruedToReserves;

        reserves += accruedToReserves;

        if (suppliesBefore > 0) {
            baseSupplyIndex += (baseSupplyIndex * accruedToSuppliers) / suppliesBefore;
        }

        lastAccrualTime = block.timestamp;
    }

    // -------------------------------------------------------------------------------------------
    // Supplier actions
    // -------------------------------------------------------------------------------------------

    function supply(uint256 amount) external whenNotPaused {
        require(amount > 0, "zero amount");
        accrueInterest();

        uint256 balanceBefore = baseToken.balanceOf(address(this));
        _safeTransferFrom(baseToken, msg.sender, address(this), amount);
        uint256 received = baseToken.balanceOf(address(this)) - balanceBefore;
        require(received > 0, "zero received");

        uint256 principal = _principalForSupply(received);
        supplyPrincipal[msg.sender] += principal;
        totalSupplyPrincipal += principal;

        emit Supply(msg.sender, received);
    }

    function withdraw(uint256 amount) external whenNotPaused {
        require(amount > 0, "zero amount");
        accrueInterest();

        uint256 principal = _principalForSupply(amount);
        require(supplyPrincipal[msg.sender] >= principal, "insufficient balance");
        require(_availableBaseLiquidity() >= amount, "insufficient liquidity");

        supplyPrincipal[msg.sender] -= principal;
        totalSupplyPrincipal -= principal;

        _safeTransfer(baseToken, msg.sender, amount);

        emit Withdraw(msg.sender, amount);
    }

    // -------------------------------------------------------------------------------------------
    // Borrower actions
    // -------------------------------------------------------------------------------------------

    function supplyCollateral(uint256 amount) external whenNotPaused {
        require(amount > 0, "zero amount");

        uint256 balanceBefore = collateralToken.balanceOf(address(this));
        _safeTransferFrom(collateralToken, msg.sender, address(this), amount);
        uint256 received = collateralToken.balanceOf(address(this)) - balanceBefore;
        require(received > 0, "zero received");

        collateralBalance[msg.sender] += received;
        totalCollateral += received;

        emit SupplyCollateral(msg.sender, received);
    }

    function withdrawCollateral(uint256 amount) external whenNotPaused {
        require(amount > 0, "zero amount");
        require(collateralBalance[msg.sender] >= amount, "insufficient collateral");

        collateralBalance[msg.sender] -= amount;
        totalCollateral -= amount;

        require(isHealthy(msg.sender), "would be undercollateralized");

        _safeTransfer(collateralToken, msg.sender, amount);

        emit WithdrawCollateral(msg.sender, amount);
    }

    function borrow(uint256 amount) external whenNotPaused {
        require(amount > 0, "zero amount");
        accrueInterest();
        require(_availableBaseLiquidity() >= amount, "insufficient liquidity");

        uint256 principal = _principalForBorrow(amount);
        borrowPrincipal[msg.sender] += principal;
        totalBorrowPrincipal += principal;

        require(isHealthy(msg.sender), "would be undercollateralized");

        _safeTransfer(baseToken, msg.sender, amount);

        emit Borrow(msg.sender, amount);
    }

    function repay(uint256 amount) external {
        require(amount > 0, "zero amount");
        accrueInterest();

        uint256 owed = borrowBalanceOf(msg.sender);
        if (amount > owed) amount = owed;

        uint256 balanceBefore = baseToken.balanceOf(address(this));
        _safeTransferFrom(baseToken, msg.sender, address(this), amount);
        uint256 received = baseToken.balanceOf(address(this)) - balanceBefore;
        require(received > 0, "zero received");
        if (received > owed) received = owed;

        uint256 principal = received >= owed ? borrowPrincipal[msg.sender] : _principalForBorrow(received);

        borrowPrincipal[msg.sender] -= principal;
        totalBorrowPrincipal -= principal;

        emit Repay(msg.sender, received);
    }

    // -------------------------------------------------------------------------------------------
    // Liquidation
    // -------------------------------------------------------------------------------------------

    /**
     * @notice Repays part of an unhealthy borrower's debt in exchange for their collateral,
     *         plus the liquidation incentive.
     * @param borrower the account being liquidated
     * @param repayAmount how much of the borrower's debt the liquidator is repaying
     */
    function liquidate(address borrower, uint256 repayAmount) external whenNotPaused {
        require(repayAmount > 0, "zero amount");
        accrueInterest();

        require(!isHealthy(borrower), "borrower is healthy");

        uint256 owed = borrowBalanceOf(borrower);
        if (repayAmount > owed) repayAmount = owed;

        uint256 balanceBefore = baseToken.balanceOf(address(this));
        _safeTransferFrom(baseToken, msg.sender, address(this), repayAmount);
        uint256 received = baseToken.balanceOf(address(this)) - balanceBefore;
        require(received > 0, "zero received");
        if (received > owed) received = owed;

        uint256 seizeValue = (received * liquidationIncentive) / FACTOR;
        uint256 seizeAmount = (seizeValue * FACTOR) / getPrice();
        if (seizeAmount > collateralBalance[borrower]) {
            seizeAmount = collateralBalance[borrower];
        }

        uint256 principal = received >= owed ? borrowPrincipal[borrower] : _principalForBorrow(received);
        borrowPrincipal[borrower] -= principal;
        totalBorrowPrincipal -= principal;

        collateralBalance[borrower] -= seizeAmount;
        totalCollateral -= seizeAmount;

        _safeTransfer(collateralToken, msg.sender, seizeAmount);

        emit Liquidate(msg.sender, borrower, received, seizeAmount);
    }

    // -------------------------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------------------------

    function borrowBalanceOf(address account) public view returns (uint256) {
        return presentValueBorrow(borrowPrincipal[account]);
    }

    function supplyBalanceOf(address account) public view returns (uint256) {
        return presentValueSupply(supplyPrincipal[account]);
    }

    function presentValueBorrow(uint256 principal) public view returns (uint256) {
        return (principal * baseBorrowIndex) / FACTOR;
    }

    function presentValueSupply(uint256 principal) public view returns (uint256) {
        return (principal * baseSupplyIndex) / FACTOR;
    }

    /// @notice Fraction of supplied base currently borrowed, 1e18 scaled.
    /// @dev Multiplication is applied before the division so the 1e18 scale survives; the
    ///      intermediate cannot realistically overflow at supported market sizes.
    function utilization() public view returns (uint256) {
        uint256 supplied = presentValueSupply(totalSupplyPrincipal);
        if (supplied == 0) return 0;
        return (presentValueBorrow(totalBorrowPrincipal) * FACTOR) / supplied;
    }

    /// @notice True when the account's borrowing power covers its debt.
    function isHealthy(address account) public view returns (bool) {
        uint256 debt = borrowBalanceOf(account);
        if (debt == 0) return true;

        uint256 collateralValue = (collateralBalance[account] * getPrice()) / FACTOR;
        uint256 borrowingPower = (collateralValue * collateralFactor) / FACTOR;

        return borrowingPower >= debt;
    }

    /// @notice Collateral price in base-asset terms, 1e18 scaled.
    function getPrice() public view returns (uint256) {
        (uint80 roundId, int256 answer,, uint256 updatedAt, uint80 answeredInRound) = oracle.latestRoundData();
        require(answer > 0, "invalid price");
        require(updatedAt != 0, "incomplete oracle round");
        require(answeredInRound >= roundId, "stale oracle round");
        require(block.timestamp - updatedAt <= MAX_ORACLE_STALENESS, "stale oracle price");
        return uint256(answer);
    }

    // -------------------------------------------------------------------------------------------
    // Internal accounting helpers
    // -------------------------------------------------------------------------------------------

    function _principalForBorrow(uint256 amount) internal view returns (uint256) {
        return (amount * FACTOR) / baseBorrowIndex;
    }

    function _principalForSupply(uint256 amount) internal view returns (uint256) {
        return (amount * FACTOR) / baseSupplyIndex;
    }

    // -------------------------------------------------------------------------------------------
    // Administration
    // -------------------------------------------------------------------------------------------

    function setOracle(address newOracle) external onlyAdmin {
        require(newOracle != address(0), "zero oracle");
        require(IPriceOracle(newOracle).decimals() == 18, "invalid oracle decimals");
        oracle = IPriceOracle(newOracle);
        emit OracleUpdated(newOracle);
    }

    function setParameters(uint256 collateralFactor_, uint256 liquidationIncentive_, uint256 borrowRatePerSecond_)
        external
        onlyAdmin
    {
        require(collateralFactor_ <= FACTOR, "cf too high");
        require(liquidationIncentive_ >= FACTOR, "incentive below par");
        require(borrowRatePerSecond_ <= MAX_BORROW_RATE_PER_SECOND, "borrow rate too high");

        accrueInterest();

        collateralFactor = collateralFactor_;
        liquidationIncentive = liquidationIncentive_;
        borrowRatePerSecond = borrowRatePerSecond_;

        emit ParametersUpdated(collateralFactor_, liquidationIncentive_, borrowRatePerSecond_);
    }

    function setPaused(bool paused_) external onlyGuardian {
        paused = paused_;
        emit PausedSet(paused_);
    }

    function setAdmin(address newAdmin) external onlyAdmin {
        require(newAdmin != address(0), "zero admin");
        admin = newAdmin;
    }

    function setReserveFactor(uint256 reserveFactor_) external onlyAdmin {
        require(reserveFactor_ <= FACTOR, "reserve factor too high");

        accrueInterest();

        reserveFactor = reserveFactor_;

        emit ReserveFactorUpdated(reserveFactor_);
    }

    function withdrawReserves(address to, uint256 amount) external onlyAdmin {
        require(to != address(0), "zero recipient");
        require(amount > 0, "zero amount");
        require(amount <= reserves, "insufficient reserves");

        reserves -= amount;

        _safeTransfer(baseToken, to, amount);

        emit ReservesWithdrawn(to, amount);
    }

    function _availableBaseLiquidity() internal view returns (uint256) {
        uint256 cash = baseToken.balanceOf(address(this));
        if (cash <= reserves) return 0;
        return cash - reserves;
    }

    // -------------------------------------------------------------------------------------------
    // ERC20 Safe transfer helpers (It is more optimal to use OpenZepp's SafeERC20 lib instead)
    // -------------------------------------------------------------------------------------------

    function _safeTransfer(IERC20 token, address to, uint256 amount) internal {
        (bool ok, bytes memory data) = address(token).call(
            abi.encodeCall(IERC20.transfer, (to, amount))
        );
        require(ok && (data.length == 0 || abi.decode(data, (bool))), "transfer failed");
    }

    function _safeTransferFrom(IERC20 token, address from, address to, uint256 amount) internal {
        (bool ok, bytes memory data) = address(token).call(
            abi.encodeCall(IERC20.transferFrom, (from, to, amount))
        );
        require(ok && (data.length == 0 || abi.decode(data, (bool))), "transferFrom failed");
    }
}
