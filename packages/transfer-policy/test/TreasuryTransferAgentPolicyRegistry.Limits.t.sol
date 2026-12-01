// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TreasuryTransferAgentPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferAgentPolicyRegistry.sol";
import {MockSCA} from "./helpers/AgentMocks.sol";
import {AgentRegTestBase} from "./TreasuryTransferAgentPolicyRegistry.Base.t.sol";

/// @notice (6) intent/limit/signature reverts, (7) period math, (8) epoch invalidation.
contract TreasuryTransferAgentPolicyRegistryLimitsTest is AgentRegTestBase {
    uint256 internal constant N = 0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFE_BAAE_DCE6;
    uint256 internal constant HALF_N = N / 2;

    function setUp() public override {
        super.setUp();
        _configureTreasury(treasury, agent);
    }

    function _g() internal view returns (R.AgentPolicyGrant memory) {
        return _grant(treasury, agent, 1);
    }

    function _b(uint256 amount, uint256 nonce) internal view returns (Bundle memory) {
        return _bundle(_g(), amount, nonce, T_PK, A_PK);
    }

    function _verifyExpect(Bundle memory b, bytes memory err) internal {
        vm.expectRevert(err);
        reg.verifyAgentExecution(b.g, b.tSig, b.i, b.aSig);
    }

    function _resignIntent(Bundle memory b) internal view {
        b.aSig = _sign(A_PK, reg.agentExecutionIntentDigest(b.i));
    }

    // ============================================================ intent checks
    function test_Intent_TreasuryMismatch() public {
        Bundle memory b = _b(10, 1);
        b.i.treasuryAccount = relayer;
        _verifyExpect(b, abi.encodeWithSelector(R.TreasuryMismatch.selector));
    }

    function test_Intent_GrantHashMismatch_GrantTamperedAfterSigning() public {
        Bundle memory b = _b(10, 1);
        b.g.totalLimitUsdCents += 1; // grant changed after intent/signatures were produced
        _verifyExpect(b, abi.encodeWithSelector(R.GrantHashMismatch.selector));
        // an intent over a different grant hash entirely
        b = _b(10, 2);
        b.i.grantHash = keccak256("other");
        _verifyExpect(b, abi.encodeWithSelector(R.GrantHashMismatch.selector));
    }

    function test_Intent_RevokedGrant() public {
        // pre-compute the digest the grant will have after the revoking action bumps the epoch
        R.AgentPolicyGrant memory g = _g();
        g.policyEpoch += 1;
        bytes32 gh = reg.agentPolicyGrantDigest(g);
        vm.prank(treasury);
        reg.revokeGrant(gh);
        assertEq(_epochOf(treasury), g.policyEpoch);
        Bundle memory b = _bundle(g, 10, 1, T_PK, A_PK);
        _verifyExpect(b, abi.encodeWithSelector(R.GrantIsRevoked.selector));
        vm.expectRevert(R.GrantIsRevoked.selector);
        reg.consumeAgentExecution(b.g, b.tSig, b.i, b.aSig);
    }

    function test_Intent_ZeroPayloadAndZeroNonce() public {
        Bundle memory b = _b(10, 1);
        b.i.payloadCommitment = bytes32(0);
        _verifyExpect(b, abi.encodeWithSelector(R.ZeroCommitment.selector));
        b = _b(10, 1);
        b.i.intentNonce = bytes32(0);
        _verifyExpect(b, abi.encodeWithSelector(R.ZeroCommitment.selector));
    }

    function test_Intent_AmountZeroAndAboveMax() public {
        Bundle memory b = _b(0, 1);
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidAmount.selector));
        b = _b(101, 2);
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidAmount.selector));
        b = _b(type(uint256).max, 3);
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidAmount.selector));
    }

    function test_Intent_Expired() public {
        Bundle memory b = _b(10, 1);
        b.i.deadline = uint64(block.timestamp - 1);
        _resignIntent(b);
        _verifyExpect(b, abi.encodeWithSelector(R.IntentExpired.selector, b.i.deadline));
        b.i.deadline = 0;
        _resignIntent(b);
        _verifyExpect(b, abi.encodeWithSelector(R.IntentExpired.selector, uint64(0)));
        // deadline == now is still valid
        b.i.deadline = uint64(block.timestamp);
        _resignIntent(b);
        reg.verifyAgentExecution(b.g, b.tSig, b.i, b.aSig);
    }

    function test_Intent_TtlExceeded() public {
        Bundle memory b = _b(10, 1);
        b.i.deadline = uint64(block.timestamp + TTL + 1);
        _resignIntent(b);
        _verifyExpect(b, abi.encodeWithSelector(R.IntentTtlExceeded.selector, TTL));
        b.i.deadline = type(uint64).max;
        _resignIntent(b);
        _verifyExpect(b, abi.encodeWithSelector(R.IntentTtlExceeded.selector, TTL));
        b.i.deadline = uint64(block.timestamp + TTL);
        _resignIntent(b);
        reg.verifyAgentExecution(b.g, b.tSig, b.i, b.aSig);
    }

    function test_Intent_ReplayOfConsumedIntent() public {
        Bundle memory b = _b(10, 1);
        _consume(b);
        vm.expectRevert(R.IntentAlreadyConsumed.selector);
        reg.consumeAgentExecution(b.g, b.tSig, b.i, b.aSig);
        _verifyExpect(b, abi.encodeWithSelector(R.IntentAlreadyConsumed.selector));
        assertEq(reg.totalSpent(reg.agentPolicyGrantDigest(b.g)), 10);
    }

    function test_Intent_AmountTamperedAfterAgentSigned() public {
        Bundle memory b = _b(10, 1);
        b.i.amountUsdCents = 11;
        bytes32 ih = reg.agentExecutionIntentDigest(b.i);
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidAgentSignature.selector, agent, ih));
    }

    // ============================================================ signatures
    function test_Sig_BadTreasurySignature() public {
        Bundle memory b = _b(10, 1);
        b.tSig = _sign(X_PK, reg.agentPolicyGrantDigest(b.g));
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidTreasurySignature.selector, treasury, reg.agentPolicyGrantDigest(b.g)));
    }

    function test_Sig_BadAgentSignature() public {
        Bundle memory b = _b(10, 1);
        b.aSig = _sign(X_PK, reg.agentExecutionIntentDigest(b.i));
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidAgentSignature.selector, agent, reg.agentExecutionIntentDigest(b.i)));
    }

    function test_Sig_AgentSignsWithTreasuryKey() public {
        Bundle memory b = _b(10, 1);
        b.aSig = _sign(T_PK, reg.agentExecutionIntentDigest(b.i));
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidAgentSignature.selector, agent, reg.agentExecutionIntentDigest(b.i)));
    }

    function test_Sig_TreasurySignsGrantWithAgentKey() public {
        Bundle memory b = _b(10, 1);
        b.tSig = _sign(A_PK, reg.agentPolicyGrantDigest(b.g));
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidTreasurySignature.selector, treasury, reg.agentPolicyGrantDigest(b.g)));
    }

    function test_Sig_TreasurySignatureOverIntentDigestRejected() public {
        Bundle memory b = _b(10, 1);
        b.tSig = _sign(T_PK, reg.agentExecutionIntentDigest(b.i));
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidTreasurySignature.selector, treasury, reg.agentPolicyGrantDigest(b.g)));
    }

    function test_Sig_AgentSignatureOverGrantDigestRejected() public {
        Bundle memory b = _b(10, 1);
        b.aSig = _sign(A_PK, reg.agentPolicyGrantDigest(b.g));
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidAgentSignature.selector, agent, reg.agentExecutionIntentDigest(b.i)));
    }

    function test_Sig_SwappedSignaturesRejected() public {
        Bundle memory b = _b(10, 1);
        (b.tSig, b.aSig) = (b.aSig, b.tSig);
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidTreasurySignature.selector, treasury, reg.agentPolicyGrantDigest(b.g)));
    }

    function test_Sig_BadLengthsRejected() public {
        Bundle memory b = _b(10, 1);
        bytes32 gh = reg.agentPolicyGrantDigest(b.g);
        bytes memory good = b.tSig;
        b.tSig = "";
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidTreasurySignature.selector, treasury, gh));
        b.tSig = bytes.concat(good, hex"00");
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidTreasurySignature.selector, treasury, gh));
        b.tSig = new bytes(64);
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidTreasurySignature.selector, treasury, gh));
    }

    function test_Sig_HighSMalleatedSignatureRejected() public {
        Bundle memory b = _b(10, 1);
        bytes32 gh = reg.agentPolicyGrantDigest(b.g);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(T_PK, gh);
        assertLe(uint256(s), HALF_N);
        bytes32 sHigh = bytes32(N - uint256(s));
        uint8 vFlip = v == 27 ? 28 : 27;
        b.tSig = abi.encodePacked(r, sHigh, vFlip); // would recover the same signer without the low-s rule
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidTreasurySignature.selector, treasury, gh));
    }

    function test_Sig_SCAWithWrongOwnerRejected() public {
        MockSCA asca = new MockSCA(vm.addr(0xFEED));
        vm.prank(treasury);
        reg.setAgentKey(address(asca));
        R.AgentPolicyGrant memory g = _grant(treasury, address(asca), 1);
        Bundle memory b = _bundle(g, 10, 1, T_PK, AO_PK); // AO_PK is not asca's owner
        _verifyExpect(b, abi.encodeWithSelector(R.InvalidAgentSignature.selector, address(asca), reg.agentExecutionIntentDigest(b.i)));
    }

    // ============================================================ (7) period math
    function test_CurrentPeriodIndex_Anchoring() public view {
        R.AgentPolicyGrant memory g = _g();
        uint64 iv = g.refreshIntervalSeconds;
        assertEq(reg.currentPeriodIndex(g, g.validAfter), 0);
        assertEq(reg.currentPeriodIndex(g, g.validAfter + iv - 1), 0);
        assertEq(reg.currentPeriodIndex(g, g.validAfter + iv), 1);
        assertEq(reg.currentPeriodIndex(g, g.validAfter + 2 * iv - 1), 1);
        assertEq(reg.currentPeriodIndex(g, g.validAfter + 2 * iv), 2);
    }

    function test_CurrentPeriodIndex_BeforeValidAfterAndZeroIntervalRevert() public {
        R.AgentPolicyGrant memory g = _g();
        vm.expectRevert(R.InvalidGrant.selector);
        reg.currentPeriodIndex(g, g.validAfter - 1);
        g.refreshIntervalSeconds = 0;
        vm.expectRevert(R.InvalidGrant.selector);
        reg.currentPeriodIndex(g, g.validAfter);
    }

    function _consumeAt(R.AgentPolicyGrant memory g, uint256 amount, uint256 nonce) internal returns (uint256 pi) {
        Bundle memory b = _bundle(g, amount, nonce, T_PK, A_PK);
        (,, pi) = _consume(b);
    }

    function test_PeriodSpendResets_TotalNeverResets() public {
        R.AgentPolicyGrant memory g = _g(); // max 100 / period 500 / total 2000, 1 day
        bytes32 gh = reg.agentPolicyGrantDigest(g);
        for (uint256 k = 0; k < 5; k++) {
            assertEq(_consumeAt(g, 100, k + 1), 0);
        }
        assertEq(reg.periodSpent(gh, 0), 500);
        Bundle memory b = _b(1, 100);
        _verifyExpect(b, abi.encodeWithSelector(R.PeriodLimitExceeded.selector, 0, 0));
        // one second before the boundary: still period 0
        vm.warp(g.validAfter + g.refreshIntervalSeconds - 1);
        b = _b(1, 101);
        _verifyExpect(b, abi.encodeWithSelector(R.PeriodLimitExceeded.selector, 0, 0));
        // exactly at the boundary: period 1 with a fresh period budget
        vm.warp(g.validAfter + g.refreshIntervalSeconds);
        assertEq(_consumeAt(g, 100, 102), 1);
        assertEq(reg.periodSpent(gh, 1), 100);
        assertEq(reg.periodSpent(gh, 0), 500, "old period untouched");
        assertEq(reg.totalSpent(gh), 600);
        // go through periods until the lifetime cap (2000) bites
        uint256 nonce = 200;
        for (uint256 p = 1; p < 4; p++) {
            vm.warp(g.validAfter + p * g.refreshIntervalSeconds);
            uint256 room = 500 - reg.periodSpent(gh, p);
            while (room > 0) {
                _consumeAt(g, 100, nonce++);
                room -= 100;
            }
        }
        assertEq(reg.totalSpent(gh), 2000);
        vm.warp(g.validAfter + 4 * g.refreshIntervalSeconds);
        b = _b(1, 999);
        _verifyExpect(b, abi.encodeWithSelector(R.TotalLimitExceeded.selector, 0));
    }

    function test_PeriodLimitExceeded_ReportsRemaining() public {
        R.AgentPolicyGrant memory g = _g();
        for (uint256 k = 0; k < 4; k++) _consumeAt(g, 100, k + 1);
        _consumeAt(g, 50, 10); // 450 spent
        Bundle memory b = _b(60, 11);
        _verifyExpect(b, abi.encodeWithSelector(R.PeriodLimitExceeded.selector, 0, 50));
        vm.expectRevert(abi.encodeWithSelector(R.PeriodLimitExceeded.selector, 0, 50));
        reg.consumeAgentExecution(b.g, b.tSig, b.i, b.aSig);
        _consumeAt(g, 50, 12); // exactly the remainder is fine
    }

    function test_TotalLimitExceeded_ReportsRemaining() public {
        R.AgentPolicyGrant memory g = _g();
        g.totalLimitUsdCents = 750;
        for (uint256 k = 0; k < 5; k++) _consumeAt(g, 100, k + 1);
        vm.warp(g.validAfter + g.refreshIntervalSeconds);
        _consumeAt(g, 100, 10);
        _consumeAt(g, 100, 11); // 700 total
        Bundle memory b = _bundle(g, 100, 12, T_PK, A_PK);
        _verifyExpect(b, abi.encodeWithSelector(R.TotalLimitExceeded.selector, 50));
        _consumeAt(g, 50, 13);
        assertEq(reg.totalSpent(reg.agentPolicyGrantDigest(g)), 750);
    }

    // ============================================================ (8) epoch invalidation
    function _keep(uint256 i) internal view returns (R.AdminAction, bytes memory) {
        if (i == 0) return (R.AdminAction.ConfigurePolicy, abi.encode(_cfg(true, agent, 0, TTL)));
        if (i == 1) return (R.AdminAction.SetEnabled, abi.encode(true));
        if (i == 2) return (R.AdminAction.SetAgentKey, abi.encode(agent));
        if (i == 3) return (R.AdminAction.SetRouteCommitment, abi.encode(uint8(1), ROUTE1, true));
        if (i == 4) return (R.AdminAction.RevokeGrant, abi.encode(SOME_GRANT));
        if (i == 5) return (R.AdminAction.PauseAgent, abi.encode());
        return (R.AdminAction.BumpPolicyEpoch, abi.encode());
    }

    function test_EveryAdminActionInvalidatesPreviousGrant() public {
        for (uint256 i = 0; i < 7; i++) {
            Bundle memory old = _b(10, i + 1);
            reg.verifyAgentExecution(old.g, old.tSig, old.i, old.aSig); // valid before
            uint256 e0 = _epochOf(treasury);
            (R.AdminAction a, bytes memory p) = _keep(i);
            vm.prank(treasury);
            (bool ok,) = address(reg).call(_directCd(a, p));
            assertTrue(ok);
            if (i == 5) {
                _verifyExpect(old, abi.encodeWithSelector(R.PolicyDisabled.selector));
                vm.prank(treasury);
                reg.setEnabled(true); // re-enable
            } else {
                _verifyExpect(old, abi.encodeWithSelector(R.InvalidEpoch.selector, e0 + 1, e0));
            }
            // the old grant stays dead even after re-enabling...
            _verifyExpect(old, abi.encodeWithSelector(R.InvalidEpoch.selector, _epochOf(treasury), e0));
            // ...but a re-signed grant at the new epoch works
            Bundle memory fresh = _b(10, i + 100);
            _consume(fresh);
        }
    }

    function test_RevokingGrantKillsIt_AndResignedGrantGetsFreshBudget() public {
        R.AgentPolicyGrant memory g = _g();
        for (uint256 k = 0; k < 5; k++) _consumeAt(g, 100, k + 1); // period budget exhausted
        bytes32 gh = reg.agentPolicyGrantDigest(g);
        vm.prank(treasury);
        reg.revokeGrant(gh);
        Bundle memory old = _bundle(g, 1, 50, T_PK, A_PK);
        _verifyExpect(old, abi.encodeWithSelector(R.InvalidEpoch.selector, g.policyEpoch + 1, g.policyEpoch));
        // Design note: limits are keyed by grant digest (which includes the epoch), so an
        // identical grant re-signed at the new epoch starts with fresh period/total budgets.
        R.AgentPolicyGrant memory g2 = _g();
        assertNotEq(reg.agentPolicyGrantDigest(g2), gh);
        _consumeAt(g2, 100, 60);
        assertEq(reg.totalSpent(reg.agentPolicyGrantDigest(g2)), 100);
    }

    function test_PauseBlocksAndReenableWithResignedGrantWorks() public {
        Bundle memory old = _b(10, 1);
        vm.prank(treasury);
        reg.pauseAgent();
        _verifyExpect(old, abi.encodeWithSelector(R.PolicyDisabled.selector));
        Bundle memory attempt = _b(10, 2);
        vm.expectRevert(R.PolicyDisabled.selector);
        reg.consumeAgentExecution(attempt.g, attempt.tSig, attempt.i, attempt.aSig);
        vm.prank(treasury);
        reg.setEnabled(true);
        _consume(_b(10, 3));
    }
}
