// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";

import {LendingMarket} from "../src/LendingMarket.sol";
import {TransparentUpgradeableProxy} from "../src/TransparentUpgradeableProxy.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {FeeOnTransferERC20} from "../src/mocks/FeeOnTransferERC20.sol";
import {MockOracle} from "../src/mocks/MockOracle.sol";
import {OMGLikeToken} from "../src/mocks/OMGLikeToken.sol";

/**
 * @notice The suite the market ships with today. It covers the happy paths and nothing else,
 *         which is roughly where the coverage stood when this went to production.
 *
 *         Treat it as a starting point rather than a specification. Extend it.
 */
contract LendingMarketTest is Test {
    uint256 internal constant FACTOR = 1e18;
    uint256 internal constant RATE_PER_SECOND = uint256(0.05e18) / 365 days;

    address internal admin = makeAddr("admin");
    address internal guardian = makeAddr("guardian");
    address internal supplier = makeAddr("supplier");
    address internal borrower = makeAddr("borrower");
    address internal liquidator = makeAddr("liquidator");

    MockERC20 internal base;
    MockERC20 internal weth;
    MockOracle internal wethOracle;

    LendingMarket internal market;

    function setUp() public {
        base = new MockERC20("Base USD", "bUSD", 18);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        wethOracle = new MockOracle(2_000e18, 18);

        LendingMarket impl = new LendingMarket();
        bytes memory initData = abi.encodeCall(
            LendingMarket.initialize,
            (
                admin,
                guardian,
                address(wethOracle),
                address(base),
                address(weth),
                0.80e18,
                1.10e18,
                RATE_PER_SECOND
            )
        );
        market = LendingMarket(address(new TransparentUpgradeableProxy(address(impl), admin, initData)));

        // Seed the market with base liquidity for borrowers to draw against.
        base.mint(supplier, 1_000_000e18);
        vm.startPrank(supplier);
        base.approve(address(market), type(uint256).max);
        market.supply(1_000_000e18);
        vm.stopPrank();
    }

    function _postCollateral(address who, uint256 amount) internal {
        weth.mint(who, amount);
        vm.startPrank(who);
        weth.approve(address(market), type(uint256).max);
        market.supplyCollateral(amount);
        vm.stopPrank();
    }

    function _deployMarketWithCollateral(address collateral, address oracle)
        internal
        returns (LendingMarket)
    {
        LendingMarket impl = new LendingMarket();
        bytes memory initData = abi.encodeCall(
            LendingMarket.initialize,
            (admin, guardian, oracle, address(base), collateral, 0.8e18, 1.1e18, RATE_PER_SECOND)
        );
        return LendingMarket(address(new TransparentUpgradeableProxy(address(impl), admin, initData)));
    }

    function _deployMarketWithBase(address baseToken_) internal returns (LendingMarket) {
        LendingMarket impl = new LendingMarket();
        bytes memory initData = abi.encodeCall(
            LendingMarket.initialize,
            (admin, guardian, address(wethOracle), baseToken_, address(weth), 0.8e18, 1.1e18, RATE_PER_SECOND)
        );
        return LendingMarket(address(new TransparentUpgradeableProxy(address(impl), admin, initData)));
    }

    function _deployMarketExpectingRevert(
        bytes memory reason,
        address admin_,
        address guardian_,
        address oracle_,
        address baseToken_,
        address collateralToken_,
        uint256 collateralFactor_,
        uint256 liquidationIncentive_,
        uint256 borrowRatePerSecond_
    ) internal {
        LendingMarket impl = new LendingMarket();
        bytes memory initData = abi.encodeCall(
            LendingMarket.initialize,
            (
                admin_,
                guardian_,
                oracle_,
                baseToken_,
                collateralToken_,
                collateralFactor_,
                liquidationIncentive_,
                borrowRatePerSecond_
            )
        );

        vm.expectRevert(reason);
        new TransparentUpgradeableProxy(address(impl), admin, initData);
    }

    function test_initializeRejectsZeroAdmin() public {
        _deployMarketExpectingRevert(
            bytes("zero admin"),
            address(0),
            guardian,
            address(wethOracle),
            address(base),
            address(weth),
            0.8e18,
            1.1e18,
            RATE_PER_SECOND
        );
    }

    function test_initializeRejectsZeroTokenAddresses() public {
        _deployMarketExpectingRevert(
            bytes("zero base token"),
            admin,
            guardian,
            address(wethOracle),
            address(0),
            address(weth),
            0.8e18,
            1.1e18,
            RATE_PER_SECOND
        );

        _deployMarketExpectingRevert(
            bytes("zero collateral token"),
            admin,
            guardian,
            address(wethOracle),
            address(base),
            address(0),
            0.8e18,
            1.1e18,
            RATE_PER_SECOND
        );
    }

    function test_initializeRejectsInvalidRiskParameters() public {
        _deployMarketExpectingRevert(
            bytes("cf too high"),
            admin,
            guardian,
            address(wethOracle),
            address(base),
            address(weth),
            1.01e18,
            1.1e18,
            RATE_PER_SECOND
        );

        _deployMarketExpectingRevert(
            bytes("incentive below par"),
            admin,
            guardian,
            address(wethOracle),
            address(base),
            address(weth),
            0.8e18,
            0.99e18,
            RATE_PER_SECOND
        );
    }

    function test_initializeAllowsMaxBorrowRate() public {
        uint256 maxBorrowRate = market.MAX_BORROW_RATE_PER_SECOND();

        LendingMarket impl = new LendingMarket();
        bytes memory initData = abi.encodeCall(
            LendingMarket.initialize,
            (
                admin,
                guardian,
                address(wethOracle),
                address(base),
                address(weth),
                0.8e18,
                1.1e18,
                maxBorrowRate
            )
        );

        LendingMarket maxRateMarket =
            LendingMarket(address(new TransparentUpgradeableProxy(address(impl), admin, initData)));

        assertEq(maxRateMarket.borrowRatePerSecond(), maxBorrowRate);

        _deployMarketExpectingRevert(
            bytes("borrow rate too high"),
            admin,
            guardian,
            address(wethOracle),
            address(base),
            address(weth),
            0.8e18,
            1.1e18,
            maxBorrowRate + 1
        );
    }

    function test_setParametersAllowsMaxBorrowRate() public {
        uint256 maxBorrowRate = market.MAX_BORROW_RATE_PER_SECOND();

        vm.prank(admin);
        market.setParameters(0.8e18, 1.1e18, maxBorrowRate);

        assertEq(market.borrowRatePerSecond(), maxBorrowRate);

        vm.prank(admin);
        vm.expectRevert("borrow rate too high");
        market.setParameters(0.8e18, 1.1e18, maxBorrowRate + 1);
    }

    function test_guardianCannotSetOracle() public {
        MockOracle newOracle = new MockOracle(1_900e18, 18);

        vm.prank(guardian);
        vm.expectRevert("not admin");
        market.setOracle(address(newOracle));
    }

    function test_adminCanSetOracle() public {
        MockOracle newOracle = new MockOracle(1_900e18, 18);

        vm.prank(admin);
        market.setOracle(address(newOracle));

        assertEq(address(market.oracle()), address(newOracle));
    }

    function test_initializeRejectsInvalidTokenDecimals() public {
        MockERC20 sixDecimalBase = new MockERC20("Base USD", "bUSD", 6);
        MockERC20 sixDecimalCollateral = new MockERC20("Wrapped Ether", "WETH", 6);

        _deployMarketExpectingRevert(
            bytes("invalid base decimals"),
            admin,
            guardian,
            address(wethOracle),
            address(sixDecimalBase),
            address(weth),
            0.8e18,
            1.1e18,
            RATE_PER_SECOND
        );

        _deployMarketExpectingRevert(
            bytes("invalid collateral decimals"),
            admin,
            guardian,
            address(wethOracle),
            address(base),
            address(sixDecimalCollateral),
            0.8e18,
            1.1e18,
            RATE_PER_SECOND
        );
    }

    function test_initializeRejectsInvalidOracleDecimals() public {
        MockOracle sixDecimalOracle = new MockOracle(2_000e18, 6);

        _deployMarketExpectingRevert(
            bytes("invalid oracle decimals"),
            admin,
            guardian,
            address(sixDecimalOracle),
            address(base),
            address(weth),
            0.8e18,
            1.1e18,
            RATE_PER_SECOND
        );
    }

    function test_supplyCreditsTheSupplier() public {
        assertApproxEqAbs(market.supplyBalanceOf(supplier), 1_000_000e18, 1);
    }

    function test_withdrawReturnsBase() public {
        vm.prank(supplier);
        market.withdraw(1_000e18);

        assertEq(base.balanceOf(supplier), 1_000e18);
    }

    function test_borrowAgainstCollateral() public {
        _postCollateral(borrower, 10e18); // 20,000 of collateral, 16,000 of borrowing power

        vm.prank(borrower);
        market.borrow(5_000e18);

        assertEq(base.balanceOf(borrower), 5_000e18);
        assertApproxEqAbs(market.borrowBalanceOf(borrower), 5_000e18, 1);
        assertTrue(market.isHealthy(borrower));
    }

    function test_borrowBeyondBorrowingPowerReverts() public {
        _postCollateral(borrower, 10e18);

        vm.prank(borrower);
        vm.expectRevert("would be undercollateralized");
        market.borrow(17_000e18);
    }

    function test_repayClearsTheDebt() public {
        _postCollateral(borrower, 10e18);

        vm.startPrank(borrower);
        market.borrow(5_000e18);
        base.approve(address(market), type(uint256).max);
        market.repay(5_000e18);
        vm.stopPrank();

        assertEq(market.borrowBalanceOf(borrower), 0);
    }

    function test_interestAccruesOnOpenDebt() public {
        _postCollateral(borrower, 10e18);

        vm.prank(borrower);
        market.borrow(10_000e18);

        vm.warp(block.timestamp + 365 days);
        wethOracle.setPrice(2_000e18);
        market.accrueInterest();

        assertGt(market.borrowBalanceOf(borrower), 10_000e18);
    }

    function test_underwaterPositionCanBeLiquidated() public {
        _postCollateral(borrower, 10e18);

        vm.prank(borrower);
        market.borrow(15_000e18);

        wethOracle.setPrice(1_800e18); // borrowing power falls to 14,400
        assertFalse(market.isHealthy(borrower));

        base.mint(liquidator, 1_000e18);
        vm.startPrank(liquidator);
        base.approve(address(market), type(uint256).max);
        market.liquidate(borrower, 1_000e18);
        vm.stopPrank();

        assertGt(weth.balanceOf(liquidator), 0);
    }

    function test_liquidationSeizureByCollateralValue() public {
        _postCollateral(borrower, 10e18);

        vm.prank(borrower);
        market.borrow(15_000e18);

        wethOracle.setPrice(1_800e18);

        base.mint(liquidator, 1_000e18);
        vm.startPrank(liquidator);
        base.approve(address(market), type(uint256).max);
        market.liquidate(borrower, 1_000e18);
        vm.stopPrank();

        uint256 expectedSeized = ((1_000e18 * 1.1e18) / FACTOR) * FACTOR / 1_800e18;
        assertEq(weth.balanceOf(liquidator), expectedSeized);
    }

    function testFuzz_liquidationSeizureByCollateralValue(
        uint96 repayAmountRaw
    ) public {
        uint256 repayAmount = bound(uint256(repayAmountRaw), 1e18, 1_000e18);

        _postCollateral(borrower, 10e18);

        vm.prank(borrower);
        market.borrow(15_000e18);

        wethOracle.setPrice(1_800e18);

        base.mint(liquidator, repayAmount);
        vm.startPrank(liquidator);
        base.approve(address(market), type(uint256).max);
        market.liquidate(borrower, repayAmount);
        vm.stopPrank();

        uint256 expectedSeized = ((repayAmount * 1.1e18) / FACTOR) * FACTOR / 1_800e18;
        assertEq(weth.balanceOf(liquidator), expectedSeized);
    }

    function test_feeOnTokenTransferCreditsActualReceived() public {
        FeeOnTransferERC20 strm = new FeeOnTransferERC20("Stream Reward", "STRM", 200);
        MockOracle strmOracle = new MockOracle(5e18, 18);
        LendingMarket strmMarket = _deployMarketWithCollateral(address(strm), address(strmOracle));

        strm.mint(borrower, 100e18);
        vm.startPrank(borrower);
        strm.approve(address(strmMarket), type(uint256).max);
        strmMarket.supplyCollateral(100e18);
        vm.stopPrank();

        assertEq(strmMarket.collateralBalance(borrower), 98e18);
        assertEq(strm.balanceOf(address(strmMarket)), 98e18);
    }

    function test_feeOnTransferBaseCreditsActualReceived() public {
        FeeOnTransferERC20 feeBase = new FeeOnTransferERC20("Fee Base", "fBASE", 200);
        LendingMarket feeBaseMarket = _deployMarketWithBase(address(feeBase));

        feeBase.mint(supplier, 100e18);
        vm.startPrank(supplier);
        feeBase.approve(address(feeBaseMarket), type(uint256).max);
        feeBaseMarket.supply(100e18);
        vm.stopPrank();

        assertEq(feeBaseMarket.supplyBalanceOf(supplier), 98e18);
        assertEq(feeBase.balanceOf(address(feeBaseMarket)), 98e18);
    }

    function test_noReturnBaseTokenCanBeSupplied() public {
        OMGLikeToken noReturnBase = new OMGLikeToken();
        LendingMarket noReturnMarket = _deployMarketWithBase(address(noReturnBase));

        noReturnBase.mint(supplier, 100e18);
        vm.startPrank(supplier);
        noReturnBase.approve(address(noReturnMarket), type(uint256).max);
        noReturnMarket.supply(100e18);
        vm.stopPrank();

        assertEq(noReturnMarket.supplyBalanceOf(supplier), 100e18);
        assertEq(noReturnBase.balanceOf(address(noReturnMarket)), 100e18);
    }

    function test_zeroOraclePriceReverts() public {
        _postCollateral(borrower, 10e18);

        vm.prank(borrower);
        market.borrow(5_000e18);

        wethOracle.setPrice(0);

        vm.expectRevert("invalid price");
        market.isHealthy(borrower);
    }

    function test_staleOraclePriceReverts() public {
        _postCollateral(borrower, 10e18);

        vm.prank(borrower);
        market.borrow(5_000e18);

        vm.warp(block.timestamp + 10 days);
        wethOracle.setUpdatedAt(block.timestamp - 2 days);

        vm.expectRevert("stale oracle price");
        market.isHealthy(borrower);
    }

    function test_repayFullDebtClearsRoundingDust() public {
        _postCollateral(borrower, 10e18);

        vm.prank(borrower);
        market.borrow(10_000e18);

        vm.warp(block.timestamp + 365 days);
        market.accrueInterest();

        uint256 owed = market.borrowBalanceOf(borrower);
        base.mint(borrower, owed);

        vm.startPrank(borrower);
        base.approve(address(market), type(uint256).max);
        market.repay(owed);
        vm.stopPrank();

        assertEq(market.borrowPrincipal(borrower), 0);
        assertEq(market.borrowBalanceOf(borrower), 0);
    }

    function test_reserveFactorDivertsBorrowerInterestToReserves() public {
        vm.prank(admin);
        market.setReserveFactor(0.2e18);

        _postCollateral(borrower, 10e18);

        vm.prank(borrower);
        market.borrow(10_000e18);

        vm.warp(block.timestamp + 365 days);
        market.accrueInterest();

        uint256 accruedInterest = (10_000e18 * (RATE_PER_SECOND * 365 days)) / FACTOR;
        uint256 expectedReserves = (accruedInterest * 0.2e18) / FACTOR;
        assertEq(market.reserves(), expectedReserves);
    }

    function testFuzz_reserveFactorAccruesExpectedShare(
        uint96 borrowAmountRaw,
        uint32 elapsedRaw,
        uint96 reserveFactorRaw
    ) public {
        uint256 borrowAmount = bound(uint256(borrowAmountRaw), 1e18, 100_000e18);
        uint256 elapsed = bound(uint256(elapsedRaw), 1, 365 days);
        uint256 reserveFactor_ = bound(uint256(reserveFactorRaw), 0, FACTOR);

        vm.prank(admin);
        market.setReserveFactor(reserveFactor_);

        _postCollateral(borrower, 100e18);

        vm.prank(borrower);
        market.borrow(borrowAmount);

        vm.warp(block.timestamp + elapsed);
        market.accrueInterest();

        uint256 accruedInterest = (borrowAmount * (RATE_PER_SECOND * elapsed)) / FACTOR;
        uint256 expectedReserves = (accruedInterest * reserveFactor_) / FACTOR;

        assertEq(market.reserves(), expectedReserves);
    }

    function test_adminCanWithdrawAvailableReserves() public {
        vm.prank(admin);
        market.setReserveFactor(0.2e18);

        _postCollateral(borrower, 10e18);

        vm.prank(borrower);
        market.borrow(10_000e18);

        vm.warp(block.timestamp + 365 days);
        market.accrueInterest();

        uint256 reserveAmount = market.reserves();

        vm.prank(admin);
        market.withdrawReserves(admin, reserveAmount);

        assertEq(base.balanceOf(admin), reserveAmount);
        assertEq(market.reserves(), 0);
    }

    function test_guardianCanPause() public {
        vm.prank(guardian);
        market.setPaused(true);

        assertTrue(market.paused());
    }
}
