// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TreasuryTransferAgentPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferAgentPolicyRegistry.sol";
import {BadSigner, ReentrantSigner} from "./helpers/AgentMocks.sol";
import {AgentRegTestBase} from "./TreasuryTransferAgentPolicyRegistry.Base.t.sol";

/// @notice (9) gas-bounded hostile ERC-1271 signers and (10) nonReentrant.
contract TreasuryTransferAgentPolicyRegistryBadSignerTest is AgentRegTestBase {
    uint256 internal constant KINDS = 9;
    uint256 internal constant GAS_BOUND = 600_000;
    bytes internal constant JUNK_SIG = hex"1234";

    // ------------------------------------------------------------------ helpers
    function _agentBundle(address badAgent, uint256 nonce) internal view returns (Bundle memory b) {
        R.AgentPolicyGrant memory g = _grant(treasury, badAgent, 1);
        b.g = g;
        b.tSig = _sign(T_PK, reg.agentPolicyGrantDigest(g));
        b.i = _intent(g, 10, nonce);
        b.aSig = JUNK_SIG;
    }

    /// @dev Calls with 2M gas, returns (ok, revertData, gasUsed).
    function _measure(bytes memory cd, bool isStatic) internal returns (bool ok, bytes memory ret, uint256 used) {
        uint256 g0 = gasleft();
        if (isStatic) {
            (ok, ret) = address(reg).staticcall{gas: 2_000_000}(cd);
        } else {
            (ok, ret) = address(reg).call{gas: 2_000_000}(cd);
        }
        used = g0 - gasleft();
    }

    // ------------------------------------------------------------------ bad AGENT signers
    function test_BadAgentSigners_AllRejectedAndGasBounded() public {
        for (uint256 k = 0; k < KINDS; k++) {
            BadSigner bad = new BadSigner(BadSigner.Kind(k));
            vm.prank(treasury);
            reg.configurePolicy(_cfg(true, address(bad), 0, TTL));
            vm.startPrank(treasury);
            reg.setRouteCommitment(1, ROUTE1, true);
            vm.stopPrank();
            Bundle memory b = _agentBundle(address(bad), k + 1);
            bytes32 ih = reg.agentExecutionIntentDigest(b.i);

            bytes memory cd = abi.encodeCall(R.verifyAgentExecution, (b.g, b.tSig, b.i, b.aSig));
            (bool ok, bytes memory ret, uint256 used) = _measure(cd, true);
            assertFalse(ok, "verify must fail");
            assertEq(ret, abi.encodeWithSelector(R.InvalidAgentSignature.selector, address(bad), ih));
            assertLt(used, GAS_BOUND, "verify gas unbounded");

            bytes memory ccd = abi.encodeCall(R.consumeAgentExecution, (b.g, b.tSig, b.i, b.aSig));
            (ok, ret, used) = _measure(ccd, false);
            assertFalse(ok, "consume must fail");
            assertEq(_revertSel(ret), R.InvalidAgentSignature.selector);
            assertLt(used, GAS_BOUND, "consume gas unbounded");
            assertFalse(reg.consumedIntents(ih));
            assertEq(reg.totalSpent(reg.agentPolicyGrantDigest(b.g)), 0);
            if (BadSigner.Kind(k) == BadSigner.Kind.StateWrite) assertEq(bad.counter(), 0, "state write leaked");
        }
    }

    function test_InfiniteLoopAgent_VerifyGasBoundedBelow600k() public {
        BadSigner bad = new BadSigner(BadSigner.Kind.InfiniteLoop);
        vm.startPrank(treasury);
        reg.configurePolicy(_cfg(true, address(bad), 0, TTL));
        reg.setRouteCommitment(1, ROUTE1, true);
        vm.stopPrank();
        Bundle memory b = _agentBundle(address(bad), 1);
        bytes memory cd = abi.encodeCall(R.verifyAgentExecution, (b.g, b.tSig, b.i, b.aSig));
        (bool ok,, uint256 used) = _measure(cd, true);
        assertFalse(ok);
        assertGe(used, 500_000, "signer was given the full capped stipend");
        assertLt(used, GAS_BOUND);
    }

    function test_OuterCallRetainsGasToRevertCleanly_Agent() public {
        BadSigner bad = new BadSigner(BadSigner.Kind.InfiniteLoop);
        vm.startPrank(treasury);
        reg.configurePolicy(_cfg(true, address(bad), 0, TTL));
        reg.setRouteCommitment(1, ROUTE1, true);
        vm.stopPrank();
        Bundle memory b = _agentBundle(address(bad), 1);
        bytes memory ccd = abi.encodeCall(R.consumeAgentExecution, (b.g, b.tSig, b.i, b.aSig));
        // Only 700k supplied: signer burns its 500k cap, the registry still has gas to revert with the error.
        (bool ok, bytes memory ret) = address(reg).call{gas: 700_000}(ccd);
        assertFalse(ok);
        assertEq(_revertSel(ret), R.InvalidAgentSignature.selector, "must be a clean InvalidAgentSignature revert");
    }

    // ------------------------------------------------------------------ bad TREASURY signers
    function test_BadTreasurySigners_AllRejectedAndGasBounded() public {
        for (uint256 k = 0; k < KINDS; k++) {
            address t = address(new BadSigner(BadSigner.Kind(k)));
            vm.startPrank(t);
            reg.configurePolicy(_cfg(true, agent, 0, TTL));
            reg.setRouteCommitment(1, ROUTE1, true);
            vm.stopPrank();
            _badTreasuryVerify(t, k);
            _badTreasuryRelay(t, k);
        }
    }

    function _badTreasuryVerify(address t, uint256 k) internal {
        R.AgentPolicyGrant memory g = _grant(t, agent, 1);
        R.AgentExecutionIntent memory i = _intent(g, 10, k + 1);
        bytes memory aSig = _sign(A_PK, reg.agentExecutionIntentDigest(i));
        bytes memory cd = abi.encodeCall(R.verifyAgentExecution, (g, JUNK_SIG, i, aSig));
        (bool ok, bytes memory ret, uint256 used) = _measure(cd, true);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(R.InvalidTreasurySignature.selector, t, reg.agentPolicyGrantDigest(g)));
        assertLt(used, GAS_BOUND);
    }

    function _badTreasuryRelay(address t, uint256 k) internal {
        bytes32 nonce = bytes32(k + 1);
        uint256 ep = _epochOf(t);
        Env memory e = _env(t, R.AdminAction.BumpPolicyEpoch, "", ep, nonce, T0 + 100, X_PK);
        bytes32 d = _mAdmin(address(reg), t, uint8(R.AdminAction.BumpPolicyEpoch), keccak256(""), ep, nonce, T0 + 100);
        (bool ok, bytes memory ret, uint256 used) = _measure(_relayCd(R.AdminAction.BumpPolicyEpoch, "", e), false);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(R.InvalidSignature.selector, t, d));
        assertLt(used, GAS_BOUND);
        assertFalse(reg.usedAdminNonces(t, nonce));
        assertEq(_epochOf(t), ep);
    }

    function test_OuterCallRetainsGasToRevertCleanly_Treasury() public {
        BadSigner bad = new BadSigner(BadSigner.Kind.InfiniteLoop);
        address t = address(bad);
        Env memory e = _env(t, R.AdminAction.PauseAgent, "", 0, bytes32(uint256(1)), T0 + 100, X_PK);
        bytes memory rcd = _relayCd(R.AdminAction.PauseAgent, "", e);
        (bool ok, bytes memory ret) = address(reg).call{gas: 700_000}(rcd);
        assertFalse(ok);
        assertEq(_revertSel(ret), R.InvalidSignature.selector);
    }

    // ------------------------------------------------------------------ nonReentrant
    function _reentrantAgentSetup(bool magicIfReentrySucceeds, bytes memory attack)
        internal
        returns (ReentrantSigner s, Bundle memory b)
    {
        s = new ReentrantSigner();
        vm.startPrank(treasury);
        reg.configurePolicy(_cfg(true, address(s), 0, TTL));
        reg.setRouteCommitment(1, ROUTE1, true);
        vm.stopPrank();
        b = _agentBundle(address(s), 1);
        if (attack.length == 0) {
            // attack = consume of a second, otherwise valid intent of the same grant
            R.AgentExecutionIntent memory i2 = _intent(b.g, 10, 2);
            attack = abi.encodeCall(R.consumeAgentExecution, (b.g, b.tSig, i2, JUNK_SIG));
        }
        s.configure(address(reg), attack, magicIfReentrySucceeds);
    }

    function test_Reentrancy_ConsumeCannotReenterConsume() public {
        (ReentrantSigner s, Bundle memory b) = _reentrantAgentSetup(false, "");
        bytes32 gh = reg.agentPolicyGrantDigest(b.g);
        R.AgentExecutionIntent memory i2 = _intent(b.g, 10, 2);
        _consume(b); // signer vouches only because the nested consume FAILED
        assertTrue(reg.consumedIntents(reg.agentExecutionIntentDigest(b.i)));
        assertFalse(reg.consumedIntents(reg.agentExecutionIntentDigest(i2)), "nested intent must not be consumed");
        assertEq(reg.totalSpent(gh), 10);
        assertEq(s.target(), address(reg));
    }

    function test_Reentrancy_NestedSuccessWouldInvalidateOuter() public {
        // The signer only vouches if the nested consume succeeds; since it cannot, the outer call fails closed.
        (, Bundle memory b) = _reentrantAgentSetup(true, "");
        vm.expectRevert(
            abi.encodeWithSelector(R.InvalidAgentSignature.selector, b.g.agentKey, reg.agentExecutionIntentDigest(b.i))
        );
        reg.consumeAgentExecution(b.g, b.tSig, b.i, b.aSig);
        assertEq(reg.totalSpent(reg.agentPolicyGrantDigest(b.g)), 0);
    }

    function test_Reentrancy_ConsumeCannotReenterAdmin() public {
        // nested call: signer (as msg.sender) bumps its own policy epoch -> must fail
        (ReentrantSigner s, Bundle memory b) =
            _reentrantAgentSetup(false, abi.encodeCall(R.bumpPolicyEpoch, ()));
        _consume(b);
        assertEq(_epochOf(address(s)), 0, "nested admin call must not have run");
        assertTrue(reg.consumedIntents(reg.agentExecutionIntentDigest(b.i)));
    }

    function test_Reentrancy_RelayedAdminCannotReenterAdmin() public {
        ReentrantSigner s = new ReentrantSigner();
        address t = address(s);
        // nested attempt: the treasury contract itself calls bumpPolicyEpoch during signature validation
        s.configure(address(reg), abi.encodeCall(R.bumpPolicyEpoch, ()), false);
        Env memory e = _env(t, R.AdminAction.BumpPolicyEpoch, "", 0, bytes32(uint256(1)), T0 + 100, X_PK);
        vm.prank(relayer);
        reg.bumpPolicyEpochWithSig(t, 0, bytes32(uint256(1)), T0 + 100, e.sig);
        assertEq(_epochOf(t), 1, "exactly one bump: nested call failed");

        // if the signer insists the nested call must succeed, the relay fails closed
        ReentrantSigner s2 = new ReentrantSigner();
        s2.configure(address(reg), abi.encodeCall(R.bumpPolicyEpoch, ()), true);
        Env memory e2 = _env(address(s2), R.AdminAction.BumpPolicyEpoch, "", 0, bytes32(uint256(1)), T0 + 100, X_PK);
        bytes32 d = _mAdmin(address(reg), address(s2), 6, keccak256(""), 0, bytes32(uint256(1)), T0 + 100);
        vm.expectRevert(abi.encodeWithSelector(R.InvalidSignature.selector, address(s2), d));
        reg.bumpPolicyEpochWithSig(address(s2), 0, bytes32(uint256(1)), T0 + 100, e2.sig);
        assertEq(_epochOf(address(s2)), 0);
    }

    function test_Reentrancy_RelayedAdminCannotReenterConsume() public {
        ReentrantSigner s = new ReentrantSigner();
        address t = address(s);
        vm.startPrank(t);
        reg.configurePolicy(_cfg(true, agent, 0, TTL));
        reg.setRouteCommitment(1, ROUTE1, true);
        vm.stopPrank();
        R.AgentPolicyGrant memory g = _grant(t, agent, 1);
        // treasury sig for the grant is produced by the contract itself (vouches only if nested call failed)
        R.AgentExecutionIntent memory i = _intent(g, 10, 1);
        bytes memory aSig = _sign(A_PK, reg.agentExecutionIntentDigest(i));
        s.configure(address(reg), abi.encodeCall(R.consumeAgentExecution, (g, JUNK_SIG, i, aSig)), false);
        // outer consume (treasury = signer). Nested consume of the very same intent must fail to re-enter.
        reg.consumeAgentExecution(g, JUNK_SIG, i, aSig);
        assertEq(reg.totalSpent(reg.agentPolicyGrantDigest(g)), 10, "spent exactly once");
    }
}
