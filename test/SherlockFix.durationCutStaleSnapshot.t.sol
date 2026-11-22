// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {StocksStaking} from "../src/StocksStaking.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockHookV5} from "./mocks/MockHookV5.sol";

/// @notice Sherlock #28 fix review, second follow-up. The leftover recorded at a duration cut is what restarts
/// protect. A liquidation or a redemption can take that stock out of the stream afterwards; the recorded amount
/// has to follow it down, or the next inflow would be spread over the old window to protect stock that is gone.
contract SherlockDurationCutStaleSnapshotTest is Test {
    MockERC20 tst;
    MockERC20 stock;
    MockHookV5 hook;
    StocksStaking staking;

    address governor = address(0x6046);
    address honest = address(0xA11CE);
    address whale = address(0x3A1E);

    uint256 constant DURATION = 30 days;

    function setUp() public {
        vm.warp(1_800_000_000);
        tst = new MockERC20("ACME", "ACME");
        stock = new MockERC20("Stock", "STK");
        hook = new MockHookV5(stock, tst, 1 hours, 1);
        staking = new StocksStaking(address(tst), address(stock), DURATION, governor, address(hook), address(this));
        bool tstIsCurrency0 = address(tst) < address(stock);
        staking.setPool(
            PoolKey({
                currency0: tstIsCurrency0 ? Currency.wrap(address(tst)) : Currency.wrap(address(stock)),
                currency1: tstIsCurrency0 ? Currency.wrap(address(stock)) : Currency.wrap(address(tst)),
                fee: 0,
                tickSpacing: 60,
                hooks: IHooks(address(hook))
            })
        );
        tst.mint(address(hook), 1_000_000_000e18);
        tst.mint(honest, 1_000e18);
        vm.startPrank(honest);
        tst.approve(address(staking), 1_000e18);
        staking.stake(1_000e18);
        vm.stopPrank();
    }

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function _inflow(uint256 amount) internal {
        stock.mint(address(staking), amount);
        staking.notifyRewardAmount();
    }

    function _leftover() internal view returns (uint256) {
        uint256 pf = staking.periodFinish();
        return _now() >= pf ? 0 : (pf - _now()) * staking.rewardRate();
    }

    /// @dev A 30-day stream, cut to 1 day after 10 days: two thirds of it are recorded as the protected leftover.
    function _streamThenCut() internal {
        _inflow(1e18);
        vm.warp(_now() + 10 days);
        vm.prank(governor);
        staking.setRewardsDuration(1 days);
        assertApproxEqAbs(staking.leftoverAtDurationCut(), uint256(2e18) / 3, 1e13, "two thirds recorded at the cut");
    }

    /// @dev The reviewer's example: the liquidation zeroes the rate, so nothing is left to protect and the next
    /// inflow must vest over the configured day, not over the 20 days the old period still had.
    function test_Liquidation_ClearsTheRecordedLeftover_NextInflowUsesTheNewDuration() public {
        _streamThenCut();
        vm.prank(governor);
        staking.liquidateTreasury(24);
        assertEq(staking.rewardRate(), 0, "the liquidation took the whole stream");
        assertEq(staking.leftoverAtDurationCut(), 0, "nothing is left to protect");
        assertGt(staking.periodFinish(), _now() + 1 days, "the old period's end is still ahead");

        _inflow(1e18);
        assertEq(staking.periodFinish(), _now() + 1 days, "the inflow vests over the configured duration");
    }

    /// @dev A redemption that takes most of the stream lowers the recorded leftover to what is still streaming.
    /// An inflow more than ten times that remainder then restarts over the configured day.
    function test_Redemption_LowersTheRecordedLeftover_ToWhatIsStillStreaming() public {
        _streamThenCut();
        // The whale holds 99% of the supply and redeems all of it, which takes most of the stream.
        uint256 amount = tst.totalSupply() * 99;
        tst.mint(whale, amount);
        vm.startPrank(whale);
        tst.approve(address(staking), amount);
        staking.redeem(amount, 0);
        vm.stopPrank();

        uint256 live = _leftover();
        // The redeemer's flywheel cost stays behind, so a little under a tenth of the stream survives.
        assertLt(live, 1e17, "under a tenth of the stream is left");
        assertLe(staking.leftoverAtDurationCut(), live + 20 days, "recorded leftover follows the stream down");

        _inflow(1e18); // far more than ten times what is left
        assertEq(staking.periodFinish(), _now() + 1 days, "the inflow vests over the configured duration");
    }

    /// @dev A redemption must not end the protection of what is left. Six times the recorded leftover has
    /// arrived since the cut, so the window is protected (the bar is ten times). A holder then redeems almost the
    /// whole supply. The stream and the recorded leftover shrink, and so must the inflows counted since the cut:
    /// the next material inflow still keeps the old period's end, exactly as it would have without the redemption.
    function test_PartialRedemption_DoesNotEndTheProtection() public {
        _streamThenCut();
        uint256 recorded = staking.leftoverAtDurationCut();
        uint256 stalePf = staking.periodFinish();
        for (uint256 i; i < 6; ++i) {
            _inflow(recorded);
            assertEq(staking.periodFinish(), stalePf, "protected while under ten times the recorded leftover");
        }

        uint256 amount = tst.totalSupply() * 999;
        tst.mint(whale, amount);
        vm.startPrank(whale);
        tst.approve(address(staking), amount);
        staking.redeem(amount, 0);
        vm.stopPrank();

        // Both sides of the test moved together: still about six to one.
        assertApproxEqRel(staking.inflowsSinceDurationCut(), staking.leftoverAtDurationCut() * 6, 1e15, "ratio kept");

        _inflow(_leftover() * 28 / 100); // material, and well under what is left of the ten-times bar
        assertEq(staking.periodFinish(), stalePf, "the redemption did not end the protection");
    }

    /// @dev The same property for any amount of inflow since the cut and any size of redemption: whichever side of
    /// the ten-times bar the protection was on before the redemption, it is on the same side after it, and neither
    /// recorded value ever grows. Cases within a rounding error of the bar itself are skipped.
    function testFuzz_Redemption_KeepsTheProtectionOnTheSameSide(uint256 tenths, uint256 shareBps) public {
        tenths = bound(tenths, 0, 140); // inflows since the cut: 0 to 14 times the recorded leftover
        shareBps = bound(shareBps, 100, 9_990); // the redeemer ends up holding 1% to 99.9% of the supply

        _streamThenCut();
        uint256 recorded = staking.leftoverAtDurationCut();
        for (uint256 i; i < tenths / 10; ++i) {
            _inflow(recorded);
        }
        if (tenths % 10 != 0) _inflow(recorded * (tenths % 10) / 10);

        uint256 leftoverBefore = staking.leftoverAtDurationCut();
        uint256 inflowsBefore = staking.inflowsSinceDurationCut();
        // Too close to the bar to call: integer division may land either side.
        uint256 bar = leftoverBefore * 10;
        uint256 gap = bar > inflowsBefore ? bar - inflowsBefore : inflowsBefore - bar;
        vm.assume(gap > bar / 1e6 + 1e6);
        bool protectedBefore = bar >= inflowsBefore;

        uint256 amount = tst.totalSupply() * shareBps / (10_000 - shareBps);
        tst.mint(whale, amount);
        vm.startPrank(whale);
        tst.approve(address(staking), amount);
        staking.redeem(amount, 0);
        vm.stopPrank();

        uint256 leftoverAfter = staking.leftoverAtDurationCut();
        uint256 inflowsAfter = staking.inflowsSinceDurationCut();
        assertLe(leftoverAfter, leftoverBefore, "the recorded leftover never grows");
        assertLe(inflowsAfter, inflowsBefore, "the inflows counted since the cut never grow");
        assertEq(leftoverAfter * 10 >= inflowsAfter, protectedBefore, "same side of the bar as before");
    }

    function _redeemShare(uint256 shareBps) internal {
        uint256 amount = tst.totalSupply() * shareBps / (10_000 - shareBps);
        tst.mint(whale, amount);
        vm.startPrank(whale);
        tst.approve(address(staking), amount);
        staking.redeem(amount, 0);
        vm.stopPrank();
    }

    /// @dev Thirty small redemptions in a row keep the two recorded values in step just as one large one does:
    /// rounding does not accumulate into a drift.
    function test_ManySmallRedemptions_KeepTheRatio() public {
        _streamThenCut();
        uint256 recorded = staking.leftoverAtDurationCut();
        for (uint256 i; i < 6; ++i) {
            _inflow(recorded);
        }
        for (uint256 i; i < 30; ++i) {
            _redeemShare(500); // each takes 5% of the supply at that moment
        }
        assertGt(staking.leftoverAtDurationCut(), 0, "something is still recorded");
        assertApproxEqRel(staking.inflowsSinceDurationCut(), staking.leftoverAtDurationCut() * 6, 1e12, "ratio kept");
    }

    /// @dev A redemption paid entirely out of stock that is not funding the stream leaves the record alone. Rewards
    /// are paused so the new stock stays unrecognised and is used first.
    function test_Redemption_ThatDoesNotTouchTheStream_LeavesTheRecordAlone() public {
        _streamThenCut();
        _inflow(staking.leftoverAtDurationCut());
        vm.prank(governor);
        staking.setRewardsPaused(true);
        stock.mint(address(staking), 1_000e18); // arrives while paused: not recognised, so not part of the stream

        uint256 leftoverBefore = staking.leftoverAtDurationCut();
        uint256 inflowsBefore = staking.inflowsSinceDurationCut();
        uint256 rateBefore = staking.rewardRate();
        _redeemShare(100);
        assertEq(staking.rewardRate(), rateBefore, "the stream was not touched");
        assertEq(staking.leftoverAtDurationCut(), leftoverBefore, "recorded leftover unchanged");
        assertEq(staking.inflowsSinceDurationCut(), inflowsBefore, "inflows since the cut unchanged");
    }

    /// @dev The same scaling while rewards are paused, when the redemption does reach into the stream.
    function test_Redemption_WhilePaused_ScalesBothSides() public {
        _streamThenCut();
        uint256 recorded = staking.leftoverAtDurationCut();
        for (uint256 i; i < 6; ++i) {
            _inflow(recorded);
        }
        vm.prank(governor);
        staking.setRewardsPaused(true);
        uint256 rateBefore = staking.rewardRate();
        _redeemShare(9_000);
        assertLt(staking.rewardRate(), rateBefore, "the stream was cut");
        assertApproxEqRel(staking.inflowsSinceDurationCut(), staking.leftoverAtDurationCut() * 6, 1e15, "ratio kept");
    }

    /// @dev With no duration cut there is nothing recorded, and a redemption keeps it that way without reverting.
    function test_Redemption_WithNoDurationCut_RecordsNothing() public {
        _inflow(1e18);
        vm.warp(_now() + 10 days);
        _inflow(1e18);
        assertEq(staking.leftoverAtDurationCut(), 0);
        _redeemShare(9_000);
        assertEq(staking.leftoverAtDurationCut(), 0, "still nothing recorded");
        _inflow(1e18);
        assertEq(staking.periodFinish(), _now() + DURATION, "a restart runs over the configured duration");
    }

    /// @dev A liquidation that finds a period still running at a zero rate (a dust deposit started it) has no
    /// stream to scale against. It must clear the record and go through, not divide by zero.
    function test_Liquidation_OverAZeroRatePeriod_GoesThrough() public {
        _inflow(1_000); // 1,000 wei over 30 days: the rate rounds to zero, the period runs anyway
        assertEq(staking.rewardRate(), 0);
        assertGt(staking.periodFinish(), _now());
        vm.prank(governor);
        staking.setRewardsPaused(true);
        stock.mint(address(staking), 5e18); // unrecognised while paused, so the rate stays zero
        vm.prank(governor);
        staking.liquidateTreasury(24);
        assertEq(staking.leftoverAtDurationCut(), 0, "nothing recorded");
        assertEq(staking.rewardRate(), 0);
    }

    /// @dev For any history since the cut and any moment afterwards: once a liquidation has emptied the stream,
    /// the next inflow vests over the configured duration and never over what was left of the old period.
    function testFuzz_AfterALiquidation_TheNextInflowUsesTheNewDuration(uint256 tenths, uint256 wait, uint256 inflow)
        public
    {
        tenths = bound(tenths, 0, 140);
        wait = bound(wait, 0, 40 days);
        inflow = bound(inflow, 1e9, 1_000e18);

        _streamThenCut();
        uint256 recorded = staking.leftoverAtDurationCut();
        for (uint256 i; i < tenths / 10; ++i) {
            _inflow(recorded);
        }
        if (tenths % 10 != 0) _inflow(recorded * (tenths % 10) / 10);

        vm.prank(governor);
        staking.liquidateTreasury(24);
        assertEq(staking.rewardRate(), 0, "the liquidation took the whole stream");
        assertEq(staking.leftoverAtDurationCut(), 0, "nothing is left to protect");

        vm.warp(_now() + wait);
        _inflow(inflow);
        assertEq(staking.periodFinish(), _now() + 1 days, "the inflow vests over the configured duration");
    }

    /// @dev Two redemptions one after the other leave the same record as their order reversed would, to within
    /// rounding: the scaling does not depend on who goes first.
    function testFuzz_TwoRedemptions_OrderDoesNotMatter(uint256 shareA, uint256 shareB) public {
        shareA = bound(shareA, 100, 9_000);
        shareB = bound(shareB, 100, 9_000);
        _streamThenCut();
        uint256 recorded = staking.leftoverAtDurationCut();
        for (uint256 i; i < 4; ++i) {
            _inflow(recorded);
        }

        uint256 snap = vm.snapshotState();
        _redeemShare(shareA);
        _redeemShare(shareB);
        uint256 leftoverAB = staking.leftoverAtDurationCut();
        uint256 inflowsAB = staking.inflowsSinceDurationCut();

        vm.revertToState(snap);
        _redeemShare(shareB);
        _redeemShare(shareA);
        // Both orders: the ratio between the two recorded values is the one they started with.
        assertApproxEqRel(inflowsAB, leftoverAB * 4, 1e13, "ratio kept, first order");
        assertApproxEqRel(staking.inflowsSinceDurationCut(), staking.leftoverAtDurationCut() * 4, 1e13, "ratio kept, second order");
    }

    /// @dev Control: with nothing taken out of the stream the recorded leftover is untouched and still protected.
    function test_Control_UntouchedLeftoverIsStillProtected() public {
        _streamThenCut();
        uint256 recorded = staking.leftoverAtDurationCut();
        uint256 stalePf = staking.periodFinish();
        _inflow(1e18); // material, but under ten times the recorded leftover
        assertEq(staking.leftoverAtDurationCut(), recorded, "unchanged");
        assertEq(staking.periodFinish(), stalePf, "the restart keeps the time left");
    }
}
