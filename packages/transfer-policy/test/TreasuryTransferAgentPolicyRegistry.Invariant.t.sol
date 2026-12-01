// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console2} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {TreasuryTransferAgentPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferAgentPolicyRegistry.sol";
import {AgentRegTestBase} from "./TreasuryTransferAgentPolicyRegistry.Base.t.sol";
import {AgentRegHandler} from "./TreasuryTransferAgentPolicyRegistry.Handler.t.sol";

/// @notice Stateful invariants driven by AgentRegHandler (depth 60, 256 runs, fail_on_revert = false).
contract TreasuryTransferAgentPolicyRegistryInvariantTest is AgentRegTestBase {
    AgentRegHandler internal h;

    function setUp() public override {
        super.setUp();
        h = new AgentRegHandler(reg);
        h.init();

        bytes4[] memory sels = new bytes4[](11);
        sels[10] = h.spendBurst.selector;
        sels[0] = h.warp.selector;
        sels[1] = h.adminDirect.selector;
        sels[2] = h.adminRelay.selector;
        sels[3] = h.createGrant.selector;
        sels[4] = h.consume.selector;
        sels[5] = h.consumeFresh.selector;
        sels[6] = h.replay.selector;
        sels[7] = h.heal.selector;
        sels[8] = h.sendEth.selector;
        sels[9] = h.revokeFuture.selector;
        targetContract(address(h));
        targetSelector(FuzzSelector({addr: address(h), selectors: sels}));
    }

    // ------------------------------------------------------------------ invariants
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 60
    /// forge-config: default.invariant.fail_on_revert = false
    function invariant_SpendNeverExceedsLimits() public view {
        uint256 n = h.recCount();
        for (uint256 i = 0; i < n; i++) {
            (R.AgentPolicyGrant memory g, bytes32 gh) = h.recAt(i);
            assertLe(reg.totalSpent(gh), g.totalLimitUsdCents, "totalSpent > totalLimit");
            uint256 pc = h.periodCount(gh);
            for (uint256 k = 0; k < pc; k++) {
                uint256 pi = h.periodAt(gh, k);
                assertLe(reg.periodSpent(gh, pi), g.periodLimitUsdCents, "periodSpent > periodLimit");
            }
        }
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 60
    /// forge-config: default.invariant.fail_on_revert = false
    function invariant_GhostSumsEqualOnchain_PeriodsSumToTotal() public view {
        uint256 n = h.recCount();
        for (uint256 i = 0; i < n; i++) {
            (, bytes32 gh) = h.recAt(i);
            assertEq(reg.totalSpent(gh), h.ghostTotal(gh), "ghost total mismatch");
            uint256 pc = h.periodCount(gh);
            uint256 sum;
            for (uint256 k = 0; k < pc; k++) {
                uint256 pi = h.periodAt(gh, k);
                assertEq(reg.periodSpent(gh, pi), h.ghostPeriod(gh, pi), "ghost period mismatch");
                sum += reg.periodSpent(gh, pi);
            }
            assertEq(sum, reg.totalSpent(gh), "sum(period spends) != totalSpent");
        }
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 60
    /// forge-config: default.invariant.fail_on_revert = false
    function invariant_NoReplay_EachIntentConsumedOnce() public view {
        assertEq(h.successCount(), h.distinctCount(), "successful consumes != distinct intents");
        uint256 n = h.seenCount();
        assertEq(n, h.successCount());
        for (uint256 k = 0; k < n; k++) {
            assertTrue(reg.consumedIntents(h.seenAt(k)), "recorded intent not marked consumed");
        }
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 60
    /// forge-config: default.invariant.fail_on_revert = false
    function invariant_EpochEqualsSuccessfulAdminActions() public view {
        for (uint256 t = 0; t < 2; t++) {
            address tr = h.treasuries(t);
            assertEq(_epochOf(tr), h.ghostEpoch(tr), "epoch != ghost admin counter");
        }
    }

    /// @dev Aggregates: no replay accepted, no consume under disabled policy / stale epoch / revoked grant /
    /// disallowed (or other-type) route / bad signature / outside window, epoch +1 per success, nonce rollback.
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 60
    /// forge-config: default.invariant.fail_on_revert = false
    function invariant_NoHandlerDetectedViolation() public view {
        assertFalse(h.violated(), h.firstViolation());
        assertEq(h.freshFails(), 0, "a freshly signed, valid consume failed");
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 60
    /// forge-config: default.invariant.fail_on_revert = false
    function invariant_RevokedGrantsStayRevoked() public view {
        uint256 n = h.recCount();
        for (uint256 i = 0; i < n; i++) {
            (R.AgentPolicyGrant memory g, bytes32 gh) = h.recAt(i);
            if (h.ghostRevoked(g.treasuryAccount, gh)) assertTrue(reg.revokedGrants(g.treasuryAccount, gh));
        }
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 60
    /// forge-config: default.invariant.fail_on_revert = false
    function invariant_EthBalanceAlwaysZero() public view {
        assertEq(address(reg).balance, 0);
    }

    // ------------------------------------------------------------------ reachability of success paths
    /// @dev Aggregates successful consumes across runs of a campaign (process env survives between runs) and
    /// fails the campaign if 256 runs produced no successful consume at all.
    function afterInvariant() public {
        uint256 runs = vm.envOr("AGENT_INV_RUNS", uint256(0)) + 1;
        uint256 succ = vm.envOr("AGENT_INV_SUCC", uint256(0)) + h.successCount();
        uint256 t1 = vm.envOr("AGENT_INV_T1", uint256(0)) + h.typeSuccess(1);
        uint256 t2 = vm.envOr("AGENT_INV_T2", uint256(0)) + h.typeSuccess(2);
        uint256 tcr = vm.envOr("AGENT_INV_TCR", uint256(0)) + h.totalCapRejects();
        if (runs >= 256) {
            console2.log("campaign: runs", runs);
            console2.log("successful consumes (aggregate)", succ);
            console2.log("  type1 / type2", t1, t2);
            console2.log("total-cap rejections (aggregate)", tcr);
            assertGt(tcr, 0, "total cap never bound");
            tcr = 0;
            assertGt(succ, 0, "no successful consume reached in aggregate");
            assertGt(t1, 0, "type 1 never consumed");
            assertGt(t2, 0, "type 2 never consumed");
            runs = 0;
            succ = 0;
            t1 = 0;
            t2 = 0;
        }
        vm.setEnv("AGENT_INV_TCR", vm.toString(tcr));
        vm.setEnv("AGENT_INV_RUNS", vm.toString(runs));
        vm.setEnv("AGENT_INV_SUCC", vm.toString(succ));
        vm.setEnv("AGENT_INV_T1", vm.toString(t1));
        vm.setEnv("AGENT_INV_T2", vm.toString(t2));
    }
}
