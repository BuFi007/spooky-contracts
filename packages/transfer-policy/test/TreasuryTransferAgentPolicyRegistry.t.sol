// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Test.sol";
import {TreasuryTransferAgentPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferAgentPolicyRegistry.sol";
import {TreasuryTransferPolicyRegistry as Other} from "../src/bufi/transfer-policy/TreasuryTransferPolicyRegistry.sol";
import {AgentRegTestBase} from "./TreasuryTransferAgentPolicyRegistry.Base.t.sol";

/// @notice Domain/EIP-712 + direct admin + ETH-rejection unit tests.
contract TreasuryTransferAgentPolicyRegistryTest is AgentRegTestBase {
    // ============================================================ (1) EIP-712 domain & digests
    function test_Eip712Domain() public view {
        (bytes1 fields, string memory name, string memory version, uint256 chainId, address vc, bytes32 salt, uint256[] memory ext) =
            reg.eip712Domain();
        assertEq(fields, bytes1(0x0f));
        assertEq(name, "TreasuryTransferAgentPolicyRegistry");
        assertEq(version, "1");
        assertEq(chainId, block.chainid);
        assertEq(vc, address(reg));
        assertEq(salt, bytes32(0));
        assertEq(ext.length, 0);
    }

    function test_TypehashConstantsMatchTypeStrings() public view {
        assertEq(reg.AGENT_POLICY_GRANT_TYPEHASH(), keccak256(bytes(GRANT_T)));
        assertEq(reg.AGENT_EXECUTION_INTENT_TYPEHASH(), keccak256(bytes(INTENT_T)));
        assertEq(reg.AGENT_POLICY_ADMIN_AUTHORIZATION_TYPEHASH(), keccak256(bytes(ADMIN_T)));
    }

    function test_GrantDigestMatchesManualHashing() public view {
        R.AgentPolicyGrant memory g = _grant(treasury, agent, 1);
        assertEq(reg.agentPolicyGrantDigest(g), _mGrant(address(reg), g));
    }

    function test_IntentDigestMatchesManualHashing() public view {
        R.AgentPolicyGrant memory g = _grant(treasury, agent, 2);
        R.AgentExecutionIntent memory i = _intent(g, 42, 7);
        assertEq(reg.agentExecutionIntentDigest(i), _mIntent(address(reg), i));
    }

    function test_AdminDigestMatchesManualHashing() public view {
        R.AgentPolicyAdminAuthorization memory au = R.AgentPolicyAdminAuthorization(
            treasury, R.AdminAction.SetAgentKey, keccak256(abi.encode(agent)), 5, bytes32(uint256(9)), 12345
        );
        assertEq(
            reg.agentPolicyAdminDigest(au),
            _mAdmin(address(reg), treasury, uint8(R.AdminAction.SetAgentKey), au.paramsHash, 5, bytes32(uint256(9)), 12345)
        );
    }

    function test_DigestsDifferFromOtherRegistry() public {
        Other other = new Other();
        // equivalent data: same treasury/epoch/nonce/deadline; action index 5 on both.
        R.AgentPolicyAdminAuthorization memory a1 =
            R.AgentPolicyAdminAuthorization(treasury, R.AdminAction.PauseAgent, keccak256(""), 0, bytes32(uint256(1)), T0 + 100);
        Other.PolicyAdminAuthorization memory a2 = Other.PolicyAdminAuthorization(
            treasury, Other.AdminAction.BumpPolicyEpoch, keccak256(""), 0, bytes32(uint256(1)), T0 + 100
        );
        assertEq(uint8(R.AdminAction.PauseAgent), uint8(Other.AdminAction.BumpPolicyEpoch));
        assertNotEq(reg.agentPolicyAdminDigest(a1), other.policyAdminAuthorizationDigest(a2));

        R.AgentPolicyGrant memory g = _grant(treasury, agent, 1);
        R.AgentExecutionIntent memory i = _intent(g, 10, 1);
        Other.TransferIntent memory ti = Other.TransferIntent(
            treasury, ROUTE1, PAYLOAD, 10, false, 0, bytes32(uint256(1)), i.deadline
        );
        assertNotEq(reg.agentExecutionIntentDigest(i), other.transferIntentDigest(ti));
        assertNotEq(reg.AGENT_POLICY_ADMIN_AUTHORIZATION_TYPEHASH(), other.POLICY_ADMIN_AUTHORIZATION_TYPEHASH());
        assertNotEq(reg.AGENT_EXECUTION_INTENT_TYPEHASH(), other.TRANSFER_INTENT_TYPEHASH());
    }

    function test_AdminSigFromOtherRegistryRejected() public {
        Other other = new Other();
        bytes32 nonce = bytes32(uint256(1));
        uint64 dl = T0 + 100;
        // signed for the OTHER registry (its bump action), submitted here
        Other.PolicyAdminAuthorization memory a2 =
            Other.PolicyAdminAuthorization(treasury, Other.AdminAction.BumpPolicyEpoch, keccak256(""), 0, nonce, dl);
        bytes memory sigOther = _sign(T_PK, other.policyAdminAuthorizationDigest(a2));
        bytes32 expected = _mAdmin(address(reg), treasury, 6, keccak256(""), 0, nonce, dl);
        vm.prank(relayer);
        vm.expectRevert(abi.encodeWithSelector(R.InvalidSignature.selector, treasury, expected));
        reg.bumpPolicyEpochWithSig(treasury, 0, nonce, dl, sigOther);

        // signed for THIS registry, submitted to the other
        bytes memory sigHere = _sign(T_PK, expected);
        vm.prank(relayer);
        vm.expectRevert(Other.InvalidSignature.selector);
        other.bumpPolicyEpochWithSig(treasury, 0, nonce, dl, sigHere);
        assertEq(_epochOf(treasury), 0);
    }

    function test_AdminSigFromDifferentInstanceRejected() public {
        R reg2 = new R();
        bytes32 nonce = bytes32(uint256(1));
        uint64 dl = T0 + 100;
        bytes32 d1 = _mAdmin(address(reg), treasury, 6, keccak256(""), 0, nonce, dl);
        bytes32 d2 = _mAdmin(address(reg2), treasury, 6, keccak256(""), 0, nonce, dl);
        assertNotEq(d1, d2);
        bytes memory sig1 = _sign(T_PK, d1);
        vm.expectRevert(abi.encodeWithSelector(R.InvalidSignature.selector, treasury, d2));
        reg2.bumpPolicyEpochWithSig(treasury, 0, nonce, dl, sig1);
        // sanity: accepted on the instance it was signed for
        reg.bumpPolicyEpochWithSig(treasury, 0, nonce, dl, sig1);
        assertEq(_epochOf(treasury), 1);
    }

    function test_GrantAndIntentSigFromDifferentInstanceRejected() public {
        R reg2 = new R();
        _configureTreasury(treasury, agent);
        vm.startPrank(treasury);
        reg2.configurePolicy(_cfg(true, agent, 0, TTL));
        reg2.setRouteCommitment(1, ROUTE1, true);
        reg2.setRouteCommitment(2, ROUTE2, true);
        vm.stopPrank();
        R.AgentPolicyGrant memory g = _grant(treasury, agent, 1);
        // grant + intent bound to reg2's grant digest, but signatures produced for `reg`'s domain
        bytes32 gh2 = reg2.agentPolicyGrantDigest(g);
        R.AgentExecutionIntent memory i = _intent(g, 10, 1);
        i.grantHash = gh2;
        bytes memory tSigReg = _sign(T_PK, reg.agentPolicyGrantDigest(g));
        bytes memory aSigReg = _sign(A_PK, reg.agentExecutionIntentDigest(i));
        // treasury grant signature is for the wrong instance
        vm.expectRevert(abi.encodeWithSelector(R.InvalidTreasurySignature.selector, treasury, gh2));
        reg2.verifyAgentExecution(g, tSigReg, i, aSigReg);
        // correct grant sig for reg2, intent sig for reg -> agent signature rejected
        bytes memory tSig2 = _sign(T_PK, gh2);
        vm.expectRevert(
            abi.encodeWithSelector(R.InvalidAgentSignature.selector, agent, reg2.agentExecutionIntentDigest(i))
        );
        reg2.verifyAgentExecution(g, tSig2, i, aSigReg);
        // with both signatures for reg2 it verifies
        reg2.verifyAgentExecution(g, tSig2, i, _sign(A_PK, reg2.agentExecutionIntentDigest(i)));
    }

    // ============================================================ (2) direct admin: epochs & events
    function test_DirectAdmin_AllSevenActions_EpochAndEvents() public {
        for (uint256 i = 0; i < 7; i++) {
            (R.AdminAction a, bytes memory p) = _seq(i, agent);
            assertEq(_epochOf(treasury), i, "epoch before");
            _expectAdminEvents(i, treasury, agent, i + 1);
            vm.recordLogs();
            vm.prank(treasury);
            (bool ok,) = address(reg).call(_directCd(a, p));
            assertTrue(ok, "action failed");
            assertEq(_epochOf(treasury), i + 1, "epoch after");
            _assertSingleBump(i);
        }
    }

    function _assertSingleBump(uint256 i) internal view {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 bumps;
        for (uint256 k = 0; k < logs.length; k++) {
            if (logs[k].topics[0] == R.PolicyEpochBumped.selector) bumps++;
        }
        assertEq(bumps, 1, "PolicyEpochBumped exactly once");
        assertEq(logs.length, i == 6 ? 1 : 2, "specific + bump only");
    }

    function test_EpochStartsZeroAndFirstActionGoesToOne() public {
        assertEq(_epochOf(treasury), 0);
        vm.prank(treasury);
        reg.bumpPolicyEpoch();
        assertEq(_epochOf(treasury), 1);
    }

    function test_NoOpActionsStillBumpEpoch() public {
        vm.startPrank(treasury);
        reg.setEnabled(false); // no-op on unconfigured policy
        assertEq(_epochOf(treasury), 1);
        reg.pauseAgent();
        assertEq(_epochOf(treasury), 2);
        reg.setRouteCommitment(1, ROUTE1, false); // no-op disallow
        assertEq(_epochOf(treasury), 3);
        reg.bumpPolicyEpoch();
        assertEq(_epochOf(treasury), 4);
        vm.stopPrank();
    }

    function test_ConfigureStoresPolicy() public {
        vm.prank(treasury);
        reg.configurePolicy(_cfg(true, agent, 77, 600));
        (bool en, address key, uint256 id, uint64 ttl, uint256 ep) = reg.policies(treasury);
        assertTrue(en);
        assertEq(key, agent);
        assertEq(id, 77);
        assertEq(ttl, 600);
        assertEq(ep, 1);
    }

    function test_SetEnabledAfterConfigure() public {
        vm.startPrank(treasury);
        reg.configurePolicy(_cfg(false, agent, 0, TTL));
        reg.setEnabled(true);
        (bool en,,,,) = reg.policies(treasury);
        assertTrue(en);
        reg.setEnabled(false);
        (en,,,,) = reg.policies(treasury);
        assertFalse(en);
        vm.stopPrank();
    }

    function test_SetAgentKeyStores() public {
        vm.prank(treasury);
        reg.setAgentKey(agent);
        (, address key,,,) = reg.policies(treasury);
        assertEq(key, agent);
    }

    function test_PauseAgentDisables() public {
        _configureTreasury(treasury, agent);
        vm.prank(treasury);
        reg.pauseAgent();
        (bool en,,,,) = reg.policies(treasury);
        assertFalse(en);
    }

    function test_RevokeGrantMarksRevoked() public {
        vm.prank(treasury);
        reg.revokeGrant(SOME_GRANT);
        assertTrue(reg.revokedGrants(treasury, SOME_GRANT));
        assertFalse(reg.revokedGrants(relayer, SOME_GRANT));
    }

    // ============================================================ (2) validation reverts
    function _assertReverts(bytes memory cd, bytes memory err) internal {
        uint256 e0 = _epochOf(treasury);
        vm.prank(treasury);
        (bool ok, bytes memory ret) = address(reg).call(cd);
        assertFalse(ok);
        assertEq(ret, err);
        assertEq(_epochOf(treasury), e0, "epoch must not move on revert");
    }

    function test_Configure_TtlBounds() public {
        bytes memory bad = abi.encodeWithSelector(R.InvalidPolicyConfig.selector);
        _assertReverts(_directCd(R.AdminAction.ConfigurePolicy, abi.encode(_cfg(true, agent, 0, 59))), bad);
        _assertReverts(_directCd(R.AdminAction.ConfigurePolicy, abi.encode(_cfg(true, agent, 0, 0))), bad);
        _assertReverts(_directCd(R.AdminAction.ConfigurePolicy, abi.encode(_cfg(true, agent, 0, 86_401))), bad);
        vm.startPrank(treasury);
        reg.configurePolicy(_cfg(true, agent, 0, 60));
        reg.configurePolicy(_cfg(true, agent, 0, 86_400));
        vm.stopPrank();
    }

    function test_Configure_AgentKeyEqualsTreasuryReverts() public {
        bytes memory bad = abi.encodeWithSelector(R.InvalidPolicyConfig.selector);
        _assertReverts(_directCd(R.AdminAction.ConfigurePolicy, abi.encode(_cfg(true, treasury, 0, TTL))), bad);
        _assertReverts(_directCd(R.AdminAction.ConfigurePolicy, abi.encode(_cfg(false, treasury, 0, TTL))), bad);
    }

    function test_Configure_EnabledWithZeroKeyReverts_DisabledZeroKeyOk() public {
        bytes memory bad = abi.encodeWithSelector(R.InvalidPolicyConfig.selector);
        _assertReverts(_directCd(R.AdminAction.ConfigurePolicy, abi.encode(_cfg(true, address(0), 0, TTL))), bad);
        vm.prank(treasury);
        reg.configurePolicy(_cfg(false, address(0), 0, TTL));
        assertEq(_epochOf(treasury), 1);
    }

    function test_SetEnabledTrue_BeforeConfigureReverts() public {
        bytes memory bad = abi.encodeWithSelector(R.InvalidPolicyConfig.selector);
        _assertReverts(_directCd(R.AdminAction.SetEnabled, abi.encode(true)), bad);
        // key set but TTL never initialized -> still reverts
        vm.prank(treasury);
        reg.setAgentKey(agent);
        _assertReverts(_directCd(R.AdminAction.SetEnabled, abi.encode(true)), bad);
        // configured disabled with zero key -> enabling still reverts
        vm.prank(relayer);
        reg.configurePolicy(_cfg(false, address(0), 0, TTL));
        vm.prank(relayer);
        vm.expectRevert(R.InvalidPolicyConfig.selector);
        reg.setEnabled(true);
    }

    function test_SetAgentKey_ZeroOrTreasuryReverts() public {
        bytes memory bad = abi.encodeWithSelector(R.InvalidPolicyConfig.selector);
        _assertReverts(_directCd(R.AdminAction.SetAgentKey, abi.encode(address(0))), bad);
        _assertReverts(_directCd(R.AdminAction.SetAgentKey, abi.encode(treasury)), bad);
    }

    function test_SetRoute_InvalidActionTypesAndZeroRoute() public {
        bytes memory badType = abi.encodeWithSelector(R.InvalidActionType.selector);
        _assertReverts(_directCd(R.AdminAction.SetRouteCommitment, abi.encode(uint8(0), ROUTE1, true)), badType);
        _assertReverts(_directCd(R.AdminAction.SetRouteCommitment, abi.encode(uint8(3), ROUTE1, true)), badType);
        _assertReverts(_directCd(R.AdminAction.SetRouteCommitment, abi.encode(uint8(255), ROUTE1, true)), badType);
        bytes memory zero = abi.encodeWithSelector(R.ZeroCommitment.selector);
        _assertReverts(_directCd(R.AdminAction.SetRouteCommitment, abi.encode(uint8(1), bytes32(0), true)), zero);
        _assertReverts(_directCd(R.AdminAction.SetRouteCommitment, abi.encode(uint8(2), bytes32(0), false)), zero);
        // action type is validated before the route
        _assertReverts(_directCd(R.AdminAction.SetRouteCommitment, abi.encode(uint8(0), bytes32(0), true)), badType);
    }

    function test_RevokeZeroGrantHashReverts() public {
        _assertReverts(_directCd(R.AdminAction.RevokeGrant, abi.encode(bytes32(0))), abi.encodeWithSelector(R.ZeroCommitment.selector));
    }

    // ============================================================ (4) route commitments
    function test_RouteAllowedPerActionTypeOnly_AndDisallowWorks() public {
        vm.startPrank(treasury);
        reg.setRouteCommitment(1, ROUTE1, true);
        assertTrue(reg.allowedRouteCommitments(treasury, 1, ROUTE1));
        assertFalse(reg.allowedRouteCommitments(treasury, 2, ROUTE1));
        reg.setRouteCommitment(2, ROUTE1, true);
        assertTrue(reg.allowedRouteCommitments(treasury, 2, ROUTE1));
        reg.setRouteCommitment(1, ROUTE1, false);
        assertFalse(reg.allowedRouteCommitments(treasury, 1, ROUTE1));
        assertTrue(reg.allowedRouteCommitments(treasury, 2, ROUTE1), "other type unaffected");
        vm.stopPrank();
        assertFalse(reg.allowedRouteCommitments(relayer, 2, ROUTE1), "other treasury unaffected");
    }

    function test_RouteAllowedForType1CannotBeUsedByType2Grant_AndViceVersa() public {
        _configureTreasury(treasury, agent); // ROUTE1 only for type 1, ROUTE2 only for type 2
        R.AgentPolicyGrant memory g2 = _grant(treasury, agent, 2);
        g2.routeCommitment = ROUTE1; // type-2 grant on route allowed only for type 1
        R.AgentExecutionIntent memory i2 = _intent(g2, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.RouteNotAllowed.selector, uint8(2), ROUTE1));
        reg.verifyAgentExecution(g2, "", i2, "");
        R.AgentPolicyGrant memory g1 = _grant(treasury, agent, 1);
        g1.routeCommitment = ROUTE2;
        R.AgentExecutionIntent memory i1 = _intent(g1, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.RouteNotAllowed.selector, uint8(1), ROUTE2));
        reg.verifyAgentExecution(g1, "", i1, "");
    }

    function test_DisallowedRouteBlocksGrant() public {
        _configureTreasury(treasury, agent);
        vm.prank(treasury);
        reg.setRouteCommitment(1, ROUTE1, false);
        R.AgentPolicyGrant memory g = _grant(treasury, agent, 1);
        R.AgentExecutionIntent memory i = _intent(g, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.RouteNotAllowed.selector, uint8(1), ROUTE1));
        reg.verifyAgentExecution(g, "", i, "");
    }

    // ============================================================ direct path scoping
    function test_DirectCallFromNonTreasuryOnlyAffectsOwnPolicy() public {
        vm.prank(relayer);
        reg.configurePolicy(_cfg(true, agent, 5, TTL));
        assertEq(_epochOf(relayer), 1);
        assertEq(_epochOf(treasury), 0);
        (bool en,,,,) = reg.policies(treasury);
        assertFalse(en);
        (en,,,,) = reg.policies(relayer);
        assertTrue(en);
    }

    // ============================================================ (11) no ETH, no owner
    function test_RejectsPlainEth() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(reg).call{value: 1 wei}("");
        assertFalse(ok);
        (ok,) = address(reg).call{value: 1 wei}(hex"deadbeef");
        assertFalse(ok);
        assertEq(address(reg).balance, 0);
    }

    function test_RejectsEthOnNonPayableFunctions() public {
        vm.deal(treasury, 1 ether);
        vm.prank(treasury);
        (bool ok,) = address(reg).call{value: 1}(abi.encodeCall(R.bumpPolicyEpoch, ()));
        assertFalse(ok);
        assertEq(address(reg).balance, 0);
        assertEq(_epochOf(treasury), 0);
    }

    function test_NoOwnerOrPrivilegedFunctions() public {
        string[5] memory sigs = ["owner()", "transferOwnership(address)", "upgradeTo(address)", "withdraw()", "admin()"];
        for (uint256 i = 0; i < sigs.length; i++) {
            (bool ok,) = address(reg).call(abi.encodeWithSignature(sigs[i], address(1)));
            assertFalse(ok, sigs[i]);
        }
    }

    function test_ZeroTreasuryRelayReverts() public {
        vm.expectRevert(R.ZeroAddress.selector);
        reg.bumpPolicyEpochWithSig(address(0), 0, bytes32(uint256(1)), T0 + 1, "");
    }
}
