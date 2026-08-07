// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";

import {LendingMarket} from "../src/LendingMarket.sol";
import {LendingMarket as OldLendingMarket} from "../src/OldLendingMarket.sol";
import {TransparentUpgradeableProxy} from "../src/TransparentUpgradeableProxy.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockOracle} from "../src/mocks/MockOracle.sol";

contract UpgradeLendingMarketTest is Test {
    uint256 internal constant RATE_PER_SECOND = uint256(0.05e18) / 365 days;

    address internal admin = makeAddr("admin");
    address internal guardian = makeAddr("guardian");
    address internal supplier = makeAddr("supplier");
    address internal borrower = makeAddr("borrower");

    MockERC20 internal base;
    MockERC20 internal weth;
    MockOracle internal wethOracle;

    function setUp() public {
        base = new MockERC20("Base USD", "bUSD", 18);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        wethOracle = new MockOracle(2_000e18, 18);
    }

    function test_upgradeFromOldImplementationPreservesExistingState() public {
        OldLendingMarket oldImplementation = new OldLendingMarket();
        bytes memory initData = abi.encodeCall(
            OldLendingMarket.initialize,
            (
                admin,
                guardian,
                address(wethOracle),
                address(base),
                address(weth),
                0.8e18,
                1.1e18,
                RATE_PER_SECOND
            )
        );
        TransparentUpgradeableProxy proxy =
            new TransparentUpgradeableProxy(address(oldImplementation), admin, initData);
        OldLendingMarket oldMarket = OldLendingMarket(address(proxy));

        base.mint(supplier, 100_000e18);
        vm.startPrank(supplier);
        base.approve(address(oldMarket), type(uint256).max);
        oldMarket.supply(100_000e18);
        vm.stopPrank();

        weth.mint(borrower, 10e18);
        vm.startPrank(borrower);
        weth.approve(address(oldMarket), type(uint256).max);
        oldMarket.supplyCollateral(10e18);
        oldMarket.borrow(10_000e18);
        vm.stopPrank();

        uint256 supplierPrincipalBefore = oldMarket.supplyPrincipal(supplier);
        uint256 borrowerPrincipalBefore = oldMarket.borrowPrincipal(borrower);
        uint256 collateralBefore = oldMarket.collateralBalance(borrower);
        uint256 totalSupplyPrincipalBefore = oldMarket.totalSupplyPrincipal();
        uint256 totalBorrowPrincipalBefore = oldMarket.totalBorrowPrincipal();
        uint256 totalCollateralBefore = oldMarket.totalCollateral();
        uint256 borrowIndexBefore = oldMarket.baseBorrowIndex();
        uint256 supplyIndexBefore = oldMarket.baseSupplyIndex();
        uint256 lastAccrualTimeBefore = oldMarket.lastAccrualTime();
        uint256 supplierBalanceBefore = oldMarket.supplyBalanceOf(supplier);
        uint256 borrowerBalanceBefore = oldMarket.borrowBalanceOf(borrower);

        LendingMarket newImplementation = new LendingMarket();

        vm.prank(admin);
        proxy.upgradeTo(address(newImplementation));

        LendingMarket upgradedMarket = LendingMarket(address(proxy));

        assertEq(proxy.implementation(), address(newImplementation));
        assertEq(upgradedMarket.admin(), admin);
        assertEq(upgradedMarket.pauseGuardian(), guardian);
        assertEq(address(upgradedMarket.oracle()), address(wethOracle));
        assertEq(address(upgradedMarket.baseToken()), address(base));
        assertEq(address(upgradedMarket.collateralToken()), address(weth));
        assertEq(upgradedMarket.supplyPrincipal(supplier), supplierPrincipalBefore);
        assertEq(upgradedMarket.borrowPrincipal(borrower), borrowerPrincipalBefore);
        assertEq(upgradedMarket.collateralBalance(borrower), collateralBefore);
        assertEq(upgradedMarket.totalSupplyPrincipal(), totalSupplyPrincipalBefore);
        assertEq(upgradedMarket.totalBorrowPrincipal(), totalBorrowPrincipalBefore);
        assertEq(upgradedMarket.totalCollateral(), totalCollateralBefore);
        assertEq(upgradedMarket.baseBorrowIndex(), borrowIndexBefore);
        assertEq(upgradedMarket.baseSupplyIndex(), supplyIndexBefore);
        assertEq(upgradedMarket.lastAccrualTime(), lastAccrualTimeBefore);
        assertEq(upgradedMarket.supplyBalanceOf(supplier), supplierBalanceBefore);
        assertEq(upgradedMarket.borrowBalanceOf(borrower), borrowerBalanceBefore);

        vm.expectRevert("already initialized");
        upgradedMarket.initialize(
            admin,
            guardian,
            address(wethOracle),
            address(base),
            address(weth),
            0.8e18,
            1.1e18,
            RATE_PER_SECOND
        );

        assertEq(upgradedMarket.reserveFactor(), 0);

        vm.prank(admin);
        upgradedMarket.setReserveFactor(0.25e18);

        assertEq(upgradedMarket.reserveFactor(), 0.25e18);
    }
}
