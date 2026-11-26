// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {StocksStaking} from "../src/StocksStaking.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockHookV5} from "./mocks/MockHookV5.sol";

/// @notice Sherlock #28 fix review, final form: a duration cut re-times the running reward period.
///
/// History. Round 24 found that after governance lowered `rewardsDuration` below the time a period had left, a
/// permissionless restart compressed the leftover into the shorter window. The first fix made a restart run
/// over the longer of the two; Sherlock #28 and its fix review then showed that rule could be held open by dust,
/// and the "protect the leftover until ten times it has arrived" rule that replaced it kept needing edge cases.
///
/// The rule now: `setRewardsDuration` applies a cut to the running period at the moment governance makes it.
/// What the period still owes is spread over the new duration, from now. No period therefore ever has more
/// time to run than `rewardsDuration`, a restart always runs over `rewardsDuration`, and nothing is recorded.
///
/// The accepted trade-off (raised by the reviewer): a cut speeds up rewards that are already streaming, so a
/// stake made ahead of a large cut earns that part sooner. It is a governance decision, made by public vote,
/// and smaller cuts limit it. `test_AcceptedTradeOff_*` below pin down exactly how much that is.
contract SherlockDurationCutRetimeTest is Test {
    MockERC20 tst;
    MockERC20 stock;
    MockHookV5 hook;
    StocksStaking staking;

    address governor = address(0x6046);
    address honest = address(0xA11CE);
    address whale = address(0xB16);
    address griefer = address(0xBAD);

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
    }

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function _stake(address who, uint256 amount) internal {
        tst.mint(who, amount);
        vm.startPrank(who);
        tst.approve(address(staking), amount);
        staking.stake(amount);
        vm.stopPrank();
    }

    function _inflow(uint256 amount) internal {
        stock.mint(address(staking), amount);
        staking.notifyRewardAmount();
    }

    /// @dev Time the period has left on the reward clock, which stands still while rewards are paused.
    function _timeLeft() internal view returns (uint256) {
        uint256 clock = staking.rewardsPaused() ? staking.pausedAt() : _now();
        uint256 finish = staking.periodFinish();
        return finish > clock ? finish - clock : 0;
    }

    function _leftover() internal view returns (uint256) {
        return _timeLeft() * staking.rewardRate();
    }

    function _setDuration(uint256 newDuration) internal {
        vm.prank(governor);
        staking.setRewardsDuration(newDuration);
    }

    function _claimed(address who) internal returns (uint256) {
        vm.prank(who);
        staking.claim();
        return stock.balanceOf(who);
    }

    // ================= the rule =================

    function test_Cut_RetimesTheRunningPeriod() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + 1 days);
        uint256 leftover = _leftover();
        assertEq(_timeLeft(), 29 days, "sanity: 29 days were left");

        _setDuration(1 days);

        assertEq(staking.rewardsDuration(), 1 days);
        assertEq(staking.periodFinish(), _now() + 1 days, "the running period ends after the new duration");
        assertEq(staking.rewardRate(), leftover / uint256(1 days), "what was left is spread over the new duration");
    }

    function test_Cut_ToMoreThanTheTimeLeft_LeavesTheRunningPeriodAlone() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + 27 days); // 3 days left
        uint256 finishBefore = staking.periodFinish();
        uint256 rateBefore = staking.rewardRate();

        _setDuration(7 days);

        assertEq(staking.periodFinish(), finishBefore, "3 days left is already inside 7 days");
        assertEq(staking.rewardRate(), rateBefore);

        uint256 leftover = _leftover();
        _inflow(500e18); // material
        assertEq(staking.periodFinish(), _now() + 7 days, "a restart runs over the new duration");
        assertEq(staking.rewardRate(), (500e18 + leftover) / 7 days);
    }

    function test_Cut_ToExactlyTheTimeLeft_ChangesNothingButTheDuration() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + 23 days); // 7 days left
        uint256 finishBefore = staking.periodFinish();
        uint256 rateBefore = staking.rewardRate();

        _setDuration(7 days);

        assertEq(staking.periodFinish(), finishBefore);
        assertEq(staking.rewardRate(), rateBefore);
    }

    function test_Raise_LeavesTheRunningPeriodAlone_AndARestartUsesTheLongerDuration() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + 10 days);
        uint256 finishBefore = staking.periodFinish();
        uint256 rateBefore = staking.rewardRate();

        _setDuration(60 days);

        assertEq(staking.periodFinish(), finishBefore, "a longer duration does not touch the running period");
        assertEq(staking.rewardRate(), rateBefore);

        uint256 leftover = _leftover();
        _inflow(1_000e18);
        assertEq(staking.periodFinish(), _now() + 60 days);
        assertEq(staking.rewardRate(), (1_000e18 + leftover) / 60 days);
    }

    function test_Cut_WhileNoPeriodIsRunning_OnlyChangesTheDuration() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(staking.periodFinish() + 1);
        uint256 finishBefore = staking.periodFinish();
        uint256 rateBefore = staking.rewardRate();

        _setDuration(1 days);

        assertEq(staking.periodFinish(), finishBefore);
        assertEq(staking.rewardRate(), rateBefore);

        _inflow(500e18);
        assertEq(staking.periodFinish(), _now() + 1 days, "a fresh period uses the governed duration");
        assertEq(staking.rewardRate(), 500e18 / uint256(1 days));
    }

    function test_ImmaterialInflow_AfterACut_IsSpreadOverTheTimeLeft() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + 1 days);
        _setDuration(5 days);

        uint256 finishBefore = staking.periodFinish();
        uint256 rateBefore = staking.rewardRate();
        uint256 reward = _leftover() / 200; // 0.5%: immaterial
        _inflow(reward);

        assertEq(staking.periodFinish(), finishBefore);
        assertEq(staking.rewardRate(), rateBefore + reward / uint256(5 days));
    }

    // ================= what has been earned is never touched =================

    function test_Cut_DoesNotChangeWhatHasBeenEarned() public {
        _stake(honest, 1_000e18);
        _stake(whale, 3_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + 9 days);

        uint256 honestBefore = staking.pendingReward(honest);
        uint256 whaleBefore = staking.pendingReward(whale);
        assertGt(honestBefore, 0);

        _setDuration(2 days);

        assertEq(staking.pendingReward(honest), honestBefore, "earned rewards are settled at the old rate");
        assertEq(staking.pendingReward(whale), whaleBefore);
    }

    function test_Cut_EverythingStillVests_AndNeverOverpays() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + 1 days);
        _setDuration(1 days);

        vm.warp(_now() + 1 days + 1);
        uint256 got = _claimed(honest);
        assertLe(got, 1_000e18, "never more than was added");
        assertGe(got + DURATION + 1 days, 1_000e18, "and everything vests: only rounding dust stays behind");
    }

    function test_RepeatedCuts_NeverOverpay() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        uint256[4] memory steps = [uint256(20 days), 10 days, 3 days, 1 days];
        for (uint256 i; i < steps.length; ++i) {
            vm.warp(_now() + 6 hours);
            _setDuration(steps[i]);
            assertEq(_timeLeft(), steps[i], "each cut re-times the running period");
        }
        vm.warp(_now() + 1 days + 1);
        uint256 got = _claimed(honest);
        assertLe(got, 1_000e18);
        assertGe(got + DURATION + 34 days, 1_000e18, "each cut loses at most one rounding step");
    }

    // ================= pause =================

    function test_Cut_WhilePaused_RetimesFromTheFrozenClock() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + 1 days);
        vm.prank(governor);
        staking.setRewardsPaused(true);
        uint256 earnedAtPause = staking.pendingReward(honest);
        uint256 leftover = _leftover();

        vm.warp(_now() + 5 days); // paused: the reward clock does not move
        _setDuration(2 days);

        assertEq(_timeLeft(), 2 days, "two days left on the frozen clock");
        assertEq(staking.rewardRate(), leftover / uint256(2 days));
        assertEq(staking.pendingReward(honest), earnedAtPause, "nothing accrues while paused, cut or no cut");

        vm.warp(_now() + 3 days);
        vm.prank(governor);
        staking.setRewardsPaused(false);
        assertEq(staking.periodFinish(), _now() + 2 days, "the two days start when the stream resumes");

        vm.warp(_now() + 2 days + 1);
        uint256 got = _claimed(honest);
        assertLe(got, 1_000e18);
        assertGe(got + DURATION + 2 days, 1_000e18);
    }

    // ================= Sherlock #28: dust cannot hold a window open =================

    function test_DustPings_AfterACut_CannotStretchTheNextRealInflow() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + 1 days);
        _setDuration(1 days);

        for (uint256 i; i < 12; ++i) {
            vm.warp(_now() + 1 hours);
            stock.mint(griefer, 1);
            vm.prank(griefer);
            stock.transfer(address(staking), 1);
            vm.prank(griefer);
            staking.notifyRewardAmount();
            assertLe(_timeLeft(), 1 days, "no ping gives the period more than the governed duration");
        }

        _inflow(500e18);
        assertEq(staking.periodFinish(), _now() + 1 days, "the real inflow vests over the governed duration");
    }

    // ================= the accepted trade-off =================

    /// @dev The reviewer's point, pinned down. Day 1 of a 30-day, 1,000-stock stream; a whale with 99 times the
    /// honest stake joins just before governance cuts the duration to 1 day. The ~967 still to come now streams
    /// in one day and the whale collects its pro-rata share of it for a one-day stay. It never receives more
    /// than its share of the stake entitles it to, and the honest staker's earlier day is untouched.
    function test_AcceptedTradeOff_StakingAheadOfALargeCut_EarnsTheLeftoverSooner() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + 1 days);
        uint256 honestEarnedBefore = staking.pendingReward(honest);

        _stake(whale, 99_000e18);
        uint256 leftover = _leftover();
        _setDuration(1 days);

        vm.warp(_now() + 1 days);
        uint256 whaleEarned = staking.pendingReward(whale);
        uint256 honestEarned = staking.pendingReward(honest) - honestEarnedBefore;

        assertLe(whaleEarned, leftover * 99 / 100, "never more than its share of the stake");
        assertGt(whaleEarned, leftover * 98 / 100, "the whale does collect ~99% of the leftover in one day");
        assertApproxEqRel(honestEarned, leftover / 100, 0.01e18, "the honest staker gets its 1% share of it");
    }

    /// @dev The mitigation the reviewer names: a small cut gives a stake made ahead of it almost nothing extra.
    /// Cutting 29 days left to 25 lets the same whale earn one day's worth at 29/25 of the old pace.
    function test_AcceptedTradeOff_ASmallCut_GivesAlmostNothingExtra() public {
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + 1 days);

        _stake(whale, 99_000e18);
        uint256 leftover = _leftover();
        _setDuration(25 days);

        vm.warp(_now() + 1 days);
        uint256 whaleEarned = staking.pendingReward(whale);
        uint256 oneDayAtTheOldPace = leftover * 99 / 100 / 29;
        assertLe(whaleEarned, oneDayAtTheOldPace * 29 / 25 + 1e12, "29/25 of one day's share, about 16% more");
        assertLt(whaleEarned, leftover * 5 / 100, "under 5% of the leftover, against ~99% for the large cut");
    }

    // ================= randomized =================

    /// @dev For any elapsed time and any new duration: a cut pays out exactly what was left (less one rounding
    /// step), over min(time left, new duration), and leaves earned rewards alone.
    function testFuzz_Cut_ConservesTheLeftover(uint256 elapsed, uint256 newDays, uint256 reward) public {
        elapsed = bound(elapsed, 1, DURATION - 1);
        newDays = bound(newDays, 1, 365);
        reward = bound(reward, 1e18, 1_000_000_000e18);
        _stake(honest, 1_000e18);
        _inflow(reward);
        vm.warp(_now() + elapsed);

        uint256 timeLeftBefore = _timeLeft();
        uint256 leftover = _leftover();
        uint256 earnedBefore = staking.pendingReward(honest);

        _setDuration(newDays * 1 days);

        uint256 expected = newDays * 1 days < timeLeftBefore ? newDays * 1 days : timeLeftBefore;
        assertEq(_timeLeft(), expected, "the period runs over the shorter of the time left and the new duration");
        assertLe(_leftover(), leftover, "a cut never adds to the stream");
        assertGe(_leftover() + expected, leftover, "and loses at most one rounding step");
        assertEq(staking.pendingReward(honest), earnedBefore, "earned rewards are untouched");
    }

    /// @dev For any governed duration, elapsed time and material inflow: a restart runs over `rewardsDuration`,
    /// never moves the period's end earlier, and never streams more than inflow + leftover.
    function testFuzz_Restart_NeverMovesThePeriodEndEarlier(uint256 elapsed, uint256 newDays, uint256 reward) public {
        elapsed = bound(elapsed, 1, DURATION - 1);
        newDays = bound(newDays, 1, 365);
        _stake(honest, 1_000e18);
        _inflow(1_000e18);
        vm.warp(_now() + elapsed);
        _setDuration(newDays * 1 days);

        uint256 finishBefore = staking.periodFinish();
        uint256 leftover = _leftover();
        reward = bound(reward, leftover / 10 + 1, 1_000_000e18); // always material
        _inflow(reward);

        uint256 duration = newDays * 1 days;
        assertEq(staking.periodFinish(), _now() + duration, "a restart runs over rewardsDuration");
        assertGe(staking.periodFinish(), finishBefore, "and never ends the period earlier");
        assertLe(staking.rewardRate() * duration, reward + leftover, "never streams more than inflow + leftover");
        assertGe(staking.rewardRate() * duration + duration, reward + leftover, "and loses at most one rounding step");
    }

    /// @dev Any mix of inflows, waits, duration changes, pauses and resumes: a period never has more time to
    /// run than `rewardsDuration`, and what the staker has earned is always covered by the stock held.
    function testFuzz_TimeLeftNeverExceedsTheDuration(uint256 seed) public {
        _stake(honest, 1_000e18);
        for (uint256 i; i < 24; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 action = r % 5;
            uint256 x = r >> 8;
            if (action == 0) {
                _inflow(1 + x % 10_000e18);
            } else if (action == 1) {
                vm.warp(_now() + 1 + x % 20 days);
            } else if (action == 2) {
                _setDuration((1 + x % 365) * 1 days);
            } else {
                vm.prank(governor);
                staking.setRewardsPaused(action == 3);
            }
            assertLe(_timeLeft(), staking.rewardsDuration(), "time left exceeds rewardsDuration");
            assertLe(staking.pendingReward(honest), stock.balanceOf(address(staking)), "earned rewards not covered");
        }
    }
}
