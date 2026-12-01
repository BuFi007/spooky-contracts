// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Test.sol";
import {TreasuryTransferAgentPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferAgentPolicyRegistry.sol";
import {MockSCA} from "./helpers/AgentMocks.sol";
import {AgentRegTestBase} from "./TreasuryTransferAgentPolicyRegistry.Base.t.sol";

/// @notice (5) happy paths and (6) grant-shape / policy / intent revert branches.
contract TreasuryTransferAgentPolicyRegistryConsumeTest is AgentRegTestBase {
    MockSCA internal tsca;
    MockSCA internal asca;

    function setUp() public override {
        super.setUp();
        tsca = new MockSCA(vm.addr(TO_PK));
        asca = new MockSCA(vm.addr(AO_PK));
    }

    // ============================================================ (5) happy paths
    function _runHappy(address t, address key, uint256 tPk, uint256 aPk, uint8 at) internal {
        _configureTreasury(t, key);
        Bundle memory b = _bundle(_grant(t, key, at), 77, 1, tPk, aPk);
        _checkVerify(b);
        _checkConsume(b);
    }

    function _checkVerify(Bundle memory b) internal view {
        bytes32 gh = _mGrant(address(reg), b.g);
        bytes32 ih = _mIntent(address(reg), b.i);
        // verify: correct return values, view-compatible, reserves nothing
        (bytes32 vg, bytes32 vi, uint256 vp, uint256 nps, uint256 nts) =
            reg.verifyAgentExecution(b.g, b.tSig, b.i, b.aSig);
        assertEq(vg, gh);
        assertEq(vi, ih);
        assertEq(vp, 0);
        assertEq(nps, 77);
        assertEq(nts, 77);
        (bool ok,) = address(reg).staticcall(abi.encodeCall(R.verifyAgentExecution, (b.g, b.tSig, b.i, b.aSig)));
        assertTrue(ok, "verify must be staticcall-safe");
        assertFalse(reg.consumedIntents(ih));
        assertEq(reg.totalSpent(gh), 0);
        assertEq(reg.periodSpent(gh, 0), 0);
    }

    function _checkConsume(Bundle memory b) internal {
        bytes32 gh = _mGrant(address(reg), b.g);
        bytes32 ih = _mIntent(address(reg), b.i);
        // exact event, third-party submitter
        vm.expectEmit(true, true, true, true, address(reg));
        emit R.AgentActionAuthorized(
            b.g.treasuryAccount,
            b.g.agentKey,
            ih,
            gh,
            b.g.actionType,
            b.g.routeCommitment,
            PAYLOAD,
            b.g.policyEpoch,
            0,
            uint64(block.timestamp)
        );
        vm.recordLogs();
        vm.prank(relayer);
        (bytes32 cg, bytes32 ci, uint256 cp) = _consume(b);
        assertEq(cg, gh);
        assertEq(ci, ih);
        assertEq(cp, 0);
        _assertNoAmountInLog(vm.getRecordedLogs());
        assertTrue(reg.consumedIntents(ih));
        assertEq(reg.periodSpent(gh, 0), 77);
        assertEq(reg.totalSpent(gh), 77);
    }

    function _assertNoAmountInLog(Vm.Log[] memory logs) internal pure {
        assertEq(logs.length, 1);
        assertEq(logs[0].data.length, 7 * 32, "7 non-indexed words");
        for (uint256 k = 0; k < 7; k++) {
            assertNotEq(abi.decode(_slice(logs[0].data, k), (uint256)), 77, "amount leaked in event");
        }
        for (uint256 k = 1; k < logs[0].topics.length; k++) {
            assertNotEq(uint256(logs[0].topics[k]), 77);
        }
    }

    function _slice(bytes memory d, uint256 word) internal pure returns (bytes memory out) {
        out = new bytes(32);
        for (uint256 k = 0; k < 32; k++) out[k] = d[word * 32 + k];
    }

    function test_Happy_EOATreasury_EOAAgent_Type1() public {
        _runHappy(treasury, agent, T_PK, A_PK, 1);
    }

    function test_Happy_EOATreasury_EOAAgent_Type2() public {
        _runHappy(treasury, agent, T_PK, A_PK, 2);
    }

    function test_Happy_EOATreasury_SCAAgent() public {
        _runHappy(treasury, address(asca), T_PK, AO_PK, 1);
    }

    function test_Happy_SCATreasury_EOAAgent_Type2() public {
        _runHappy(address(tsca), agent, TO_PK, A_PK, 2);
    }

    function test_Happy_SCATreasury_SCAAgent_Type1() public {
        _runHappy(address(tsca), address(asca), TO_PK, AO_PK, 1);
    }

    function test_Happy_SCATreasury_SCAAgent_Type2() public {
        _runHappy(address(tsca), address(asca), TO_PK, AO_PK, 2);
    }

    function test_Happy_IdentityBound() public {
        vm.startPrank(treasury);
        reg.configurePolicy(_cfg(true, agent, 42, TTL));
        reg.setRouteCommitment(1, ROUTE1, true);
        vm.stopPrank();
        R.AgentPolicyGrant memory g = _grant(treasury, agent, 1);
        g.erc8004IdentityId = 42;
        Bundle memory b = _bundle(g, 5, 1, T_PK, A_PK);
        _consume(b);
        assertEq(reg.totalSpent(reg.agentPolicyGrantDigest(g)), 5);
    }

    function test_Happy_MaxAmountAndWindowBoundaries() public {
        _configureTreasury(treasury, agent);
        R.AgentPolicyGrant memory g = _grant(treasury, agent, 1);
        g.validUntil = uint64(block.timestamp + 10);
        vm.warp(g.validUntil); // valid exactly at validUntil
        R.AgentExecutionIntent memory i = _intent(g, 100, 1); // == maxPerIntent
        i.deadline = uint64(block.timestamp + TTL); // exactly at TTL
        Bundle memory b = Bundle(g, _sign(T_PK, reg.agentPolicyGrantDigest(g)), i, "");
        b.aSig = _sign(A_PK, reg.agentExecutionIntentDigest(i));
        _consume(b);
        assertEq(reg.totalSpent(reg.agentPolicyGrantDigest(g)), 100);
    }

    function test_Happy_RefreshIntervalBoundsAccepted() public {
        _configureTreasury(treasury, agent);
        uint64[2] memory iv = [uint64(60), uint64(31_536_000)];
        for (uint256 k = 0; k < 2; k++) {
            R.AgentPolicyGrant memory g = _grant(treasury, agent, 1);
            g.refreshIntervalSeconds = iv[k];
            Bundle memory b = _bundle(g, 1, k + 1, T_PK, A_PK);
            _consume(b);
        }
    }

    // ============================================================ (6) grant shape
    function _shape(R.AgentPolicyGrant memory g, bytes memory err) internal {
        _configureTreasury(treasury, agent);
        R.AgentExecutionIntent memory i = _intent(_grant(treasury, agent, 1), 1, 1);
        vm.expectRevert(err);
        reg.verifyAgentExecution(g, "", i, "");
    }

    function _g() internal view returns (R.AgentPolicyGrant memory) {
        return _grant(treasury, agent, 1);
    }

    function test_Shape_ZeroTreasury() public {
        R.AgentPolicyGrant memory g = _g();
        g.treasuryAccount = address(0);
        _shape(g, abi.encodeWithSelector(R.ZeroAddress.selector));
    }

    function test_Shape_AgentKeyZeroOrTreasury() public {
        R.AgentPolicyGrant memory g = _g();
        g.agentKey = address(0);
        _shape(g, abi.encodeWithSelector(R.InvalidGrant.selector));
        g.agentKey = treasury;
        R.AgentExecutionIntent memory i = _intent(_grant(treasury, agent, 1), 1, 1);
        vm.expectRevert(R.InvalidGrant.selector);
        reg.verifyAgentExecution(g, "", i, "");
    }

    function test_Shape_ActionType() public {
        uint8[3] memory bad = [uint8(0), uint8(3), uint8(255)];
        _configureTreasury(treasury, agent);
        R.AgentExecutionIntent memory i = _intent(_g(), 1, 1);
        for (uint256 k = 0; k < 3; k++) {
            R.AgentPolicyGrant memory g = _g();
            g.actionType = bad[k];
            vm.expectRevert(R.InvalidActionType.selector);
            reg.verifyAgentExecution(g, "", i, "");
        }
    }

    function test_Shape_ZeroRouteAndZeroGrantNonce() public {
        R.AgentPolicyGrant memory g = _g();
        g.routeCommitment = bytes32(0);
        _shape(g, abi.encodeWithSelector(R.ZeroCommitment.selector));
        g = _g();
        g.grantNonce = bytes32(0);
        R.AgentExecutionIntent memory i = _intent(_g(), 1, 1);
        vm.expectRevert(R.ZeroCommitment.selector);
        reg.verifyAgentExecution(g, "", i, "");
    }

    function test_Shape_LimitsOrdering() public {
        R.AgentPolicyGrant memory g = _g();
        g.maxPerIntentUsdCents = 0;
        _shape(g, abi.encodeWithSelector(R.InvalidGrant.selector));
        R.AgentExecutionIntent memory i = _intent(_g(), 1, 1);
        g = _g();
        g.maxPerIntentUsdCents = g.periodLimitUsdCents + 1;
        vm.expectRevert(R.InvalidGrant.selector);
        reg.verifyAgentExecution(g, "", i, "");
        g = _g();
        g.periodLimitUsdCents = g.totalLimitUsdCents + 1;
        vm.expectRevert(R.InvalidGrant.selector);
        reg.verifyAgentExecution(g, "", i, "");
    }

    function test_Shape_RefreshInterval() public {
        R.AgentPolicyGrant memory g = _g();
        g.refreshIntervalSeconds = 59;
        _shape(g, abi.encodeWithSelector(R.InvalidGrant.selector));
        R.AgentExecutionIntent memory i = _intent(_g(), 1, 1);
        g.refreshIntervalSeconds = 0;
        vm.expectRevert(R.InvalidGrant.selector);
        reg.verifyAgentExecution(g, "", i, "");
        g.refreshIntervalSeconds = 31_536_001;
        vm.expectRevert(R.InvalidGrant.selector);
        reg.verifyAgentExecution(g, "", i, "");
    }

    function test_Shape_ValidityWindow() public {
        R.AgentPolicyGrant memory g = _g();
        g.validAfter = 0;
        _shape(g, abi.encodeWithSelector(R.InvalidGrant.selector));
        R.AgentExecutionIntent memory i = _intent(_g(), 1, 1);
        g = _g();
        g.validUntil = g.validAfter;
        vm.expectRevert(R.InvalidGrant.selector);
        reg.verifyAgentExecution(g, "", i, "");
        g.validUntil = g.validAfter - 1;
        vm.expectRevert(R.InvalidGrant.selector);
        reg.verifyAgentExecution(g, "", i, "");
    }

    // ============================================================ (6) policy binding
    function test_Policy_NeverConfiguredIsDisabled() public {
        R.AgentPolicyGrant memory g = _g();
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        vm.expectRevert(R.PolicyDisabled.selector);
        reg.verifyAgentExecution(g, "", i, "");
    }

    function test_Policy_Paused() public {
        _configureTreasury(treasury, agent);
        vm.prank(treasury);
        reg.pauseAgent();
        R.AgentPolicyGrant memory g = _g();
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        vm.expectRevert(R.PolicyDisabled.selector);
        reg.verifyAgentExecution(g, "", i, "");
    }

    function test_Policy_AgentKeyMismatch() public {
        _configureTreasury(treasury, agent);
        R.AgentPolicyGrant memory g = _g();
        g.agentKey = address(0xABCD);
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.AgentKeyMismatch.selector, agent, address(0xABCD)));
        reg.verifyAgentExecution(g, "", i, "");
    }

    function test_Policy_IdentityMismatch_BothDirections() public {
        vm.startPrank(treasury);
        reg.configurePolicy(_cfg(true, agent, 42, TTL));
        reg.setRouteCommitment(1, ROUTE1, true);
        vm.stopPrank();
        R.AgentPolicyGrant memory g = _g(); // identity 0
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.IdentityMismatch.selector, 42, 0));
        reg.verifyAgentExecution(g, "", i, "");
        g.erc8004IdentityId = 43;
        i = _intent(g, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.IdentityMismatch.selector, 42, 43));
        reg.verifyAgentExecution(g, "", i, "");
        // unbound policy (0) vs nonzero grant id
        vm.prank(treasury);
        reg.configurePolicy(_cfg(true, agent, 0, TTL));
        g = _g();
        g.erc8004IdentityId = 1;
        i = _intent(g, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.IdentityMismatch.selector, 0, 1));
        reg.verifyAgentExecution(g, "", i, "");
    }

    function test_Policy_EpochMismatch_FutureAndPast() public {
        _configureTreasury(treasury, agent);
        uint256 ep = _epochOf(treasury);
        R.AgentPolicyGrant memory g = _g();
        g.policyEpoch = ep + 1;
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.InvalidEpoch.selector, ep, ep + 1));
        reg.verifyAgentExecution(g, "", i, "");
        g.policyEpoch = ep - 1;
        i = _intent(g, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.InvalidEpoch.selector, ep, ep - 1));
        reg.verifyAgentExecution(g, "", i, "");
    }

    function test_Policy_RouteNotAllowedUnknownRoute() public {
        _configureTreasury(treasury, agent);
        R.AgentPolicyGrant memory g = _g();
        g.routeCommitment = keccak256("unknown");
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.RouteNotAllowed.selector, uint8(1), keccak256("unknown")));
        reg.verifyAgentExecution(g, "", i, "");
    }

    function test_Policy_GrantNotYetValid_ThenValidAfterWarp() public {
        _configureTreasury(treasury, agent);
        R.AgentPolicyGrant memory g = _g();
        g.validAfter = uint64(block.timestamp + 100);
        g.validUntil = g.validAfter + 1 days;
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        vm.expectRevert(R.GrantNotYetValid.selector);
        reg.verifyAgentExecution(g, "", i, "");
        vm.warp(g.validAfter);
        Bundle memory b = _bundle(g, 1, 2, T_PK, A_PK);
        _consume(b);
    }

    function test_Policy_GrantExpired() public {
        _configureTreasury(treasury, agent);
        R.AgentPolicyGrant memory g = _g();
        g.validUntil = uint64(block.timestamp + 10);
        vm.warp(g.validUntil + 1);
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        vm.expectRevert(R.GrantExpired.selector);
        reg.verifyAgentExecution(g, "", i, "");
    }
}
